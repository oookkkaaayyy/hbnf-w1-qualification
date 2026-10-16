-- RC9: persist the physical tag held by a Skins player who leaves after Front 9.
-- This is a revisioned draft field on the existing Round Tags row. It does not
-- write current holders or alter event-finalization ordering/formula.
alter table public.hbnf_round_tag_entries
  add column if not exists front_handoff_tag_number integer;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.hbnf_round_tag_entries'::regclass
      and conname='hbnf_round_tag_entries_front_handoff_tag_number_check'
  ) then
    alter table public.hbnf_round_tag_entries
      add constraint hbnf_round_tag_entries_front_handoff_tag_number_check
      check (front_handoff_tag_number is null or front_handoff_tag_number between 1 and 999999) not valid;
  end if;
end $$;

alter table public.hbnf_round_tag_entries
  validate constraint hbnf_round_tag_entries_front_handoff_tag_number_check;

comment on column public.hbnf_round_tag_entries.front_handoff_tag_number is
  'RC9: physical tag recorded as handed to a player leaving after Skins Front 9; remains a round draft until full-event finalization.';
