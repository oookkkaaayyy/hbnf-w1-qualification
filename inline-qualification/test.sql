\set ON_ERROR_STOP on

-- The workflow applies the staged additive migration immediately before this test.
do $$ begin
  if not exists (
    select 1 from information_schema.columns
    where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='back_tag_number'
  ) then raise exception 'Back 9 draft column was not installed'; end if;
end $$;

insert into public.hbnf_current_tag_entries(player_key,player_name,tag_number) values ('inline-player','Inline Player',7)
on conflict(player_key) do update set tag_number=excluded.tag_number;
insert into public.hbnf_round_tag_entries(round_date,player_key,player_name,tag_number,status)
values(date '2026-09-01','inline-player','Inline Player',7,'confirmed');

-- Draft corrections use the existing per-row expected revision and do not
-- update official physical-holder tables before the finalization RPC.
set role anon;
update public.hbnf_round_tag_entries set back_tag_number=12
where round_date=date '2026-09-01' and player_key='inline-player' and revision=1;
reset role;
do $$ begin
  if (select back_tag_number from public.hbnf_round_tag_entries where player_key='inline-player') <> 12 then raise exception 'Back 9 tag draft write failed'; end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='inline-player') <> 7 then raise exception 'provisional Back 9 tag write changed official holder'; end if;
end $$;

-- A stale revision writes zero rows, matching the application's compare-and-swap update.
do $$ declare n integer; begin
  update public.hbnf_round_tag_entries set back_tag_number=13
   where round_date=date '2026-09-01' and player_key='inline-player' and revision=1;
  get diagnostics n = row_count;
  if n <> 0 then raise exception 'stale inline tag revision was accepted'; end if;
  if (select back_tag_number from public.hbnf_round_tag_entries where player_key='inline-player') <> 12 then raise exception 'stale inline correction replaced the saved draft'; end if;
end $$;

-- Duplicate numbers remain permissible and no swap is performed.
insert into public.hbnf_round_tag_entries(round_date,player_key,player_name,tag_number,status,back_tag_number)
values(date '2026-09-01','other-player','Other Player',7,'confirmed',12);
do $$ begin
  if (select count(*) from public.hbnf_round_tag_entries where round_date=date '2026-09-01' and back_tag_number=12) <> 2 then raise exception 'duplicate tags were not retained as data'; end if;
  if (select back_tag_number from public.hbnf_round_tag_entries where player_key='other-player') <> 12 then raise exception 'partner Back 9 tag was not stored'; end if;
end $$;

-- The established atomic finalization RPC remains the only operation that updates holders.
set role anon;
do $$ declare r jsonb; authority_revision bigint; begin
  select revision into authority_revision from public.hbnf_tag_authority_state where id=1;
  r := public.hbnf_finalize_round_tags_v2(
    date '2026-09-01',
    '[{"player_key":"inline-player","player_name":"Inline Player","tag_number":12,"status":"confirmed"}]'::jsonb,
    '[]'::jsonb,
    '20000000-0000-4000-8000-000000000001',0,authority_revision);
  if r->>'status' <> 'saved' or r->>'applied_current' <> 'true' then raise exception 'existing finalizer rejected the inline projection: %',r; end if;
end $$;
reset role;
do $$ begin
  if (select tag_number from public.hbnf_current_tag_entries where player_key='inline-player') <> 12 then raise exception 'existing atomic finalization did not apply the projected Back 9 assignment'; end if;
end $$;

select 'PASS: Back 9 correction shares the per-round Round Tags row; stale CAS and no-premature-master-change verified.' as result;
