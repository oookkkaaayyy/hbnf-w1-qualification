\set ON_ERROR_STOP on
begin;
\ir ../migrations/20261015_w1_corrective_handoff_pending.sql

-- Real Postgres execution against the qualification schema, prior verified
-- migrations, anonymous role, RLS policies, and public RPCs. Synthetic data only.
set role anon;
do $$
declare
  v_date date := date '2099-01-01';
  v_authority bigint;
  v_round_revision bigint;
  v_before_alice integer;
  v_before_bob integer;
  v_mirror jsonb;
  v_result jsonb;
  v_retry jsonb;
  v_initial jsonb := '[{"player_key":"alice","player_name":"Alice","tag_number":31,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":30,"status":"confirmed"}]'::jsonb;
  v_corrected jsonb := '[{"player_key":"alice","player_name":"Alice","tag_number":30,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":31,"status":"confirmed"}]'::jsonb;
  v_later jsonb := '[{"player_key":"alice","player_name":"Alice","tag_number":45,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":46,"status":"confirmed"}]'::jsonb;
  v_future_corrected jsonb := '[{"player_key":"alice","player_name":"Alice","tag_number":40,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":41,"status":"confirmed"}]'::jsonb;
  v_edit uuid := '51000000-0000-4000-8000-000000000001';
  v_correction uuid := '51000000-0000-4000-8000-000000000002';
  v_confirm uuid := '51000000-0000-4000-8000-000000000003';
  v_later_edit uuid := '51000000-0000-4000-8000-000000000004';
  v_old_correction uuid := '51000000-0000-4000-8000-000000000005';
  v_old_confirm uuid := '51000000-0000-4000-8000-000000000006';
  v_v2_edit uuid := '51000000-0000-4000-8000-000000000007';
  v_v2_correction uuid := '51000000-0000-4000-8000-000000000008';
  v_v2_confirm uuid := '51000000-0000-4000-8000-000000000009';
  v_challenge_round jsonb;
  v_challenge_assignments jsonb;
  v_challenge_result jsonb;
  v_challenge_state_time timestamptz;
begin
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  select state_json->'bagTags' into v_mirror from public.league_state where id=1;
  select tag_number into v_before_alice from public.hbnf_current_tag_entries where player_key='alice';
  select tag_number into v_before_bob from public.hbnf_current_tag_entries where player_key='bob';

  -- An ordinary new round still applies immediately, without an extra step.
  v_result := public.hbnf_finalize_round_tags_v3(v_date,'skins',v_initial,'[]'::jsonb,v_edit,0,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' or v_result->>'handoff_pending'<>'false' then
    raise exception 'ordinary new Skins handoff did not apply immediately: %',v_result;
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>31
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>30 then
    raise exception 'ordinary event holder update failed';
  end if;
  if (select state_json->'bagTags' from public.league_state where id=1) is distinct from v_mirror then
    raise exception 'shared lifecycle wrote the legacy Bag Tags mirror';
  end if;

  -- Retrospective correction changes the saved result, not physical ownership.
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_finalize_round_tags_v3(v_date,'skins',v_corrected,'[]'::jsonb,v_correction,1,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'handoff_pending'<>'true' or v_result->>'applied_current'<>'false' then
    raise exception 'retrospective correction was not held pending: %',v_result;
  end if;
  if v_result->'assignments' is distinct from v_initial or v_result->'pending_assignments' is distinct from v_corrected then
    raise exception 'official versus corrected result snapshots were not kept distinct: %',v_result;
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>31
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>30 then
    raise exception 'pending correction changed official holders before physical confirmation';
  end if;
  select revision into v_round_revision from public.hbnf_round_tag_finalizations where round_date=v_date and event_type='skins';
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;

  -- Exact retries are no-ops; an edit ID cannot be reused for new contents.
  v_retry := public.hbnf_finalize_round_tags_v3(v_date,'skins',v_corrected,'[]'::jsonb,v_correction,1,0);
  if v_retry->>'status'<>'saved' then raise exception 'exact pending correction retry failed: %',v_retry; end if;
  if (select revision from public.hbnf_round_tag_finalizations where round_date=v_date and event_type='skins')<>v_round_revision
     or (select revision from public.hbnf_tag_authority_state where id=1)<>v_authority then
    raise exception 'idempotent correction retry advanced a revision';
  end if;
  v_retry := public.hbnf_finalize_round_tags_v3(v_date,'skins',v_initial,'[]'::jsonb,v_correction,v_round_revision,v_authority);
  if v_retry->>'status'<>'conflict' or v_retry->>'reason'<>'edit_id_reused' then
    raise exception 'correction edit ID was reusable with changed contents: %',v_retry;
  end if;

  -- A stale confirmation is rejected; a current organizer confirmation commits atomically.
  v_result := public.hbnf_confirm_round_tag_handoff_v1(v_date,'skins','51000000-0000-4000-8000-000000000099',1,v_authority-1);
  if v_result->>'status'<>'conflict' then raise exception 'stale handoff confirmation was accepted: %',v_result; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>31 then raise exception 'stale confirmation changed holders'; end if;
  v_result := public.hbnf_confirm_round_tag_handoff_v1(v_date,'skins',v_confirm,v_round_revision,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'handoff_pending'<>'false' or v_result->>'applied_current'<>'true' then
    raise exception 'valid physical confirmation failed: %',v_result;
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>30
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>31 then
    raise exception 'confirmed correction did not synchronize official holders';
  end if;
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_retry := public.hbnf_confirm_round_tag_handoff_v1(v_date,'skins',v_confirm,0,0);
  if v_retry->>'status'<>'saved' or v_retry->>'idempotent'<>'true'
     or (select revision from public.hbnf_tag_authority_state where id=1)<>v_authority then
    raise exception 'idempotent confirmation retry changed state: %',v_retry;
  end if;
  v_retry := public.hbnf_finalize_round_tags_v3(v_date,'skins',v_future_corrected,'[]'::jsonb,v_confirm,v_round_revision+1,v_authority);
  if v_retry->>'status'<>'conflict' or v_retry->>'reason'<>'edit_id_reused' then
    raise exception 'confirmed handoff ID was reusable with changed content: %',v_retry;
  end if;

  -- A later finalized Glow event owns current tags; correcting and confirming
  -- the older Skins result must never move holders back to the older event.
  v_result := public.hbnf_finalize_round_tags_v3(v_date+1,'glow',v_later,'[]'::jsonb,v_later_edit,0,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'later Glow event failed: %',v_result; end if;
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_finalize_round_tags_v3(v_date,'skins',v_future_corrected,'[]'::jsonb,v_old_correction,v_round_revision+1,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'handoff_pending'<>'true' or v_result->>'applied_current'<>'false' then
    raise exception 'older-event correction was not safely held pending: %',v_result;
  end if;
  select revision into v_round_revision from public.hbnf_round_tag_finalizations where round_date=v_date and event_type='skins';
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_confirm_round_tag_handoff_v1(v_date,'skins',v_old_confirm,v_round_revision,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'false' then raise exception 'historical physical correction failed: %',v_result; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>45
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>46 then
    raise exception 'confirmed older correction overwrote newer Glow ownership';
  end if;

  -- The established v2 Skins RPC must be rebound to the handoff-aware v3.
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_finalize_round_tags_v2(v_date+2,v_later,'[]'::jsonb,v_v2_edit,0,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'v2 compatibility wrapper initial call failed: %',v_result; end if;
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_finalize_round_tags_v2(v_date+2,v_future_corrected,'[]'::jsonb,v_v2_correction,1,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'handoff_pending'<>'true' then raise exception 'v2 wrapper bypassed handoff correction rule: %',v_result; end if;
  select revision into v_round_revision from public.hbnf_round_tag_finalizations where round_date=v_date+2 and event_type='skins';
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_confirm_round_tag_handoff_v1(v_date+2,'skins',v_v2_confirm,v_round_revision,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'v2 correction confirmation failed: %',v_result; end if;

  -- Recovered Tag Challenge RPC must also route through the new lifecycle.
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  select updated_at into v_challenge_state_time from public.league_state where id=1;
  v_challenge_round := jsonb_build_object('id','scenario10-challenge','title','Scenario 10','date',(v_date+3)::text,
    'status','finalized','tagsApplied',true,'participants',jsonb_build_array(
      jsonb_build_object('id','a','name','Alice','tagBefore',40,'tagAfter',41,'scores',jsonb_build_array(1),'total',1),
      jsonb_build_object('id','b','name','Bob','tagBefore',41,'tagAfter',40,'scores',jsonb_build_array(2),'total',2)));
  v_challenge_assignments := '[{"player_key":"alice","player_name":"Alice","tag_number":41,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":40,"status":"confirmed"}]'::jsonb;
  v_challenge_result := public.hbnf_finalize_tag_challenge_v1(v_date+3,'scenario10-challenge',v_challenge_round,'{}'::jsonb,'{}'::jsonb,
    v_challenge_assignments,'[]'::jsonb,'51000000-0000-4000-8000-000000000010',0,v_authority,v_challenge_state_time);
  if v_challenge_result->>'status'<>'saved' then raise exception 'Tag Challenge initial finalize failed: %',v_challenge_result; end if;
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_challenge_state_time := (v_challenge_result->>'state_updated_at')::timestamptz;
  v_challenge_round := jsonb_set(v_challenge_round,'{participants,0,tagAfter}','40'::jsonb);
  v_challenge_round := jsonb_set(v_challenge_round,'{participants,1,tagAfter}','41'::jsonb);
  v_challenge_assignments := '[{"player_key":"alice","player_name":"Alice","tag_number":40,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":41,"status":"confirmed"}]'::jsonb;
  v_challenge_result := public.hbnf_finalize_tag_challenge_v1(v_date+3,'scenario10-challenge',v_challenge_round,'{}'::jsonb,'{}'::jsonb,
    v_challenge_assignments,'[]'::jsonb,'51000000-0000-4000-8000-000000000011',1,v_authority,v_challenge_state_time);
  if v_challenge_result->>'status'<>'saved' or v_challenge_result->>'handoff_pending'<>'true' then
    raise exception 'Tag Challenge correction bypassed physical confirmation: %',v_challenge_result;
  end if;
  select revision into v_round_revision from public.hbnf_round_tag_finalizations where round_date=v_date+3 and event_type='tag-challenge:scenario10-challenge';
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  v_result := public.hbnf_confirm_round_tag_handoff_v1(v_date+3,'tag-challenge:scenario10-challenge',
    '51000000-0000-4000-8000-000000000012',v_round_revision,v_authority);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'Tag Challenge physical confirmation failed: %',v_result; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>40
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>41 then
    raise exception 'Tag Challenge confirmation did not update current holders';
  end if;

  if has_function_privilege('anon','public.hbnf_confirm_round_tag_handoff_v1(date,text,uuid,bigint,bigint)','EXECUTE') is not true then
    raise exception 'no-login organizer handoff confirmation is not executable';
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='nonparticipant') is null then
    raise exception 'nonparticipant current holder was lost';
  end if;
  if (select state_json->'bagTags' from public.league_state where id=1) is distinct from v_mirror then
    raise exception 'handoff confirmation wrote the retired legacy mirror';
  end if;
end $$;
reset role;

-- Rollback is executed against this migrated test transaction, then the whole
-- transaction is rolled back to leave the workflow's qualified base intact.
\ir ../rollback/rollback_w1_corrective_handoff_pending.sql
do $$ begin
  if to_regprocedure('public.hbnf_confirm_round_tag_handoff_v1(date,text,uuid,bigint,bigint)') is not null then
    raise exception 'confirm RPC remained after staged rollback';
  end if;
  if to_regprocedure('public.hbnf_finalize_round_tags_v3_legacy(date,text,jsonb,jsonb,uuid,bigint,bigint)') is null then
    raise exception 'rollback target was not preserved';
  end if;
  if has_function_privilege('anon','public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint)','EXECUTE') is not true then
    raise exception 'anonymous Skins compatibility was removed during rollback';
  end if;
end $$;
rollback;
select 'PASS: ordinary handoff, pending correction, retry/edit-ID safety, stale and authorized confirmation, later-event authority, v2 rebind, Tag Challenge routing, no-login access, mirror retirement, and staged rollback.' as result;
