\set ON_ERROR_STOP on
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='front_handoff_tag_number') then
    raise exception 'RC9 F9 migration rollback left its draft column installed';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='back_tag_number') then
    raise exception 'RC9 rollback removed the existing B9 draft column';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='tag_number') then
    raise exception 'RC9 rollback removed the established F9 starting tag';
  end if;
end $$;
select 'PASS: RC9 departure migration rollback preserved earlier tag columns.' as result;
