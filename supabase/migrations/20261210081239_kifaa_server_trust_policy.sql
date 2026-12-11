-- KIFAA: the gateway decides the Trust and Consent floor itself.
--
-- Before: the agent sent its own assessment and risk level, so it could downgrade a BLOCK or
-- label a risky action "low". Now a fixed policy in the database assesses every consent request.
-- The agent's assessment is kept as advice and can only make the result stricter:
--   final recommendation = strictest of (gateway policy, agent)   BLOCK > ASK_USER > ALLOW
--   final risk           = highest of (gateway floor, agent)
-- The policy never returns ALLOW: every protected action needs the user's approval.

create or replace function public.kifaa_trust_policy(p_action_type text, p_parameters jsonb)
returns jsonb
language plpgsql stable
set search_path = ''
as $$
declare
  v_reasons text[] := '{}';
  v_rec     text   := 'ASK_USER';
  v_risk    text;
  v_text    text   := coalesce(p_parameters::text, '');
  v_sens    text;
begin
  v_risk := case p_action_type
    when 'set_alarm'             then 'low'
    when 'create_calendar_event' then 'low'
    when 'update_calendar_event' then 'medium'
    when 'delete_calendar_event' then 'medium'
    when 'send_message'          then 'medium'
    when 'send_email'            then 'medium'
    when 'book_service'          then 'medium'
    else 'high'   -- purchase, payment, share_data, delete_data, change_account, anything new
  end;

  -- Account and security changes, and deleting data, are for the user to do in the app itself.
  if p_action_type in ('change_account', 'delete_data') then
    v_rec := 'BLOCK';
    v_reasons := v_reasons || (p_action_type || ' must be done by the user in the app''s own settings');
  end if;

  -- Sharing sensitive personal data with a third party is never requested on the user's behalf.
  if p_action_type = 'share_data' then
    v_sens := public.kifaa_sensitive_reason(v_text);
    if v_sens is not null then
      v_rec := 'BLOCK';
      v_reasons := v_reasons || ('share_data includes ' || v_sens);
    end if;
  end if;

  -- Spending money needs a stated amount and currency so the user sees the cost before approving.
  if p_action_type in ('purchase', 'payment') then
    if coalesce(p_parameters ->> 'amount', '') !~ '^[0-9]+(\.[0-9]{1,2})?$'
       or coalesce(p_parameters ->> 'currency', '') !~ '^[A-Z]{3}$' then
      v_rec := 'BLOCK';
      v_reasons := v_reasons || (p_action_type || ' needs "amount" (a number) and "currency" (e.g. AED) in its parameters');
    end if;
  end if;

  if v_rec = 'ASK_USER' then
    v_reasons := v_reasons || 'every protected action needs the user''s approval in the app'::text;
  end if;

  return jsonb_build_object('recommendation', v_rec, 'risk', v_risk,
                            'reasons', to_jsonb(v_reasons), 'policy_version', 1);
end $$;

-- Runs on every insert, whatever the path, and overwrites what the caller sent.
create or replace function public.kifaa_apply_trust_policy()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  pol        jsonb := public.kifaa_trust_policy(new.action_type, new.parameters);
  agent      jsonb := coalesce(new.trust_assessment, '{}'::jsonb);
  agent_rec  text  := upper(coalesce(agent ->> 'recommendation', ''));
  rank_risk  jsonb := '{"low": 0, "medium": 1, "high": 2}';
  final_rec  text  := pol ->> 'recommendation';
begin
  if agent_rec = 'BLOCK' then
    final_rec := 'BLOCK';
  end if;
  if final_rec = 'BLOCK' then
    raise exception 'consent request refused by the gateway trust policy: %',
      coalesce(pol -> 'reasons' ->> 0, 'the agent assessed it as BLOCK') using errcode = '42501';
  end if;

  if (rank_risk ->> coalesce(new.risk, 'low'))::int < (rank_risk ->> (pol ->> 'risk'))::int then
    new.risk := pol ->> 'risk';
  end if;

  new.trust_assessment := jsonb_build_object(
    'recommendation', final_rec,
    'source', 'gateway_policy',
    'policy', pol,
    'agent_assessment', jsonb_build_object(
      'recommendation', nullif(agent_rec, ''),
      'assessment_id', left(agent ->> 'assessment_id', 100),
      'rationale', left(agent ->> 'rationale', 500)));
  return new;
end $$;

drop trigger if exists trg_consent_trust_policy on public.consent_requests;
create trigger trg_consent_trust_policy
  before insert on public.consent_requests
  for each row execute function public.kifaa_apply_trust_policy();

-- The gateway function checks the policy first so a BLOCK returns a clear "refused" outcome
-- (and is audited) instead of an error.
create or replace function public.gw_create_consent_request(
  p_token text, p_action_type text, p_parameters jsonb, p_summary text,
  p_trust_assessment jsonb, p_risk text default 'medium', p_ttl_minutes integer default 1440)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  s   public.sessions := public.kifaa_resolve_session(p_token);
  rec text := upper(coalesce(p_trust_assessment ->> 'recommendation', ''));
  pol jsonb;
  r   public.consent_requests;
begin
  if rec not in ('ALLOW', 'ASK_USER', 'BLOCK') then
    raise exception 'a Trust and Consent assessment with recommendation ALLOW, ASK_USER or BLOCK is required'
      using errcode = '22023';
  end if;
  if rec = 'BLOCK' then
    perform public.kifaa_audit(s.user_id, s.id, 'create_consent_request', 'refused_block',
                               jsonb_build_object('action_type', p_action_type, 'by', 'agent'));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'your Trust and Consent assessment is BLOCK; this action cannot be requested');
  end if;

  pol := public.kifaa_trust_policy(p_action_type, p_parameters);
  if pol ->> 'recommendation' = 'BLOCK' then
    perform public.kifaa_audit(s.user_id, s.id, 'create_consent_request', 'refused_block',
                               jsonb_build_object('action_type', p_action_type, 'by', 'gateway_policy',
                                                  'reasons', pol -> 'reasons'));
    return jsonb_build_object('outcome', 'refused', 'by', 'gateway_policy', 'reasons', pol -> 'reasons');
  end if;

  insert into public.consent_requests
    (user_id, session_id, action_type, parameters, params_hash, summary, risk, trust_assessment, expires_at)
  values
    (s.user_id, s.id, p_action_type, p_parameters, '', p_summary, coalesce(p_risk, 'medium'), p_trust_assessment,
     now() + make_interval(mins => least(greatest(coalesce(p_ttl_minutes, 1440), 5), 10080)))
  returning * into r;
  perform public.kifaa_audit(s.user_id, s.id, 'create_consent_request', 'ok',
                             jsonb_build_object('request_id', r.id, 'action_type', r.action_type), r.params_hash);
  return jsonb_build_object('outcome', 'created', 'request_id', r.id, 'status', r.status,
                            'risk', r.risk, 'trust', r.trust_assessment -> 'policy',
                            'params_hash', r.params_hash, 'expires_at', r.expires_at);
end $$;

revoke all on function public.kifaa_trust_policy(text, jsonb) from public, anon, authenticated;
revoke all on function public.kifaa_apply_trust_policy()      from public, anon, authenticated;
revoke all on function public.gw_create_consent_request(text, text, jsonb, text, jsonb, text, integer)
  from public, anon, authenticated;
