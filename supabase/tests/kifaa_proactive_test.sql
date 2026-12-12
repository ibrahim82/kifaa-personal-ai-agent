-- KIFAA proactive approvals tests. Run as postgres after applying
-- 20261212100000_kifaa_proactive_approvals.sql (SQL editor, or psql -1 -f).
-- Ends with a deliberate error that rolls everything back; the error message is the report.

create temp table t_results (n serial, name text, pass boolean, detail text);
create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$ insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail) $$;

do $$
declare
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  chat_a bigint := 900000000001;
  chat_b bigint := 900000000002;
  params jsonb := '{"calendar":"primary","change":"update","event_id":"evt_supplier_call_1",
                    "set":{"all_day":false,"start":"2026-12-14T10:30:00","end":"2026-12-14T11:00:00","timezone":"Asia/Dubai"},
                    "before":{"title":"Call with supplier","when":"Mon 14 Dec 2026, 10:00–10:30 (Asia/Dubai)"}}';
  j jsonb; r1 uuid; h1 text; r2 uuid; h2 text; n int; t uuid;
begin
  insert into auth.users (id, aud, role, email, created_at, updated_at)
  values (a, 'authenticated', 'authenticated', 'kifaa-proactive-a@example.invalid', now(), now()),
         (b, 'authenticated', 'authenticated', 'kifaa-proactive-b@example.invalid', now(), now());
  insert into public.profiles (user_id, language) values (a, 'en'), (b, 'ar')
    on conflict (user_id) do update set language = excluded.language;

  -- Nothing can be suggested without a calendar and a Telegram chat.
  j := public.kifaa_proactive_consent(a, 'brief', params, 'Move it');
  perform pg_temp.ok('no calendar: refused', j ->> 'outcome' = 'refused', j::text);

  insert into public.calendar_connections (user_id, vault_secret_id, scope)
  values (a, vault.create_secret('test-refresh-token-a', 'kifaa-test-a-' || a), 'calendar.events'),
         (b, vault.create_secret('test-refresh-token-b', 'kifaa-test-b-' || b), 'calendar.events');
  j := public.kifaa_proactive_consent(a, 'brief', params, 'Move it');
  perform pg_temp.ok('no Telegram: refused', j ->> 'outcome' = 'refused', j::text);
  insert into public.telegram_links (user_id, chat_id) values (a, chat_a), (b, chat_b);

  -- Only a time change to one event can be suggested.
  j := public.kifaa_proactive_consent(a, 'brief', params || '{"change":"delete"}', 'Delete it');
  perform pg_temp.ok('a delete cannot be suggested', j ->> 'outcome' = 'refused', j::text);
  begin
    j := public.kifaa_proactive_consent(a, 'agent', params, 'x');
    perform pg_temp.ok('unknown origin is an error', false, j::text);
  exception when others then perform pg_temp.ok('unknown origin is an error', true); end;

  -- A real suggestion is an ordinary pending consent request, with the trust policy applied.
  j := public.kifaa_proactive_consent(a, 'brief', params, 'Move "Call with supplier" to 10:30');
  r1 := (j ->> 'request_id')::uuid; h1 := j ->> 'params_hash';
  perform pg_temp.ok('suggestion created', j ->> 'outcome' = 'created' and j ->> 'chat_id' = chat_a::text, j::text);
  perform pg_temp.ok('stored as a pending update_calendar_event, hashed by the database',
    exists (select 1 from public.consent_requests where id = r1 and user_id = a and status = 'pending'
              and action_type = 'update_calendar_event'
              and params_hash = public.compute_params_hash('update_calendar_event', params)), null);
  perform pg_temp.ok('the gateway policy wrote the trust assessment',
    (select trust_assessment ->> 'source' = 'gateway_policy' and trust_assessment ->> 'recommendation' = 'ASK_USER'
       from public.consent_requests where id = r1), null);
  perform pg_temp.ok('its session is closed and unusable',
    (select s.status = 'closed' and s.expires_at <= now() from public.sessions s
       join public.consent_requests c on c.session_id = s.id where c.id = r1), null);

  j := public.kifaa_proactive_consent(a, 'watcher', params, 'again');
  perform pg_temp.ok('one open suggestion per event', j ->> 'outcome' = 'duplicate', j::text);

  -- Telegram taps: wrong chat, stale button, skipping the first tap.
  j := public.kifaa_tg_decide(chat_b, r1, left(h1, 8), 'y');
  perform pg_temp.ok('another user''s chat cannot decide it', j ->> 'outcome' = 'refused', j::text);
  j := public.kifaa_tg_decide(123, r1, left(h1, 8), 'y');
  perform pg_temp.ok('an unlinked chat gets nothing', j ->> 'outcome' = 'unlinked', j::text);
  j := public.kifaa_tg_decide(chat_a, r1, '00000000', 'a');
  perform pg_temp.ok('a button with the wrong hash is refused', j ->> 'outcome' = 'refused', j::text);
  j := public.kifaa_tg_decide(chat_a, r1, left(h1, 8), 'y');
  perform pg_temp.ok('"Yes" before "Approve" is refused', j ->> 'outcome' = 'refused'
    and (select status from public.consent_requests where id = r1) = 'pending', j::text);

  -- Two taps run it once.
  j := public.kifaa_tg_decide(chat_a, r1, left(h1, 8), 'a');
  perform pg_temp.ok('first tap asks to confirm and changes nothing', j ->> 'outcome' = 'confirm'
    and (select status from public.consent_requests where id = r1) = 'pending', j::text);
  j := public.kifaa_tg_decide(chat_a, r1, left(h1, 8), 'y');
  perform pg_temp.ok('second tap approves and consumes it', j ->> 'outcome' = 'go'
    and j -> 'parameters' = params and j ->> 'refresh_token' = 'test-refresh-token-a'
    and (select status from public.consent_requests where id = r1) = 'consumed', j::text);
  perform pg_temp.ok('one running execution, mode real',
    (select count(*) = 1 and bool_and(mode = 'real' and outcome = 'running') from public.action_executions where consent_id = r1), null);
  j := public.kifaa_tg_decide(chat_a, r1, left(h1, 8), 'y');
  perform pg_temp.ok('a double tap does nothing more', j ->> 'outcome' = 'used'
    and (select count(*) from public.action_executions where consent_id = r1) = 1, j::text);

  -- Not now.
  j := public.kifaa_proactive_consent(b, 'watcher', params, 'Move it');
  r2 := (j ->> 'request_id')::uuid; h2 := j ->> 'params_hash';
  j := public.kifaa_tg_decide(chat_b, r2, left(h2, 8), 'n');
  perform pg_temp.ok('Not now denies it, in the user''s language', j ->> 'outcome' = 'declined' and j ->> 'language' = 'ar'
    and (select status from public.consent_requests where id = r2) = 'denied', j::text);

  -- Approved on the web page: the watcher's tick runs it, once.
  j := public.kifaa_proactive_consent(b, 'watcher', params || '{"event_id":"evt_other_meeting"}', 'Move the other one');
  r2 := (j ->> 'request_id')::uuid;
  update public.consent_requests set status = 'approved', decision_id = gen_random_uuid(), decided_at = now() where id = r2;
  perform pg_temp.ok('a web approval is waiting', public.kifaa_proactive_waiting(), null);
  j := public.kifaa_proactive_take();
  perform pg_temp.ok('take hands it over once', jsonb_array_length(j) = 1 and j -> 0 ->> 'request_id' = r2::text
    and (select status from public.consent_requests where id = r2) = 'consumed', j::text);
  perform pg_temp.ok('nothing left to take', jsonb_array_length(public.kifaa_proactive_take()) = 0 and not public.kifaa_proactive_waiting(), null);

  -- Agent requests are never decided from Telegram.
  insert into public.consent_requests (user_id, session_id, action_type, parameters, params_hash, summary, risk, trust_assessment, expires_at)
  select a, session_id, 'update_calendar_event', params || '{"event_id":"evt_agent_made"}', '', 'agent request', 'medium',
         '{"recommendation":"ASK_USER"}', now() + interval '1 hour'
    from public.consent_requests where id = r1
  returning id, params_hash into r2, h2;
  j := public.kifaa_tg_decide(chat_a, r2, left(h2, 8), 'a');
  perform pg_temp.ok('an agent request cannot be approved from Telegram', j ->> 'outcome' = 'refused', j::text);

  -- Expiry.
  j := public.kifaa_proactive_consent(a, 'brief', params || '{"event_id":"evt_expiring"}', 'Move it', 15);
  r2 := (j ->> 'request_id')::uuid; h2 := j ->> 'params_hash';
  -- expires_at is frozen by the guard trigger, so lift it for this one row only.
  alter table public.consent_requests disable trigger trg_consent_guard;
  update public.consent_requests set expires_at = now() - interval '1 second' where id = r2;
  alter table public.consent_requests enable trigger trg_consent_guard;
  j := public.kifaa_tg_decide(chat_a, r2, left(h2, 8), 'a');
  perform pg_temp.ok('an expired suggestion cannot be approved', j ->> 'outcome' = 'expired'
    and (select status from public.consent_requests where id = r2) = 'expired', j::text);
end $$;

-- Daily cap and the watcher's context, in a fresh block.
do $$
declare
  c uuid := gen_random_uuid(); t uuid; j jsonb; i int;
begin
  insert into auth.users (id, aud, role, email, created_at, updated_at)
  values (c, 'authenticated', 'authenticated', 'kifaa-proactive-c@example.invalid', now(), now());
  insert into public.calendar_connections (user_id, vault_secret_id, scope)
  values (c, vault.create_secret('test-refresh-token-c', 'kifaa-test-c-' || c), 'calendar.events');
  insert into public.telegram_links (user_id, chat_id) values (c, 900000000003);
  insert into public.tasks (user_id, title, due_at) values (c, 'Dentist', now() + interval '2 hours') returning id into t;
  perform pg_temp.ok('watcher context gives the owner and token', (public.kifaa_proactive_context(t) ->> 'user_id')::uuid = c, null);
  for i in 1..public.kifaa_proactive_daily_cap() loop
    j := public.kifaa_proactive_consent(c, 'watcher',
      jsonb_build_object('calendar', 'primary', 'change', 'update', 'event_id', 'evt_cap_' || i,
        'set', '{"all_day":false,"start":"2026-12-14T12:00:00","end":"2026-12-14T12:30:00","timezone":"Asia/Dubai"}'::jsonb,
        'before', '{"title":"x","when":"y"}'::jsonb), 'Move it');
  end loop;
  j := public.kifaa_proactive_consent(c, 'watcher',
    jsonb_build_object('calendar', 'primary', 'change', 'update', 'event_id', 'evt_cap_extra',
      'set', '{"all_day":false,"start":"2026-12-14T12:00:00","end":"2026-12-14T12:30:00","timezone":"Asia/Dubai"}'::jsonb,
      'before', '{"title":"x","when":"y"}'::jsonb), 'Move it');
  perform pg_temp.ok('at most ' || public.kifaa_proactive_daily_cap() || ' suggestions a day', j ->> 'outcome' = 'limit', j::text);
  perform pg_temp.ok('the watcher stops asking once the cap is reached', public.kifaa_proactive_context(t) is null, null);

  -- The browser roles can't call any of it.
  perform pg_temp.ok('authenticated cannot call kifaa_tg_decide',
    not has_function_privilege('authenticated', 'public.kifaa_tg_decide(bigint, uuid, text, text)', 'execute'), null);
  perform pg_temp.ok('anon cannot call kifaa_proactive_consent',
    not has_function_privilege('anon', 'public.kifaa_proactive_consent(uuid, text, jsonb, text, int)', 'execute'), null);
  perform pg_temp.ok('nobody but the database reaches kifaa_proactive_begin',
    not has_function_privilege('service_role', 'public.kifaa_proactive_begin(public.consent_requests, text)', 'execute'), null);
end $$;

do $$
declare
  v_report text;
  v_fail   integer;
begin
  select count(*) filter (where not pass),
         string_agg((case when pass then 'PASS ' else 'FAIL ' end) || name || coalesce(' :: ' || detail, ''), E'\n' order by n)
    into v_fail, v_report from t_results;
  raise exception E'KIFAA proactive approvals: % failed\n%', v_fail, v_report;
end $$;
