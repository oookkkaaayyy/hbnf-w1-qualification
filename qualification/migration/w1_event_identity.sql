-- Event identity for the single global tag lifecycle. Existing rows are legacy Skins rows.
alter table public.hbnf_round_tag_entries add column if not exists event_type text not null default 'skins';
alter table public.hbnf_round_available_tags add column if not exists event_type text not null default 'skins';
alter table public.hbnf_round_tag_finalizations add column if not exists event_type text not null default 'skins';
alter table public.hbnf_round_tag_finalizations add column if not exists finalization_order bigint;
alter table public.hbnf_tag_authority_state add column if not exists latest_finalized_event_type text;
alter table public.hbnf_tag_authority_state add column if not exists latest_finalization_order bigint;
alter table public.hbnf_round_tag_entries add constraint hbnf_round_tag_entries_event_type_check check (event_type in ('skins','glow')) not valid;
alter table public.hbnf_round_available_tags add constraint hbnf_round_available_tags_event_type_check check (event_type in ('skins','glow')) not valid;
alter table public.hbnf_round_tag_finalizations add constraint hbnf_round_tag_finalizations_event_type_check check (event_type in ('skins','glow')) not valid;
alter table public.hbnf_round_tag_entries validate constraint hbnf_round_tag_entries_event_type_check;
alter table public.hbnf_round_available_tags validate constraint hbnf_round_available_tags_event_type_check;
alter table public.hbnf_round_tag_finalizations validate constraint hbnf_round_tag_finalizations_event_type_check;

do $$ declare t text; pk_name text; cols text[]; begin
  foreach t in array array['hbnf_round_tag_entries','hbnf_round_available_tags','hbnf_round_tag_finalizations'] loop
    select c.conname, array_agg(a.attname order by u.ord) into pk_name, cols
    from pg_constraint c
    cross join lateral unnest(c.conkey) with ordinality u(attnum,ord)
    join pg_attribute a on a.attrelid=c.conrelid and a.attnum=u.attnum
    where c.conrelid=format('public.%I',t)::regclass and c.contype='p'
    group by c.conname;
    if pk_name is not null and not ('event_type'=any(cols)) then
      execute format('alter table public.%I drop constraint %I',t,pk_name);
      if t='hbnf_round_tag_entries' then execute format('alter table public.%I add primary key(round_date,event_type,player_key)',t);
      elsif t='hbnf_round_available_tags' then execute format('alter table public.%I add primary key(round_date,event_type,tag_number)',t);
      else execute format('alter table public.%I add primary key(round_date,event_type)',t); end if;
    end if;
  end loop;
end $$;

create sequence if not exists public.hbnf_tag_finalization_order_seq;
with ordered as (select ctid,row_number() over(order by finalized_at,round_date,event_type) as n from public.hbnf_round_tag_finalizations where finalization_order is null)
update public.hbnf_round_tag_finalizations f set finalization_order=o.n from ordered o where f.ctid=o.ctid;
select setval('public.hbnf_tag_finalization_order_seq',greatest(coalesce((select max(finalization_order) from public.hbnf_round_tag_finalizations),0),1),(select coalesce(max(finalization_order),0)>0 from public.hbnf_round_tag_finalizations));

update public.hbnf_tag_authority_state a set
 latest_finalized_round=f.round_date, latest_finalized_event_type=f.event_type, latest_finalization_order=f.finalization_order
from (select round_date,event_type,finalization_order from public.hbnf_round_tag_finalizations order by round_date desc,finalization_order desc limit 1) f where a.id=1 and (a.latest_finalized_event_type is null or a.latest_finalization_order is null) and f.round_date=a.latest_finalized_round;

create or replace function public.hbnf_finalize_round_tags_v3(
  p_round_date date,
  p_event_type text,
  p_assignments jsonb,
  p_available_tags jsonb,
  p_client_edit_id uuid,
  p_expected_round_revision bigint,
  p_expected_authority_revision bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  item jsonb;
  v_key text; v_name text; v_status text; v_tag integer; v_source text; v_notes text;
  v_revision bigint; v_current_revision bigint; v_state jsonb; v_bag_tags jsonb;
  v_players jsonb; v_manual jsonb; v_current_entries jsonb; v_current_available_tags jsonb;
  v_authority public.hbnf_tag_authority_state%rowtype;
  v_existing public.hbnf_round_tag_finalizations%rowtype;
  v_has_round boolean; v_apply_current boolean; v_idempotent boolean := false;
  v_existing_round_revision bigint;
  v_latest_finalized_round date;
  v_event_order bigint;
  v_latest_order bigint;
  v_latest_type text;
  v_edit_id uuid := coalesce(p_client_edit_id,gen_random_uuid());
  v_finalized_at timestamptz := clock_timestamp();
begin
  if p_round_date is null then raise exception 'round_date is required'; end if;
  if p_event_type not in ('skins','glow') and p_event_type !~ '^tag-challenge:[A-Za-z0-9_-]{1,120}$' then
    raise exception 'event_type must identify Skins, Glow, or a Tag Challenge round';
  end if;
  if jsonb_typeof(coalesce(p_assignments,'[]'::jsonb)) <> 'array' then raise exception 'assignments must be an array'; end if;
  if jsonb_typeof(coalesce(p_available_tags,'[]'::jsonb)) <> 'array' then raise exception 'available_tags must be an array'; end if;
  if jsonb_array_length(coalesce(p_assignments,'[]'::jsonb)) > 200 then raise exception 'assignments exceeds 200 rows'; end if;
  if jsonb_array_length(coalesce(p_available_tags,'[]'::jsonb)) > 200 then raise exception 'available_tags exceeds 200 rows'; end if;

  -- Shared lock order serializes finalize and manual-holder updates.
  select state_json into v_state from public.league_state where id=1 for update;
  if not found then raise exception 'league_state row 1 is required'; end if;
  select a.* into v_authority from public.hbnf_tag_authority_state as a where a.id=1 for update;
  if not found then raise exception 'tag authority row 1 is required'; end if;
  select f.* into v_existing from public.hbnf_round_tag_finalizations as f where f.round_date=p_round_date and f.event_type=p_event_type for update;
  v_has_round := found;
  v_existing_round_revision := case when v_has_round then v_existing.revision else 0 end;

  if v_has_round and v_existing.client_edit_id=v_edit_id then
    if v_existing.assignments is distinct from coalesce(p_assignments,'[]'::jsonb)
       or v_existing.available_tags is distinct from coalesce(p_available_tags,'[]'::jsonb) then
      return jsonb_build_object('status','conflict','reason','edit_id_reused','revision',v_existing.revision,'current_revision',v_authority.revision,'latest_finalized_round',v_authority.latest_finalized_round);
    end if;
    v_idempotent := true;
    v_revision := v_existing.revision;
    v_finalized_at := v_existing.finalized_at;
  elsif p_expected_authority_revision is null or p_expected_authority_revision <> v_authority.revision
     or p_expected_round_revision is null
     or p_expected_round_revision <> v_existing_round_revision then
    return jsonb_build_object('status','conflict','reason','revision','revision',v_existing_round_revision,'current_revision',v_authority.revision,'latest_finalized_round',v_authority.latest_finalized_round);
  end if;

  v_event_order := case when v_has_round then v_existing.finalization_order else nextval('public.hbnf_tag_finalization_order_seq') end;
  v_apply_current := v_authority.latest_finalized_round is null
    or p_round_date > v_authority.latest_finalized_round
    or (p_round_date = v_authority.latest_finalized_round and v_event_order >= coalesce(v_authority.latest_finalization_order,0));
  v_latest_finalized_round := v_authority.latest_finalized_round;
  if not v_idempotent then
    if v_apply_current then
      for item in select value from jsonb_array_elements(coalesce(p_assignments,'[]'::jsonb)) loop
        v_key := lower(trim(coalesce(item->>'player_key','')));
        v_name := trim(coalesce(item->>'player_name',''));
        v_status := coalesce(item->>'status','confirmed');
        v_tag := case when coalesce(item->>'tag_number','') ~ '^[0-9]+$' then (item->>'tag_number')::integer else null end;
        if v_key='' then continue; end if;
        if v_name='' or length(v_name)>120 or v_key<>lower(v_name) then raise exception 'invalid player identity for %',v_key; end if;
        if v_tag is not null and (v_tag<1 or v_tag>999999) then raise exception 'invalid tag number for %',v_key; end if;
        if v_status not in ('confirmed','unconfirmed','unknown','untagged') then raise exception 'invalid assignment status for %',v_key; end if;
        if v_status='untagged' then
          delete from public.hbnf_current_tag_entries where player_key=v_key;
        elsif v_tag is not null and v_tag>0 then
          insert into public.hbnf_current_tag_entries(player_key,player_name,tag_number,updated_at)
          values(v_key,v_name,v_tag,v_finalized_at)
          on conflict(player_key) do update set player_name=excluded.player_name,tag_number=excluded.tag_number,updated_at=v_finalized_at;
          delete from public.hbnf_current_available_tags where tag_number=v_tag;
        end if;
      end loop;

      delete from public.hbnf_current_available_tags current_tag
       where not exists (
         select 1 from jsonb_array_elements(coalesce(p_available_tags,'[]'::jsonb)) desired(tag_json)
          where coalesce(tag_json->>'tag_number','') ~ '^[0-9]+$'
            and (tag_json->>'tag_number')::integer>0
            and (tag_json->>'tag_number')::integer=current_tag.tag_number
       );
      for item in select value from jsonb_array_elements(coalesce(p_available_tags,'[]'::jsonb)) loop
        v_tag := case when coalesce(item->>'tag_number','') ~ '^[0-9]+$' then (item->>'tag_number')::integer else null end;
        v_source := trim(coalesce(item->>'source','')); v_notes := trim(coalesce(item->>'notes',''));
        if v_tag is null or v_tag<=0 then continue; end if;
        insert into public.hbnf_current_available_tags(tag_number,source,notes,updated_at)
        values(v_tag,v_source,v_notes,v_finalized_at)
        on conflict(tag_number) do update set source=excluded.source,notes=excluded.notes,updated_at=v_finalized_at;
      end loop;
    end if;

    insert into public.hbnf_round_tag_finalizations(round_date,event_type,finalization_order,assignments,available_tags,client_edit_id,revision,finalized_at)
    values(p_round_date,p_event_type,v_event_order,coalesce(p_assignments,'[]'::jsonb),coalesce(p_available_tags,'[]'::jsonb),v_edit_id,1,v_finalized_at)
    on conflict(round_date,event_type) do update set assignments=excluded.assignments,available_tags=excluded.available_tags,client_edit_id=excluded.client_edit_id,revision=public.hbnf_round_tag_finalizations.revision+1,finalized_at=v_finalized_at
    returning revision into v_revision;

    update public.hbnf_tag_authority_state
       set revision=revision+1,
           latest_finalized_round=case when latest_finalized_round is null or p_round_date>latest_finalized_round or (p_round_date=latest_finalized_round and v_event_order>=coalesce(latest_finalization_order,0)) then p_round_date else latest_finalized_round end,
           latest_finalized_event_type=case when latest_finalized_round is null or p_round_date>latest_finalized_round or (p_round_date=latest_finalized_round and v_event_order>=coalesce(latest_finalization_order,0)) then p_event_type else latest_finalized_event_type end,
           latest_finalization_order=case when latest_finalized_round is null or p_round_date>latest_finalized_round or (p_round_date=latest_finalized_round and v_event_order>=coalesce(latest_finalization_order,0)) then v_event_order else latest_finalization_order end,
           updated_at=v_finalized_at
     where id=1 returning revision,latest_finalized_round into v_current_revision,v_latest_finalized_round;
  else
    v_current_revision := v_authority.revision;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('tag',tag_number,'name',player_name) order by tag_number,lower(player_name)),'[]'::jsonb) into v_players from public.hbnf_current_tag_entries;
  select coalesce(jsonb_object_agg(player_name,tag_number),'{}'::jsonb) into v_manual from public.hbnf_current_tag_entries;
  select coalesce(jsonb_agg(to_jsonb(current_row) order by tag_number,lower(player_name)),'[]'::jsonb) into v_current_entries from public.hbnf_current_tag_entries current_row;
  select coalesce(jsonb_agg(to_jsonb(available_row) order by tag_number),'[]'::jsonb) into v_current_available_tags from public.hbnf_current_available_tags available_row;
  v_bag_tags := coalesce(v_state->'bagTags','{}'::jsonb);
  if jsonb_typeof(v_bag_tags)<>'object' then v_bag_tags := '{}'::jsonb; end if;
  v_bag_tags := jsonb_set(v_bag_tags,'{players}',v_players,true);
  v_bag_tags := jsonb_set(v_bag_tags,'{manual}',v_manual,true);
  v_bag_tags := jsonb_set(v_bag_tags,'{lastManualSaveAt}',to_jsonb(v_finalized_at::text),true);
  update public.league_state set state_json=jsonb_set(v_state,'{bagTags}',v_bag_tags,true),updated_at=v_finalized_at where id=1;

  return jsonb_build_object('status','saved','round_date',p_round_date,'event_type',p_event_type,'finalization_order',v_event_order,'revision',v_revision,'finalized_at',v_finalized_at,'current_revision',v_current_revision,'latest_finalized_round',v_latest_finalized_round,'latest_finalized_event_type',(select latest_finalized_event_type from public.hbnf_tag_authority_state where id=1),'latest_finalization_order',(select latest_finalization_order from public.hbnf_tag_authority_state where id=1),'applied_current',v_apply_current,'bag_tags',v_bag_tags,'current_entries',v_current_entries,'current_available_tags',v_current_available_tags);
end;
$function$;

create or replace function public.hbnf_finalize_round_tags_v2(
  p_round_date date, p_assignments jsonb, p_available_tags jsonb, p_client_edit_id uuid,
  p_expected_round_revision bigint, p_expected_authority_revision bigint
) returns jsonb language sql security definer set search_path = '' as $function$
  select public.hbnf_finalize_round_tags_v3(p_round_date,'skins',p_assignments,p_available_tags,p_client_edit_id,p_expected_round_revision,p_expected_authority_revision);
$function$;


revoke all on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) to anon, authenticated;
revoke all on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) to anon, authenticated;
comment on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) is 'Public no-login event-aware tag finalizer. Revision checks, event ordering, and global holder updates are atomic. Corrections preserve an event original finalization order.';
notify pgrst, 'reload schema';
