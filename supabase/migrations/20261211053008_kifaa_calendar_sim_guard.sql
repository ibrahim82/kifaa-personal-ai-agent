-- Calendar approvals run only through execute_calendar_change (gw_calendar_begin). The simulation executor
-- refuses them without using the approval up, so a calendar approval can't be spent on a no-op.
create or replace function public.gw_execute_simulated_action(p_token text, p_decision_id uuid, p_parameters jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $function$
declare
  s      public.sessions := public.kifaa_resolve_session(p_token);
  r      public.consent_requests;
  v_exec uuid;
  v_note constant text := 'Simulation only. Nothing was sent, booked, set or paid.';
begin
  select * into r from public.consent_requests
   where decision_id = p_decision_id and user_id = s.user_id
   for update;
  if not found then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'refused',
                               jsonb_build_object('reason', 'unknown decision_id'));
    return jsonb_build_object('outcome', 'refused', 'reason', 'unknown decision_id');
  end if;
  if r.action_type in ('create_calendar_event', 'update_calendar_event', 'delete_calendar_event') then
    return jsonb_build_object('outcome', 'refused',
      'reason', 'calendar changes run for real with execute_calendar_change; the approval is still unused');
  end if;
  if r.status = 'approved' and r.expires_at <= now() then
    update public.consent_requests set status = 'expired' where id = r.id
    returning * into r;
  end if;
  if r.status <> 'approved' then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'status ' || r.status));
    return jsonb_build_object('outcome', 'refused', 'reason', 'consent status is ' || r.status);
  end if;
  if p_parameters is null or public.compute_params_hash(r.action_type, p_parameters) <> r.params_hash then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'parameters differ'));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'parameters differ from the approved ones; a new consent request is required');
  end if;

  insert into public.action_executions (consent_id, decision_id, user_id, params_hash, mode, outcome, result)
  values (r.id, r.decision_id, s.user_id, r.params_hash, 'simulation', 'simulated', jsonb_build_object('note', v_note))
  returning id into v_exec;
  update public.consent_requests set status = 'consumed', consumed_at = now() where id = r.id;
  perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'simulated',
                             jsonb_build_object('request_id', r.id, 'execution_id', v_exec), r.params_hash);
  return jsonb_build_object('outcome', 'simulated', 'mode', 'simulation', 'execution_id', v_exec, 'note', v_note);
end $function$;
