\set ON_ERROR_STOP on
begin;
do $$ begin
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='front_handoff_tag_number') then
    raise exception 'RC9 Front 9 physical handoff draft column missing';
  end if;
end $$;

-- Alice's F9 departure is a revisioned event draft. Its B9 start is empty,
-- and official ownership must remain unchanged until normal finalization.
set role anon;
do $$ declare
  n integer; v_before integer; v_authority bigint; r jsonb;
begin
  select tag_number into v_before from public.hbnf_current_tag_entries where player_key='alice';
  insert into public.hbnf_round_tag_entries(round_date,event_type,player_key,player_name,tag_number,back_tag_number,front_handoff_tag_number,status)
    values(date '2099-09-15','skins','alice','Alice',coalesce(v_before,20),null,coalesce(v_before,20),'confirmed');
  update public.hbnf_round_tag_entries set front_handoff_tag_number=31
    where round_date=date '2099-09-15' and event_type='skins' and player_key='alice' and revision=1;
  if (select front_handoff_tag_number from public.hbnf_round_tag_entries where round_date=date '2099-09-15' and event_type='skins' and player_key='alice')<>31 then
    raise exception 'F9 handoff tag correction did not persist in the Round Tags draft';
  end if;
  if (select back_tag_number from public.hbnf_round_tag_entries where round_date=date '2099-09-15' and event_type='skins' and player_key='alice') is not null then
    raise exception 'departed player unexpectedly received a B9 starting tag';
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') is distinct from v_before then
    raise exception 'F9 draft changed Alice’s official holder before finalization';
  end if;
  update public.hbnf_round_tag_entries set front_handoff_tag_number=32
    where round_date=date '2099-09-15' and event_type='skins' and player_key='alice' and revision=1;
  get diagnostics n=row_count;
  if n<>0 then raise exception 'stale F9 handoff revision was accepted'; end if;
  if (select front_handoff_tag_number from public.hbnf_round_tag_entries where round_date=date '2099-09-15' and event_type='skins' and player_key='alice')<>31 then
    raise exception 'stale correction replaced the saved physical handoff';
  end if;
  select revision into v_authority from public.hbnf_tag_authority_state where id=1;
  r:=public.hbnf_finalize_round_tags_v3(date '2099-09-15','skins',
    '[{"player_key":"alice","player_name":"Alice","tag_number":31,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":32,"status":"confirmed"}]'::jsonb,
    '[]'::jsonb,'61000000-0000-4000-8000-000000000001',0,v_authority);
  if r->>'status'<>'saved' or r->>'applied_current'<>'true' or r->>'handoff_pending'<>'false' then
    raise exception 'finalized F9/B9 round did not use the existing atomic tag lifecycle: %',r;
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice')<>31 then
    raise exception 'finalized handoff did not update official holder';
  end if;
  if (select tag_number from public.hbnf_current_tag_entries where player_key='nonparticipant') is null then
    raise exception 'nonparticipant holder was lost';
  end if;
end $$;
reset role;
select 'PASS: RC9 F9 handoff draft, empty B9 start for leaver, no-premature holder write, stale revision, and normal finalization.' as result;
commit;
