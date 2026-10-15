\set ON_ERROR_STOP on
begin;

-- This test extends the already-passing W1 lifecycle fixture. All mutations
-- below are rolled back at the end; only synthetic PostgreSQL rows are used.
create function public.test_abort_tag_challenge_final_store() returns trigger
language plpgsql as $$
begin
  if new.state_json#>>'{tagChallenges,rounds,forced-atomic,id}'='forced-atomic' then
    raise exception 'synthetic failure after shared tag RPC';
  end if;
  return new;
end $$;
create trigger test_abort_tag_challenge_final_store
before update on public.league_state
for each row execute function public.test_abort_tag_challenge_final_store();

set role anon;
do $$
declare
  v_date date;
  v_rev bigint;
  v_state_updated timestamptz;
  v_stale_state_updated timestamptz;
  v_alice integer;
  v_bob integer;
  v_nonparticipant integer;
  v_available jsonb;
  v_round jsonb;
  v_assignments jsonb;
  v_result jsonb;
  v_retry jsonb;
  v_id uuid := '50000000-0000-4000-8000-000000000001';
  v_correction_id uuid := '50000000-0000-4000-8000-000000000002';
  v_atomic_id uuid := '50000000-0000-4000-8000-000000000003';
  v_caught boolean := false;
begin
  select latest_finalized_round,revision into v_date,v_rev
    from public.hbnf_tag_authority_state where id=1;
  select updated_at into v_state_updated from public.league_state where id=1;
  v_stale_state_updated := v_state_updated;
  select tag_number into v_alice from public.hbnf_current_tag_entries where player_key='alice';
  select tag_number into v_bob from public.hbnf_current_tag_entries where player_key='bob';
  select tag_number into v_nonparticipant from public.hbnf_current_tag_entries where player_key='nonparticipant';
  if v_alice is null or v_bob is null or v_alice=v_bob then raise exception 'unexpected baseline holder fixture: Alice %, Bob %',v_alice,v_bob; end if;
  select coalesce(jsonb_agg(jsonb_build_object('tag_number',tag_number,'source',source,'notes',notes) order by tag_number),'[]'::jsonb)
    into v_available from public.hbnf_current_available_tags;

  -- Historical helper result for this synthetic challenge: Alice wins and
  -- takes Bob's tag. The nonparticipant is omitted from the assignment pool.
  v_round := jsonb_build_object(
    'id','tag-2026-01-04-challenge-01','title','Same-day challenge','date',v_date::text,
    'status','finalized','tagsApplied',true,
    'participants',jsonb_build_array(
      jsonb_build_object('id','tc-a','name','Alice','tagBefore',v_alice,'tagAfter',v_bob,'place',1,'scores',jsonb_build_array(2),'total',2,'relativeToPar',-1,'status','active'),
      jsonb_build_object('id','tc-b','name','Bob','tagBefore',v_bob,'tagAfter',v_alice,'place',2,'scores',jsonb_build_array(3),'total',3,'relativeToPar',0,'status','active')
    )
  );
  v_assignments := jsonb_build_array(jsonb_build_object('player_key','alice','player_name','Alice','tag_number',v_bob,'status','confirmed'),jsonb_build_object('player_key','bob','player_name','Bob','tag_number',v_alice,'status','confirmed'));
  v_result := public.hbnf_finalize_tag_challenge_v1(v_date,v_round->>'id',v_round,'{}'::jsonb,'{}'::jsonb,
    v_assignments,v_available,v_id,0,v_rev,v_state_updated);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'anon Tag Challenge finalization failed: %',v_result; end if;
  if (select latest_finalized_event_type from public.hbnf_tag_authority_state where id=1) <> 'tag-challenge:tag-2026-01-04-challenge-01' then raise exception 'challenge did not win same-date chronology'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>v_bob
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>v_alice
     or (select tag_number from public.hbnf_current_tag_entries where player_key='nonparticipant')<>v_nonparticipant then
    raise exception 'challenge changed an unexpected physical holder';
  end if;
  if (select state_json#>>array['tagChallenges','rounds',v_round->>'id','status'] from public.league_state where id=1)<>'finalized' then raise exception 'round scorecard did not save atomically'; end if;
  if (select tag_number from public.hbnf_current_available_tags where tag_number=22)<>22 then raise exception 'challenge changed available inventory'; end if;
  v_rev := v_rev+1;
  select updated_at into v_state_updated from public.league_state where id=1;

  -- Same-date Glow finalizes after the uniquely identified challenge; the
  -- existing Skins and Glow event keys remain distinct and chronological.
  v_result := public.hbnf_finalize_round_tags_v3(v_date,'glow',
    jsonb_build_array(jsonb_build_object('player_key','alice','player_name','Alice','tag_number',v_alice,'status','confirmed'),jsonb_build_object('player_key','bob','player_name','Bob','tag_number',v_bob,'status','confirmed')),
    v_available,'50000000-0000-4000-8000-000000000004',0,v_rev);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'same-date Glow did not follow challenge: %',v_result; end if;
  v_rev := v_rev+1;
  select updated_at into v_state_updated from public.league_state where id=1;

  -- A newer Skins event controls the shared holders after both same-date event
  -- types. The challenge event's correction below must not roll them back.
  v_result := public.hbnf_finalize_round_tags_v3(v_date+1,'skins',
    jsonb_build_array(jsonb_build_object('player_key','alice','player_name','Alice','tag_number',v_bob,'status','confirmed'),jsonb_build_object('player_key','bob','player_name','Bob','tag_number',v_alice,'status','confirmed')),
    v_available,'50000000-0000-4000-8000-000000000005',0,v_rev);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'true' then raise exception 'newer Skins event did not become authoritative: %',v_result; end if;
  v_rev := v_rev+1;
  select updated_at into v_state_updated from public.league_state where id=1;
  v_stale_state_updated := v_state_updated;

  -- Correct the older challenge using its existing revision. It stays in
  -- history, but the newer Skins holders are not overwritten.
  v_round := jsonb_set(v_round,'{participants,0,tagAfter}',to_jsonb(v_alice));
  v_round := jsonb_set(v_round,'{participants,1,tagAfter}',to_jsonb(v_bob));
  v_assignments := jsonb_build_array(jsonb_build_object('player_key','alice','player_name','Alice','tag_number',v_alice,'status','confirmed'),jsonb_build_object('player_key','bob','player_name','Bob','tag_number',v_bob,'status','confirmed'));
  v_result := public.hbnf_finalize_tag_challenge_v1((v_round->>'date')::date,v_round->>'id',v_round,'{}'::jsonb,'{}'::jsonb,
    v_assignments,v_available,v_correction_id,1,v_rev,v_state_updated);
  if v_result->>'status'<>'saved' or v_result->>'applied_current'<>'false' then raise exception 'historical challenge correction applied to current holders: %',v_result; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>v_bob
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>v_alice then raise exception 'older challenge correction overwrote newer Skins holders'; end if;
  if (select latest_finalized_event_type from public.hbnf_tag_authority_state where id=1)<>'skins' then raise exception 'latest event identity changed after old correction'; end if;
  v_rev := v_rev+1;
  select updated_at into v_state_updated from public.league_state where id=1;

  -- Same edit ID and identical stored challenge content is a no-write retry.
  v_retry := public.hbnf_finalize_tag_challenge_v1((v_round->>'date')::date,v_round->>'id',v_round,'{}'::jsonb,'{}'::jsonb,
    v_assignments,v_available,v_correction_id,1,v_rev-1,v_stale_state_updated);
  if v_retry->>'status'<>'saved' or v_retry->>'idempotent'<>'true' then raise exception 'challenge retry was not idempotent: %',v_retry; end if;
  if (select revision from public.hbnf_tag_authority_state where id=1)<>v_rev then raise exception 'idempotent retry advanced authority revision'; end if;

  -- A stale state revision cannot create a new challenge round.
  v_round := jsonb_set(v_round,'{id}','"tag-stale-challenge"'::jsonb);
  v_round := jsonb_set(v_round,'{date}',to_jsonb((v_date+2)::text));
  v_round := jsonb_set(v_round,'{status}','"finalized"'::jsonb);
  v_result := public.hbnf_finalize_tag_challenge_v1(v_date+2,'tag-stale-challenge',v_round,'{}'::jsonb,'{}'::jsonb,
    v_assignments,v_available,'50000000-0000-4000-8000-000000000006',0,v_rev,v_stale_state_updated);
  if v_result->>'status'<>'conflict' or v_result->>'reason'<>'state_revision' then raise exception 'stale challenge state was not rejected: %',v_result; end if;

  -- Force failure after v3 has tentatively updated global holders. The outer
  -- RPC must roll back its nested finalizer and scorecard/history together.
  select tag_number into v_alice from public.hbnf_current_tag_entries where player_key='alice';
  select tag_number into v_bob from public.hbnf_current_tag_entries where player_key='bob';
  select updated_at into v_state_updated from public.league_state where id=1;
  v_round := jsonb_build_object('id','forced-atomic','title','Rollback fixture','date',(v_date+3)::text,'status','finalized','tagsApplied',true,
    'participants',jsonb_build_array(
      jsonb_build_object('id','tc-a','name','Alice','tagBefore',v_alice,'tagAfter',v_bob),
      jsonb_build_object('id','tc-b','name','Bob','tagBefore',v_bob,'tagAfter',v_alice)
    ));
  v_assignments := jsonb_build_array(
    jsonb_build_object('player_key','alice','player_name','Alice','tag_number',v_bob,'status','confirmed'),
    jsonb_build_object('player_key','bob','player_name','Bob','tag_number',v_alice,'status','confirmed'));
  begin
    perform public.hbnf_finalize_tag_challenge_v1(v_date+3,'forced-atomic',v_round,'{}'::jsonb,'{}'::jsonb,
      v_assignments,v_available,v_atomic_id,0,v_rev,v_state_updated);
  exception when others then
    if sqlerrm not like '%synthetic failure after shared tag RPC%' then raise; end if;
    v_caught := true;
  end;
  if not v_caught then raise exception 'atomic rollback trigger did not fire'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>v_alice
     or (select tag_number from public.hbnf_current_tag_entries where player_key='bob')<>v_bob then raise exception 'failed Tag Challenge left holder changes behind'; end if;
  if exists(select 1 from public.hbnf_round_tag_finalizations where event_type='tag-challenge:forced-atomic') then raise exception 'failed Tag Challenge left a finalization record behind'; end if;
  if (select state_json#>>'{tagChallenges,rounds,forced-atomic,id}' from public.league_state where id=1) is not null then raise exception 'failed Tag Challenge left its round payload behind'; end if;
end $$;
reset role;

drop trigger test_abort_tag_challenge_final_store on public.league_state;
drop function public.test_abort_tag_challenge_final_store();
rollback;
select 'PASS: recovered Tag Challenge helper payload, anonymous shared RPC, same-date Skins/Glow/challenge order, participant-only holder updates, older correction protection, idempotency, stale state conflict, atomic rollback, and no-login compatibility.' as result;
