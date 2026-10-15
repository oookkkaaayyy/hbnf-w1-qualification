-- Reuse the verified Tag Challenge ranking and exchange helper while routing
-- finalization through the shared Round Tags authority. A challenge round ID
-- is its event identity; date alone is not unique across same-day rounds.
alter table public.hbnf_round_tag_finalizations
  drop constraint if exists hbnf_round_tag_finalizations_event_type_check;
alter table public.hbnf_round_tag_finalizations
  add constraint hbnf_round_tag_finalizations_event_type_check
  check (event_type in ('skins','glow') or event_type ~ '^tag-challenge:[A-Za-z0-9_-]{1,120}$') not valid;
alter table public.hbnf_round_tag_finalizations
  validate constraint hbnf_round_tag_finalizations_event_type_check;

create or replace function public.hbnf_finalize_tag_challenge_v1(
  p_round_date date,
  p_round_id text,
  p_round jsonb,
  p_aliases jsonb,
  p_backup jsonb,
  p_assignments jsonb,
  p_available_tags jsonb,
  p_client_edit_id uuid,
  p_expected_round_revision bigint,
  p_expected_authority_revision bigint,
  p_expected_state_updated_at timestamptz
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_event_type text;
  v_state jsonb;
  v_updated_at timestamptz;
  v_authority public.hbnf_tag_authority_state%rowtype;
  v_existing public.hbnf_round_tag_finalizations%rowtype;
  v_result jsonb;
  v_store jsonb;
  v_rounds jsonb;
  v_aliases jsonb;
  v_backups jsonb;
  v_new_backups jsonb;
  v_item jsonb;
  v_assignment_count integer := 0;
begin
  if p_round_date is null or p_round_id is null or p_round_id !~ '^[A-Za-z0-9_-]{1,120}$' or p_client_edit_id is null then
    raise exception 'valid round date and round id are required';
  end if;
  if jsonb_typeof(p_round) <> 'object'
     or p_round->>'id' is distinct from p_round_id
     or p_round->>'date' is distinct from p_round_date::text
     or p_round->>'status' is distinct from 'finalized'
     or coalesce((p_round->>'tagsApplied')::boolean,false) is distinct from true
     or jsonb_typeof(p_round->'participants') <> 'array' then
    raise exception 'finalized Tag Challenge payload is invalid';
  end if;
  if jsonb_typeof(coalesce(p_aliases,'{}'::jsonb)) <> 'object'
     or jsonb_typeof(coalesce(p_assignments,'[]'::jsonb)) <> 'array'
     or jsonb_typeof(coalesce(p_available_tags,'[]'::jsonb)) <> 'array' then
    raise exception 'Tag Challenge payload types are invalid';
  end if;
  if exists(select 1 from jsonb_array_elements(p_round->'participants') participant where trim(coalesce(participant->>'name',''))='')
     or exists(select 1 from jsonb_array_elements(p_round->'participants') participant where length(trim(coalesce(participant->>'name','')))>120)
     or jsonb_array_length(p_round->'participants') > 200
     or (select count(*) from jsonb_array_elements(p_round->'participants')) <>
        (select count(distinct lower(trim(participant->>'name'))) from jsonb_array_elements(p_round->'participants') participant) then
    raise exception 'Tag Challenge participants must have unique, non-empty names';
  end if;
  v_event_type := 'tag-challenge:' || p_round_id;

  -- Lock league_state first, matching the shared v3 finalizer lock order.
  select state_json,updated_at into v_state,v_updated_at
    from public.league_state where id=1 for update;
  if not found then raise exception 'league_state row 1 is required'; end if;
  select * into v_existing from public.hbnf_round_tag_finalizations
    where round_date=p_round_date and event_type=v_event_type for update;

  -- An exact retry after a lost response is safe even if other state changed
  -- after the original commit. Reusing an edit ID with different content is not.
  if found and v_existing.client_edit_id=p_client_edit_id then
    if v_existing.assignments is distinct from coalesce(p_assignments,'[]'::jsonb)
       or v_existing.available_tags is distinct from coalesce(p_available_tags,'[]'::jsonb)
       or v_state->'tagChallenges'->'rounds'->p_round_id is distinct from p_round then
      return jsonb_build_object('status','conflict','reason','edit_id_reused','revision',v_existing.revision);
    end if;
    return jsonb_build_object('status','saved','idempotent',true,'round_date',p_round_date,
      'event_type',v_event_type,'finalization_order',v_existing.finalization_order,
      'revision',v_existing.revision,'finalized_at',v_existing.finalized_at,
      'state_updated_at',v_updated_at);
  end if;

  if p_expected_state_updated_at is null or p_expected_state_updated_at is distinct from v_updated_at then
    return jsonb_build_object('status','conflict','reason','state_revision','state_updated_at',v_updated_at);
  end if;

  select a.* into v_authority from public.hbnf_tag_authority_state a where a.id=1 for update;
  if not found then raise exception 'tag authority row 1 is required'; end if;
  if p_expected_authority_revision is null or p_expected_authority_revision <> v_authority.revision then
    return jsonb_build_object('status','conflict','reason','authority_revision','current_revision',v_authority.revision);
  end if;
  if p_expected_round_revision is null or p_expected_round_revision <> coalesce(v_existing.revision,0) then
    return jsonb_build_object('status','conflict','reason','round_revision','current_revision',coalesce(v_existing.revision,0));
  end if;

  -- A challenge may update only existing holders participating in this exact
  -- finalized round. New tags are never manufactured by the bridge function.
  for v_item in select value from jsonb_array_elements(coalesce(p_assignments,'[]'::jsonb)) loop
    if not exists (
      select 1 from jsonb_array_elements(p_round->'participants') participant
       where lower(trim(coalesce(participant->>'name',''))) = lower(trim(coalesce(v_item->>'player_name','')))
         and coalesce(participant->>'tagBefore','') ~ '^[0-9]+$'
         and coalesce(participant->>'tagAfter','') ~ '^[0-9]+$'
         and (participant->>'tagAfter')::integer = case when coalesce(v_item->>'tag_number','') ~ '^[0-9]+$' then (v_item->>'tag_number')::integer else -1 end
    ) then raise exception 'assignment does not match a tagged participant in this round'; end if;
    v_assignment_count := v_assignment_count + 1;
  end loop;
  if v_assignment_count <> (select count(distinct lower(trim(item->>'player_key'))) from jsonb_array_elements(coalesce(p_assignments,'[]'::jsonb)) item) then
    raise exception 'Tag Challenge holder assignments must be unique';
  end if;
  if v_assignment_count <> (
    select count(*) from jsonb_array_elements(p_round->'participants') participant
     where coalesce(participant->>'tagBefore','') ~ '^[0-9]+$'
       and coalesce(participant->>'tagAfter','') ~ '^[0-9]+$'
  ) then raise exception 'every participating official tag must be included'; end if;

  v_result := public.hbnf_finalize_round_tags_v3(
    p_round_date,v_event_type,coalesce(p_assignments,'[]'::jsonb),coalesce(p_available_tags,'[]'::jsonb),
    p_client_edit_id,p_expected_round_revision,p_expected_authority_revision
  );
  if v_result->>'status' = 'conflict' then return v_result; end if;

  -- Merge into the state refreshed by v3 so its atomic bagTags projection and
  -- this round's scorecard/history are committed together.
  select state_json,updated_at into v_state,v_updated_at from public.league_state where id=1;
  v_store := coalesce(v_state->'tagChallenges','{}'::jsonb);
  if jsonb_typeof(v_store) <> 'object' then v_store := '{}'::jsonb; end if;
  v_rounds := coalesce(v_store->'rounds','{}'::jsonb);
  if jsonb_typeof(v_rounds) <> 'object' then v_rounds := '{}'::jsonb; end if;
  v_rounds := jsonb_set(v_rounds,array[p_round_id],p_round,true);
  v_store := jsonb_set(v_store,'{rounds}',v_rounds,true);
  v_store := jsonb_set(v_store,'{activeRoundId}',to_jsonb(p_round_id),true);
  v_aliases := coalesce(v_store->'aliases','{}'::jsonb) || coalesce(p_aliases,'{}'::jsonb);
  v_store := jsonb_set(v_store,'{aliases}',v_aliases,true);
  v_state := jsonb_set(v_state,'{tagChallenges}',v_store,true);

  if jsonb_typeof(p_backup)='object' then
    v_backups := coalesce(v_state->'__backups','[]'::jsonb);
    if jsonb_typeof(v_backups) <> 'array' then v_backups := '[]'::jsonb; end if;
    select coalesce(jsonb_agg(value order by ord),'[]'::jsonb) into v_new_backups
      from jsonb_array_elements(jsonb_build_array(p_backup) || v_backups) with ordinality as b(value,ord)
     where ord <= 50;
    v_state := jsonb_set(v_state,'{__backups}',v_new_backups,true);
  end if;
  update public.league_state set state_json=v_state,updated_at=clock_timestamp() where id=1 returning updated_at into v_updated_at;
  return v_result || jsonb_build_object('event_type',v_event_type,'round',p_round,'state_updated_at',v_updated_at);
end;
$function$;

revoke all on function public.hbnf_finalize_tag_challenge_v1(date,text,jsonb,jsonb,jsonb,jsonb,jsonb,uuid,bigint,bigint,timestamptz) from public;
grant execute on function public.hbnf_finalize_tag_challenge_v1(date,text,jsonb,jsonb,jsonb,jsonb,jsonb,uuid,bigint,bigint,timestamptz) to anon, authenticated;
comment on function public.hbnf_finalize_tag_challenge_v1(date,text,jsonb,jsonb,jsonb,jsonb,jsonb,uuid,bigint,bigint,timestamptz) is
  'No-login Tag Challenge bridge. It reuses the established shared event tag finalizer and atomically stores the challenge round, checks stale state/round/authority revisions, preserves participant-only holder updates, and uses a unique round event identity. It does not authenticate callers, consistent with the owner-accepted public-write model.';
notify pgrst, 'reload schema';
