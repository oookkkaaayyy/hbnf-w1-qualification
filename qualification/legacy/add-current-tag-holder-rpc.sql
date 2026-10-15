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
