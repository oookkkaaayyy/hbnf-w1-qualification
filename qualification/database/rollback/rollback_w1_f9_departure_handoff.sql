-- Guarded rollback for 20261016_w1_f9_departure_handoff.sql.
-- Source rollback is safe while this additive nullable column remains; remove
-- it only when no physical-handoff draft data is stored.
do $$
begin
  if exists (select 1 from public.hbnf_round_tag_entries where front_handoff_tag_number is not null) then
    raise exception 'Rollback blocked: Front 9 physical handoff records exist. Restore the RC9 app or export/reconcile those records first.';
  end if;
end $$;

alter table public.hbnf_round_tag_entries
  drop constraint if exists hbnf_round_tag_entries_front_handoff_tag_number_check;
alter table public.hbnf_round_tag_entries
  drop column if exists front_handoff_tag_number;
