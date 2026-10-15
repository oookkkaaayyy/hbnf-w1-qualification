\set ON_ERROR_STOP on
do $$ declare definition text; begin
  if to_regprocedure('public.hbnf_finalize_tag_challenge_v1(date,text,jsonb,jsonb,jsonb,jsonb,jsonb,uuid,bigint,bigint,timestamptz)') is not null then
    raise exception 'Tag Challenge RPC survived forward rollback';
  end if;
  select pg_get_constraintdef(oid) into definition from pg_constraint
    where conrelid='public.hbnf_round_tag_finalizations'::regclass
      and conname='hbnf_round_tag_finalizations_event_type_check';
  if definition is null or definition like '%tag-challenge%' then raise exception 'Tag Challenge event identity constraint survived rollback: %',definition; end if;
end $$;
select 'PASS: no Tag Challenge data existed, so the reversible entry-point migration rolled back cleanly.' as result;
