-- A retrospective correction is kept separate from the completed physical
-- handoff until an organizer confirms that the corrective exchange occurred.
alter table public.hbnf_round_tag_finalizations
  add column if not exists pending_assignments jsonb,
  add column if not exists pending_available_tags jsonb,
  add column if not exists handoff_pending boolean not null default false,
  add column if not exists pending_client_edit_id uuid,
  add column if not exists handoff_confirmation_id uuid;

-- Keep the previously qualified implementation as an explicit rollback target.
alter function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint)
  rename to hbnf_finalize_round_tags_v3_legacy;
revoke all on function public.hbnf_finalize_round_tags_v3_legacy(date,text,jsonb,jsonb,uuid,bigint,bigint) from public,anon,authenticated;

create or replace function public.hbnf_apply_round_tag_handoff_v1(
  p_assignments jsonb, p_available_tags jsonb, p_applied_at timestamptz
) returns void language plpgsql security definer set search_path = '' as $function$
declare item jsonb; v_key text; v_name text; v_status text; v_tag integer; v_source text; v_notes text;
begin
  if jsonb_typeof(coalesce(p_assignments,'[]'::jsonb))<>'array' or jsonb_typeof(coalesce(p_available_tags,'[]'::jsonb))<>'array' then
    raise exception 'assignments and available_tags must be arrays';
  end if;
  for item in select value from jsonb_array_elements(coalesce(p_assignments,'[]'::jsonb)) loop
    v_key:=lower(trim(coalesce(item->>'player_key',''))); v_name:=trim(coalesce(item->>'player_name',''));
    v_status:=coalesce(item->>'status','confirmed');
    v_tag:=case when coalesce(item->>'tag_number','')~'^[0-9]+$' then (item->>'tag_number')::integer else null end;
    if v_key='' then continue; end if;
    if v_name='' or length(v_name)>120 or v_key<>lower(v_name) then raise exception 'invalid player identity for %',v_key; end if;
    if v_tag is not null and (v_tag<1 or v_tag>999999) then raise exception 'invalid tag number for %',v_key; end if;
    if v_status not in ('confirmed','unconfirmed','unknown','untagged') then raise exception 'invalid assignment status for %',v_key; end if;
    if v_status='untagged' then delete from public.hbnf_current_tag_entries where player_key=v_key;
    elsif v_tag is not null then
      insert into public.hbnf_current_tag_entries(player_key,player_name,tag_number,updated_at)
      values(v_key,v_name,v_tag,p_applied_at)
      on conflict(player_key) do update set player_name=excluded.player_name,tag_number=excluded.tag_number,updated_at=p_applied_at;
      delete from public.hbnf_current_available_tags where tag_number=v_tag;
    end if;
  end loop;
  delete from public.hbnf_current_available_tags current_tag
   where not exists (select 1 from jsonb_array_elements(coalesce(p_available_tags,'[]'::jsonb)) d(tag_json)
     where coalesce(d.tag_json->>'tag_number','')~'^[0-9]+$' and (d.tag_json->>'tag_number')::integer>0 and (d.tag_json->>'tag_number')::integer=current_tag.tag_number);
  for item in select value from jsonb_array_elements(coalesce(p_available_tags,'[]'::jsonb)) loop
    v_tag:=case when coalesce(item->>'tag_number','')~'^[0-9]+$' then (item->>'tag_number')::integer else null end;
    v_source:=trim(coalesce(item->>'source','')); v_notes:=trim(coalesce(item->>'notes',''));
    if v_tag is null or v_tag<=0 then continue; end if;
    insert into public.hbnf_current_available_tags(tag_number,source,notes,updated_at) values(v_tag,v_source,v_notes,p_applied_at)
    on conflict(tag_number) do update set source=excluded.source,notes=excluded.notes,updated_at=p_applied_at;
  end loop;
end;
$function$;
revoke all on function public.hbnf_apply_round_tag_handoff_v1(jsonb,jsonb,timestamptz) from public,anon,authenticated;

-- Keep the existing public RPC contract for Skins, Glow, and Tag Challenge.
create or replace function public.hbnf_finalize_round_tags_v3(
  p_round_date date,p_event_type text,p_assignments jsonb,p_available_tags jsonb,p_client_edit_id uuid,
  p_expected_round_revision bigint,p_expected_authority_revision bigint
) returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  v_authority public.hbnf_tag_authority_state%rowtype; v_round public.hbnf_round_tag_finalizations%rowtype;
  v_id uuid:=coalesce(p_client_edit_id,gen_random_uuid()); v_rev bigint:=0; v_order bigint;
  v_at timestamptz:=clock_timestamp(); v_has boolean:=false; v_latest boolean:=false; v_idempotent boolean:=false;
  v_pending boolean:=false; v_assignments jsonb:=coalesce(p_assignments,'[]'::jsonb); v_available jsonb:=coalesce(p_available_tags,'[]'::jsonb);
begin
  if p_round_date is null or p_event_type is null then raise exception 'event identity is required'; end if;
  if p_event_type not in ('skins','glow') and p_event_type !~ '^tag-challenge:[A-Za-z0-9_-]{1,120}$' then raise exception 'invalid event_type'; end if;
  if jsonb_typeof(v_assignments)<>'array' or jsonb_typeof(v_available)<>'array' or jsonb_array_length(v_assignments)>200 or jsonb_array_length(v_available)>200 then raise exception 'invalid tag handoff payload'; end if;
  perform 1 from public.league_state where id=1 for update;
  if not found then raise exception 'league_state row 1 is required'; end if;
  select a.* into v_authority from public.hbnf_tag_authority_state a where a.id=1 for update;
  if not found then raise exception 'tag authority row 1 is required'; end if;
  select f.* into v_round from public.hbnf_round_tag_finalizations f where f.round_date=p_round_date and f.event_type=p_event_type for update;
  v_has:=found; if v_has then v_rev:=v_round.revision; end if;

  if v_has and (
      (v_round.client_edit_id=v_id and (v_round.assignments is distinct from v_assignments or v_round.available_tags is distinct from v_available))
      or (v_round.pending_client_edit_id=v_id and (v_round.pending_assignments is distinct from v_assignments or v_round.pending_available_tags is distinct from v_available))
      or (v_round.handoff_confirmation_id=v_id and (v_round.assignments is distinct from v_assignments or v_round.available_tags is distinct from v_available))
  ) then
    return jsonb_build_object('status','conflict','reason','edit_id_reused','revision',v_round.revision,'current_revision',v_authority.revision);
  elsif v_has and v_round.client_edit_id=v_id and v_round.assignments=v_assignments and v_round.available_tags=v_available then v_idempotent:=true;
  elsif v_has and v_round.handoff_pending and v_round.pending_client_edit_id=v_id and v_round.pending_assignments=v_assignments and v_round.pending_available_tags=v_available then v_idempotent:=true;
  elsif v_has and v_round.handoff_confirmation_id=v_id and v_round.assignments=v_assignments and v_round.available_tags=v_available then v_idempotent:=true;
  elsif p_expected_authority_revision is null or p_expected_authority_revision<>v_authority.revision or p_expected_round_revision is null or p_expected_round_revision<>v_rev then
    return jsonb_build_object('status','conflict','reason','revision','revision',v_rev,'current_revision',v_authority.revision,'latest_finalized_round',v_authority.latest_finalized_round);
  end if;

  v_order:=case when v_has then v_round.finalization_order else nextval('public.hbnf_tag_finalization_order_seq') end;
  v_latest:=v_authority.latest_finalized_round=p_round_date and v_authority.latest_finalized_event_type=p_event_type and v_authority.latest_finalization_order=v_order;
  if not v_idempotent then
    if v_has then
      v_pending:=v_assignments is distinct from v_round.assignments or v_available is distinct from v_round.available_tags;
      if v_pending then
        update public.hbnf_round_tag_finalizations set pending_assignments=v_assignments,pending_available_tags=v_available,
          handoff_pending=true,pending_client_edit_id=v_id,handoff_confirmation_id=null,revision=revision+1
        where round_date=p_round_date and event_type=p_event_type;
      else
        update public.hbnf_round_tag_finalizations set pending_assignments=null,pending_available_tags=null,
          handoff_pending=false,pending_client_edit_id=null,revision=revision+case when handoff_pending then 1 else 0 end
        where round_date=p_round_date and event_type=p_event_type;
      end if;
      update public.hbnf_tag_authority_state set revision=revision+1,updated_at=v_at where id=1;
    else
      v_latest:=v_authority.latest_finalized_round is null or p_round_date>v_authority.latest_finalized_round
        or (p_round_date=v_authority.latest_finalized_round and v_order>=coalesce(v_authority.latest_finalization_order,0));
      if v_latest then perform public.hbnf_apply_round_tag_handoff_v1(v_assignments,v_available,v_at); end if;
      insert into public.hbnf_round_tag_finalizations(round_date,event_type,finalization_order,assignments,available_tags,client_edit_id,revision,finalized_at,handoff_pending)
        values(p_round_date,p_event_type,v_order,v_assignments,v_available,v_id,1,v_at,false);
      update public.hbnf_tag_authority_state set revision=revision+1,
        latest_finalized_round=case when v_latest then p_round_date else latest_finalized_round end,
        latest_finalized_event_type=case when v_latest then p_event_type else latest_finalized_event_type end,
        latest_finalization_order=case when v_latest then v_order else latest_finalization_order end,updated_at=v_at where id=1;
    end if;
  end if;
  select f.* into v_round from public.hbnf_round_tag_finalizations f where f.round_date=p_round_date and f.event_type=p_event_type;
  select a.* into v_authority from public.hbnf_tag_authority_state a where a.id=1;
  return jsonb_build_object('status','saved','round_date',p_round_date,'event_type',p_event_type,'finalization_order',v_order,
    'revision',v_round.revision,'finalized_at',v_round.finalized_at,'current_revision',v_authority.revision,
    'latest_finalized_round',v_authority.latest_finalized_round,'latest_finalized_event_type',v_authority.latest_finalized_event_type,
    'latest_finalization_order',v_authority.latest_finalization_order,'applied_current',case when v_has then false else v_latest end,
    'handoff_pending',v_round.handoff_pending,'assignments',v_round.assignments,'available_tags',v_round.available_tags,
    'pending_assignments',v_round.pending_assignments,'pending_available_tags',v_round.pending_available_tags,
    'current_entries',(select coalesce(jsonb_agg(to_jsonb(t) order by t.tag_number,lower(t.player_name)),'[]'::jsonb) from public.hbnf_current_tag_entries t),
    'current_available_tags',(select coalesce(jsonb_agg(to_jsonb(t) order by t.tag_number),'[]'::jsonb) from public.hbnf_current_available_tags t));
end;
$function$;

-- Rebind the compatibility wrapper after renaming the previous v3 RPC. SQL
-- wrappers can retain a dependency on the renamed function OID otherwise.
create or replace function public.hbnf_finalize_round_tags_v2(
  p_round_date date,p_assignments jsonb,p_available_tags jsonb,p_client_edit_id uuid,
  p_expected_round_revision bigint,p_expected_authority_revision bigint
) returns jsonb language sql security definer set search_path = '' as $function$
  select public.hbnf_finalize_round_tags_v3(p_round_date,'skins',p_assignments,p_available_tags,p_client_edit_id,p_expected_round_revision,p_expected_authority_revision)
$function$;
revoke all on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_finalize_round_tags_v2(date,jsonb,jsonb,uuid,bigint,bigint) to anon,authenticated;

create or replace function public.hbnf_confirm_round_tag_handoff_v1(
  p_round_date date,p_event_type text,p_client_edit_id uuid,p_expected_round_revision bigint,p_expected_authority_revision bigint
) returns jsonb language plpgsql security definer set search_path = '' as $function$
declare v_authority public.hbnf_tag_authority_state%rowtype; v_round public.hbnf_round_tag_finalizations%rowtype;
  v_at timestamptz:=clock_timestamp(); v_latest boolean; v_new_revision bigint;
begin
  if p_round_date is null or p_event_type is null or p_client_edit_id is null then raise exception 'event identity and confirmation ID are required'; end if;
  perform 1 from public.league_state where id=1 for update;
  if not found then raise exception 'league_state row 1 is required'; end if;
  select a.* into v_authority from public.hbnf_tag_authority_state a where a.id=1 for update;
  if not found then raise exception 'tag authority row 1 is required'; end if;
  select f.* into v_round from public.hbnf_round_tag_finalizations f where f.round_date=p_round_date and f.event_type=p_event_type for update;
  if not found then return jsonb_build_object('status','conflict','reason','missing_round'); end if;
  if not v_round.handoff_pending and v_round.handoff_confirmation_id=p_client_edit_id then
    return jsonb_build_object('status','saved','idempotent',true,'handoff_pending',false,
      'applied_current',v_authority.latest_finalized_round=p_round_date and v_authority.latest_finalized_event_type=p_event_type and v_authority.latest_finalization_order=v_round.finalization_order,
      'revision',v_round.revision,'current_revision',v_authority.revision,'assignments',v_round.assignments,'available_tags',v_round.available_tags,
      'current_entries',(select coalesce(jsonb_agg(to_jsonb(t) order by t.tag_number,lower(t.player_name)),'[]'::jsonb) from public.hbnf_current_tag_entries t),
      'current_available_tags',(select coalesce(jsonb_agg(to_jsonb(t) order by t.tag_number),'[]'::jsonb) from public.hbnf_current_available_tags t));
  end if;
  if not v_round.handoff_pending or v_round.pending_assignments is null then return jsonb_build_object('status','conflict','reason','no_pending_handoff'); end if;
  if p_expected_round_revision is null or p_expected_round_revision<>v_round.revision or p_expected_authority_revision is null or p_expected_authority_revision<>v_authority.revision then
    return jsonb_build_object('status','conflict','reason','revision','revision',v_round.revision,'current_revision',v_authority.revision);
  end if;
  v_latest:=v_authority.latest_finalized_round=p_round_date and v_authority.latest_finalized_event_type=p_event_type and v_authority.latest_finalization_order=v_round.finalization_order;
  if v_latest then perform public.hbnf_apply_round_tag_handoff_v1(v_round.pending_assignments,v_round.pending_available_tags,v_at); end if;
  update public.hbnf_round_tag_finalizations set assignments=pending_assignments,available_tags=pending_available_tags,
    pending_assignments=null,pending_available_tags=null,handoff_pending=false,pending_client_edit_id=null,
    handoff_confirmation_id=p_client_edit_id,finalized_at=v_at,revision=revision+1
   where round_date=p_round_date and event_type=p_event_type returning revision into v_new_revision;
  update public.hbnf_tag_authority_state set revision=revision+1,updated_at=v_at where id=1 returning revision into v_new_revision;
  select f.* into v_round from public.hbnf_round_tag_finalizations f where f.round_date=p_round_date and f.event_type=p_event_type;
  select a.* into v_authority from public.hbnf_tag_authority_state a where a.id=1;
  return jsonb_build_object('status','saved','handoff_pending',false,'applied_current',v_latest,'revision',v_round.revision,
    'current_revision',v_authority.revision,'finalized_at',v_round.finalized_at,'assignments',v_round.assignments,'available_tags',v_round.available_tags,
    'current_entries',(select coalesce(jsonb_agg(to_jsonb(t) order by t.tag_number,lower(t.player_name)),'[]'::jsonb) from public.hbnf_current_tag_entries t),
    'current_available_tags',(select coalesce(jsonb_agg(to_jsonb(t) order by t.tag_number),'[]'::jsonb) from public.hbnf_current_available_tags t));
end;
$function$;

revoke all on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_finalize_round_tags_v3(date,text,jsonb,jsonb,uuid,bigint,bigint) to anon,authenticated;
revoke all on function public.hbnf_confirm_round_tag_handoff_v1(date,text,uuid,bigint,bigint) from public;
grant execute on function public.hbnf_confirm_round_tag_handoff_v1(date,text,uuid,bigint,bigint) to anon,authenticated;
comment on function public.hbnf_confirm_round_tag_handoff_v1(date,text,uuid,bigint,bigint) is
  'No-login organizer confirmation that a saved retrospective tag correction was physically exchanged. Revision checked and atomic; never overwrites a later finalized event.';
notify pgrst,'reload schema';
