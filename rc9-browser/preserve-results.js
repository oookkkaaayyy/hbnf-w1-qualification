'use strict';
const fs=require('node:fs'),path=require('node:path');
const repo=process.env.GITHUB_REPOSITORY,branch=process.env.GITHUB_REF_NAME,expected=process.env.GITHUB_SHA,token=process.env.GITHUB_TOKEN;
if(!repo||!branch||!expected||!token)throw Error('Missing GitHub Actions context for evidence preservation');
const root=path.resolve(__dirname,'artifacts'),files=[];
function walk(dir){for(const e of fs.readdirSync(dir,{withFileTypes:true})){const f=path.join(dir,e.name);if(e.isDirectory())walk(f);else files.push(f)}}
walk(root);files.push(path.resolve(__dirname,'source-manifest.json'));
async function api(url,method='GET',body){const r=await fetch(`https://api.github.com${url}`,{method,headers:{Authorization:`Bearer ${token}`,Accept:'application/vnd.github+json','X-GitHub-Api-Version':'2022-11-28','Content-Type':'application/json'},body:body?JSON.stringify(body):undefined});const t=await r.text();if(!r.ok)throw Error(`${method} ${url} ${r.status}: ${t.slice(0,500)}`);return t?JSON.parse(t):{}}
(async()=>{
 const ref=await api(`/repos/${repo}/git/ref/heads/${encodeURIComponent(branch)}`);if(ref.object.sha!==expected)throw Error(`Branch moved during qualification: expected ${expected}, found ${ref.object.sha}`);
 const commit=await api(`/repos/${repo}/git/commits/${expected}`),elements=[];
 for(const file of files){const rel=path.relative(path.resolve(__dirname,'..'),file).replaceAll(path.sep,'/');const content=fs.readFileSync(file).toString('base64');const blob=await api(`/repos/${repo}/git/blobs`,'POST',{content,encoding:'base64'});elements.push({path:`qualification-results/rc9/${rel.startsWith('artifacts/')?rel.slice('artifacts/'.length):rel.split('/').pop()}`,mode:'100644',type:'blob',sha:blob.sha})}
 const tree=await api(`/repos/${repo}/git/trees`,'POST',{base_tree:commit.tree.sha,tree:elements});
 const next=await api(`/repos/${repo}/git/commits`,'POST',{message:'Record RC9 browser screenshots and qualification results',tree:tree.sha,parents:[expected]});
 await api(`/repos/${repo}/git/refs/heads/${encodeURIComponent(branch)}`,'PATCH',{sha:next.sha,force:false});
 console.log(JSON.stringify({evidenceCommit:next.sha,files:elements.map(e=>e.path),parent:expected}));
})().catch(e=>{console.error(e.stack||e);process.exit(1)});
