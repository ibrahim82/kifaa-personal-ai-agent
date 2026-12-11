-- KIFAA travel watcher tests. Run as postgres. Ends with a deliberate error that rolls everything back
-- (including any HTTP request the tick queues); the error message is the report.

create temp table t_results (n serial, name text, pass boolean, detail text);
create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$ insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail) $$;
create function pg_temp.as_user(p_uid uuid) returns void
language plpgsql as $$
begin
  perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
end $$;

do $$
declare
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  tok_a text; tok_b text;
  code_a text; code_b text;
  j jsonb; n integer;
  t_soon uuid; t_later uuid; t_noloc uuid; t_b uuid;
begin
  insert into auth.users (id, aud, role, email, created_at, updated_at)
  values (a, 'authenticated', 'authenticated', 'kifaa-watch-a@example.invalid', now(), now()),
         (b, 'authenticated', 'authenticated', 'kifaa-watch-b@example.invalid', now(), now());

  -- Addresses
  perform pg_temp.as_user(a);
  perform public.set_place('home', 'The Dubai Mall, Dubai');
  perform public.set_place('work', 'Dubai Internet City, Dubai');
  execute 'reset role';
  perform pg_temp.ok('a user can save home and work addresses',
    (select count(*) from public.user_places where user_id = a) = 2);

  begin
    perform pg_temp.as_user(a);
    perform public.set_place('gym', 'Somewhere');
    execute 'reset role';
    perform pg_temp.ok('only home and work are accepted', false, 'it was saved');
  exception when others then
    execute 'reset role';
    perform pg_temp.ok('only home and work are accepted', sqlstate = '22023', sqlerrm);
  end;

  perform pg_temp.as_user(b);
  select count(*) into n from public.user_places where user_id = a;
  execute 'reset role';
  perform pg_temp.ok('RLS: B cannot see A''s addresses', n = 0);

  begin
    perform pg_temp.as_user(b);
    insert into public.user_places (user_id, label, address) values (b, 'home', 'Direct insert');
    execute 'reset role';
    perform pg_temp.ok('addresses can only be written through set_place', false, 'direct insert worked');
  exception when others then
    execute 'reset role';
    perform pg_temp.ok('addresses can only be written through set_place', sqlstate = '42501', sqlerrm);
  end;

  -- Telegram link
  perform pg_temp.as_user(a);
  code_a := public.start_telegram_link() ->> 'code';
  execute 'reset role';
  perform pg_temp.ok('a link code is 24 hex characters', code_a ~ '^[0-9a-f]{24}$');
  perform pg_temp.ok('only a hash of the link code is stored',
    not exists (select 1 from public.telegram_link_codes where code_hash = code_a));

  j := public.kifaa_complete_telegram_link(code_a, 111111);
  perform pg_temp.ok('the bot links the chat with a valid code', j ->> 'outcome' = 'linked', j::text);
  j := public.kifaa_complete_telegram_link(code_a, 222222);
  perform pg_temp.ok('a link code works only once', j ->> 'outcome' = 'invalid', j::text);
  j := public.kifaa_complete_telegram_link('not-a-code', 222222);
  perform pg_temp.ok('a malformed code is refused', j ->> 'outcome' = 'invalid', j::text);

  perform pg_temp.as_user(b);
  code_b := public.start_telegram_link() ->> 'code';
  execute 'reset role';
  update public.telegram_link_codes set expires_at = now() - interval '1 minute' where user_id = b;
  j := public.kifaa_complete_telegram_link(code_b, 333333);
  perform pg_temp.ok('an expired code is refused', j ->> 'outcome' = 'invalid', j::text);

  perform pg_temp.as_user(a);
  j := public.get_travel_settings();
  execute 'reset role';
  perform pg_temp.ok('settings show A''s home address and the link',
    j ->> 'home' = 'The Dubai Mall, Dubai' and j ->> 'telegram_linked_at' is not null, j::text);
  perform pg_temp.ok('settings never show the chat id', position('111111' in j::text) = 0);

  -- Tasks and what is due
  perform pg_temp.as_user(a);
  select s.agent_token into tok_a from public.start_agent_session('watch-a', 'text') s;
  execute 'reset role';
  perform pg_temp.as_user(b);
  select s.agent_token into tok_b from public.start_agent_session('watch-b', 'text') s;
  execute 'reset role';

  t_soon  := (public.gw_upsert_task(tok_a, 'Dentist', p_due => now() + interval '30 minutes',
              p_location => 'Dubai Hospital, Deira', p_start_from => 'work') ->> 'task_id')::uuid;
  t_later := (public.gw_upsert_task(tok_a, 'Dinner', p_due => now() + interval '3 hours',
              p_location => 'Al Fanar, Festival City') ->> 'task_id')::uuid;
  t_noloc := (public.gw_upsert_task(tok_a, 'Call mum', p_due => now() + interval '20 minutes') ->> 'task_id')::uuid;
  t_b     := (public.gw_upsert_task(tok_b, 'B meeting', p_due => now() + interval '30 minutes',
              p_location => 'DIFC, Dubai') ->> 'task_id')::uuid;

  perform pg_temp.ok('start_from is saved and listed',
    (select x ->> 'start_from' from jsonb_array_elements(public.gw_list_tasks(tok_a)) x
      where x ->> 'id' = t_soon::text) = 'work');

  begin
    perform public.gw_upsert_task(tok_a, 'Bad', p_start_from => 'gym');
    perform pg_temp.ok('start_from must be home or work', false, 'it was saved');
  exception when others then
    perform pg_temp.ok('start_from must be home or work', sqlstate = '22023', sqlerrm);
  end;

  perform pg_temp.ok('a task within the hour with a place is due',
    exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_soon));
  perform pg_temp.ok('the drive starts from the task''s start point',
    (select origin_address from public.kifaa_watcher_due_rows() where task_id = t_soon) = 'Dubai Internet City, Dubai');
  perform pg_temp.ok('a task three hours away is not due yet',
    not exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_later));
  perform pg_temp.ok('a task without a place is never due',
    not exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_noloc));
  perform pg_temp.ok('a user without Telegram gets no checks',
    not exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_b));

  -- After the first alert: wait until the next check, stop at the leave-by time
  perform public.kifaa_watcher_record(t_soon, 'watching', 900, now() + interval '5 minutes',
                                      now() + interval '10 minutes', true, false, true);
  perform pg_temp.ok('after an alert the task waits for its next check',
    not exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_soon));
  update public.travel_alerts set next_check_at = now() - interval '1 second' where task_id = t_soon;
  perform pg_temp.ok('the task is re-checked when its next check is due',
    (select alert_status from public.kifaa_watcher_due_rows() where task_id = t_soon) = 'watching');
  update public.travel_alerts set leave_by = now() - interval '1 second' where task_id = t_soon;
  perform pg_temp.ok('checks stop after the leave-by time',
    not exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_soon));

  perform public.gw_upsert_task(tok_a, 'Dentist', p_due => now() + interval '45 minutes',
                                p_location => 'Dubai Hospital, Deira', p_start_from => 'work', p_task_id => t_soon);
  perform pg_temp.ok('a changed time counts as a new alert',
    exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_soon and alert_status is null));

  perform public.kifaa_watcher_record(t_soon, 'watching', 1000, now() + interval '20 minutes',
                                      now() + interval '10 minutes', true, false, true);
  perform pg_temp.ok('a new alert resets the message count',
    (select messages_sent from public.travel_alerts where task_id = t_soon) = 1);

  update public.tasks set status = 'done' where id = t_soon;
  update public.travel_alerts set next_check_at = now() - interval '1 second' where task_id = t_soon;
  perform pg_temp.ok('a finished task is no longer checked',
    not exists (select 1 from public.kifaa_watcher_due_rows() where task_id = t_soon));

  perform public.kifaa_watcher_tick();
  perform pg_temp.ok('the cron job is scheduled every minute',
    exists (select 1 from cron.job where jobname = 'kifaa-travel-watcher' and schedule = '* * * * *' and active));

  -- Turning alerts off
  update public.tasks set status = 'todo', due_at = now() + interval '25 minutes' where id = t_soon;
  j := public.kifaa_unlink_telegram_chat(111111);
  perform pg_temp.ok('/stop in Telegram unlinks the chat', (j ->> 'unlinked')::boolean, j::text);
  perform pg_temp.ok('after unlinking nothing is due for A',
    not exists (select 1 from public.kifaa_watcher_due_rows() r join public.tasks t on t.id = r.task_id where t.user_id = a));

  -- Privileges
  perform pg_temp.ok('signed-in users cannot read watcher internals',
    not has_function_privilege('authenticated', 'public.kifaa_watcher_due()', 'EXECUTE')
    and not has_function_privilege('authenticated', 'public.kifaa_watcher_due_rows()', 'EXECUTE')
    and not has_function_privilege('authenticated', 'public.kifaa_internal_secret(text)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'public.kifaa_complete_telegram_link(text, bigint)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'public.kifaa_watcher_call(jsonb)', 'EXECUTE'));
  perform pg_temp.ok('the service role cannot fire the watcher call directly',
    not has_function_privilege('service_role', 'public.kifaa_watcher_call(jsonb)', 'EXECUTE'));
  perform pg_temp.ok('anon cannot use the travel settings functions',
    not has_function_privilege('anon', 'public.set_place(text, text)', 'EXECUTE')
    and not has_function_privilege('anon', 'public.start_telegram_link()', 'EXECUTE')
    and not has_function_privilege('anon', 'public.get_travel_settings()', 'EXECUTE'));
  perform pg_temp.ok('signed-in users can use the travel settings functions',
    has_function_privilege('authenticated', 'public.set_place(text, text)', 'EXECUTE')
    and has_function_privilege('authenticated', 'public.start_telegram_link()', 'EXECUTE')
    and has_function_privilege('authenticated', 'public.unlink_telegram()', 'EXECUTE'));
  perform pg_temp.ok('signed-in users cannot read links, codes, alerts or settings',
    not has_table_privilege('authenticated', 'public.telegram_links', 'SELECT')
    and not has_table_privilege('authenticated', 'public.telegram_link_codes', 'SELECT')
    and not has_table_privilege('authenticated', 'public.travel_alerts', 'SELECT')
    and not has_table_privilege('authenticated', 'public.kifaa_settings', 'SELECT'));
  perform pg_temp.ok('only the service role can call the new gw_upsert_task',
    not has_function_privilege('authenticated', 'public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text)', 'EXECUTE')
    and has_function_privilege('service_role', 'public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text)', 'EXECUTE'));

  -- Erasing a user
  perform public.erase_user_data(a);
  perform pg_temp.ok('erasing a user removes addresses, links and alerts',
    not exists (select 1 from public.user_places where user_id = a)
    and not exists (select 1 from public.telegram_links where user_id = a)
    and not exists (select 1 from public.travel_alerts where user_id = a)
    and not exists (select 1 from public.telegram_link_codes where user_id = a));
end $$;

do $$
declare v_total integer; v_failed integer; v_lines text;
begin
  select count(*), count(*) filter (where not pass),
         string_agg(case when pass then 'PASS  ' else 'FAIL  ' end || name
                    || case when not pass and detail is not null then '  [' || detail || ']' else '' end, E'\n' order by n)
    into v_total, v_failed, v_lines from t_results;
  raise exception E'KIFAA travel watcher tests: % of % passed. This error is deliberate: it rolls back the test data.\n%',
    v_total - v_failed, v_total, v_lines;
end $$;
