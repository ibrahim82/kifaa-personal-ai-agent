-- KIFAA pilot impact: what KIFAA has done for the people in the pilot, as counts only.
--
-- Counts come from the audit log, approvals, executions and the weekly check-in. No message text, event
-- title, place or other content is read. Admins, the judge account and guest accounts are left out, so the
-- numbers are the pilot participants' own.
--
-- The landing page shows these numbers to anyone (get_impact), but only once at least 5 people are in the
-- pilot, so no one person's use can be picked out. Numbers are worked out hourly into a one-row cache, so
-- the public page never runs the counting queries. Admins see the live numbers at any size (admin_impact).

create table if not exists public.kifaa_impact_cache (
  id          int primary key default 1 check (id = 1),
  data        jsonb not null,
  computed_at timestamptz not null default now()
);
alter table public.kifaa_impact_cache enable row level security;
revoke all on public.kifaa_impact_cache from public, anon, authenticated;

create or replace function public.kifaa_impact_min_people() returns int language sql immutable as $$ select 5 $$;

-- Pilot participants still in the pilot, without admins, the judge account or guests.
create or replace function public.kifaa_impact_population()
returns uuid[] language sql stable security definer set search_path = '' as $$
  select coalesce(array_agg(p.user_id), '{}')
    from public.pilot_participants p
   where p.removed_at is null
     and not exists (select 1 from public.kifaa_admins a where a.user_id = p.user_id)
     and not exists (select 1 from public.kifaa_demo_accounts d where d.user_id = p.user_id)
     and not exists (select 1 from public.kifaa_guest_accounts g where g.user_id = p.user_id);
$$;

create or replace function public.kifaa_impact_compute()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  pop uuid[] := public.kifaa_impact_population();
  v_msgs bigint; v_access bigint; v_up bigint; v_down bigint; v_decided bigint; v_yes bigint;
  v_offered bigint; v_accepted bigint;
begin
  select coalesce(sum(messages), 0), coalesce(sum(gaze_messages + voice_messages), 0)
    into v_msgs, v_access from public.chat_conversations where user_id = any(pop);
  select count(*) filter (where rating = 1), count(*) filter (where rating = -1)
    into v_up, v_down from public.reply_feedback where user_id = any(pop);
  select count(*) filter (where status in ('approved', 'consumed', 'denied', 'revoked') and decided_at is not null),
         count(*) filter (where status in ('approved', 'consumed'))
    into v_decided, v_yes from public.consent_requests where user_id = any(pop);
  select count(*) into v_offered from public.audit_log
   where user_id = any(pop) and tool = 'proactive_suggest' and result_status = 'ok';
  select count(*) into v_accepted from public.kifaa_proactive k join public.consent_requests r on r.id = k.request_id
   where k.user_id = any(pop) and r.status = 'consumed';

  return jsonb_build_object(
    'people', cardinality(pop),
    'since', (select min(invited_at) from public.pilot_participants where user_id = any(pop)),
    'active_7d', (select count(distinct x.user_id) from (
        select user_id from public.chat_conversations where user_id = any(pop) and coalesce(last_message_at, created_at) > now() - interval '7 days'
        union select user_id from public.audit_log where user_id = any(pop) and created_at > now() - interval '7 days'
          and tool not in ('travel_alert', 'morning_brief', 'pilot_invite', 'pilot_remove', 'proactive_suggest')) x),
    -- Leave on time: leave-by plans, nudges and traffic warnings that reached the person on Telegram.
    'leave_by_messages', (select count(*) from public.audit_log where user_id = any(pop) and tool = 'travel_alert'
                            and result_status in ('plan', 'nudge', 'worse', 'late')),
    'traffic_warnings', (select count(*) from public.audit_log where user_id = any(pop) and tool = 'travel_alert'
                            and result_status in ('worse', 'late')),
    'morning_briefs', (select count(*) from public.audit_log where user_id = any(pop) and tool = 'morning_brief' and result_status = 'sent'),
    -- Calendar changes made for real after the person approved them.
    'calendar_changes', (select count(*) from public.action_executions e join public.consent_requests r on r.id = e.consent_id
                            where e.user_id = any(pop) and e.mode = 'real' and e.outcome = 'done'
                              and r.action_type in ('create_calendar_event', 'update_calendar_event', 'delete_calendar_event')),
    -- KIFAA spotting a problem first and offering a fix the person can approve in two taps.
    'suggestions_offered', v_offered,
    'suggestions_accepted', v_accepted,
    -- Asking first: decisions people made, how many they approved, and what the safety rules stopped outright.
    'decisions', v_decided,
    'approval_rate', case when v_decided > 0 then round(100.0 * v_yes / v_decided) end,
    'safety_stops', (select count(*) from public.audit_log where user_id = any(pop)
                       and tool = 'create_consent_request' and result_status = 'refused_block'),
    -- What people say: the weekly check-in and thumbs on replies.
    'minutes_saved', (select coalesce(sum(minutes_saved), 0) from public.weekly_checkins where user_id = any(pop) and not skipped),
    'checkins', (select count(*) from public.weekly_checkins where user_id = any(pop) and not skipped),
    'avg_helpfulness', (select round(avg(helpfulness), 1) from public.weekly_checkins where user_id = any(pop) and not skipped),
    'helpful_pct', case when v_up + v_down > 0 then round(100.0 * v_up / (v_up + v_down)) end,
    'ratings', v_up + v_down,
    -- Access: messages by voice or eye gaze, and people using KIFAA in Arabic.
    'messages', v_msgs,
    'voice_or_gaze_pct', case when v_msgs > 0 then round(100.0 * v_access / v_msgs) end,
    'arabic_people', (select count(*) from public.profiles where user_id = any(pop) and language = 'ar'),
    'computed_at', now());
end $$;

create or replace function public.kifaa_impact_refresh()
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.kifaa_impact_cache (id, data, computed_at) values (1, public.kifaa_impact_compute(), now())
  on conflict (id) do update set data = excluded.data, computed_at = excluded.computed_at;
end $$;

-- Anyone (the landing page): the cached numbers, or only that there aren't enough people yet.
create or replace function public.get_impact()
returns jsonb language sql stable security definer set search_path = '' as $$
  select case
    when c.data is null then jsonb_build_object('enough', false, 'min_people', public.kifaa_impact_min_people())
    when (c.data ->> 'people')::int < public.kifaa_impact_min_people()
      then jsonb_build_object('enough', false, 'min_people', public.kifaa_impact_min_people())
    else c.data || jsonb_build_object('enough', true)
  end
  from (select (select data from public.kifaa_impact_cache where id = 1) data) c;
$$;

-- Admins: live numbers at any size, and whether the landing page shows them yet.
create or replace function public.admin_impact()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare d jsonb;
begin
  if not public.kifaa_is_admin(auth.uid()) then raise exception 'not an admin' using errcode = '42501'; end if;
  perform public.kifaa_impact_refresh();
  select data into d from public.kifaa_impact_cache where id = 1;
  return d || jsonb_build_object('public', (d ->> 'people')::int >= public.kifaa_impact_min_people(),
                                 'min_people', public.kifaa_impact_min_people());
end $$;

select cron.unschedule(jobid) from cron.job where jobname = 'kifaa-impact-refresh';
select cron.schedule('kifaa-impact-refresh', '7 * * * *', 'select public.kifaa_impact_refresh()');
select public.kifaa_impact_refresh();

revoke all on function public.kifaa_impact_min_people() from public, anon, authenticated;
revoke all on function public.kifaa_impact_population() from public, anon, authenticated, service_role;
revoke all on function public.kifaa_impact_compute() from public, anon, authenticated, service_role;
revoke all on function public.kifaa_impact_refresh() from public, anon, authenticated;
revoke all on function public.admin_impact() from public, anon;
revoke all on function public.get_impact() from public;
grant execute on function public.get_impact() to anon, authenticated;
grant execute on function public.admin_impact() to authenticated;
grant execute on function public.kifaa_impact_refresh() to service_role;
