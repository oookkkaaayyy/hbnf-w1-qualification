-- Synthetic, isolated PostgreSQL fixture based on read-only Supabase public
-- table metadata for the current HBNF tag tables. No production rows copied.
-- Postgres 16 provides gen_random_uuid() in pg_catalog.

do $$ begin
  if not exists (select 1 from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
  if not exists (select 1 from pg_roles where rolname='service_role') then create role service_role nologin bypassrls; end if;
end $$;

create table public.league_state (
  id bigint primary key,
  state_json jsonb not null,
  updated_at timestamptz not null default now()
);
create table public.hbnf_current_tag_entries (
  player_key text primary key,
  player_name text not null,
  tag_number integer not null check (tag_number > 0),
  updated_at timestamptz not null default now()
);
create table public.hbnf_current_available_tags (
  tag_number integer primary key check (tag_number > 0),
  source text not null default '',
  notes text not null default '',
  updated_at timestamptz not null default now()
);
create table public.hbnf_round_tag_finalizations (
  round_date date primary key,
  assignments jsonb not null default '[]'::jsonb,
  available_tags jsonb not null default '[]'::jsonb,
  client_edit_id uuid not null default gen_random_uuid(),
  revision bigint not null default 1,
  finalized_at timestamptz not null default now()
);

alter table public.league_state enable row level security;
alter table public.hbnf_current_tag_entries enable row level security;
alter table public.hbnf_current_available_tags enable row level security;
alter table public.hbnf_round_tag_finalizations enable row level security;

-- Match the existing no-login site model: anonymous score/state updates and
-- public tag reads/RPC execution. The W1 migration narrows only direct writes
-- to current tag rows so clients cannot bypass its compare-and-swap RPCs.
grant usage on schema public to anon, authenticated;
grant select, insert, update, delete on public.league_state to anon, authenticated;
grant select, insert, update on public.hbnf_current_tag_entries to anon, authenticated;
grant all on public.hbnf_current_available_tags to anon, authenticated;
grant all on public.hbnf_round_tag_finalizations to anon, authenticated;

create policy league_state_public_read on public.league_state for select to anon, authenticated using (true);
create policy league_state_public_insert on public.league_state for insert to anon, authenticated with check (true);
create policy league_state_public_update on public.league_state for update to anon, authenticated using (true) with check (true);
create policy league_state_public_delete on public.league_state for delete to anon, authenticated using (true);
create policy current_tags_public_read on public.hbnf_current_tag_entries for select to anon, authenticated using (true);
create policy "public insert current tag holder corrections" on public.hbnf_current_tag_entries for insert to anon, authenticated with check (player_key=lower(trim(player_name)) and length(trim(player_name)) between 1 and 120 and tag_number between 1 and 999999);
create policy "public update current tag holder corrections" on public.hbnf_current_tag_entries for update to anon, authenticated using (true) with check (player_key=lower(trim(player_name)) and length(trim(player_name)) between 1 and 120 and tag_number between 1 and 999999);
create policy available_tags_public_all on public.hbnf_current_available_tags for all to anon, authenticated using (true) with check (true);
create policy finalizations_public_all on public.hbnf_round_tag_finalizations for all to anon, authenticated using (true) with check (true);

insert into public.league_state(id,state_json) values
 (1,'{"skins":{"week":{"weekDate":"2026-01-01","front":{"cards":[]},"back":{"cards":[]}}},"glow":{"weeks":[]},"bagTags":{"players":[{"name":"Alice","tag":20},{"name":"Bob","tag":21},{"name":"Nonparticipant","tag":99}],"manual":{"Alice":20,"Bob":21,"Nonparticipant":99}}}'::jsonb);
insert into public.hbnf_current_tag_entries(player_key,player_name,tag_number) values
 ('alice','Alice',20),('bob','Bob',21),('nonparticipant','Nonparticipant',99);
insert into public.hbnf_current_available_tags(tag_number,source,notes) values (22,'fixture','seed pool');
insert into public.hbnf_round_tag_finalizations(round_date,assignments,available_tags,client_edit_id,revision,finalized_at) values
 ('2026-01-01','[{"player_key":"alice","player_name":"Alice","tag_number":20,"status":"confirmed"},{"player_key":"bob","player_name":"Bob","tag_number":21,"status":"confirmed"}]'::jsonb,'[{"tag_number":22,"source":"fixture","notes":"seed pool"}]'::jsonb,'00000000-0000-4000-8000-000000000001',1,'2026-01-01T12:00:00Z');


-- RC7 realistic draft schema.
create table public.hbnf_round_tag_entries (round_date date not null, player_key text not null, player_name text not null, tag_number integer, status text not null default 'unconfirmed' check (status in ('confirmed','unconfirmed','unknown','untagged')), client_edit_id uuid not null default gen_random_uuid(), revision bigint not null default 1, updated_at timestamptz not null default now(), primary key(round_date,player_key), check(tag_number is null or tag_number between 1 and 999999));
create function public.test_bump_round_tag_revision() returns trigger language plpgsql as $$ begin new.revision := old.revision + 1; new.updated_at := clock_timestamp(); return new; end $$;
create trigger test_bump_round_tag_revision before update on public.hbnf_round_tag_entries for each row execute function public.test_bump_round_tag_revision();
create table public.hbnf_round_available_tags (round_date date not null, tag_number integer not null check(tag_number>0), source text not null default '', notes text not null default '', client_edit_id uuid not null default gen_random_uuid(), revision bigint not null default 1, updated_at timestamptz not null default now(), primary key(round_date,tag_number));
alter table public.hbnf_round_tag_entries enable row level security;
alter table public.hbnf_round_available_tags enable row level security;
grant select,insert,update on public.hbnf_round_tag_entries to anon,authenticated;
grant select,insert,update,delete on public.hbnf_round_available_tags to anon,authenticated;
create policy round_tag_entries_public_read on public.hbnf_round_tag_entries for select to anon,authenticated using(true);
create policy round_tag_entries_public_insert on public.hbnf_round_tag_entries for insert to anon,authenticated with check(true);
create policy round_tag_entries_public_update on public.hbnf_round_tag_entries for update to anon,authenticated using(true) with check(true);
create policy round_available_public_all on public.hbnf_round_available_tags for all to anon,authenticated using(true) with check(true);

