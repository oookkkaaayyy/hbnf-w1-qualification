-- Revert the RPC behavior while retaining additive columns and confirmation
-- history. Refuse rollback while a physical corrective handoff is unresolved.
do $$ begin
  if exists(select 1 from public.hbnf_round_tag_finalizations where handoff_pending) then
    raise exception 'resolve every pending physical handoff before rollback';
  end if;
end $$;

create or replace function public.hbnf_finalize_round_tags_v3(
  p_round_date date,p_event_type text,p_assignments jsonb,p_available_tags jsonb,p_client_edit_id uuid,
  p_expected_round_revision bigint,p_expected_authority_revision bigint
) returns jsonb language sql security definer set search_path = '' as $function$
  select public.hbnf_finalize_round_tags_v3_legacy(
    p_round_date,p_event_type,p_assignments,p_available_tags,p_client_edit_id,
    p_expected_round_revision,p_expected_authority_revision
  );
$function$;
revoke all on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) to anon,authenticated;
drop function public.hbnf_confirm_round_tag_handoff_v1(date,text,uuid,bigint,bigint);
drop function public.hbnf_apply_round_tag_handoff_v1(jsonb,jsonb,timestamptz);
notify pgrst,'reload schema';
