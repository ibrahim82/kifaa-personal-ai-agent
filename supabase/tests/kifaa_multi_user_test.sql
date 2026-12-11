-- KIFAA multi-user gateway tests. Run as postgres (SQL editor, or psql -1 -f).
-- Creates two test users, checks isolation, memories, consent, simulation, audit and privileges,
-- then ENDS WITH A DELIBERATE ERROR that rolls everything back. The error message is the report.

create temp table t_results (n serial, name text, pass boolean, detail text);

create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$
  insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail)
$$;

create function pg_temp.as_user(p_uid uuid) returns void
language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
end $$;

do $$
declare
  a      uuid := gen_random_uuid();
  b      uuid := gen_random_uuid();
  tok_a  text;
  tok_b  text;
  ses_a  uuid;
  goal_b uuid;
  mem_a  uuid;
  c_id   uuid;
  c_hash text;
  c_dec  uuid;
  c2     uuid;
  j      jsonb;
  n      integer;
  m      integer;
  params constant jsonb := '{"to": "sara@example.com", "subject": "Thursday", "body": "See you at 8"}';
  trust  constant jsonb := '{"recommendation": "ASK_USER", "assessment_id": "tc-1"}';
begin
  insert into auth.users (id, aud, role, email, created_at, updated_at)
  values (a, 'authenticated', 'authenticated', 'kifaa-test-a@example.invalid', now(), now()),
         (b, 'authenticated', 'authenticated', 'kifaa-test-b@example.invalid', now(), now());

  perform pg_temp.ok('profile and preferences are created for new users',
    (select count(*) from public.profiles where user_id in (a, b)) = 2
    and (select count(*) from public.user_preferences where user_id in (a, b)) = 2);

  -- Agent sessions are started by the app as the signed-in user.
  perform pg_temp.as_user(a);
  select s.session_id, s.agent_token into ses_a, tok_a from public.start_agent_session('test-session-a', 'text') s;
  execute 'reset role';
  perform pg_temp.as_user(b);
  select s.agent_token into tok_b from public.start_agent_session('test-session-b', 'voice') s;
  execute 'reset role';

  perform pg_temp.ok('agent token is 64 hex characters', tok_a ~ '^[0-9a-f]{64}$');
  perform pg_temp.ok('only a hash of the token is stored',
    not exists (select 1 from public.sessions where token_hash = tok_a)
    and exists (select 1 from public.sessions where token_hash = public.kifaa_token_hash(tok_a)));

  -- Goals need the user's own words.
  begin
    perform public.gw_upsert_goal(tok_b, 'Run 5k', '   ');
    perform pg_temp.ok('goal without the user''s wording is refused', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('goal without the user''s wording is refused', sqlstate = '22023', sqlerrm);
  end;

  j := public.gw_upsert_goal(tok_b, 'Run 5k', 'I want to run 5k by March');
  goal_b := (j ->> 'goal_id')::uuid;
  perform pg_temp.ok('confirmed goal is saved for B with the wording',
    (select confirmed_by_user and user_wording is not null from public.goals where id = goal_b and user_id = b));

  -- Isolation through the gateway.
  j := public.gw_list_goals(tok_a);
  perform pg_temp.ok('A''s agent token does not list B''s goals', jsonb_array_length(j) = 0, j::text);

  begin
    perform public.gw_upsert_goal(tok_a, 'Hijacked', 'my words', p_goal_id => goal_b);
    perform pg_temp.ok('A''s agent token cannot edit B''s goal', false, 'it was edited');
  exception when others then
    perform pg_temp.ok('A''s agent token cannot edit B''s goal', sqlstate = 'P0002', sqlerrm);
  end;

  begin
    perform public.gw_upsert_task(tok_a, 'Linked to B''s goal', p_goal_id => goal_b);
    perform pg_temp.ok('A''s task cannot point at B''s goal', false, 'it was linked');
  exception when others then
    perform pg_temp.ok('A''s task cannot point at B''s goal', sqlerrm like '%does not belong%', sqlerrm);
  end;

  j := public.gw_upsert_task(tok_a, 'Dentist', p_due => now() + interval '1 day', p_location => 'Clinic, Olaya St');
  perform pg_temp.ok('a task with a location is saved for A',
    (select location from public.tasks where id = (j ->> 'task_id')::uuid and user_id = a) = 'Clinic, Olaya St');

  -- Isolation through row-level security.
  perform pg_temp.as_user(a);
  select count(*) into n from public.goals where id = goal_b;
  update public.goals set title = 'changed by A' where id = goal_b;
  get diagnostics m = row_count;
  execute 'reset role';
  perform pg_temp.ok('RLS: A cannot see B''s goal', n = 0);
  perform pg_temp.ok('RLS: A cannot change B''s goal',
    m = 0 and (select title from public.goals where id = goal_b) = 'Run 5k');

  -- Memories stay pending until the user confirms them in the app.
  j := public.gw_propose_memory(tok_a, 'Prefers short replies in Arabic', 'preference');
  mem_a := (j ->> 'memory_id')::uuid;
  perform pg_temp.ok('proposed memory is pending', j ->> 'status' = 'pending', j::text);

  j := public.gw_get_user_context(tok_a);
  perform pg_temp.ok('pending memory is not in the context', jsonb_array_length(j -> 'memories') = 0, j::text);
  perform pg_temp.ok('context never contains the user id', position(a::text in j::text) = 0);

  begin
    perform pg_temp.as_user(a);
    update public.memory_candidates set status = 'confirmed', reviewed_at = now() where id = mem_a;
    execute 'reset role';
    perform pg_temp.ok('app cannot confirm a memory by direct update', false, 'it was updated');
  exception when others then
    perform pg_temp.ok('app cannot confirm a memory by direct update', sqlstate = '42501', sqlerrm);
  end;

  begin
    perform pg_temp.as_user(b);
    perform public.review_memory(mem_a, true);
    execute 'reset role';
    perform pg_temp.ok('B cannot confirm A''s memory', false, 'it was confirmed');
  exception when others then
    perform pg_temp.ok('B cannot confirm A''s memory', sqlstate = 'P0002', sqlerrm);
  end;

  perform pg_temp.as_user(a);
  perform public.review_memory(mem_a, true);
  execute 'reset role';
  j := public.gw_get_user_context(tok_a);
  perform pg_temp.ok('memory confirmed by A appears in A''s context', jsonb_array_length(j -> 'memories') = 1, j::text);
  j := public.gw_get_user_context(tok_b);
  perform pg_temp.ok('A''s memory never appears in B''s context', jsonb_array_length(j -> 'memories') = 0);

  -- Sensitive-content screening (prompt §0 and §7).
  begin
    perform public.gw_propose_memory(tok_a, 'Keeps savings in bank account 0123', 'context');
    perform pg_temp.ok('memory naming a bank account is refused', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('memory naming a bank account is refused', sqlstate = '22023', sqlerrm);
  end;
  begin
    perform public.gw_propose_memory(tok_a, 'Takes medication every evening', 'pattern');
    perform pg_temp.ok('memory about medication is refused', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('memory about medication is refused', sqlstate = '22023', sqlerrm);
  end;
  begin
    perform public.gw_propose_memory(tok_a, 'Card 4111111111111111 for bookings', 'preference');
    perform pg_temp.ok('memory with a card-length number is refused', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('memory with a card-length number is refused', sqlstate = '22023', sqlerrm);
  end;
  j := public.gw_propose_memory(tok_a, 'Prefers meetings before noon', 'preference');
  perform pg_temp.ok('an ordinary memory is still accepted', j ->> 'status' = 'pending', j::text);
  begin
    perform public.gw_save_session_summary(tok_a, 'Renewed passport details discussed');
    perform pg_temp.ok('summary with passport details is refused', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('summary with passport details is refused', sqlstate = '22023', sqlerrm);
  end;
  j := public.gw_save_session_summary(tok_a, 'Planned Thursday; dentist moved to 11:00', '["confirm dentist"]');
  perform pg_temp.ok('an ordinary summary is saved', j ? 'summary_id', j::text);
  begin
    perform public.gw_create_consent_request(tok_a, 'purchase', '{"item": "Book", "amount": "45", "currency": "AED", "card_number": "4111"}',
                                             'Buy a book', trust);
    perform pg_temp.ok('consent with a card field is refused', false, 'it was created');
  exception when others then
    perform pg_temp.ok('consent with a card field is refused', sqlstate = '22023', sqlerrm);
  end;
  begin
    perform public.gw_create_consent_request(tok_a, 'share_data', '{"service": {"auth_token": "x"}}',
                                             'Share data', trust);
    perform pg_temp.ok('consent with a nested token field is refused', false, 'it was created');
  exception when others then
    perform pg_temp.ok('consent with a nested token field is refused', sqlstate = '22023', sqlerrm);
  end;

  -- Consent.
  j := public.gw_create_consent_request(tok_a, 'send_email', params, 'Email Sara about Thursday',
                                        '{"recommendation": "BLOCK"}');
  perform pg_temp.ok('a BLOCK assessment cannot become a consent request', j ->> 'outcome' = 'refused', j::text);
  perform pg_temp.ok('the BLOCK refusal is audited',
    exists (select 1 from public.audit_log where user_id = a and result_status = 'refused_block'));

  begin
    perform public.gw_create_consent_request(tok_a, 'send_email', params, 'Email Sara', '{}');
    perform pg_temp.ok('a consent request needs a trust assessment', false, 'it was created');
  exception when others then
    perform pg_temp.ok('a consent request needs a trust assessment', sqlstate = '22023', sqlerrm);
  end;

  begin
    perform public.gw_create_consent_request(tok_a, 'launch_rocket', params, 'Unknown action', trust);
    perform pg_temp.ok('unknown action types are refused', false, 'it was created');
  exception when others then
    perform pg_temp.ok('unknown action types are refused', sqlstate = '23514', sqlerrm);
  end;

  -- The gateway's own trust policy (the agent's assessment can only make it stricter).
  j := public.gw_create_consent_request(tok_a, 'payment', '{"to": "Gym", "amount": "250", "currency": "AED"}',
                                        'Pay the gym', '{"recommendation": "ALLOW"}', 'low');
  perform pg_temp.ok('an agent ALLOW is stored as the gateway''s ASK_USER',
    (select trust_assessment ->> 'recommendation' = 'ASK_USER'
        and trust_assessment ->> 'source' = 'gateway_policy'
        and trust_assessment -> 'agent_assessment' ->> 'recommendation' = 'ALLOW'
       from public.consent_requests where id = (j ->> 'request_id')::uuid), j::text);
  perform pg_temp.ok('an agent cannot lower the risk of a payment',
    (select risk from public.consent_requests where id = (j ->> 'request_id')::uuid) = 'high', j::text);

  j := public.gw_create_consent_request(tok_a, 'change_account', '{"setting": "email", "value": "x@example.com"}',
                                        'Change my email', '{"recommendation": "ALLOW"}');
  perform pg_temp.ok('the policy blocks account changes even after an agent ALLOW',
    j ->> 'outcome' = 'refused' and j ->> 'by' = 'gateway_policy', j::text);
  perform pg_temp.ok('a policy BLOCK is audited',
    exists (select 1 from public.audit_log where user_id = a and result_status = 'refused_block'
              and details ->> 'by' = 'gateway_policy'));

  j := public.gw_create_consent_request(tok_a, 'delete_data', '{"what": "all my tasks"}', 'Delete tasks', trust);
  perform pg_temp.ok('the policy blocks deleting data', j ->> 'outcome' = 'refused', j::text);

  j := public.gw_create_consent_request(tok_a, 'payment', '{"to": "Gym"}', 'Pay the gym', trust);
  perform pg_temp.ok('a payment without amount and currency is blocked', j ->> 'outcome' = 'refused', j::text);

  j := public.gw_create_consent_request(tok_a, 'share_data', '{"with": "Coach", "what": "my medication list"}',
                                        'Share my medication list', trust);
  perform pg_temp.ok('sharing sensitive data is blocked', j ->> 'outcome' = 'refused', j::text);

  j := public.gw_create_consent_request(tok_a, 'share_data', '{"with": "Sara", "what": "my Thursday plan"}',
                                        'Share my Thursday plan with Sara', trust);
  perform pg_temp.ok('ordinary sharing is allowed to ask, as high risk',
    j ->> 'outcome' = 'created' and j ->> 'risk' = 'high', j::text);

  begin
    insert into public.consent_requests (user_id, session_id, action_type, parameters, params_hash, summary, risk, trust_assessment, expires_at)
    values (a, ses_a, 'change_account', '{"setting": "password"}', '', 'x', 'low', '{"recommendation": "ALLOW"}', now() + interval '1 hour');
    perform pg_temp.ok('a direct insert cannot skip the policy', false, 'it was created');
  exception when others then
    perform pg_temp.ok('a direct insert cannot skip the policy', sqlstate = '42501', sqlerrm);
  end;

  j := public.gw_create_consent_request(tok_a, 'send_email', params, 'Email Sara about Thursday', trust);
  c_id   := (j ->> 'request_id')::uuid;
  c_hash := j ->> 'params_hash';
  perform pg_temp.ok('consent request starts pending', j ->> 'status' = 'pending', j::text);
  perform pg_temp.ok('the database computes the parameter hash',
    c_hash = public.compute_params_hash('send_email', params));

  j := public.gw_get_consent_status(tok_a, c_id);
  perform pg_temp.ok('no decision_id while pending', j ->> 'decision_id' is null, j::text);

  begin
    perform pg_temp.as_user(a);
    update public.consent_requests set status = 'approved', decision_id = gen_random_uuid() where id = c_id;
    execute 'reset role';
    perform pg_temp.ok('app cannot approve by direct update (the old bypass)', false, 'it was approved');
  exception when others then
    perform pg_temp.ok('app cannot approve by direct update (the old bypass)', sqlstate = '42501', sqlerrm);
  end;

  begin
    perform pg_temp.as_user(b);
    perform public.approve_consent(c_id, c_hash);
    execute 'reset role';
    perform pg_temp.ok('B cannot approve A''s consent', false, 'it was approved');
  exception when others then
    perform pg_temp.ok('B cannot approve A''s consent', sqlstate = 'P0002', sqlerrm);
  end;

  begin
    perform pg_temp.as_user(a);
    perform public.approve_consent(c_id, 'not-the-shown-hash');
    execute 'reset role';
    perform pg_temp.ok('approval with a different hash is refused', false, 'it was approved');
  exception when others then
    perform pg_temp.ok('approval with a different hash is refused', sqlstate = '22023', sqlerrm);
  end;

  perform pg_temp.as_user(a);
  j := public.approve_consent(c_id, c_hash);
  execute 'reset role';
  c_dec := (j ->> 'decision_id')::uuid;
  perform pg_temp.ok('A approves with the shown hash; the server issues decision_id',
    j ->> 'status' = 'approved' and c_dec is not null, j::text);

  j := public.gw_get_consent_status(tok_a, c_id);
  perform pg_temp.ok('the gateway returns the same decision_id after approval',
    (j ->> 'decision_id')::uuid = c_dec, j::text);

  j := public.gw_execute_simulated_action(tok_a, c_id, params);
  perform pg_temp.ok('the request id is not accepted as a decision_id', j ->> 'outcome' = 'refused', j::text);

  j := public.gw_execute_simulated_action(tok_a, c_dec, params || '{"body": "See you at 9"}');
  perform pg_temp.ok('changed parameters are refused', j ->> 'outcome' = 'refused', j::text);
  perform pg_temp.ok('a refused attempt leaves the approval unused',
    (select status from public.consent_requests where id = c_id) = 'approved');

  j := public.gw_execute_simulated_action(tok_b, c_dec, params);
  perform pg_temp.ok('B''s agent token cannot use A''s approval', j ->> 'outcome' = 'refused', j::text);

  j := public.gw_execute_simulated_action(tok_a, c_dec, params);
  perform pg_temp.ok('the approved action runs as a simulation only',
    j ->> 'outcome' = 'simulated' and j ->> 'mode' = 'simulation', j::text);
  perform pg_temp.ok('the approval is consumed',
    (select status from public.consent_requests where id = c_id) = 'consumed');

  j := public.gw_execute_simulated_action(tok_a, c_dec, params);
  perform pg_temp.ok('one approval runs once', j ->> 'outcome' = 'refused', j::text);

  begin
    update public.consent_requests set parameters = '{"to": "someone-else@example.com"}' where id = c_id;
    perform pg_temp.ok('approved parameters cannot be edited', false, 'they were edited');
  exception when others then
    perform pg_temp.ok('approved parameters cannot be edited', sqlstate = '42501', sqlerrm);
  end;

  -- Expiry.
  j := public.gw_create_consent_request(tok_a, 'book_service', '{"venue": "Cafe", "party": 4}',
                                        'Book a table for four', trust);
  c2 := (j ->> 'request_id')::uuid;
  alter table public.consent_requests disable trigger trg_consent_guard;
  update public.consent_requests
     set created_at = now() - interval '2 days', expires_at = now() - interval '1 minute'
   where id = c2;
  alter table public.consent_requests enable trigger trg_consent_guard;

  perform pg_temp.as_user(a);
  j := public.approve_consent(c2, (select params_hash from public.consent_requests where id = c2));
  execute 'reset role';
  perform pg_temp.ok('an expired request cannot be approved', j ->> 'status' = 'expired', j::text);

  begin
    insert into public.action_executions (consent_id, decision_id, user_id, params_hash, mode, outcome)
    values (c2, gen_random_uuid(), a, 'x', 'live', 'simulated');
    perform pg_temp.ok('only simulation mode can be recorded', false, 'a live execution was recorded');
  exception when others then
    perform pg_temp.ok('only simulation mode can be recorded', sqlstate = '23514', sqlerrm);
  end;

  -- Audit trail.
  perform pg_temp.ok('actions are audited', (select count(*) from public.audit_log where user_id = a) >= 8);
  begin
    update public.audit_log set result_status = 'rewritten' where user_id = a;
    perform pg_temp.ok('audit log cannot be edited', false, 'it was edited');
  exception when others then
    perform pg_temp.ok('audit log cannot be edited', sqlerrm like '%append-only%', sqlerrm);
  end;

  -- Tokens.
  begin
    perform public.gw_get_user_context(repeat('0', 64));
    perform pg_temp.ok('an unknown token is refused', false, 'it was accepted');
  exception when others then
    perform pg_temp.ok('an unknown token is refused', sqlstate = '28000', sqlerrm);
  end;

  perform pg_temp.as_user(a);
  perform public.end_agent_session(ses_a);
  execute 'reset role';
  begin
    perform public.gw_list_tasks(tok_a);
    perform pg_temp.ok('an ended session''s token stops working', false, 'it still worked');
  exception when others then
    perform pg_temp.ok('an ended session''s token stops working', sqlstate = '28000', sqlerrm);
  end;
  j := public.gw_list_tasks(tok_b);
  perform pg_temp.ok('ending A''s session leaves B''s working', jsonb_typeof(j) = 'array');

  -- Privileges.
  perform pg_temp.ok('authenticated cannot call gateway functions',
    not has_function_privilege('authenticated', 'public.gw_get_user_context(text)', 'EXECUTE'));
  perform pg_temp.ok('anon cannot call gateway functions',
    not has_function_privilege('anon', 'public.gw_execute_simulated_action(text, uuid, jsonb)', 'EXECUTE'));
  perform pg_temp.ok('service_role can call gateway functions',
    has_function_privilege('service_role', 'public.gw_execute_simulated_action(text, uuid, jsonb)', 'EXECUTE'));
  perform pg_temp.ok('service_role can still create consent requests',
    has_function_privilege('service_role', 'public.gw_create_consent_request(text, text, jsonb, text, jsonb, text, integer)', 'EXECUTE'));
  perform pg_temp.ok('anon cannot approve consent',
    not has_function_privilege('anon', 'public.approve_consent(uuid, text)', 'EXECUTE'));
  perform pg_temp.ok('authenticated can approve consent',
    has_function_privilege('authenticated', 'public.approve_consent(uuid, text)', 'EXECUTE'));
  perform pg_temp.ok('anon cannot call handle_new_user or rls_auto_enable',
    not has_function_privilege('anon', 'public.handle_new_user()', 'EXECUTE')
    and not has_function_privilege('anon', 'public.rls_auto_enable()', 'EXECUTE'));
  perform pg_temp.ok('anon has no table access',
    not has_table_privilege('anon', 'public.goals', 'SELECT')
    and not has_table_privilege('anon', 'public.consent_requests', 'SELECT'));
  perform pg_temp.ok('authenticated cannot truncate',
    not has_table_privilege('authenticated', 'public.goals', 'TRUNCATE')
    and not has_table_privilege('authenticated', 'public.audit_log', 'TRUNCATE'));
  perform pg_temp.ok('authenticated cannot write consent or audit rows',
    not has_table_privilege('authenticated', 'public.consent_requests', 'UPDATE')
    and not has_table_privilege('authenticated', 'public.consent_requests', 'INSERT')
    and not has_table_privilege('authenticated', 'public.audit_log', 'INSERT'));
end $$;

do $$
declare
  v_total  integer;
  v_failed integer;
  v_lines  text;
begin
  select count(*), count(*) filter (where not pass),
         string_agg(case when pass then 'PASS  ' else 'FAIL  ' end || name
                    || case when not pass and detail is not null then '  [' || detail || ']' else '' end,
                    E'\n' order by n)
    into v_total, v_failed, v_lines
    from t_results;
  raise exception E'KIFAA multi-user tests: % of % passed. This error is deliberate: it rolls back the test data.\n%',
    v_total - v_failed, v_total, v_lines;
end $$;
