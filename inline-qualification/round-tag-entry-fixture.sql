-- Synthetic row shape matching the candidate Round Tags client contract.
-- This exists only in ephemeral CI PostgreSQL, never production.
create table public.hbnf_round_tag_entries (
  round_date date not null,
  player_key text not null,
  player_name text not null,
  tag_number integer,
  status text not null default 'unconfirmed' check (status in ('confirmed','unconfirmed','unknown','untagged')),
  client_edit_id uuid not null default gen_random_uuid(),
  revision bigint not null default 1,
  updated_at timestamptz not null default now(),
  primary key (round_date, player_key),
  check (tag_number is null or tag_number between 1 and 999999)
);
create function public.test_bump_round_tag_revision() returns trigger language plpgsql as $$
begin new.revision := old.revision + 1; new.updated_at := clock_timestamp(); return new; end $$;
create trigger test_bump_round_tag_revision before update on public.hbnf_round_tag_entries
  for each row execute function public.test_bump_round_tag_revision();
alter table public.hbnf_round_tag_entries enable row level security;
grant select, insert, update on public.hbnf_round_tag_entries to anon, authenticated;
create policy round_tag_entries_public_read on public.hbnf_round_tag_entries for select to anon, authenticated using (true);
create policy round_tag_entries_public_insert on public.hbnf_round_tag_entries for insert to anon, authenticated with check (true);
create policy round_tag_entries_public_update on public.hbnf_round_tag_entries for update to anon, authenticated using (true) with check (true);
