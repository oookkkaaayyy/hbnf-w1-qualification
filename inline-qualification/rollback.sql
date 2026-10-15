-- Rollback for 20261015_w1_inline_back_start_tag.sql.
-- Applying this rollback deletes any Back 9 manual-start corrections stored
-- since installation. Preserve/export those values first if data has been
-- entered after the migration.

alter table public.hbnf_round_tag_entries
  drop constraint if exists hbnf_round_tag_entries_back_tag_number_check;
alter table public.hbnf_round_tag_entries
  drop column if exists back_tag_number;
notify pgrst, 'reload schema';
