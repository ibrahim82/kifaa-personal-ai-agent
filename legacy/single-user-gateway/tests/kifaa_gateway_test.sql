-- KIFAA Trust Gateway tests.
--
-- Run as the postgres role on a project (or branch) where the migration is applied: paste it into the
-- SQL editor, or run it with `psql -1 -f` so it is one transaction.
-- It creates two test users, exercises isolation, memories, consent and simulation, and then ENDS WITH
-- AN ERROR ON PURPOSE. That error rolls everything back, so nothing is kept, and its message is the
-- test report: one PASS or FAIL line per check.

create temp table t_results (n serial, name text, pass boolean, detail text);

create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$
  insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail)
$$;

-- Act as a signed-in app user, the way PostgREST would.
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
  goal_b uuid;
  mem_a  uuid;
  c_id   uuid;
  c_hash text;
  c2     uuid;
  j      jsonb;
  n      integer;
  m      integer;
  st     text;
  params constant jsonb := '{"to": "sara@example.com", "subject": "Thursday", "body": "See you at 8"}';
begin
  insert into auth.users (id, aud, role, email, created_at, updated_at)
  values (a, 'authenticated', 'authenticated', 'kifaa-test-a@example.invalid', now(), now()),
         (b, 'authenticated', 'authenticated', 'kifaa-test-b@example.invalid', now(), now());

  perform pg_temp.ok('profile is created for each new user',
    (select count(*) from public.profiles where user_id in (a, b)) = 2);

  -- Agent sessions are started by the app, as the signed-in user.
  perform pg_temp.as_user(a);
  select agent_token into tok_a from public.start_agent_session('text');
  execute 'reset role';
  perform pg_temp.as_user(b);
  select agent_token into tok_b from public.start_agent_session('voice');
  execute 'reset role';

  perform pg_temp.ok('agent token is 64 hex characters', tok_a ~ '^[0-9a-f]{64}$');
  perform pg_temp.ok('only a hash of the token is stored',
    not exists (select 1 from private.agent_sessions where token_hash = tok_a)
    and exists (select 1 from private.agent_sessions where token_hash = private.token_hash(tok_a)));

  -- Goals need the user's own words.
  begin
    perform gateway.upsert_goal(tok_b, 'Run 5k', '   ');
    perform pg_temp.ok('goal without the user''s wording is refused', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('goal without the user''s wording is refused', sqlstate = '22023', sqlerrm);
  end;

  j := gateway.upsert_goal(tok_b, 'Run 5k', 'I want to run 5k by March');
  goal_b := (j ->> 'goal_id')::uuid;
  perform pg_temp.ok('confirmed goal is saved for B',
    (select confirmed from public.goals where id = goal_b and user_id = b));

  -- Isolation through the gateway.
  j := gateway.list_goals(tok_a);
  perform pg_temp.ok('A''s agent token does not list B''s goals', jsonb_array_length(j) = 0, j::text);

  begin
    perform gateway.upsert_goal(tok_a, 'Hijacked', 'my words', null, 'active', goal_b);
    perform pg_temp.ok('A''s agent token cannot edit B''s goal', false, 'it was edited');
  exception when others then
    perform pg_temp.ok('A''s agent token cannot edit B''s goal', sqlstate = 'P0002', sqlerrm);
  end;

  begin
    perform gateway.upsert_task(tok_a, 'Linked to B''s goal', p_goal_id => goal_b);
    perform pg_temp.ok('A''s task cannot point at B''s goal', false, 'it was linked');
  exception when others then
    perform pg_temp.ok('A''s task cannot point at B''s goal', sqlstate = '23503', sqlerrm);
  end;

  -- Isolation through row-level security (the app's own access).
  perform pg_temp.as_user(a);
  select count(*) into n from public.goals where id = goal_b;
  update public.goals set title = 'changed by A' where id = goal_b;
  get diagnostics m = row_count;
  execute 'reset role';
  perform pg_temp.ok('RLS: A cannot see B''s goal', n = 0);
  perform pg_temp.ok('RLS: A cannot change B''s goal',
    m = 0 and (select title from public.goals where id = goal_b) = 'Run 5k');

  begin
    perform pg_temp.as_user(a);
    insert into public.consent_requests (user_id, action_type, params, params_hash, summary, trust_assessment, expires_at)
    values (a, 'send_email', '{}', '', 'x', '{"recommendation": "ALLOW"}', now() + interval '1 day');
    execute 'reset role';
    perform pg_temp.ok('app cannot create consent requests directly', false, 'it was inserted');
  exception when others then
    perform pg_temp.ok('app cannot create consent requests directly', sqlstate = '42501', sqlerrm);
  end;

  begin
    perform pg_temp.as_user(a);
    insert into public.memories (user_id, category, content, status, reviewed_at)
    values (a, 'preference', 'self-confirmed', 'confirmed', now());
    execute 'reset role';
    perform pg_temp.ok('app cannot insert confirmed memories directly', false, 'it was inserted');
  exception when others then
    perform pg_temp.ok('app cannot insert confirmed memories directly', sqlstate = '42501', sqlerrm);
  end;

  -- Memories stay pending until the user confirms them.
  j := gateway.propose_memory(tok_a, 'format', 'Prefers short replies in Arabic');
  mem_a := (j ->> 'memory_id')::uuid;
  perform pg_temp.ok('proposed memory is pending', j ->> 'status' = 'pending', j::text);

  j := gateway.get_user_context(tok_a);
  perform pg_temp.ok('pending memory is not in the context', jsonb_array_length(j -> 'confirmed_memories') = 0, j::text);
  perform pg_temp.ok('context never contains the user id', position(a::text in j::text) = 0);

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
  j := gateway.get_user_context(tok_a);
  perform pg_temp.ok('memory confirmed by A appears in A''s context', jsonb_array_length(j -> 'confirmed_memories') = 1);
  j := gateway.get_user_context(tok_b);
  perform pg_temp.ok('A''s memory never appears in B''s context', jsonb_array_length(j -> 'confirmed_memories') = 0);

  -- Consent.
  j := gateway.create_consent_request(tok_a, 'send_email', params, 'Send an email to Sara about Thursday',
                                      '{"recommendation": "BLOCK"}');
  perform pg_temp.ok('a BLOCK assessment cannot become a consent request', j ->> 'outcome' = 'refused', j::text);
  perform pg_temp.ok('the BLOCK refusal is audited',
    exists (select 1 from public.audit_log where user_id = a and event = 'consent_request_refused_block'));

  begin
    perform gateway.create_consent_request(tok_a, 'send_email', params, 'Send an email to Sara', '{}');
    perform pg_temp.ok('a consent request needs a trust assessment', false, 'it was created');
  exception when others then
    perform pg_temp.ok('a consent request needs a trust assessment', sqlstate = '22023', sqlerrm);
  end;

  j := gateway.create_consent_request(tok_a, 'send_email', params, 'Send an email to Sara about Thursday',
                                      '{"recommendation": "ASK_USER", "assessment_id": "tc-1"}',
                                      p_risk_notes => 'Shares your plans with Sara');
  c_id   := (j ->> 'consent_id')::uuid;
  c_hash := j ->> 'params_hash';
  perform pg_temp.ok('consent request starts pending', j ->> 'status' = 'pending');
  perform pg_temp.ok('the database computes the parameter hash', c_hash = private.params_hash(params));

  j := gateway.get_consent_status(tok_a, c_id);
  perform pg_temp.ok('no decision_id while pending', j ->> 'decision_id' is null, j::text);

  j := gateway.execute_simulated_action(tok_a, c_id, params);
  perform pg_temp.ok('execution is refused before approval', j ->> 'outcome' = 'refused', j::text);

  begin
    perform gateway.get_consent_status(tok_b, c_id);
    perform pg_temp.ok('B''s agent token cannot read A''s consent', false, 'it was read');
  exception when others then
    perform pg_temp.ok('B''s agent token cannot read A''s consent', sqlstate = 'P0002', sqlerrm);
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
  st := public.approve_consent(c_id, c_hash);
  execute 'reset role';
  perform pg_temp.ok('A approves with the hash that was shown', st = 'approved');

  j := gateway.get_consent_status(tok_a, c_id);
  perform pg_temp.ok('decision_id is issued after approval', (j ->> 'decision_id')::uuid = c_id, j::text);

  j := gateway.execute_simulated_action(tok_a, c_id, params || '{"body": "See you at 9"}');
  perform pg_temp.ok('changed parameters are refused', j ->> 'outcome' = 'refused', j::text);
  perform pg_temp.ok('a refused attempt leaves the approval unused',
    (select status from public.consent_requests where id = c_id) = 'approved');

  j := gateway.execute_simulated_action(tok_b, c_id, params);
  perform pg_temp.ok('B''s agent token cannot use A''s approval', j ->> 'outcome' = 'refused', j::text);

  j := gateway.execute_simulated_action(tok_a, c_id, params);
  perform pg_temp.ok('approved action runs as a simulation only',
    j ->> 'outcome' = 'simulated' and j ->> 'mode' = 'simulation', j::text);
  perform pg_temp.ok('the approval is consumed',
    (select status from public.consent_requests where id = c_id) = 'consumed');

  j := gateway.execute_simulated_action(tok_a, c_id, params);
  perform pg_temp.ok('one approval runs once', j ->> 'outcome' = 'refused', j::text);

  begin
    update public.consent_requests set params = '{"to": "someone-else@example.com"}' where id = c_id;
    perform pg_temp.ok('approved parameters cannot be edited', false, 'they were edited');
  exception when others then
    perform pg_temp.ok('approved parameters cannot be edited', sqlstate = '42501', sqlerrm);
  end;

  -- Expiry.
  j := gateway.create_consent_request(tok_a, 'booking', '{"venue": "Cafe", "party": 4}', 'Book a table for four',
                                      '{"recommendation": "ASK_USER"}');
  c2 := (j ->> 'consent_id')::uuid;
  alter table public.consent_requests disable trigger consent_requests_guard;
  update public.consent_requests
     set created_at = now() - interval '2 days', expires_at = now() - interval '1 minute'
   where id = c2;
  alter table public.consent_requests enable trigger consent_requests_guard;

  perform pg_temp.as_user(a);
  st := public.approve_consent(c2, (select params_hash from public.consent_requests where id = c2));
  execute 'reset role';
  perform pg_temp.ok('an expired request cannot be approved', st = 'expired');

  begin
    insert into public.action_executions (consent_id, user_id, params_hash, mode, outcome)
    values (c2, a, 'x', 'live', 'simulated');
    perform pg_temp.ok('only simulation mode can be recorded', false, 'a live execution was recorded');
  exception when others then
    perform pg_temp.ok('only simulation mode can be recorded', sqlstate = '23514', sqlerrm);
  end;

  -- Audit trail.
  perform pg_temp.ok('actions are audited',
    (select count(*) from public.audit_log where user_id = a) >= 8);
  begin
    update public.audit_log set event = 'rewritten' where user_id = a;
    perform pg_temp.ok('audit log cannot be edited', false, 'it was edited');
  exception when others then
    perform pg_temp.ok('audit log cannot be edited', sqlstate = '42501', sqlerrm);
  end;
  begin
    delete from public.audit_log where user_id = a;
    perform pg_temp.ok('audit log cannot be deleted', false, 'it was deleted');
  exception when others then
    perform pg_temp.ok('audit log cannot be deleted', sqlstate = '42501', sqlerrm);
  end;

  -- Tokens.
  begin
    perform gateway.get_user_context(repeat('0', 64));
    perform pg_temp.ok('an unknown token is refused', false, 'it was accepted');
  exception when others then
    perform pg_temp.ok('an unknown token is refused', sqlstate = '28000', sqlerrm);
  end;

  perform pg_temp.as_user(a);
  perform public.end_agent_sessions();
  execute 'reset role';
  begin
    perform gateway.list_tasks(tok_a);
    perform pg_temp.ok('an ended session''s token stops working', false, 'it still worked');
  exception when others then
    perform pg_temp.ok('an ended session''s token stops working', sqlstate = '28000', sqlerrm);
  end;
  j := gateway.list_tasks(tok_b);
  perform pg_temp.ok('ending A''s sessions leaves B''s working', jsonb_typeof(j) = 'array');

  -- Privileges.
  perform pg_temp.ok('anon has no access to the gateway schema', not has_schema_privilege('anon', 'gateway', 'USAGE'));
  perform pg_temp.ok('authenticated has no access to the gateway schema',
    not has_schema_privilege('authenticated', 'gateway', 'USAGE'));
  perform pg_temp.ok('authenticated cannot run gateway functions',
    not has_function_privilege('authenticated', 'gateway.get_user_context(text)', 'EXECUTE'));
  perform pg_temp.ok('anon cannot approve consent',
    not has_function_privilege('anon', 'public.approve_consent(uuid, text)', 'EXECUTE'));
  perform pg_temp.ok('kifaa_gateway can run gateway functions',
    has_function_privilege('kifaa_gateway', 'gateway.execute_simulated_action(text, uuid, jsonb)', 'EXECUTE'));
  perform pg_temp.ok('kifaa_gateway cannot read tables directly',
    not has_table_privilege('kifaa_gateway', 'public.memories', 'SELECT'));
  perform pg_temp.ok('kifaa_gateway cannot approve consent',
    not has_function_privilege('kifaa_gateway', 'public.approve_consent(uuid, text)', 'EXECUTE'));
  perform pg_temp.ok('authenticated cannot truncate tables',
    not has_table_privilege('authenticated', 'public.goals', 'TRUNCATE'));
  perform pg_temp.ok('RLS is on for every KIFAA table', not exists (
    select 1 from pg_tables
     where (schemaname, tablename) in (('public', 'profiles'), ('public', 'saved_places'), ('public', 'memories'),
            ('public', 'goals'), ('public', 'tasks'), ('public', 'session_summaries'), ('public', 'consent_requests'),
            ('public', 'action_executions'), ('public', 'audit_log'), ('private', 'agent_sessions'))
       and not rowsecurity));
end $$;

-- Report, and roll everything back.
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
  raise exception E'KIFAA gateway tests: % of % passed. This error is deliberate: it rolls back the test data.\n%',
    v_total - v_failed, v_total, v_lines;
end $$;
