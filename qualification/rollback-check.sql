\set ON_ERROR_STOP on

do $$ begin
  if to_regclass('public.hbnf_tag_authority_state') is not null then raise exception 'W1 authority table survived rollback'; end if;
  if to_regprocedure('public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint)') is not null then raise exception 'W1 finalizer survived rollback'; end if;
  if has_table_privilege('anon','public.hbnf_current_tag_entries','UPDATE') is not true then raise exception 'legacy public current-tag table permission not restored'; end if;
  if has_function_privilege('anon','public.hbnf_finalize_round_tags(date,jsonb,jsonb,uuid)','EXECUTE') is not true then raise exception 'legacy anon finalizer permission not restored'; end if;
end $$;

set role anon;
select public.hbnf_finalize_round_tags(
  date '2026-01-06',
  '[{"player_key":"alice","player_name":"Alice","tag_number":33,"status":"confirmed"}]'::jsonb,
  '[]'::jsonb,
  '30000000-0000-4000-8000-000000000001');
update public.hbnf_current_tag_entries set tag_number=34 where player_key='alice';
reset role;

do $$ begin
  if (select tag_number from public.hbnf_current_tag_entries where player_key='alice') <> 34 then raise exception 'legacy anonymous workflows did not resume after rollback'; end if;
  if (select revision from public.hbnf_round_tag_finalizations where round_date=date '2026-01-06') <> 1 then raise exception 'legacy finalization did not persist after rollback'; end if;
end $$;

select 'PASS: W1 metadata/RPCs removed; verified pre-W1 public no-login RPC and table access restored.' as result;
