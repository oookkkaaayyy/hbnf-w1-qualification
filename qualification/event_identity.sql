\set ON_ERROR_STOP on

-- Same-date Skins and Glow drafts for the same people must remain distinct.
set role anon;
insert into public.hbnf_round_tag_entries(round_date,event_type,player_key,player_name,tag_number,status)
values (date '2026-09-15','skins','alice','Alice',2,'confirmed'),
       (date '2026-09-15','skins','bob','Bob',6,'confirmed'),
       (date '2026-09-15','glow','alice','Alice',10,'confirmed'),
       (date '2026-09-15','glow','bob','Bob',17,'confirmed')
on conflict(round_date,event_type,player_key) do update set tag_number=excluded.tag_number,status=excluded.status;
reset role;
do $$ begin
  if (select count(*) from public.hbnf_round_tag_entries where round_date=date '2026-09-15' and player_key='alice') <> 2 then raise exception 'same-date Skins/Glow Alice drafts collided'; end if;
  if (select tag_number from public.hbnf_round_tag_entries where round_date=date '2026-09-15' and event_type='glow' and player_key='alice') <> 10 then raise exception 'Glow draft leaked from Skins'; end if;
end $$;

-- Editing a draft changes only its event-scoped row, not official ownership.
set role anon;
update public.hbnf_round_tag_entries set tag_number=3 where round_date=date '2026-09-15' and event_type='skins' and player_key='alice' and revision=1;
reset role;
do $$ begin
  if (select revision from public.hbnf_round_tag_entries where round_date=date '2026-09-15' and event_type='skins' and player_key='alice') <> 2 then raise exception 'tag draft revision did not increment'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 17 then raise exception 'draft edit prematurely changed official holder'; end if;
end $$;

-- Finalize Skins, then Glow on the same date. Finalization order resolves the tie.
do $$ declare r jsonb; auth bigint; begin
  select revision into auth from public.hbnf_tag_authority_state where id=1;
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','skins',
   '[{"player_key":"alice","player_name":"Alice","tag_number":3,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":6,"status":"confirmed"}]'::jsonb,
   '[{"tag_number":18,"source":"fixture","notes":"skins pool"}]'::jsonb,
   '20000000-0000-4000-8000-000000000001',0,auth);
  if r->>'status'<>'saved' or r->>'applied_current'<>'true' or r->>'event_type'<>'skins' then raise exception 'Skins same-date finalization failed: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='nonparticipant')<>99 then raise exception 'nonparticipant holder changed'; end if;
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','glow',
   '[{"player_key":"alice","player_name":"Alice","tag_number":10,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":17,"status":"confirmed"}]'::jsonb,
   '[{"tag_number":3,"source":"fixture","notes":"glow pool"}]'::jsonb,
   '20000000-0000-4000-8000-000000000002',0,(r->>'current_revision')::bigint);
  if r->>'status'<>'saved' or r->>'applied_current'<>'true' or r->>'event_type'<>'glow' then raise exception 'Glow same-date finalization did not supersede Skins: %',r; end if;
  if (select latest_finalized_event_type from public.hbnf_tag_authority_state where id=1)<>'glow' then raise exception 'same-date finalization order was not recorded'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>10 then raise exception 'Glow holder did not become current'; end if;

  -- A late Skins correction is retained historically, but cannot beat the later same-day Glow event.
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','skins',
   '[{"player_key":"alice","player_name":"Alice","tag_number":4,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":5,"status":"confirmed"}]'::jsonb,
   '[{"tag_number":6,"source":"fixture","notes":"corrected skins pool"}]'::jsonb,
   '20000000-0000-4000-8000-000000000003',1,(r->>'current_revision')::bigint);
  if r->>'status'<>'saved' or r->>'applied_current'<>'false' then raise exception 'older same-day correction overwrote newest event: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>10 then raise exception 'historical correction changed global holder'; end if;
  if (select latest_finalized_event_type from public.hbnf_tag_authority_state where id=1)<>'glow' then raise exception 'historical correction changed latest event identity'; end if;

  -- Idempotent retry leaves revisions and current holders unchanged.
  auth:=(select revision from public.hbnf_tag_authority_state where id=1);
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','skins',
   '[{"player_key":"alice","player_name":"Alice","tag_number":4,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":5,"status":"confirmed"}]'::jsonb,
   '[{"tag_number":6,"source":"fixture","notes":"corrected skins pool"}]'::jsonb,
   '20000000-0000-4000-8000-000000000003',0,0);
  if r->>'status'<>'saved' or (select revision from public.hbnf_tag_authority_state where id=1)<>auth then raise exception 'idempotent retry mutated authority: %',r; end if;

  -- Stale round revision and stale global authority revision both reject.
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','glow','[]'::jsonb,'[]'::jsonb,
   '20000000-0000-4000-8000-000000000004',0,auth);
  if r->>'status'<>'conflict' or r->>'reason'<>'revision' then raise exception 'stale Glow revision accepted: %',r; end if;
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','glow','[]'::jsonb,'[]'::jsonb,
   '20000000-0000-4000-8000-000000000005',1,auth-1);
  if r->>'status'<>'conflict' then raise exception 'stale authority revision accepted: %',r; end if;

  -- A following dated Skins event becomes the shared holder authority.
  auth:=(select revision from public.hbnf_tag_authority_state where id=1);
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-16','skins',
   '[{"player_key":"alice","player_name":"Alice","tag_number":6,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":18,"status":"confirmed"}]'::jsonb,
   '[]'::jsonb,'20000000-0000-4000-8000-000000000006',0,auth);
  if r->>'status'<>'saved' or r->>'applied_current'<>'true' or r->>'latest_finalized_event_type'<>'skins' then raise exception 'Skins → Glow → Skins progression failed: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>6 then raise exception 'following Skins holder not current'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='nonparticipant')<>99 then raise exception 'nonparticipant holder was not preserved'; end if;

  -- Correcting the prior Glow event after the later Skins event cannot replace holders.
  auth:=(select revision from public.hbnf_tag_authority_state where id=1);
  r:=public.hbnf_finalize_round_tags_v3(date '2026-09-15','glow',
   '[{"player_key":"alice","player_name":"Alice","tag_number":11,"status":"confirmed"}]'::jsonb,
   '[]'::jsonb,'20000000-0000-4000-8000-000000000007',1,auth);
  if r->>'status'<>'saved' or r->>'applied_current'<>'false' then raise exception 'older Glow correction replaced later Skins: %',r; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>6 then raise exception 'older Glow correction changed holder'; end if;
end $$;

-- Anonymous public workflow remains as approved; no login/session is introduced.
do $$ begin
 if has_function_privilege('anon','public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint)','EXECUTE') is not true then raise exception 'anon cannot use no-login v3 finalizer'; end if;
 if has_table_privilege('anon','public.league_state','UPDATE') is not true then raise exception 'existing no-login score writes were removed'; end if;
end $$;
select 'PASS: event-scoped drafts, same-day order, Skins → Glow → Skins, historical corrections, stale CAS, idempotency, nonparticipants, and no-login execution' as result;
