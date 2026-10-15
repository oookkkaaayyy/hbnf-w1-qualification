-- Roll back the Challenge entry point only when no Challenge has been
-- finalized. If records exist, disable the page and retain its event identity
-- and holder history; dropping them would make current ownership unrecoverable.
do $$ begin
  if exists(select 1 from public.hbnf_round_tag_finalizations where event_type like 'tag-challenge:%') then
    raise exception 'Tag Challenge finalizations exist; preserve their shared holder history and use a forward-compatible app rollback';
  end if;
end $$;

drop function if exists public.hbnf_finalize_tag_challenge_v1(date,text,jsonb,jsonb,jsonb,jsonb,jsonb,uuid,bigint,bigint,timestamptz);
alter table public.hbnf_round_tag_finalizations
  drop constraint if exists hbnf_round_tag_finalizations_event_type_check;
alter table public.hbnf_round_tag_finalizations
  add constraint hbnf_round_tag_finalizations_event_type_check
  check (event_type in ('skins','glow')) not valid;
alter table public.hbnf_round_tag_finalizations
  validate constraint hbnf_round_tag_finalizations_event_type_check;
notify pgrst, 'reload schema';
