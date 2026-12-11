-- Traffic tracking: per-event opt-in, a per-user default, an earlier first check for long trips,
-- and delay states. See the spec "KIFAA traffic tracking for scheduled events".
--
-- 1. tasks.track_traffic (default off): the watcher only tracks events the user said yes to.
--    user_preferences.traffic_default: 'ask' (default), 'always' (new events with a time and place are
--    tracked without asking), 'never' (KIFAA does not offer).
-- 2. tasks.typical_duration_s: traffic-free trip time, looked up once by the watcher up to 6 hours ahead.
--    The first check then runs max(60 min, typical + 10 min buffer + 30 min) before the start, capped at 4 h.
-- 3. travel_alerts gains the state at the last message (on_time / tight / late), the delay then, and flags
--    for the leave-now nudge and the back-on-time message. Tracking runs until the start, or 15 minutes after
--    leave-by.
-- Existing users with Telegram linked keep getting alerts: they start on 'always', and their future events
-- with a time and place are opted in.

-- ---------------------------------------------------------------- columns
alter table public.tasks add column if not exists track_traffic boolean not null default false;
alter table public.tasks add column if not exists typical_duration_s integer
  check (typical_duration_s is null or typical_duration_s between 0 and 86400);
alter table public.tasks add column if not exists typical_checked_at timestamptz;

alter table public.user_preferences add column if not exists traffic_default text not null default 'ask'
  check (traffic_default in ('ask', 'always', 'never'));

alter table public.travel_alerts add column if not exists notified_state text
  check (notified_state is null or notified_state in ('on_time', 'tight', 'late'));
alter table public.travel_alerts add column if not exists notified_delay_s integer;
alter table public.travel_alerts add column if not exists nudge_sent boolean not null default false;
alter table public.travel_alerts add column if not exists good_sent boolean not null default false;
alter table public.travel_alerts add column if not exists alerts_sent integer not null default 0;
alter table public.travel_alerts add column if not exists last_message_at timestamptz;

-- A changed place or start point makes the typical trip time stale.
create or replace function public.kifaa_tasks_reset_typical()
returns trigger language plpgsql set search_path = '' as $$
begin
  if new.location is distinct from old.location or new.start_from is distinct from old.start_from then
    new.typical_duration_s := null;
    new.typical_checked_at := null;
  end if;
  return new;
end $$;
drop trigger if exists trg_tasks_reset_typical on public.tasks;
create trigger trg_tasks_reset_typical before update on public.tasks
  for each row execute function public.kifaa_tasks_reset_typical();

-- ---------------------------------------------------------------- existing users
insert into public.user_preferences (user_id, traffic_default)
select l.user_id, 'always' from public.telegram_links l
on conflict (user_id) do update set traffic_default = 'always';

update public.tasks t set track_traffic = true
 where exists (select 1 from public.telegram_links l where l.user_id = t.user_id)
   and t.due_at > now() and t.location is not null and btrim(t.location) <> ''
   and t.status in ('todo', 'doing');

-- ---------------------------------------------------------------- agent tools
drop function if exists public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text);
create or replace function public.gw_upsert_task(
  p_token text, p_title text, p_goal_id uuid default null, p_status text default null,
  p_priority smallint default null, p_due timestamptz default null, p_location text default null,
  p_task_id uuid default null, p_start_from text default null, p_track_traffic boolean default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s     public.sessions := public.kifaa_resolve_session(p_token);
  v_id  uuid;
  v_def text;
  v_trk boolean;
begin
  if p_start_from is not null and p_start_from not in ('home', 'work') then
    raise exception 'start_from must be home or work' using errcode = '22023';
  end if;
  select traffic_default into v_def from public.user_preferences where user_id = s.user_id;
  if p_task_id is null then
    -- With 'always', an event with a time and a place is tracked even if the agent did not say so.
    v_trk := coalesce(p_track_traffic,
                      coalesce(v_def, 'ask') = 'always' and p_due is not null
                      and nullif(btrim(coalesce(p_location, '')), '') is not null);
    insert into public.tasks (user_id, goal_id, title, status, priority, due_at, location, start_from, track_traffic)
    values (s.user_id, p_goal_id, p_title, coalesce(p_status, 'todo'), coalesce(p_priority, 3), p_due, p_location,
            p_start_from, v_trk)
    returning id, track_traffic into v_id, v_trk;
  else
    update public.tasks
       set goal_id = p_goal_id, title = p_title, status = coalesce(p_status, status),
           priority = coalesce(p_priority, priority), due_at = p_due, location = p_location,
           start_from = p_start_from, track_traffic = coalesce(p_track_traffic, track_traffic)
     where id = p_task_id and user_id = s.user_id
    returning id, track_traffic into v_id, v_trk;
    if v_id is null then
      raise exception 'task not found' using errcode = 'P0002';
    end if;
  end if;
  perform public.kifaa_audit(s.user_id, s.id, 'upsert_task', 'ok',
                             jsonb_build_object('task_id', v_id, 'track_traffic', v_trk));
  return jsonb_build_object('task_id', v_id, 'track_traffic', v_trk);
end $$;
revoke all on function public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text, boolean)
  from public, anon, authenticated;
grant execute on function public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text, boolean)
  to service_role;

create or replace function public.gw_set_traffic_default(p_token text, p_value text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  if p_value not in ('ask', 'always', 'never') then
    raise exception 'value must be ask, always or never' using errcode = '22023';
  end if;
  insert into public.user_preferences (user_id, traffic_default) values (s.user_id, p_value)
  on conflict (user_id) do update set traffic_default = excluded.traffic_default, updated_at = now();
  perform public.kifaa_audit(s.user_id, s.id, 'set_traffic_default', 'ok', jsonb_build_object('value', p_value));
  return jsonb_build_object('traffic_default', p_value);
end $$;
revoke all on function public.gw_set_traffic_default(text, text) from public, anon, authenticated;
grant execute on function public.gw_set_traffic_default(text, text) to service_role;

create or replace function public.gw_get_travel_status(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return jsonb_build_object(
    'telegram_alerts_available', exists (select 1 from public.kifaa_settings where key = 'telegram_bot_username'),
    'telegram_linked',           exists (select 1 from public.telegram_links where user_id = s.user_id),
    'home_address_saved',        exists (select 1 from public.user_places where user_id = s.user_id and label = 'home'),
    'work_address_saved',        exists (select 1 from public.user_places where user_id = s.user_id and label = 'work'),
    'traffic_default',           coalesce((select traffic_default from public.user_preferences
                                           where user_id = s.user_id), 'ask'));
end $$;

create or replace function public.gw_list_tasks(p_token text, p_status text default null,
  p_from timestamptz default null, p_to timestamptz default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'status', t.status,
                                        'priority', t.priority, 'due_at', t.due_at, 'location', t.location,
                                        'start_from', t.start_from, 'track_traffic', t.track_traffic,
                                        'goal_id', t.goal_id) order by t.due_at nulls last)
      from (select * from public.tasks
             where user_id = s.user_id and (p_status is null or status = p_status)
               and (p_from is null or due_at >= p_from) and (p_to is null or due_at < p_to)
             order by due_at nulls last limit 100) t), '[]'::jsonb);
end $$;

-- A new home or work address makes typical trip times from it stale.
create or replace function public.set_place(p_label text, p_address text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid();
  v_addr text := nullif(btrim(coalesce(p_address, '')), '');
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_label not in ('home', 'work') then raise exception 'label must be home or work' using errcode = '22023'; end if;
  if v_addr is null then
    delete from public.user_places where user_id = v_user and label = p_label;
  else
    if char_length(v_addr) > 300 then raise exception 'address is too long' using errcode = '22023'; end if;
    insert into public.user_places (user_id, label, address) values (v_user, p_label, v_addr)
    on conflict (user_id, label) do update set address = excluded.address, updated_at = now();
  end if;
  update public.tasks set typical_duration_s = null, typical_checked_at = null
   where user_id = v_user and coalesce(start_from, 'home') = p_label and typical_checked_at is not null;
  perform public.kifaa_audit(v_user, null, 'set_place', 'ok', jsonb_build_object('label', p_label, 'cleared', v_addr is null));
  return jsonb_build_object('label', p_label, 'saved', v_addr is not null);
end $$;

-- ---------------------------------------------------------------- watcher: what to check
-- Window before the start: max(1 h, typical + 10 min buffer + 30 min), at most 4 h.
create or replace function public.kifaa_watch_window(p_typical_s integer)
returns interval language sql immutable set search_path = '' as $$
  select make_interval(secs => least(14400, greatest(3600, coalesce(p_typical_s, 0) + 600 + 1800)));
$$;

drop function if exists public.kifaa_watcher_due();
drop function if exists public.kifaa_watcher_due_rows();
create function public.kifaa_watcher_due_rows()
returns table (
  task_id uuid, title text, due_at timestamptz, destination text, start_from text, origin_address text,
  chat_id bigint, timezone text, language text, alert_status text, notified_duration_s integer,
  leave_by timestamptz, messages_sent integer, errors integer,
  notified_state text, notified_delay_s integer, nudge_sent boolean, good_sent boolean,
  alerts_sent integer, last_message_at timestamptz)
language sql stable security definer set search_path = '' as $$
  select t.id, t.title, t.due_at, t.location, coalesce(t.start_from, 'home'), p.address,
         l.chat_id, coalesce(pr.timezone, 'Asia/Dubai'), coalesce(pr.language, 'en'),
         case when a.task_id is null or a.due_at <> t.due_at or a.destination <> t.location
                   or a.start_from is distinct from coalesce(t.start_from, 'home') then null
              else a.status end,
         a.notified_duration_s, a.leave_by, a.messages_sent, a.errors,
         a.notified_state, a.notified_delay_s, coalesce(a.nudge_sent, false), coalesce(a.good_sent, false),
         coalesce(a.alerts_sent, 0), a.last_message_at
    from public.tasks t
    join public.telegram_links l on l.user_id = t.user_id
    left join public.user_places p on p.user_id = t.user_id and p.label = coalesce(t.start_from, 'home')
    left join public.profiles pr on pr.user_id = t.user_id
    left join public.travel_alerts a on a.task_id = t.id
   where t.track_traffic
     and t.status in ('todo', 'doing')
     and t.location is not null and btrim(t.location) <> ''
     and t.due_at > now() and t.due_at <= now() + public.kifaa_watch_window(t.typical_duration_s)
     and (a.task_id is null
          or a.due_at <> t.due_at or a.destination <> t.location
          or a.start_from is distinct from coalesce(t.start_from, 'home')
          or (a.status = 'watching' and coalesce(a.next_check_at, now()) <= now()
              and now() < coalesce(a.leave_by, t.due_at) + interval '15 minutes'))
   order by t.due_at
   limit 50;
$$;

-- Tracked events up to 6 hours ahead whose traffic-free trip time is unknown (one lookup each,
-- retried at most every 15 minutes).
create function public.kifaa_watcher_estimate_rows()
returns table (task_id uuid, destination text, origin_address text, language text)
language sql stable security definer set search_path = '' as $$
  select t.id, t.location, p.address, coalesce(pr.language, 'en')
    from public.tasks t
    join public.telegram_links l on l.user_id = t.user_id
    join public.user_places p on p.user_id = t.user_id and p.label = coalesce(t.start_from, 'home')
    left join public.profiles pr on pr.user_id = t.user_id
   where t.track_traffic and t.typical_duration_s is null
     and t.status in ('todo', 'doing')
     and t.location is not null and btrim(t.location) <> ''
     and t.due_at > now() + interval '1 hour' and t.due_at <= now() + interval '6 hours'
     and (t.typical_checked_at is null or t.typical_checked_at < now() - interval '15 minutes')
   order by t.due_at
   limit 20;
$$;

create function public.kifaa_watcher_due()
returns jsonb language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'due',      coalesce((select jsonb_agg(to_jsonb(r)) from public.kifaa_watcher_due_rows() r), '[]'::jsonb),
    'estimate', coalesce((select jsonb_agg(to_jsonb(e)) from public.kifaa_watcher_estimate_rows() e), '[]'::jsonb));
$$;

create or replace function public.kifaa_watcher_tick()
returns void language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.kifaa_watcher_due_rows())
     or exists (select 1 from public.kifaa_watcher_estimate_rows()) then
    perform public.kifaa_watcher_call('{"action": "tick"}'::jsonb);
  end if;
end $$;

create or replace function public.kifaa_watcher_set_typical(p_task_id uuid, p_typical_s integer)
returns void language sql security definer set search_path = '' as $$
  update public.tasks set typical_duration_s = p_typical_s, typical_checked_at = now() where id = p_task_id;
$$;

-- ---------------------------------------------------------------- watcher: what happened
drop function if exists public.kifaa_watcher_record(uuid, text, integer, timestamptz, timestamptz, boolean, boolean, boolean);
create function public.kifaa_watcher_record(
  p_task_id uuid, p_status text, p_notified_duration_s integer default null, p_leave_by timestamptz default null,
  p_next_check_at timestamptz default null, p_message_kind text default null, p_error boolean default false,
  p_reset boolean default false, p_state text default null, p_delay_s integer default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  t      public.tasks;
  v_sent boolean := p_message_kind is not null;
  v_alert boolean := coalesce(p_message_kind in ('worse', 'late'), false);
begin
  if p_message_kind is not null
     and p_message_kind not in ('plan', 'nudge', 'worse', 'late', 'good', 'no_origin', 'failed') then
    raise exception 'unknown message kind' using errcode = '22023';
  end if;
  select * into t from public.tasks where id = p_task_id;
  if not found then return; end if;
  insert into public.travel_alerts as a (task_id, user_id, due_at, destination, start_from, status,
         notified_duration_s, leave_by, last_checked_at, next_check_at, messages_sent, errors,
         notified_state, notified_delay_s, nudge_sent, good_sent, alerts_sent, last_message_at)
  values (t.id, t.user_id, t.due_at, t.location, coalesce(t.start_from, 'home'), p_status,
          p_notified_duration_s, p_leave_by, now(), p_next_check_at,
          case when v_sent then 1 else 0 end, case when p_error then 1 else 0 end,
          case when v_sent then p_state end, case when v_sent then p_delay_s end,
          coalesce(p_message_kind = 'nudge' or (p_message_kind = 'plan' and p_state in ('tight', 'late')), false),
          coalesce(p_message_kind = 'good', false), case when v_alert then 1 else 0 end,
          case when v_sent then now() end)
  on conflict (task_id) do update set
    due_at = excluded.due_at, destination = excluded.destination, start_from = excluded.start_from,
    status = excluded.status,
    notified_duration_s = coalesce(excluded.notified_duration_s, case when p_reset then null else a.notified_duration_s end),
    leave_by = coalesce(excluded.leave_by, case when p_reset then null else a.leave_by end),
    last_checked_at = now(), next_check_at = excluded.next_check_at,
    messages_sent = case when p_reset then 0 else a.messages_sent end + excluded.messages_sent,
    errors = case when p_reset then 0 else a.errors end + excluded.errors,
    notified_state = case when v_sent then p_state when p_reset then null else a.notified_state end,
    notified_delay_s = case when v_sent then p_delay_s when p_reset then null else a.notified_delay_s end,
    nudge_sent = (not p_reset and a.nudge_sent) or excluded.nudge_sent,
    good_sent = (not p_reset and a.good_sent) or excluded.good_sent,
    alerts_sent = case when p_reset then 0 else a.alerts_sent end + excluded.alerts_sent,
    last_message_at = case when v_sent then now() when p_reset then null else a.last_message_at end,
    updated_at = now();
  if v_sent then
    perform public.kifaa_audit(t.user_id, null, 'travel_alert', coalesce(p_message_kind, p_status),
                               jsonb_build_object('task_id', t.id, 'duration_s', p_notified_duration_s,
                                                  'state', p_state));
  end if;
end $$;

revoke all on function public.kifaa_watcher_due_rows() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_estimate_rows() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_due() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_tick() from public, anon, authenticated;
revoke all on function public.kifaa_watcher_set_typical(uuid, integer) from public, anon, authenticated;
revoke all on function public.kifaa_watcher_record(uuid, text, integer, timestamptz, timestamptz, text, boolean, boolean, text, integer)
  from public, anon, authenticated;
revoke all on function public.kifaa_watch_window(integer) from public, anon;
grant execute on function public.kifaa_watcher_due_rows() to service_role;
grant execute on function public.kifaa_watcher_estimate_rows() to service_role;
grant execute on function public.kifaa_watcher_due() to service_role;
grant execute on function public.kifaa_watcher_set_typical(uuid, integer) to service_role;
grant execute on function public.kifaa_watcher_record(uuid, text, integer, timestamptz, timestamptz, text, boolean, boolean, text, integer)
  to service_role;
