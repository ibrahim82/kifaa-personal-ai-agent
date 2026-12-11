-- Traffic tracking, spec items 5-7: cancellation and reschedule messages, Telegram failure handling,
-- retention and "Delete travel data".
--
-- 5. When a tracked event that already got a message is cancelled, marked done, untracked or deleted,
--    a trigger queues one "Stopped tracking" notice (title and reason only) and stops its checks.
--    Rescheduled events: the due-rows query now says whether a plan was already sent, so the
--    watcher's next plan starts "Updated:".
-- 6. Delivery failures: travel_alerts.send_failures drives a 1/2/4-minute backoff. A blocked bot or a
--    missing chat removes the Telegram link and sets user_preferences.telegram_disconnected_at, which
--    the page and KIFAA show until the user links again.
-- 7. Retention: a nightly job deletes trip rows 7 days after the event, sent notices after 1 day and
--    expired link codes. delete_travel_data() lets the user clear addresses, trip rows, notices and
--    the Telegram link, untrack their events and reset the traffic default to 'ask'.

-- ---------------------------------------------------------------- columns and queue
alter table public.travel_alerts add column if not exists send_failures integer not null default 0;
alter table public.travel_alerts drop constraint if exists travel_alerts_status_check;
alter table public.travel_alerts add constraint travel_alerts_status_check
  check (status in ('watching', 'done', 'no_origin', 'failed', 'stopped'));

alter table public.user_preferences add column if not exists telegram_disconnected_at timestamptz;

create table if not exists public.travel_notices (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  title      text not null,
  reason     text not null check (reason in ('cancelled', 'done', 'untracked', 'deleted')),
  attempts   integer not null default 0,
  created_at timestamptz not null default now()
);
create index if not exists travel_notices_user_idx on public.travel_notices (user_id);
alter table public.travel_notices enable row level security;
revoke all on public.travel_notices from public, anon, authenticated;

-- ---------------------------------------------------------------- 5. stop notices
create or replace function public.kifaa_tasks_travel_stop()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_reason text;
begin
  if tg_op = 'DELETE' then
    v_reason := 'deleted';
  elsif new.status in ('dropped', 'done') and old.status not in ('dropped', 'done') then
    v_reason := case when new.status = 'done' then 'done' else 'cancelled' end;
  elsif old.track_traffic and not new.track_traffic then
    v_reason := 'untracked';
  else
    return new;
  end if;
  -- Only trips the user already heard about, that are still being watched and not over.
  if exists (select 1 from public.travel_alerts a
              where a.task_id = old.id and a.status = 'watching' and a.messages_sent > 0
                and old.due_at > now()) then
    insert into public.travel_notices (user_id, title, reason) values (old.user_id, old.title, v_reason);
    if tg_op <> 'DELETE' then
      update public.travel_alerts set status = 'stopped', next_check_at = null, updated_at = now()
       where task_id = old.id;
    end if;
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end $$;
drop trigger if exists trg_tasks_travel_stop on public.tasks;
create trigger trg_tasks_travel_stop after update of status, track_traffic on public.tasks
  for each row execute function public.kifaa_tasks_travel_stop();
drop trigger if exists trg_tasks_travel_stop_del on public.tasks;
create trigger trg_tasks_travel_stop_del before delete on public.tasks
  for each row execute function public.kifaa_tasks_travel_stop();

-- ---------------------------------------------------------------- 6. Telegram disconnected
-- Called by the watcher when Telegram says the bot was blocked or the chat no longer exists.
create or replace function public.kifaa_watcher_telegram_gone(p_chat_id bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid;
begin
  delete from public.telegram_links where chat_id = p_chat_id returning user_id into v_user;
  if v_user is null then return jsonb_build_object('unlinked', false); end if;
  insert into public.user_preferences (user_id, telegram_disconnected_at) values (v_user, now())
  on conflict (user_id) do update set telegram_disconnected_at = now(), updated_at = now();
  delete from public.travel_notices where user_id = v_user;
  perform public.kifaa_audit(v_user, null, 'unlink_telegram', 'ok', '{"via": "delivery_failed"}'::jsonb);
  return jsonb_build_object('unlinked', true);
end $$;

-- Linking again (or turning alerts off on purpose) clears the "disconnected" notice.
create or replace function public.kifaa_telegram_links_clear_disconnected()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  update public.user_preferences set telegram_disconnected_at = null
   where user_id = new.user_id and telegram_disconnected_at is not null;
  return new;
end $$;
drop trigger if exists trg_telegram_links_clear_disconnected on public.telegram_links;
create trigger trg_telegram_links_clear_disconnected after insert or update on public.telegram_links
  for each row execute function public.kifaa_telegram_links_clear_disconnected();

create or replace function public.unlink_telegram()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid();
  n integer;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  delete from public.telegram_links where user_id = v_user;
  get diagnostics n = row_count;
  delete from public.telegram_link_codes where user_id = v_user;
  delete from public.travel_notices where user_id = v_user;
  update public.user_preferences set telegram_disconnected_at = null where user_id = v_user;
  perform public.kifaa_audit(v_user, null, 'unlink_telegram', 'ok', jsonb_build_object('removed', n));
  return jsonb_build_object('unlinked', n > 0);
end $$;

create or replace function public.kifaa_unlink_telegram_chat(p_chat_id bigint)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid;
begin
  delete from public.telegram_links where chat_id = p_chat_id returning user_id into v_user;
  if v_user is not null then
    delete from public.travel_notices where user_id = v_user;
    perform public.kifaa_audit(v_user, null, 'unlink_telegram', 'ok', '{"via": "telegram"}'::jsonb);
  end if;
  return jsonb_build_object('unlinked', v_user is not null);
end $$;

create or replace function public.get_travel_settings()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  return jsonb_build_object(
    'home', (select address from public.user_places where user_id = v_user and label = 'home'),
    'work', (select address from public.user_places where user_id = v_user and label = 'work'),
    'telegram_linked_at', (select linked_at from public.telegram_links where user_id = v_user),
    'telegram_disconnected_at', (select telegram_disconnected_at from public.user_preferences where user_id = v_user),
    'tracked_upcoming', (select count(*) from public.tasks where user_id = v_user and track_traffic
                            and due_at > now() and status in ('todo', 'doing')),
    'bot_username', (select value from public.kifaa_settings where key = 'telegram_bot_username'));
end $$;

create or replace function public.gw_get_travel_status(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return jsonb_build_object(
    'telegram_alerts_available', exists (select 1 from public.kifaa_settings where key = 'telegram_bot_username'),
    'telegram_linked',           exists (select 1 from public.telegram_links where user_id = s.user_id),
    'telegram_disconnected',     exists (select 1 from public.user_preferences
                                          where user_id = s.user_id and telegram_disconnected_at is not null),
    'home_address_saved',        exists (select 1 from public.user_places where user_id = s.user_id and label = 'home'),
    'work_address_saved',        exists (select 1 from public.user_places where user_id = s.user_id and label = 'work'),
    'traffic_default',           coalesce((select traffic_default from public.user_preferences
                                           where user_id = s.user_id), 'ask'));
end $$;

-- ---------------------------------------------------------------- watcher reads and writes
drop function if exists public.kifaa_watcher_due();
drop function if exists public.kifaa_watcher_due_rows();
create function public.kifaa_watcher_due_rows()
returns table (
  task_id uuid, title text, due_at timestamptz, destination text, start_from text, origin_address text,
  chat_id bigint, timezone text, language text, alert_status text, notified_duration_s integer,
  leave_by timestamptz, messages_sent integer, errors integer,
  notified_state text, notified_delay_s integer, nudge_sent boolean, good_sent boolean,
  alerts_sent integer, last_message_at timestamptz, rescheduled boolean, send_failures integer)
language sql stable security definer set search_path = '' as $$
  select t.id, t.title, t.due_at, t.location, coalesce(t.start_from, 'home'), p.address,
         l.chat_id, coalesce(pr.timezone, 'Asia/Dubai'), coalesce(pr.language, 'en'),
         case when a.task_id is null or a.status = 'stopped' or a.due_at <> t.due_at or a.destination <> t.location
                   or a.start_from is distinct from coalesce(t.start_from, 'home') then null
              else a.status end,
         a.notified_duration_s, a.leave_by, a.messages_sent, a.errors,
         a.notified_state, a.notified_delay_s, coalesce(a.nudge_sent, false), coalesce(a.good_sent, false),
         coalesce(a.alerts_sent, 0), a.last_message_at,
         -- a plan was already sent for an earlier time, place or start point
         coalesce(a.messages_sent > 0 and a.status in ('watching', 'done')
                  and (a.due_at <> t.due_at or a.destination <> t.location
                       or a.start_from is distinct from coalesce(t.start_from, 'home')), false),
         coalesce(a.send_failures, 0)
    from public.tasks t
    join public.telegram_links l on l.user_id = t.user_id
    left join public.user_places p on p.user_id = t.user_id and p.label = coalesce(t.start_from, 'home')
    left join public.profiles pr on pr.user_id = t.user_id
    left join public.travel_alerts a on a.task_id = t.id
   where t.track_traffic
     and t.status in ('todo', 'doing')
     and t.location is not null and btrim(t.location) <> ''
     and t.due_at > now() and t.due_at <= now() + public.kifaa_watch_window(t.typical_duration_s)
     and (a.task_id is null or a.status = 'stopped'
          or a.due_at <> t.due_at or a.destination <> t.location
          or a.start_from is distinct from coalesce(t.start_from, 'home')
          or (a.status = 'watching' and coalesce(a.next_check_at, now()) <= now()
              and now() < coalesce(a.leave_by, t.due_at) + interval '15 minutes'))
   order by t.due_at
   limit 50;
$$;

create or replace function public.kifaa_watcher_notice_rows()
returns table (id bigint, title text, reason text, attempts integer, chat_id bigint, language text)
language sql stable security definer set search_path = '' as $$
  select n.id, n.title, n.reason, n.attempts, l.chat_id, coalesce(pr.language, 'en')
    from public.travel_notices n
    join public.telegram_links l on l.user_id = n.user_id
    left join public.profiles pr on pr.user_id = n.user_id
   where n.attempts < 3 and n.created_at > now() - interval '1 day'
   order by n.id
   limit 50;
$$;

create function public.kifaa_watcher_due()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'due',      coalesce((select jsonb_agg(to_jsonb(r)) from public.kifaa_watcher_due_rows() r), '[]'::jsonb),
    'estimate', coalesce((select jsonb_agg(to_jsonb(e)) from public.kifaa_watcher_estimate_rows() e), '[]'::jsonb),
    'notices',  coalesce((select jsonb_agg(to_jsonb(n)) from public.kifaa_watcher_notice_rows() n), '[]'::jsonb));
$$;

create or replace function public.kifaa_watcher_tick()
returns void language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.kifaa_watcher_due_rows())
     or exists (select 1 from public.kifaa_watcher_estimate_rows())
     or exists (select 1 from public.kifaa_watcher_notice_rows()) then
    perform public.kifaa_watcher_call('{"action": "tick"}'::jsonb);
  end if;
end $$;

-- A notice was delivered (p_sent) or failed once more.
create or replace function public.kifaa_watcher_notice_done(p_id bigint, p_sent boolean)
returns void language sql security definer set search_path = '' as $$
  with d as (delete from public.travel_notices where id = p_id and p_sent returning user_id)
  select public.kifaa_audit(d.user_id, null, 'travel_alert', 'stopped', '{}'::jsonb) from d;
  update public.travel_notices set attempts = attempts + 1 where id = p_id and not p_sent;
$$;

-- Delivery failed with a retryable error: back off 1, 2, then 4 minutes; after the 4th failure stop.
create or replace function public.kifaa_watcher_send_failed(p_task_id uuid)
returns integer language plpgsql security definer set search_path = '' as $$
declare
  t public.tasks;
  n integer;
begin
  select * into t from public.tasks where id = p_task_id;
  if not found then return 0; end if;
  insert into public.travel_alerts as a (task_id, user_id, due_at, destination, start_from, status,
         last_checked_at, next_check_at, send_failures)
  values (t.id, t.user_id, t.due_at, t.location, coalesce(t.start_from, 'home'), 'watching',
          now(), now() + interval '1 minute', 1)
  on conflict (task_id) do update set
    send_failures = a.send_failures + 1,
    status = case when a.send_failures + 1 > 3 then 'failed' else a.status end,
    next_check_at = now() + make_interval(mins => power(2, least(a.send_failures, 2))::int),
    last_checked_at = now(), updated_at = now()
  returning send_failures into n;
  if n > 3 then
    perform public.kifaa_audit(t.user_id, null, 'travel_alert', 'send_failed', jsonb_build_object('task_id', t.id));
  end if;
  return n;
end $$;

-- A message got through: clear the failure count. Wrapped so the record function keeps its signature.
create or replace function public.kifaa_travel_alerts_reset_failures()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.messages_sent > coalesce(old.messages_sent, 0) or new.last_message_at is distinct from old.last_message_at then
    new.send_failures := 0;
  end if;
  return new;
end $$;
drop trigger if exists trg_travel_alerts_reset_failures on public.travel_alerts;
create trigger trg_travel_alerts_reset_failures before update on public.travel_alerts
  for each row when (new.last_message_at is not null) execute function public.kifaa_travel_alerts_reset_failures();

-- ---------------------------------------------------------------- 7. retention and deletion
create or replace function public.kifaa_travel_retention()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a integer; n integer; c integer;
begin
  delete from public.travel_alerts where due_at < now() - interval '7 days';
  get diagnostics a = row_count;
  delete from public.travel_notices where created_at < now() - interval '1 day' or attempts >= 3;
  get diagnostics n = row_count;
  delete from public.telegram_link_codes where expires_at < now();
  get diagnostics c = row_count;
  return jsonb_build_object('trip_rows', a, 'notices', n, 'link_codes', c);
end $$;

create or replace function public.delete_travel_data()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid();
  v_places integer; v_trips integer; v_link integer; v_tasks integer;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  -- Untrack first, while the trip rows still exist, but queue no "stopped" notices: the link goes too.
  delete from public.travel_notices where user_id = v_user;
  delete from public.travel_alerts where user_id = v_user;
  get diagnostics v_trips = row_count;
  update public.tasks set track_traffic = false, typical_duration_s = null, typical_checked_at = null
   where user_id = v_user and track_traffic;
  get diagnostics v_tasks = row_count;
  delete from public.user_places where user_id = v_user;
  get diagnostics v_places = row_count;
  delete from public.telegram_links where user_id = v_user;
  get diagnostics v_link = row_count;
  delete from public.telegram_link_codes where user_id = v_user;
  insert into public.user_preferences (user_id, traffic_default) values (v_user, 'ask')
  on conflict (user_id) do update set traffic_default = 'ask', telegram_disconnected_at = null, updated_at = now();
  perform public.kifaa_audit(v_user, null, 'delete_travel_data', 'ok',
    jsonb_build_object('places', v_places, 'trips', v_trips, 'telegram', v_link > 0, 'untracked_events', v_tasks));
  return jsonb_build_object('places', v_places, 'trips', v_trips, 'telegram_unlinked', v_link > 0,
                            'untracked_events', v_tasks);
end $$;

create or replace function public.erase_user_data(p_user_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  alter table session_events disable trigger trg_events_append_only;
  alter table audit_log      disable trigger trg_audit_append_only;
  delete from session_events      where user_id = p_user_id;
  delete from audit_log           where user_id = p_user_id;
  delete from session_summaries   where user_id = p_user_id;
  delete from memory_candidates   where user_id = p_user_id;
  delete from travel_alerts       where user_id = p_user_id;
  delete from tasks               where user_id = p_user_id;
  delete from travel_notices      where user_id = p_user_id;
  delete from goals               where user_id = p_user_id;
  delete from action_executions   where user_id = p_user_id;
  delete from consent_requests    where user_id = p_user_id;
  delete from chat_conversations  where user_id = p_user_id;
  delete from kifaa_chat_access   where user_id = p_user_id;
  delete from sessions            where user_id = p_user_id;
  delete from user_preferences    where user_id = p_user_id;
  delete from user_vaults         where user_id = p_user_id;
  delete from user_places         where user_id = p_user_id;
  delete from telegram_links      where user_id = p_user_id;
  delete from telegram_link_codes where user_id = p_user_id;
  delete from profiles            where user_id = p_user_id;
  alter table session_events enable trigger trg_events_append_only;
  alter table audit_log      enable trigger trg_audit_append_only;
end $function$;

-- ---------------------------------------------------------------- grants and schedule
revoke all on function public.kifaa_tasks_travel_stop() from public, anon, authenticated;
revoke all on function public.kifaa_telegram_links_clear_disconnected() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_telegram_gone(bigint) from public, anon, authenticated;
revoke all on function public.kifaa_watcher_due_rows() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_notice_rows() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_due() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_tick() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_notice_done(bigint, boolean) from public, anon, authenticated;
revoke all on function public.kifaa_watcher_send_failed(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_travel_retention() from public, anon, authenticated;
revoke all on function public.unlink_telegram() from public, anon;
revoke all on function public.kifaa_unlink_telegram_chat(bigint) from public, anon, authenticated;
revoke all on function public.get_travel_settings() from public, anon;
revoke all on function public.delete_travel_data() from public, anon;
grant execute on function public.kifaa_watcher_telegram_gone(bigint) to service_role;
grant execute on function public.kifaa_watcher_due_rows() to service_role;
grant execute on function public.kifaa_watcher_notice_rows() to service_role;
grant execute on function public.kifaa_watcher_due() to service_role;
grant execute on function public.kifaa_watcher_notice_done(bigint, boolean) to service_role;
grant execute on function public.kifaa_watcher_send_failed(uuid) to service_role;
grant execute on function public.kifaa_unlink_telegram_chat(bigint) to service_role;
grant execute on function public.unlink_telegram() to authenticated;
grant execute on function public.get_travel_settings() to authenticated;
grant execute on function public.delete_travel_data() to authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'kifaa-travel-retention';
select cron.schedule('kifaa-travel-retention', '17 3 * * *', 'select public.kifaa_travel_retention()');
