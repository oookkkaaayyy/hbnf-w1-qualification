-- HBNF W1 tag correctness migration. Staged only; never auto-applied by the Runner.
-- Public, no-login workflow is intentionally preserved. Any caller can still use
-- the public RPCs; this migration adds stale-write and chronology protection,
-- not caller authentication or authorization.

create table if not exists public.hbnf_tag_authority_state (
  id smallint primary key check (id = 1),
  revision bigint not null default 0 check (revision >= 0),
  latest_finalized_round date,
  updated_at timestamptz not null default now()
);

alter table public.hbnf_tag_authority_state enable row level security;
drop policy if exists hbnf_tag_authority_state_public_read on public.hbnf_tag_authority_state;
create policy hbnf_tag_authority_state_public_read
  on public.hbnf_tag_authority_state for select to anon, authenticated using (true);
revoke all on public.hbnf_tag_authority_state from public, anon, authenticated;
grant select on public.hbnf_tag_authority_state to anon, authenticated;
insert into public.hbnf_tag_authority_state(id, revision, latest_finalized_round)
select 1, 0, max(round_date) from public.hbnf_round_tag_finalizations
on conflict (id) do nothing;

-- All holder writes now pass through versioned RPCs. This keeps current-tag
-- reads public and the ordinary UI frictionless while preventing unversioned
-- table writes from bypassing the normal compare-and-swap path.
revoke insert, update, delete, truncate on public.hbnf_current_tag_entries from public, anon, authenticated;
revoke insert, update, delete, truncate on public.hbnf_current_available_tags from public, anon, authenticated;
drop policy if exists "public insert current tag holder corrections" on public.hbnf_current_tag_entries;
drop policy if exists "public update current tag holder corrections" on public.hbnf_current_tag_entries;

create or replace function public.hbnf_set_current_tag_holder_v2(
  p_player_name text,
  p_tag_number integer,
  p_expected_updated_at timestamptz,
  p_expected_authority_revision bigint
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_name text := trim(coalesce(p_player_name, ''));
  v_key text;
  v_now timestamptz := clock_timestamp();
  v_existing public.hbnf_current_tag_entries%rowtype;
  v_saved public.hbnf_current_tag_entries%rowtype;
  v_authority public.hbnf_tag_authority_state%rowtype;
  v_state jsonb;
  v_bag jsonb;
  v_players jsonb;
  v_manual jsonb;
  v_current_revision bigint;
  v_row_found boolean;
begin
  if v_name = '' or length(v_name) > 120 then raise exception 'player_name must contain 1 to 120 characters'; end if;
  if p_tag_number is null or p_tag_number <= 0 or p_tag_number > 999999 then raise exception 'tag_number must be between 1 and 999999'; end if;
  v_key := lower(v_name);

  select ls.state_json into v_state from public.league_state as ls where ls.id = 1 for update;
  if not found then raise exception 'league_state row 1 is missing'; end if;
  select a.* into v_authority from public.hbnf_tag_authority_state as a where a.id = 1 for update;
  if not found then raise exception 'tag authority row 1 is missing'; end if;

  select current_row.* into v_existing
    from public.hbnf_current_tag_entries as current_row
   where current_row.player_key = v_key for update;
  v_row_found := found;

  if p_expected_authority_revision is null or p_expected_authority_revision <> v_authority.revision then
    return jsonb_build_object('status','conflict','reason','authority_revision','current_revision',v_authority.revision,'row',case when v_row_found then to_jsonb(v_existing) else null end);
  end if;
  if (v_row_found and p_expected_updated_at is null)
     or (v_row_found and v_existing.updated_at is distinct from p_expected_updated_at)
     or (not v_row_found and p_expected_updated_at is not null) then
    return jsonb_build_object('status','conflict','reason','row_revision','current_revision',v_authority.revision,'row',case when v_row_found then to_jsonb(v_existing) else null end);
  end if;

  insert into public.hbnf_current_tag_entries(player_key, player_name, tag_number, updated_at)
  values(v_key, v_name, p_tag_number, v_now)
  on conflict(player_key) do update
    set player_name=excluded.player_name, tag_number=excluded.tag_number, updated_at=excluded.updated_at
  returning * into v_saved;

  v_bag := coalesce(v_state->'bagTags','{}'::jsonb);
  if jsonb_typeof(v_bag) <> 'object' then v_bag := '{}'::jsonb; end if;
  v_players := coalesce(v_bag->'players','[]'::jsonb);
  if jsonb_typeof(v_players) <> 'array' then v_players := '[]'::jsonb; end if;
  select coalesce(jsonb_agg(item order by case when item->>'tag' ~ '^[0-9]+$' then (item->>'tag')::integer else 2147483647 end, lower(coalesce(item->>'name',''))),'[]'::jsonb)
    into v_players
    from (
      select value as item from jsonb_array_elements(v_players)
       where lower(trim(coalesce(value->>'name',''))) <> v_key
      union all select jsonb_build_object('name',v_name,'tag',p_tag_number)
    ) as desired_players;
  v_manual := coalesce(v_bag->'manual','{}'::jsonb);
  if jsonb_typeof(v_manual) <> 'object' then v_manual := '{}'::jsonb; end if;
  select coalesce(jsonb_object_agg(entry_key,entry_value),'{}'::jsonb) into v_manual
    from jsonb_each(v_manual) as manual_entry(entry_key,entry_value)
   where lower(trim(entry_key)) <> v_key;
  v_manual := v_manual || jsonb_build_object(v_name,p_tag_number);
  v_bag := jsonb_set(v_bag,'{players}',v_players,true);
  v_bag := jsonb_set(v_bag,'{manual}',v_manual,true);
  v_bag := jsonb_set(v_bag,'{lastManualSaveAt}',to_jsonb(v_now::text),true);
  update public.league_state set state_json=jsonb_set(v_state,'{bagTags}',v_bag,true), updated_at=v_now where id=1;
  update public.hbnf_tag_authority_state set revision=revision+1,updated_at=v_now where id=1 returning revision into v_current_revision;

  return jsonb_build_object('status','saved','row',to_jsonb(v_saved),'bag_tags',v_bag,'current_revision',v_current_revision,'latest_finalized_round',v_authority.latest_finalized_round);
end;
$function$;

-- Compatibility wrapper for already-open pages. It captures the current global
-- revision, while retaining the caller's existing per-player updated_at CAS.
create or replace function public.hbnf_set_current_tag_holder(
  p_player_name text,
  p_tag_number integer,
  p_expected_updated_at timestamptz default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare v_revision bigint;
begin
  select revision into v_revision from public.hbnf_tag_authority_state where id=1;
  if v_revision is null then raise exception 'tag authority state unavailable'; end if;
  return public.hbnf_set_current_tag_holder_v2(p_player_name,p_tag_number,p_expected_updated_at,v_revision);
end;
$function$;

-- Legacy finalizer calls cannot supply a snapshot revision. Fail closed rather
-- than accepting an old page's stale assignments after this migration.
create or replace function public.hbnf_finalize_round_tags(
  p_round_date date,
  p_assignments jsonb,
  p_available_tags jsonb,
  p_client_edit_id uuid default gen_random_uuid()
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
begin
  raise exception 'This page is out of date. Reload before finalizing tags.';
end;
$function$;

create or replace function public.hbnf_finalize_round_tags_v2(
  p_round_date date,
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
  v_edit_id uuid := coalesce(p_client_edit_id,gen_random_uuid());
  v_finalized_at timestamptz := clock_timestamp();
begin
  if p_round_date is null then raise exception 'round_date is required'; end if;
  if jsonb_typeof(coalesce(p_assignments,'[]'::jsonb)) <> 'array' then raise exception 'assignments must be an array'; end if;
  if jsonb_typeof(coalesce(p_available_tags,'[]'::jsonb)) <> 'array' then raise exception 'available_tags must be an array'; end if;
  if jsonb_array_length(coalesce(p_assignments,'[]'::jsonb)) > 200 then raise exception 'assignments exceeds 200 rows'; end if;
  if jsonb_array_length(coalesce(p_available_tags,'[]'::jsonb)) > 200 then raise exception 'available_tags exceeds 200 rows'; end if;

  -- Shared lock order serializes finalize and manual-holder updates.
  select state_json into v_state from public.league_state where id=1 for update;
  if not found then raise exception 'league_state row 1 is required'; end if;
  select a.* into v_authority from public.hbnf_tag_authority_state as a where a.id=1 for update;
  if not found then raise exception 'tag authority row 1 is required'; end if;
  select f.* into v_existing from public.hbnf_round_tag_finalizations as f where f.round_date=p_round_date for update;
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

  v_apply_current := v_authority.latest_finalized_round is null or p_round_date >= v_authority.latest_finalized_round;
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

    insert into public.hbnf_round_tag_finalizations(round_date,assignments,available_tags,client_edit_id,revision,finalized_at)
    values(p_round_date,coalesce(p_assignments,'[]'::jsonb),coalesce(p_available_tags,'[]'::jsonb),v_edit_id,1,v_finalized_at)
    on conflict(round_date) do update set assignments=excluded.assignments,available_tags=excluded.available_tags,client_edit_id=excluded.client_edit_id,revision=public.hbnf_round_tag_finalizations.revision+1,finalized_at=v_finalized_at
    returning revision into v_revision;

    update public.hbnf_tag_authority_state
       set revision=revision+1,
           latest_finalized_round=case when latest_finalized_round is null or p_round_date>latest_finalized_round then p_round_date else latest_finalized_round end,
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

  return jsonb_build_object('status','saved','round_date',p_round_date,'revision',v_revision,'finalized_at',v_finalized_at,'current_revision',v_current_revision,'latest_finalized_round',v_latest_finalized_round,'applied_current',v_apply_current,'bag_tags',v_bag_tags,'current_entries',v_current_entries,'current_available_tags',v_current_available_tags);
end;
$function$;

revoke all on function public.hbnf_set_current_tag_holder_v2(text,integer,timestamptz,bigint) from public;
grant execute on function public.hbnf_set_current_tag_holder_v2(text,integer,timestamptz,bigint) to anon, authenticated;
revoke all on function public.hbnf_set_current_tag_holder(text,integer,timestamptz) from public;
grant execute on function public.hbnf_set_current_tag_holder(text,integer,timestamptz) to anon, authenticated;
revoke all on function public.hbnf_finalize_round_tags(date,jsonb,jsonb,uuid) from public;
grant execute on function public.hbnf_finalize_round_tags(date,jsonb,jsonb,uuid) to anon, authenticated;
revoke all on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) to anon, authenticated;

comment on table public.hbnf_tag_authority_state is 'Global optimistic revision and latest dated finalized event for the public HBNF tag workflow. Public-readable; writes are performed atomically by the existing no-login RPC workflow.';
comment on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) is 'Public no-login HBNF finalizer. Uses compare-and-swap revisions and only changes current holders when the dated event is not older than the latest finalized event. This does not authenticate callers.';

notify pgrst, 'reload schema';
