-- KIFAA pilot impact tests. Run as postgres after applying 20261212120000_kifaa_impact.sql
-- (SQL editor, or psql -1 -f). Ends with a deliberate error that rolls everything back; the error message is the report.

create temp table t_results (n serial, name text, pass boolean, detail text);
create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$ insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail) $$;

do $$
declare
  p uuid[] := array(select gen_random_uuid() from generate_series(1, 6));   -- pilot participants
  adm uuid := gen_random_uuid(); judge uuid := gen_random_uuid(); gst uuid := gen_random_uuid(); gone uuid := gen_random_uuid();
  s uuid; r1 uuid; r2 uuid; r3 uuid; c uuid; j jsonb; i int; failed boolean;
begin
  insert into auth.users (id, aud, role, created_at, updated_at)
  select x, 'authenticated', 'authenticated', now(), now() from unnest(p || array[adm, judge, gst, gone]) x;
  -- Start from an empty pilot, whatever this database already holds.
  delete from public.kifaa_impact_cache;

  -- Four people in the pilot so far: not enough to show anyone.
  insert into public.pilot_participants (user_id, invited_at) select x, now() - interval '20 days' from unnest(p[1:4]) x;
  perform public.kifaa_impact_refresh();
  j := public.get_impact();
  perform pg_temp.ok('with 4 people the landing page shows nothing', not (j ->> 'enough')::boolean and not j ? 'people', j::text);

  -- Admins, the judge account, guests and people who left never count, even if they are pilot participants.
  insert into public.pilot_participants (user_id) values (adm), (judge), (gst), (gone);
  update public.pilot_participants set removed_at = now() where user_id = gone;
  insert into public.kifaa_admins (user_id) values (adm);
  insert into public.kifaa_demo_accounts (user_id) values (judge);
  insert into public.kifaa_guest_accounts (user_id) values (gst);
  perform public.kifaa_impact_refresh();
  perform pg_temp.ok('admins, the judge account, guests and leavers are not counted',
    (select (data ->> 'people')::int from public.kifaa_impact_cache) = 4, null);
  perform pg_temp.ok('...so it is still hidden', not (public.get_impact() ->> 'enough')::boolean, null);

  insert into public.pilot_participants (user_id) select x from unnest(p[5:6]) x;

  -- Activity: two leave-by plans and a late warning for p1, one brief, a refused block, a check-in.
  perform public.kifaa_audit(p[1], null, 'travel_alert', 'plan', '{}');
  perform public.kifaa_audit(p[1], null, 'travel_alert', 'late', '{}');
  perform public.kifaa_audit(p[2], null, 'travel_alert', 'plan', '{}');
  perform public.kifaa_audit(p[2], null, 'travel_alert', 'good', '{}');          -- "all good" is not a leave-by message
  perform public.kifaa_audit(p[3], null, 'morning_brief', 'sent', '{}');
  perform public.kifaa_audit(p[4], null, 'create_consent_request', 'refused_block', '{}');
  perform public.kifaa_audit(adm, null, 'travel_alert', 'plan', '{}');           -- an admin's alert is left out
  perform public.kifaa_audit(gst, null, 'create_consent_request', 'refused_block', '{}');
  insert into public.weekly_checkins (user_id, week_start, helpfulness, minutes_saved) values
    (p[1], current_date - 7, 4, 30), (p[2], current_date - 7, 5, 45), (judge, current_date - 7, 5, 600);
  insert into public.weekly_checkins (user_id, week_start, skipped) values (p[3], current_date - 7, true);
  insert into public.profiles (user_id, language) values (p[1], 'ar'), (p[2], 'en'), (p[3], 'ar')
    on conflict (user_id) do update set language = excluded.language;

  -- A chat with voice messages and two thumbs.
  insert into public.chat_conversations (user_id, status, messages, voice_messages, gaze_messages)
  values (p[1], 'ended', 10, 3, 1) returning id into c;
  insert into public.reply_feedback (user_id, conversation_id, reply_index, rating) values (p[1], c, 0, 1), (p[1], c, 1, 1), (p[2], c, 2, -1);

  -- Decisions: one calendar change approved and run, one suggestion accepted, one denied.
  insert into public.sessions (user_id, channel, status, token_hash, expires_at)
  values (p[1], 'chat', 'active', public.kifaa_token_hash(encode(extensions.gen_random_bytes(32), 'hex')), now() + interval '1 hour')
  returning id into s;
  insert into public.consent_requests (user_id, session_id, action_type, parameters, params_hash, summary, trust_assessment, expires_at)
  values (p[1], s, 'update_calendar_event', '{"calendar":"primary","change":"update","event_id":"evt_aaaaa","set":{"title":"x"},"before":{}}',
          'x', 'Rename', '{"recommendation":"ASK_USER"}', now() + interval '1 hour') returning id into r1;
  insert into public.consent_requests (user_id, session_id, action_type, parameters, params_hash, summary, trust_assessment, expires_at)
  values (p[1], s, 'update_calendar_event', '{"calendar":"primary","change":"update","event_id":"evt_bbbbb","set":{"title":"y"},"before":{}}',
          'x', 'Rename', '{"recommendation":"ASK_USER"}', now() + interval '1 hour') returning id into r2;
  insert into public.consent_requests (user_id, session_id, action_type, parameters, params_hash, summary, trust_assessment, expires_at)
  values (p[1], s, 'update_calendar_event', '{"calendar":"primary","change":"update","event_id":"evt_ccccc","set":{"title":"z"},"before":{}}',
          'x', 'Rename', '{"recommendation":"ASK_USER"}', now() + interval '1 hour') returning id into r3;
  update public.consent_requests set status = 'approved', decision_id = gen_random_uuid(), decided_at = now() where id in (r1, r2);
  update public.consent_requests set status = 'denied', decided_at = now() where id = r3;
  insert into public.action_executions (consent_id, decision_id, user_id, params_hash, mode, outcome)
  select id, decision_id, user_id, params_hash, 'real', 'done' from public.consent_requests where id in (r1, r2);
  update public.consent_requests set status = 'consumed', consumed_at = now() where id in (r1, r2);
  insert into public.kifaa_proactive (request_id, user_id, origin, event_id, step) values (r2, p[1], 'brief', 'evt_bbbbb', 'confirm');
  perform public.kifaa_audit(p[1], s, 'proactive_suggest', 'ok', '{}');
  perform public.kifaa_audit(p[1], s, 'proactive_suggest', 'ok', '{}');

  perform public.kifaa_impact_refresh();
  j := public.get_impact();
  perform pg_temp.ok('with 6 people the landing page shows the numbers', (j ->> 'enough')::boolean and (j ->> 'people')::int = 6, j::text);
  perform pg_temp.ok('leave-by messages count plans, nudges and warnings only', (j ->> 'leave_by_messages')::int = 3, j ->> 'leave_by_messages');
  perform pg_temp.ok('traffic warnings', (j ->> 'traffic_warnings')::int = 1, null);
  perform pg_temp.ok('morning briefs', (j ->> 'morning_briefs')::int = 1, null);
  perform pg_temp.ok('calendar changes made after approval', (j ->> 'calendar_changes')::int = 2, j ->> 'calendar_changes');
  perform pg_temp.ok('suggestions offered and accepted',
    (j ->> 'suggestions_offered')::int = 2 and (j ->> 'suggestions_accepted')::int = 1, null);
  perform pg_temp.ok('decisions and approval rate',
    (j ->> 'decisions')::int = 3 and (j ->> 'approval_rate')::int = 67, (j ->> 'decisions') || ' ' || (j ->> 'approval_rate'));
  perform pg_temp.ok('safety stops are the participants'' own', (j ->> 'safety_stops')::int = 1, null);
  perform pg_temp.ok('minutes saved leave out the judge account and skipped weeks',
    (j ->> 'minutes_saved')::int = 75 and (j ->> 'checkins')::int = 2 and (j ->> 'avg_helpfulness')::numeric = 4.5, null);
  perform pg_temp.ok('helpful replies', (j ->> 'helpful_pct')::int = 67 and (j ->> 'ratings')::int = 3, null);
  perform pg_temp.ok('voice or gaze share', (j ->> 'voice_or_gaze_pct')::int = 40, null);
  perform pg_temp.ok('people using Arabic', (j ->> 'arabic_people')::int = 2, null);
  perform pg_temp.ok('the pilot start date', (j ->> 'since')::timestamptz < now() - interval '19 days', null);

  -- Nothing but counts and dates leaves.
  perform pg_temp.ok('only counts, rates and dates are shared',
    not exists (select 1 from jsonb_each(j) e where jsonb_typeof(e.value) not in ('number', 'boolean', 'null')
                and e.key not in ('since', 'computed_at')), null);
  perform pg_temp.ok('no event ids or titles appear', position('evt_' in j::text) = 0 and position('Rename' in j::text) = 0, null);

  -- Who can call what.
  perform set_config('test.uid', p[1]::text, false);
  begin perform public.admin_impact(); failed := false; exception when insufficient_privilege then failed := true; end;
  perform pg_temp.ok('a participant cannot see the admin numbers', failed, null);
  perform set_config('test.uid', adm::text, false);
  j := public.admin_impact();
  perform pg_temp.ok('an admin sees live numbers and whether they are public', (j ->> 'public')::boolean and (j ->> 'people')::int = 6, null);
  perform pg_temp.ok('visitors can read the landing numbers', has_function_privilege('anon', 'public.get_impact()', 'execute'), null);
  perform pg_temp.ok('visitors cannot run the counts themselves',
    not has_function_privilege('anon', 'public.kifaa_impact_compute()', 'execute')
    and not has_function_privilege('anon', 'public.kifaa_impact_refresh()', 'execute')
    and not has_function_privilege('authenticated', 'public.kifaa_impact_compute()', 'execute')
    and not has_table_privilege('anon', 'public.kifaa_impact_cache', 'select'), null);
  perform pg_temp.ok('the numbers refresh every hour',
    exists (select 1 from cron.job where jobname = 'kifaa-impact-refresh' and schedule = '7 * * * *'), null);
end $$;

do $$
declare
  v_report text;
  v_fail   integer;
begin
  select count(*) filter (where not pass),
         string_agg((case when pass then 'PASS ' else 'FAIL ' end) || name || coalesce(' :: ' || detail, ''), E'\n' order by n)
    into v_fail, v_report from t_results;
  raise exception E'KIFAA pilot impact: % failed\n%', v_fail, v_report;
end $$;
