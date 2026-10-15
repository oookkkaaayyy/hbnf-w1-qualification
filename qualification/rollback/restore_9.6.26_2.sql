-- Roll back W1 tag revision/order RPCs after restoring the prior website assets.
-- This restores the exact verified 9.6.26_2 SQL RPC definitions and public grants.
drop function if exists public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint);
drop function if exists public.hbnf_set_current_tag_holder_v2(text,integer,timestamptz,bigint);
-- HBNF 8.6.26_5
-- Atomically updates one non-round current tag holder and the legacy/shared
-- league_state.bagTags mirror. Duplicate tag numbers are intentionally allowed.

create or replace function public.hbnf_set_current_tag_holder(
  p_player_name text,
  p_tag_number integer,
  p_expected_updated_at timestamptz default null
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_name text := trim(coalesce(p_player_name, ''));
  v_key text;
  v_now timestamptz := clock_timestamp();
  v_found boolean := false;
  v_existing public.hbnf_current_tag_entries%rowtype;
  v_saved public.hbnf_current_tag_entries%rowtype;
  v_state jsonb;
  v_bag jsonb;
  v_players jsonb;
  v_manual jsonb;
begin
  if v_name = '' or length(v_name) > 120 then
    raise exception 'player_name must contain 1 to 120 characters';
  end if;
  if p_tag_number is null or p_tag_number <= 0 or p_tag_number > 999999 then
    raise exception 'tag_number must be between 1 and 999999';
  end if;

  v_key := lower(v_name);

  select ls.state_json
    into v_state
    from public.league_state as ls
   where ls.id = 1
   for update;
  if not found then
    raise exception 'league_state row 1 is missing';
  end if;

  select current_row.*
    into v_existing
    from public.hbnf_current_tag_entries as current_row
   where current_row.player_key = v_key
   for update;
  v_found := found;

  if (v_found and p_expected_updated_at is null)
     or (v_found and v_existing.updated_at is distinct from p_expected_updated_at)
     or (not v_found and p_expected_updated_at is not null) then
    return jsonb_build_object(
      'status', 'conflict',
      'row', case when v_found then to_jsonb(v_existing) else null end
    );
  end if;

  insert into public.hbnf_current_tag_entries(player_key, player_name, tag_number, updated_at)
  values(v_key, v_name, p_tag_number, v_now)
  on conflict(player_key) do update
    set player_name = excluded.player_name,
        tag_number = excluded.tag_number,
        updated_at = excluded.updated_at
  returning * into v_saved;

  v_bag := coalesce(v_state->'bagTags', '{}'::jsonb);
  if jsonb_typeof(v_bag) <> 'object' then v_bag := '{}'::jsonb; end if;

  v_players := coalesce(v_bag->'players', '[]'::jsonb);
  if jsonb_typeof(v_players) <> 'array' then v_players := '[]'::jsonb; end if;
  select coalesce(
           jsonb_agg(item order by
             case when item->>'tag' ~ '^[0-9]+$' then (item->>'tag')::integer else 2147483647 end,
             lower(coalesce(item->>'name', ''))
           ),
           '[]'::jsonb
         )
    into v_players
    from (
      select value as item
        from jsonb_array_elements(v_players)
       where lower(trim(coalesce(value->>'name', ''))) <> v_key
      union all
      select jsonb_build_object('name', v_name, 'tag', p_tag_number)
    ) as desired_players;

  v_manual := coalesce(v_bag->'manual', '{}'::jsonb);
  if jsonb_typeof(v_manual) <> 'object' then v_manual := '{}'::jsonb; end if;
  select coalesce(jsonb_object_agg(entry_key, entry_value), '{}'::jsonb)
    into v_manual
    from jsonb_each(v_manual) as manual_entry(entry_key, entry_value)
   where lower(trim(entry_key)) <> v_key;
  v_manual := v_manual || jsonb_build_object(v_name, p_tag_number);

  v_bag := jsonb_set(v_bag, '{players}', v_players, true);
  v_bag := jsonb_set(v_bag, '{manual}', v_manual, true);
  v_bag := jsonb_set(v_bag, '{lastManualSaveAt}', to_jsonb(v_now::text), true);
  v_state := jsonb_set(v_state, '{bagTags}', v_bag, true);

  update public.league_state
     set state_json = v_state,
         updated_at = v_now
   where id = 1;

  return jsonb_build_object(
    'status', 'saved',
    'row', to_jsonb(v_saved),
    'bag_tags', v_bag
  );
end;
$function$;

revoke all on function public.hbnf_set_current_tag_holder(text, integer, timestamptz) from public;
revoke all on function public.hbnf_set_current_tag_holder(text, integer, timestamptz) from anon, authenticated;
grant execute on function public.hbnf_set_current_tag_holder(text, integer, timestamptz) to anon, authenticated;

revoke delete, truncate, references, trigger on table public.hbnf_current_tag_entries from anon, authenticated;
grant select, insert, update on table public.hbnf_current_tag_entries to anon, authenticated;

drop policy if exists "public insert current tag holder corrections" on public.hbnf_current_tag_entries;
create policy "public insert current tag holder corrections"
on public.hbnf_current_tag_entries
for insert
to anon, authenticated
with check (
  player_key = lower(trim(player_name))
  and length(trim(player_name)) between 1 and 120
  and tag_number between 1 and 999999
);

drop policy if exists "public update current tag holder corrections" on public.hbnf_current_tag_entries;
create policy "public update current tag holder corrections"
on public.hbnf_current_tag_entries
for update
to anon, authenticated
using (
  player_key = lower(trim(player_name))
  and length(trim(player_name)) between 1 and 120
  and tag_number between 1 and 999999
)
with check (
  player_key = lower(trim(player_name))
  and length(trim(player_name)) between 1 and 120
  and tag_number between 1 and 999999
);

comment on function public.hbnf_set_current_tag_holder(text, integer, timestamptz) is
  'HBNF public scorekeeper endpoint: runs under caller RLS permissions and CAS-updates one current tag holder plus the bagTags mirror; duplicate tag numbers are allowed.';
-- HB Night Flyers 9.6.26_2
-- Finalize a round as one authoritative transaction. The RPC updates the
-- current-tag tables, the exact available-tag pool, the finalization record,
-- and the legacy league_state.bagTags mirror used by older website code.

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
declare
  item jsonb;
  v_key text;
  v_name text;
  v_status text;
  v_tag integer;
  v_source text;
  v_notes text;
  v_revision bigint;
  v_state jsonb;
  v_bag_tags jsonb;
  v_players jsonb;
  v_manual jsonb;
  v_current_entries jsonb;
  v_current_available_tags jsonb;
  v_finalized_at timestamptz := clock_timestamp();
begin
  if p_round_date is null then raise exception 'round_date is required'; end if;
  if jsonb_typeof(coalesce(p_assignments,'[]'::jsonb)) <> 'array' then raise exception 'assignments must be an array'; end if;
  if jsonb_typeof(coalesce(p_available_tags,'[]'::jsonb)) <> 'array' then raise exception 'available_tags must be an array'; end if;
  if jsonb_array_length(coalesce(p_assignments,'[]'::jsonb)) > 200 then raise exception 'assignments exceeds 200 rows'; end if;
  if jsonb_array_length(coalesce(p_available_tags,'[]'::jsonb)) > 200 then raise exception 'available_tags exceeds 200 rows'; end if;

  -- Serialize finalization with every writer that mirrors current tags into
  -- league_state so the two official representations cannot diverge.
  select state_json
    into v_state
    from public.league_state
   where id = 1
   for update;
  if not found then raise exception 'league_state row 1 is required'; end if;

  for item in select value from jsonb_array_elements(coalesce(p_assignments,'[]'::jsonb))
  loop
    v_key := lower(trim(coalesce(item->>'player_key','')));
    v_name := trim(coalesce(item->>'player_name',''));
    v_status := coalesce(item->>'status','confirmed');
    v_tag := case when coalesce(item->>'tag_number','') ~ '^[0-9]+$' then (item->>'tag_number')::integer else null end;
    if v_key = '' then continue; end if;
    if v_name = '' or length(v_name) > 120 or v_key <> lower(v_name) then
      raise exception 'invalid player identity for %', v_key;
    end if;
    if v_tag is not null and (v_tag < 1 or v_tag > 999999) then
      raise exception 'invalid tag number for %', v_key;
    end if;
    if v_status not in ('confirmed','unconfirmed','unknown','untagged') then
      raise exception 'invalid assignment status for %', v_key;
    end if;
    if v_status = 'untagged' then
      delete from public.hbnf_current_tag_entries where player_key = v_key;
    elsif v_tag is not null and v_tag > 0 then
      insert into public.hbnf_current_tag_entries(player_key, player_name, tag_number, updated_at)
      values(v_key, coalesce(nullif(v_name,''),v_key), v_tag, v_finalized_at)
      on conflict(player_key) do update
        set player_name=excluded.player_name, tag_number=excluded.tag_number, updated_at=v_finalized_at;
      delete from public.hbnf_current_available_tags where tag_number = v_tag;
    end if;
  end loop;

  -- Finalization is authoritative: the current available pool must exactly
  -- match the final projected pool, including removals.
  delete from public.hbnf_current_available_tags current_tag
  where not exists (
    select 1
      from jsonb_array_elements(coalesce(p_available_tags,'[]'::jsonb)) desired(tag_json)
     where coalesce(tag_json->>'tag_number','') ~ '^[0-9]+$'
       and (tag_json->>'tag_number')::integer > 0
       and (tag_json->>'tag_number')::integer = current_tag.tag_number
  );

  for item in select value from jsonb_array_elements(coalesce(p_available_tags,'[]'::jsonb))
  loop
    v_tag := case when coalesce(item->>'tag_number','') ~ '^[0-9]+$' then (item->>'tag_number')::integer else null end;
    v_source := trim(coalesce(item->>'source',''));
    v_notes := trim(coalesce(item->>'notes',''));
    if v_tag is null or v_tag <= 0 then continue; end if;
    insert into public.hbnf_current_available_tags(tag_number,source,notes,updated_at)
    values(v_tag,v_source,v_notes,v_finalized_at)
    on conflict(tag_number) do update
      set source=excluded.source, notes=excluded.notes, updated_at=v_finalized_at;
  end loop;

  insert into public.hbnf_round_tag_finalizations(round_date,assignments,available_tags,client_edit_id,revision,finalized_at)
  values(p_round_date,coalesce(p_assignments,'[]'::jsonb),coalesce(p_available_tags,'[]'::jsonb),coalesce(p_client_edit_id,gen_random_uuid()),1,v_finalized_at)
  on conflict(round_date) do update
    set assignments=excluded.assignments,
        available_tags=excluded.available_tags,
        client_edit_id=excluded.client_edit_id,
        revision=public.hbnf_round_tag_finalizations.revision+1,
        finalized_at=v_finalized_at
  returning revision into v_revision;

  -- Rebuild the mirror from the entire official current-tag table, not merely
  -- this round's participants, so nonparticipants and allowed duplicates stay intact.
  select coalesce(
           jsonb_agg(jsonb_build_object('tag',tag_number,'name',player_name)
                     order by tag_number,lower(player_name)),
           '[]'::jsonb
         )
    into v_players
    from public.hbnf_current_tag_entries;

  select coalesce(jsonb_object_agg(player_name,tag_number),'{}'::jsonb)
    into v_manual
    from public.hbnf_current_tag_entries;

  select coalesce(jsonb_agg(to_jsonb(current_row) order by tag_number,lower(player_name)),'[]'::jsonb)
    into v_current_entries
    from public.hbnf_current_tag_entries current_row;

  select coalesce(jsonb_agg(to_jsonb(available_row) order by tag_number),'[]'::jsonb)
    into v_current_available_tags
    from public.hbnf_current_available_tags available_row;

  v_bag_tags := coalesce(v_state->'bagTags','{}'::jsonb);
  v_bag_tags := jsonb_set(v_bag_tags,'{players}',v_players,true);
  v_bag_tags := jsonb_set(v_bag_tags,'{manual}',v_manual,true);
  v_bag_tags := jsonb_set(v_bag_tags,'{lastManualSaveAt}',to_jsonb(v_finalized_at::text),true);

  update public.league_state
     set state_json = jsonb_set(v_state,'{bagTags}',v_bag_tags,true),
         updated_at = v_finalized_at
   where id = 1;

  return jsonb_build_object(
    'round_date',p_round_date,
    'revision',v_revision,
    'finalized_at',v_finalized_at,
    'bag_tags',v_bag_tags,
    'current_entries',v_current_entries,
    'current_available_tags',v_current_available_tags
  );
end;
$function$;

revoke execute on function public.hbnf_finalize_round_tags(date,jsonb,jsonb,uuid) from public;
grant execute on function public.hbnf_finalize_round_tags(date,jsonb,jsonb,uuid) to anon, authenticated;

grant all privileges on table public.hbnf_current_available_tags to anon, authenticated;
drop table if exists public.hbnf_tag_authority_state;
