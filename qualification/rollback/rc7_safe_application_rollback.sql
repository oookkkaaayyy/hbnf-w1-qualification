-- Safe RC6 application rollback. Keep the additive event columns, sequence,
-- composite keys, and event-specific rows; removing them would destroy same-date
-- Skins/Glow identity and could strand finalized history. The compatibility v2
-- function remains a Skins wrapper over the revisioned v3 transaction.
--
-- Rollback order: restore the prior website package, then keep this schema
-- forward-compatible. Do not drop v3 or collapse event_type values.
do $$ begin
  if to_regprocedure('public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint)') is null then
    raise exception 'event-aware finalizer is missing; restore the RC7 migration before rolling back the website';
  end if;
  if to_regprocedure('public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint)') is null then
    raise exception 'legacy Skins compatibility RPC is missing';
  end if;
end $$;
