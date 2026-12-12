-- KIFAA guest mode tests. Run as postgres after applying 20261212110000_kifaa_guest_mode.sql
-- (SQL editor, or psql -1 -f). Ends with a deliberate error that rolls everything back; the error message is the report.

create temp table t_results (n serial, name text, pass boolean, detail text);
create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$ insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail) $$;

do $$
declare
  g uuid := gen_random_uuid();        -- the guest
  u uuid := gen_random_uuid();        -- an ordinary signed-up user
  late uuid := gen_random_uuid();     -- a guest who arrives after the hourly cap
  tok_g text := encode(extensions.gen_random_bytes(32), 'hex');
  tok_u text := encode(extensions.gen_random_bytes(32), 'hex');
  sess_g uuid; sess_u uuid;
  j jsonb; n int; ev text; ev2 text; req uuid; dec uuid := gen_random_uuid(); x uuid;
  params jsonb; day date; failed boolean;
begin
  insert into auth.users (id, aud, role, email, created_at, updated_at) values
    (g, 'authenticated', 'authenticated', null, now(), now()),
    (u, 'authenticated', 'authenticated', 'kifaa-guest-test-u@example.invalid', now(), now()),
    (late, 'authenticated', 'authenticated', null, now(), now());

  -- ------------------------------------------------------------ starting
  perform set_config('test.uid', '', false);
  begin
    perform public.guest_start(); failed := false;
  exception when others then failed := true;
  end;
  perform pg_temp.ok('guest_start needs a signed-in visit', failed, null);

  perform set_config('test.uid', u::text, false);
  perform set_config('test.jwt', '{"is_anonymous": false}', false);
  j := public.guest_start();
  perform pg_temp.ok('a signed-up account cannot become a guest', j ->> 'outcome' = 'refused', j::text);
  perform pg_temp.ok('...and is not one', not public.kifaa_is_guest(u), null);

  perform set_config('test.uid', g::text, false);
  perform set_config('test.jwt', '{"is_anonymous": true}', false);
  j := public.guest_start();
  perform pg_temp.ok('an anonymous visit becomes a guest', j ->> 'outcome' = 'created', j::text);
  perform pg_temp.ok('the guest account lasts 24 hours',
    (j ->> 'expires_at')::timestamptz between now() + interval '23 hours 59 minutes' and now() + interval '24 hours 1 minute', j::text);
  j := public.guest_start();
  perform pg_temp.ok('starting again keeps the same account', j ->> 'outcome' = 'existing', j::text);
  perform pg_temp.ok('the guest gets 10 chats a day',
    (select daily_limit from public.kifaa_chat_access where user_id = g) = 10, null);
  perform pg_temp.ok('the profile says it is sample data',
    (select display_name from public.profiles where user_id = g) = 'Guest (sample data)', null);
  select count(*) into n from public.kifaa_sandbox_events where user_id = g;
  perform pg_temp.ok('the sample calendar has 5 events', n = 5, n::text);
  perform pg_temp.ok('the sample tasks and goal are there',
    (select count(*) from public.tasks where user_id = g) = 5 and (select count(*) from public.goals where user_id = g) = 1, null);
  select min(start_at at time zone 'Asia/Dubai')::date into day from public.kifaa_sandbox_events where user_id = g;
  perform pg_temp.ok('the sample day is today or tomorrow in Dubai',
    day between (now() at time zone 'Asia/Dubai')::date and (now() at time zone 'Asia/Dubai')::date + 1, day::text);
  j := public.get_guest_status();
  perform pg_temp.ok('the page sees a guest', (j ->> 'is_guest')::boolean and (j ->> 'events')::int = 5, j::text);
  perform pg_temp.ok('the page can show the sample calendar', jsonb_array_length(public.get_sandbox_events()) = 5, null);
  perform set_config('test.uid', u::text, false);
  perform pg_temp.ok('an ordinary user is not a guest', not (public.get_guest_status() ->> 'is_guest')::boolean, null);
  perform pg_temp.ok('an ordinary user sees no sample calendar', public.get_sandbox_events() = '[]'::jsonb, null);

  -- ------------------------------------------------------------ nothing reaches the outside world
  begin
    insert into public.telegram_links (user_id, chat_id) values (g, 900000000777); failed := false;
  exception when insufficient_privilege then failed := true;
  end;
  perform pg_temp.ok('a guest cannot link Telegram', failed, null);
  begin
    insert into public.calendar_connections (user_id, vault_secret_id, scope)
    values (g, vault.create_secret('test-guest-rt', 'kifaa-guest-test-' || g), 'calendar.events'); failed := false;
  exception when insufficient_privilege then failed := true;
  end;
  perform pg_temp.ok('a guest cannot connect Google Calendar', failed, null);
  insert into public.telegram_links (user_id, chat_id) values (u, 900000000778);
  perform pg_temp.ok('an ordinary user still can', exists (select 1 from public.telegram_links where user_id = u), null);

  -- ------------------------------------------------------------ the sample calendar through the gateway
  insert into public.sessions (user_id, channel, status, token_hash, expires_at)
  values (g, 'chat', 'active', public.kifaa_token_hash(tok_g), now() + interval '1 hour') returning id into sess_g;
  insert into public.sessions (user_id, channel, status, token_hash, expires_at)
  values (u, 'chat', 'active', public.kifaa_token_hash(tok_u), now() + interval '1 hour') returning id into sess_u;

  j := public.gw_calendar_access(tok_g);
  perform pg_temp.ok('the guest''s calendar is the sandbox', (j ->> 'sandbox')::boolean and j ->> 'status' = 'active'
    and not j ? 'refresh_token', j::text);
  j := public.gw_calendar_access(tok_u);
  perform pg_temp.ok('an ordinary user''s calendar is not', not j ? 'sandbox', j::text);
  j := public.gw_sandbox_call(tok_u, 'GET', null, now() - interval '1 day', now() + interval '3 days', null);
  perform pg_temp.ok('an ordinary user cannot use the sandbox', (j ->> 'error')::int = 403, j::text);

  j := public.gw_sandbox_call(tok_g, 'GET', null, now() - interval '1 day', now() + interval '3 days', null);
  perform pg_temp.ok('listing returns Google-shaped events', jsonb_array_length(j -> 'items') = 5 and j ->> 'timeZone' = 'Asia/Dubai'
    and (j -> 'items' -> 0 -> 'start' ->> 'dateTime') ~ '^\d{4}-\d\d-\d\dT\d\d:\d\d:00Z$', left(j::text, 300));
  perform pg_temp.ok('someone else''s meeting is marked as not mine',
    exists (select 1 from jsonb_array_elements(j -> 'items') e where e ->> 'summary' = 'Team sync' and (e -> 'organizer' ->> 'self')::boolean = false), null);
  select id into ev from public.kifaa_sandbox_events where user_id = g and summary = 'Call with supplier';
  select id into ev2 from public.kifaa_sandbox_events where user_id = g and summary = 'Lunch with Omar';
  j := public.gw_sandbox_call(tok_g, 'GET', ev, null, null, null);
  perform pg_temp.ok('one event can be read', j ->> 'summary' = 'Call with supplier' and j ->> 'id' = ev, j::text);
  j := public.gw_sandbox_call(tok_g, 'GET', 'sbxnope', null, null, null);
  perform pg_temp.ok('an unknown event is 404', (j ->> 'error')::int = 404, j::text);

  -- ------------------------------------------------------------ no change without an approval
  params := jsonb_build_object('calendar', 'primary', 'change', 'update', 'event_id', ev,
    'set', jsonb_build_object('all_day', false, 'start', (day::text || 'T10:30:00'), 'end', (day::text || 'T11:00:00'), 'timezone', 'Asia/Dubai'),
    'before', jsonb_build_object('title', 'Call with supplier', 'when', 'today 10:00–10:30'));
  j := public.gw_sandbox_call(tok_g, 'PATCH', ev, null, null,
    jsonb_build_object('start', jsonb_build_object('dateTime', day::text || 'T10:30:00', 'timeZone', 'Asia/Dubai'),
                       'end', jsonb_build_object('dateTime', day::text || 'T11:00:00', 'timeZone', 'Asia/Dubai')));
  perform pg_temp.ok('a change without an approval is refused', (j ->> 'error')::int = 403, j::text);
  j := public.gw_sandbox_call(tok_g, 'DELETE', ev, null, null, null, gen_random_uuid());
  perform pg_temp.ok('a made-up execution is refused', (j ->> 'error')::int = 403, j::text);

  insert into public.consent_requests (user_id, session_id, action_type, parameters, params_hash, summary, risk, trust_assessment, expires_at)
  values (g, sess_g, 'update_calendar_event', params, 'x', 'Move the supplier call to 10:30', 'medium',
          '{"recommendation":"ASK_USER"}', now() + interval '1 hour')
  returning id into req;
  j := public.gw_calendar_begin(tok_g, dec, params);
  perform pg_temp.ok('a pending request cannot run', j ->> 'outcome' = 'refused', j::text);
  update public.consent_requests set status = 'approved', decision_id = dec, decided_at = now() where id = req;
  j := public.gw_calendar_begin(tok_g, dec, params || '{"event_id":"sbxother"}');
  perform pg_temp.ok('different parameters cannot run', j ->> 'outcome' = 'refused', j::text);
  j := public.gw_calendar_begin(tok_g, dec, params);
  perform pg_temp.ok('the approved change runs on the sandbox', j ->> 'outcome' = 'go' and j ->> 'refresh_token' = 'sandbox', j::text);
  x := (j ->> 'execution_id')::uuid;
  perform pg_temp.ok('the approval is used up', (select status from public.consent_requests where id = req) = 'consumed', null);

  j := public.gw_sandbox_call(tok_g, 'PATCH', ev2, null, null, '{"summary":"Hijacked"}', x);
  perform pg_temp.ok('the execution cannot change another event', (j ->> 'error')::int = 403, j::text);
  j := public.gw_sandbox_call(tok_g, 'DELETE', ev, null, null, null, x);
  perform pg_temp.ok('the execution cannot delete instead of move', (j ->> 'error')::int = 403, j::text);
  j := public.gw_sandbox_call(tok_u, 'PATCH', ev, null, null, '{"summary":"x"}', x);
  perform pg_temp.ok('another user cannot use the execution', (j ->> 'error')::int = 403, j::text);
  j := public.gw_sandbox_call(tok_g, 'PATCH', ev, null, null,
    jsonb_build_object('start', jsonb_build_object('dateTime', day::text || 'T10:30:00', 'timeZone', 'Asia/Dubai'),
                       'end', jsonb_build_object('dateTime', day::text || 'T11:00:00', 'timeZone', 'Asia/Dubai')), x);
  perform pg_temp.ok('the approved move happens', j -> 'start' ->> 'dateTime' = day::text || 'T06:30:00Z'
    and j -> 'end' ->> 'dateTime' = day::text || 'T07:00:00Z', j::text);
  perform pg_temp.ok('...in the sample calendar',
    (select start_at from public.kifaa_sandbox_events where id = ev) = (day + time '10:30') at time zone 'Asia/Dubai', null);
  perform pg_temp.ok('...and the title is unchanged',
    (select summary from public.kifaa_sandbox_events where id = ev) = 'Call with supplier', null);
  perform public.kifaa_cal_finish(x, true, ev, 'Changed');
  j := public.gw_sandbox_call(tok_g, 'PATCH', ev, null, null, '{"summary":"Again"}', x);
  perform pg_temp.ok('a finished execution cannot change anything', (j ->> 'error')::int = 403, j::text);

  perform set_config('test.uid', g::text, false);
  perform pg_temp.ok('the page marks the moved event as changed by KIFAA',
    exists (select 1 from jsonb_array_elements(public.get_sandbox_events()) e where e ->> 'id' = ev and (e ->> 'changed')::boolean)
    and (select count(*) from jsonb_array_elements(public.get_sandbox_events()) e where (e ->> 'changed')::boolean) = 1, null);

  -- ------------------------------------------------------------ reset
  perform set_config('test.uid', g::text, false);
  j := public.guest_reset();
  perform pg_temp.ok('the guest can reset the sample data', (j ->> 'ok')::boolean, j::text);
  perform pg_temp.ok('...which puts the calendar back',
    (select start_at from public.kifaa_sandbox_events where user_id = g and summary = 'Call with supplier')
      = (day + time '10:00') at time zone 'Asia/Dubai', null);
  perform pg_temp.ok('...and clears the old approvals', not exists (select 1 from public.consent_requests where user_id = g), null);
  perform pg_temp.ok('...and closes the agent session',
    (select status from public.sessions where id = sess_g) = 'closed', null);
  j := public.guest_reset();
  perform pg_temp.ok('a second reset within a minute waits', j ->> 'reason' = 'too_soon', j::text);
  perform set_config('test.uid', u::text, false);
  begin
    perform public.guest_reset(); failed := false;
  exception when insufficient_privilege then failed := true;
  end;
  perform pg_temp.ok('an ordinary user cannot reset', failed, null);

  -- ------------------------------------------------------------ hourly cap
  insert into auth.users (id, aud, role, created_at, updated_at)
  select gen_random_uuid(), 'authenticated', 'authenticated', now(), now() from generate_series(1, 39);
  insert into public.kifaa_guest_accounts (user_id)
  select id from auth.users where id not in (g, u, late) and id not in (select user_id from public.kifaa_guest_accounts)
   order by created_at desc limit 39;
  perform set_config('test.uid', late::text, false);
  perform set_config('test.jwt', '{"is_anonymous": true}', false);
  j := public.guest_start();
  perform pg_temp.ok('after 40 guests in an hour, new guests wait', j ->> 'outcome' = 'busy', j::text);
  perform pg_temp.ok('...and get nothing', not public.kifaa_is_guest(late)
    and not exists (select 1 from public.kifaa_chat_access where user_id = late), null);

  -- ------------------------------------------------------------ ending early, and clean-up
  insert into public.chat_conversations (user_id, status, anthropic_session_id, vault_id) values (g, 'ended', 'sesn_test_guest', 'vlt_test_guest');
  perform set_config('test.uid', g::text, false);
  j := public.guest_end();
  perform pg_temp.ok('the guest can end early', (j ->> 'ok')::boolean
    and (select expires_at from public.kifaa_guest_accounts where user_id = g) <= now(), j::text);
  perform pg_temp.ok('...which queues its conversations for deletion at once',
    exists (select 1 from public.chat_purge_queue where anthropic_session_id = 'sesn_test_guest'), null);
  perform set_config('test.uid', u::text, false);
  perform pg_temp.ok('an ordinary user cannot end their account this way', (public.guest_end() ->> 'ok')::boolean is false, null);
  j := public.kifaa_guest_cleanup();
  perform pg_temp.ok('an expired guest is erased', (j ->> 'erased')::int = 1 and (j ->> 'failed')::int = 0, j::text);
  perform pg_temp.ok('...the account is gone', not exists (select 1 from auth.users where id = g), null);
  perform pg_temp.ok('...with its sample calendar', not exists (select 1 from public.kifaa_sandbox_events where user_id = g), null);
  perform pg_temp.ok('...and nothing of it is left to delete twice',
    (select count(*) from public.chat_purge_queue where anthropic_session_id = 'sesn_test_guest') = 1, null);
  perform pg_temp.ok('ordinary users are untouched', exists (select 1 from auth.users where id = u), null);
  perform pg_temp.ok('the clean-up runs every hour',
    exists (select 1 from cron.job where jobname = 'kifaa-guest-cleanup' and schedule = '41 * * * *'), null);

  -- ------------------------------------------------------------ who can call what
  perform pg_temp.ok('a visitor without a session cannot start a guest',
    not has_function_privilege('anon', 'public.guest_start()', 'execute'), null);
  perform pg_temp.ok('a signed-in (anonymous) visitor can',
    has_function_privilege('authenticated', 'public.guest_start()', 'execute'), null);
  perform pg_temp.ok('the page cannot touch the sandbox directly',
    not has_function_privilege('authenticated', 'public.gw_sandbox_call(text, text, text, timestamptz, timestamptz, jsonb, uuid)', 'execute')
    and not has_table_privilege('authenticated', 'public.kifaa_sandbox_events', 'select'), null);
  perform pg_temp.ok('the agent gateway can',
    has_function_privilege('service_role', 'public.gw_sandbox_call(text, text, text, timestamptz, timestamptz, jsonb, uuid)', 'execute'), null);
  perform pg_temp.ok('the page cannot run the clean-up or the seed',
    not has_function_privilege('authenticated', 'public.kifaa_guest_cleanup()', 'execute')
    and not has_function_privilege('authenticated', 'public.kifaa_guest_seed(uuid)', 'execute'), null);
  perform pg_temp.ok('wall time is read in its own time zone',
    public.kifaa_sandbox_time('{"dateTime":"2026-12-14T10:30:00","timeZone":"Asia/Dubai"}') = '2026-12-14T06:30:00Z'::timestamptz
    and public.kifaa_sandbox_time('{"dateTime":"2026-12-14T10:30:00+04:00"}') = '2026-12-14T06:30:00Z'::timestamptz, null);
end $$;

do $$
declare
  v_report text;
  v_fail   integer;
begin
  select count(*) filter (where not pass),
         string_agg((case when pass then 'PASS ' else 'FAIL ' end) || name || coalesce(' :: ' || detail, ''), E'\n' order by n)
    into v_fail, v_report from t_results;
  raise exception E'KIFAA guest mode: % failed\n%', v_fail, v_report;
end $$;
