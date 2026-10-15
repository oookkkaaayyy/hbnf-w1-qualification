\set ON_ERROR_STOP on
do $$ begin
  if exists (select 1 from information_schema.columns where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='back_tag_number') then
    raise exception 'inline Back 9 migration rollback left back_tag_number installed';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='public' and table_name='hbnf_round_tag_entries' and column_name='tag_number') then
    raise exception 'rollback removed the established Front 9 tag_number column';
  end if;
end $$;
select 'PASS: inline Back 9 migration rollback restored the baseline table.' as result;
