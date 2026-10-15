\set ON_ERROR_STOP on

-- No authenticated session exists here: psql connects as postgres, then SET
-- ROLE anon recreates the PostgREST anon database role. No JWT/auth.uid used.
set role anon;
select public.hbnf_set_current_tag_holder('Manual Holder',70,null);
update public.league_state
   set state_json=state_json || '{"skins":{"fixtureScore":{"hole":1,"score":3}}}'::jsonb,
       updated_at=clock_timestamp()
 where id=1;
reset role;

do $$ begin
  if (select tag_number from public.hbnf_current_tag_entries where player_key='manual holder') <> 70 then raise exception 'anonymous legacy current-tag RPC failed'; end if;
  if (select state_json#>>'{skins,fixtureScore,hole}' from public.league_state where id=1) <> '1' then raise exception 'anonymous scoring-state update failed'; end if;
end $$;
