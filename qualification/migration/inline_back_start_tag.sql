-- HBNF W1: store a manual Back 9 start-tag correction in the same
-- revisioned Round Tags row used for the event's Front 9 starting tag.
-- This does not change ranking, exchange, or finalization RPC behavior.

alter table public.hbnf_round_tag_entries
  add column if not exists back_tag_number integer;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.hbnf_round_tag_entries'::regclass
      and conname = 'hbnf_round_tag_entries_back_tag_number_check'
  ) then
    alter table public.hbnf_round_tag_entries
      add constraint hbnf_round_tag_entries_back_tag_number_check
      check (back_tag_number is null or back_tag_number between 1 and 999999);
  end if;
end $$;

notify pgrst, 'reload schema';
