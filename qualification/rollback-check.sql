\set ON_ERROR_STOP on
-- The safe application rollback retains event history and a Skins v2 wrapper.
select public.hbnf_finalize_round_tags_v2(date '2026-09-21',
 '[{"player_key":"alice","player_name":"Alice","tag_number":8,"status":"confirmed"}]'::jsonb,
 '[]'::jsonb,'40000000-0000-4000-8000-000000000001',0,
 (select revision from public.hbnf_tag_authority_state where id=1));
do $$ begin
 if to_regprocedure('public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint)') is null then raise exception 'event finalizer removed by safe rollback'; end if;
 if to_regprocedure('public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint)') is null then raise exception 'Skins compatibility RPC missing'; end if;
 if not exists(select 1 from public.hbnf_round_tag_finalizations where round_date=date '2026-09-15' and event_type='glow') then raise exception 'rollback discarded Glow historical event'; end if;
 if (select latest_finalized_event_type from public.hbnf_tag_authority_state where id=1)<>'skins' then raise exception 'Skins compatibility workflow did not run after application rollback'; end if;
end $$;
select 'PASS: application rollback remains compatible; additive event schema/history is preserved.' as result;
