\set ON_ERROR_STOP on

-- Confirm the migration seeded the last historical event but no W1 writes.
do $$ begin
  if (select revision from public.hbnf_tag_authority_state where id=1) <> 0 then raise exception 'initial authority revision is not 0'; end if;
  if (select latest_finalized_round from public.hbnf_tag_authority_state where id=1) <> date '2026-01-01' then raise exception 'initial latest round was not derived from history'; end if;
end $$;

-- The site's real public entry point: the anon database role, with no auth
-- identity, can still use the no-login finalizer.
set role anon;
do $$ declare r jsonb; begin
  r := public.hbnf_finalize_round_tags_v2(
    date '2026-01-02',
    '[{"player_key":"alice","player_name":"Alice","tag_number":12,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":13,"status":"confirmed"}]'::jsonb,
    '[{"tag_number":14,"source":"skins","notes":"F9"}]'::jsonb,
    '10000000-0000-4000-8000-000000000001',0,0);
  if r->>'status' <> 'saved' or r->>'applied_current' <> 'true' then raise exception 'anonymous Skins event failed: %',r; end if;
end $$;
reset role;

do $$ declare r jsonb; rev bigint; begin
  select revision into rev from public.hbnf_tag_authority_state where id=1;
  if rev <> 1 then raise exception 'first event did not advance global revision'; end if;
  if (select latest_finalized_round from public.hbnf_tag_authority_state where id=1) <> date '2026-01-02' then raise exception 'Skins event did not take latest ownership'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 12 then raise exception 'Skins holder not applied'; end if;
  if (select count(*) from public.hbnf_current_tag_entries where player_key='nonparticipant') <> 1 then raise exception 'nonparticipant holder was lost'; end if;
  if (select count(*) from public.hbnf_current_available_tags) <> 1 or (select tag_number from public.hbnf_current_available_tags) <> 14 then raise exception 'Skins available pool did not replace exactly'; end if;
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-02',
    '[{"player_key":"alice","player_name":"Alice","tag_number":88,"status":"confirmed"}]'::jsonb,'[]'::jsonb,
    '10000000-0000-4000-8000-000000000002',0,0);
  if r->>'status' <> 'conflict' then raise exception 'stale revisions were not rejected: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 12 then raise exception 'stale request overwrote current holder'; end if;

  -- Glow event follows Skins and becomes the current physical-holder state.
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-03',
    '[{"player_key":"alice","player_name":"Alice","tag_number":13,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":12,"status":"confirmed"}]'::jsonb,
    '[{"tag_number":14,"source":"glow","notes":"Glow"}]'::jsonb,
    '10000000-0000-4000-8000-000000000003',0,1);
  if r->>'status' <> 'saved' or r->>'applied_current' <> 'true' then raise exception 'Glow event failed: %',r; end if;

  -- A following Skins event wins over both preceding rounds.
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-04',
    '[{"player_key":"alice","player_name":"Alice","tag_number":14,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":15,"status":"confirmed"}]'::jsonb,
    '[{"tag_number":16,"source":"skins","notes":"next week"}]'::jsonb,
    '10000000-0000-4000-8000-000000000004',0,2);
  if r->>'status' <> 'saved' or r->>'applied_current' <> 'true' then raise exception 'second Skins event failed: %',r; end if;
  if (select latest_finalized_round from public.hbnf_tag_authority_state where id=1) <> date '2026-01-04' then raise exception 'latest dated event not recorded'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 14 then raise exception 'Skins → Glow → Skins holder progression failed'; end if;

  -- Correct an older event after newer ownership exists: preserve history but
  -- do not roll current physical holders backwards.
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-02',
    '[{"player_key":"alice","player_name":"Alice","tag_number":88,"status":"confirmed"}]'::jsonb,'[]'::jsonb,
    '10000000-0000-4000-8000-000000000005',1,3);
  if r->>'status' <> 'saved' or r->>'applied_current' <> 'false' then raise exception 'historical correction should be saved without current ownership: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 14 then raise exception 'older event correction replaced latest holder'; end if;

  -- Reopening an edited/finalized round uses the existing Re-finalize flow:
  -- update that date's snapshot with its current round revision and authority
  -- revision. No destructive history deletion is required.
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-04',
    '[{"player_key":"alice","player_name":"Alice","tag_number":17,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":15,"status":"confirmed"}]'::jsonb,
    '[{"tag_number":18,"source":"skins","notes":"corrected after reopen"}]'::jsonb,
    '10000000-0000-4000-8000-000000000006',1,4);
  if r->>'status' <> 'saved' or r->>'applied_current' <> 'true' or (r->>'revision')::int <> 2 then raise exception 'reopen/correction re-finalize failed: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 17 then raise exception 'latest round correction not applied'; end if;

  -- Same edit ID + same payload is a non-mutating idempotent retry.
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-04',
    '[{"player_key":"alice","player_name":"Alice","tag_number":17,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":15,"status":"confirmed"}]'::jsonb,
    '[{"tag_number":18,"source":"skins","notes":"corrected after reopen"}]'::jsonb,
    '10000000-0000-4000-8000-000000000006',1,4);
  if r->>'status' <> 'saved' or (select revision from public.hbnf_tag_authority_state where id=1) <> 5 then raise exception 'idempotent retry changed revision: %',r; end if;
  r := public.hbnf_finalize_round_tags_v2(date '2026-01-04',
    '[{"player_key":"alice","player_name":"Alice","tag_number":19,"status":"confirmed"}]'::jsonb,'[]'::jsonb,
    '10000000-0000-4000-8000-000000000006',1,4);
  if r->>'status' <> 'conflict' or r->>'reason' <> 'edit_id_reused' then raise exception 'reused edit ID with changed payload was not rejected: %',r; end if;

  -- Legacy scoring remains public/no-login and its existing current-holder RPC
  -- is still available; global revision CAS is enforced by the wrapper.
  if has_function_privilege('anon','public.hbnf_set_current_tag_holder(text,integer,timestamptz)','EXECUTE') is not true then raise exception 'anon cannot execute established current-tag RPC'; end if;
  if has_function_privilege('anon','public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint)','EXECUTE') is not true then raise exception 'anon cannot execute W1 finalizer'; end if;
  if has_table_privilege('anon','public.hbnf_current_tag_entries','UPDATE') then raise exception 'direct tag-table update bypass remains granted'; end if;
  if has_table_privilege('anon','public.league_state','UPDATE') is not true then raise exception 'existing anonymous scoring-state update was removed'; end if;
end $$;

-- Existing old-page finalization calls fail closed and cannot bypass the
-- expected-revision contract.
do $$ declare caught boolean := false; begin
  begin
    perform public.hbnf_finalize_round_tags(date '2026-01-04','[]'::jsonb,'[]'::jsonb,'10000000-0000-4000-8000-000000000099');
  exception when others then
    if sqlerrm not like '%out of date%' then raise; end if;
    caught := true;
  end;
  if not caught then raise exception 'unversioned legacy finalizer did not fail closed'; end if;
end $$;
