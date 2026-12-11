-- KIFAA morning brief: an opt-in daily Telegram message with today's events and tasks, leave-by
-- estimates, clashes and one suggestion. The brief text is never stored; only when it was sent.
--
--  brief_settings        one row per user who opened the setting; RLS on, no direct grants.
--  get/set_brief_settings, request_brief_now   page functions (auth.uid()).
--  kifaa_brief_due()     service role: claims due users (scheduled or "send now") with what the brief needs.
--  kifaa_brief_done()    service role: records the outcome, retries a failed scheduled brief twice.
--  kifaa_brief_tick()    pg_cron every minute: calls the kifaa-brief function only when someone is due.

create table if not exists public.brief_settings (
  user_id         uuid primary key references auth.users (id) on delete cascade,
  enabled         boolean not null default false,
  send_at         time not null default '07:00'
                  check (send_at between '04:00' and '12:00' and extract(minute from send_at)::int % 15 = 0
                         and extract(second from send_at) = 0),
  last_sent_on    date,          -- the user's local date of the last scheduled brief (sent, or given up)
  last_status     text check (last_status in ('sent', 'failed')),
  last_sent_at    timestamptz,
  attempts        smallint not null default 0,
  next_try_at     timestamptz,
  now_requested_at timestamptz,  -- "Send one now" from the page
  manual_count_on date,
  manual_count    smallint not null default 0,
  claimed_at      timestamptz,   -- set while the function works on it, so two ticks never send twice
  updated_at      timestamptz not null default now()
);
alter table public.brief_settings enable row level security;
revoke all on public.brief_settings from public, anon, authenticated;

-- ------------------------------------------------------------------ page functions
create or replace function public.get_brief_settings()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := auth.uid(); s public.brief_settings; v_tz text;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  select * into s from public.brief_settings where user_id = v_user;
  select coalesce(timezone, 'Asia/Dubai') into v_tz from public.profiles where user_id = v_user;
  return jsonb_build_object(
    'enabled', coalesce(s.enabled, false),
    'send_at', to_char(coalesce(s.send_at, '07:00'::time), 'HH24:MI'),
    'timezone', coalesce(v_tz, 'Asia/Dubai'),
    'last_sent_at', s.last_sent_at,
    'last_status', s.last_status,
    'pending_now', s.now_requested_at is not null,
    'telegram_linked', exists (select 1 from public.telegram_links where user_id = v_user),
    'calendar_connected', exists (select 1 from public.calendar_connections where user_id = v_user and status = 'active'),
    'home_saved', exists (select 1 from public.user_places where user_id = v_user and label = 'home'));
end $$;

create or replace function public.set_brief_settings(p_enabled boolean, p_send_at text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid(); v_time time;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_enabled is null then raise exception 'enabled is required' using errcode = '22023'; end if;
  if p_send_at is null or p_send_at !~ '^([01][0-9]|2[0-3]):[0-5][0-9]$' then
    raise exception 'send_at must be HH:MM' using errcode = '22023';
  end if;
  v_time := p_send_at::time;
  if v_time < '04:00' or v_time > '12:00' or extract(minute from v_time)::int % 15 <> 0 then
    raise exception 'send_at must be between 04:00 and 12:00, in 15-minute steps' using errcode = '22023';
  end if;
  insert into public.brief_settings (user_id, enabled, send_at)
  values (v_user, p_enabled, v_time)
  on conflict (user_id) do update
    set enabled = excluded.enabled, send_at = excluded.send_at,
        attempts = 0, next_try_at = null, updated_at = now();
  perform public.kifaa_audit(v_user, null, 'set_brief_settings', 'ok',
    jsonb_build_object('enabled', p_enabled), null);
  return public.get_brief_settings();
end $$;

-- "Send one now": at most 3 a day, and Telegram must be linked.
create or replace function public.request_brief_now()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid(); s public.brief_settings; v_today date;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if not exists (select 1 from public.telegram_links where user_id = v_user) then
    return jsonb_build_object('outcome', 'no_telegram');
  end if;
  select (now() at time zone coalesce((select timezone from public.profiles where user_id = v_user), 'Asia/Dubai'))::date
    into v_today;
  insert into public.brief_settings (user_id) values (v_user) on conflict (user_id) do nothing;
  select * into s from public.brief_settings where user_id = v_user for update;
  if s.now_requested_at is not null then return jsonb_build_object('outcome', 'already_pending'); end if;
  if s.manual_count_on = v_today and s.manual_count >= 3 then
    return jsonb_build_object('outcome', 'daily_limit');
  end if;
  update public.brief_settings
     set now_requested_at = now(),
         manual_count = case when manual_count_on = v_today then manual_count + 1 else 1 end,
         manual_count_on = v_today, updated_at = now()
   where user_id = v_user;
  perform public.kifaa_audit(v_user, null, 'request_brief_now', 'ok', '{}'::jsonb, null);
  return jsonb_build_object('outcome', 'queued');
end $$;

revoke all on function public.get_brief_settings() from public, anon;
revoke all on function public.set_brief_settings(boolean, text) from public, anon;
revoke all on function public.request_brief_now() from public, anon;
grant execute on function public.get_brief_settings() to authenticated;
grant execute on function public.set_brief_settings(boolean, text) to authenticated;
grant execute on function public.request_brief_now() to authenticated;

-- ------------------------------------------------------------------ scheduler side (service role only)
-- Who is due: a manual request, or the scheduled time has passed today (local), within 3 hours,
-- not yet sent or given up today, and any retry wait is over. Telegram must be linked.
create or replace function public.kifaa_brief_due_rows()
returns table (user_id uuid, manual boolean, local_date date)
language sql stable security definer set search_path = '' as $$
  select b.user_id,
         b.now_requested_at is not null as manual,
         (now() at time zone coalesce(p.timezone, 'Asia/Dubai'))::date as local_date
    from public.brief_settings b
    join public.telegram_links t on t.user_id = b.user_id
    left join public.profiles p on p.user_id = b.user_id
   where (b.claimed_at is null or b.claimed_at < now() - interval '5 minutes')
     and (
       b.now_requested_at is not null
       or (b.enabled
           and (now() at time zone coalesce(p.timezone, 'Asia/Dubai'))::time >= b.send_at
           and (now() at time zone coalesce(p.timezone, 'Asia/Dubai'))::time < b.send_at + interval '3 hours'
           and (b.last_sent_on is null or b.last_sent_on < (now() at time zone coalesce(p.timezone, 'Asia/Dubai'))::date)
           and (b.next_try_at is null or b.next_try_at <= now()))
     )
   limit 25;
$$;

-- Claims the due users and returns what each brief needs. Addresses go only to the function
-- (for Google Routes); tasks are today's timed ones plus the top open undated ones.
create or replace function public.kifaa_brief_due()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with due as (select * from public.kifaa_brief_due_rows()),
  claimed as (
    update public.brief_settings b set claimed_at = now()
      from due where b.user_id = due.user_id
    returning b.user_id, due.manual, due.local_date)
  select coalesce(jsonb_agg(jsonb_build_object(
      'user_id', c.user_id,
      'manual', c.manual,
      'local_date', c.local_date,
      'chat_id', t.chat_id,
      'timezone', coalesce(p.timezone, 'Asia/Dubai'),
      'language', case when p.language = 'ar' then 'ar' else 'en' end,
      'name', nullif(split_part(coalesce(p.display_name, ''), ' ', 1), ''),
      'home', (select address from public.user_places where user_id = c.user_id and label = 'home'),
      'work', (select address from public.user_places where user_id = c.user_id and label = 'work'),
      'calendar', exists (select 1 from public.calendar_connections cc where cc.user_id = c.user_id and cc.status = 'active'),
      'tasks', coalesce((
        select jsonb_agg(jsonb_build_object('title', k.title, 'due_at', k.due_at, 'location', k.location,
                                            'start_from', coalesce(k.start_from, 'home'), 'tracked', k.track_traffic)
                         order by k.due_at)
          from public.tasks k
         where k.user_id = c.user_id and k.status in ('todo', 'doing') and k.due_at is not null
           and (k.due_at at time zone coalesce(p.timezone, 'Asia/Dubai'))::date = c.local_date), '[]'::jsonb),
      'open_undated', (select count(*) from public.tasks k where k.user_id = c.user_id
                         and k.status in ('todo', 'doing') and k.due_at is null),
      'top_undated', coalesce((
        select jsonb_agg(x.title) from (
          select k.title from public.tasks k where k.user_id = c.user_id and k.status in ('todo', 'doing')
             and k.due_at is null order by k.priority nulls last, k.created_at limit 2) x), '[]'::jsonb)
    )), '[]'::jsonb) into v
    from claimed c
    join public.telegram_links t on t.user_id = c.user_id
    left join public.profiles p on p.user_id = c.user_id;
  return v;
end $$;

-- Outcome of one brief. p_status: sent | failed | gone. Counts only go to the audit log.
create or replace function public.kifaa_brief_done(p_user uuid, p_manual boolean, p_local_date date,
                                                   p_status text, p_counts jsonb default '{}'::jsonb)
returns void language plpgsql security definer set search_path = '' as $$
declare s public.brief_settings;
begin
  if p_status not in ('sent', 'failed', 'gone') then raise exception 'bad status' using errcode = '22023'; end if;
  select * into s from public.brief_settings where user_id = p_user for update;
  if not found then return; end if;
  if p_manual then
    update public.brief_settings
       set now_requested_at = null, claimed_at = null, updated_at = now(),
           last_status = case when p_status = 'sent' then 'sent' else 'failed' end,
           last_sent_at = case when p_status = 'sent' then now() else last_sent_at end
     where user_id = p_user;
  elsif p_status = 'sent' then
    update public.brief_settings
       set last_sent_on = p_local_date, last_status = 'sent', last_sent_at = now(),
           attempts = 0, next_try_at = null, claimed_at = null, updated_at = now()
     where user_id = p_user;
  elsif p_status = 'gone' or s.attempts >= 2 then
    -- Telegram unlinked, or the third failure today: give up until tomorrow.
    update public.brief_settings
       set last_sent_on = p_local_date, last_status = 'failed', attempts = 0, next_try_at = null,
           claimed_at = null, updated_at = now()
     where user_id = p_user;
  else
    update public.brief_settings
       set attempts = s.attempts + 1, next_try_at = now() + (interval '5 minutes' * power(2, s.attempts)),
           claimed_at = null, updated_at = now()
     where user_id = p_user;
  end if;
  perform public.kifaa_audit(p_user, null, 'morning_brief', p_status,
    jsonb_build_object('manual', p_manual) || coalesce(p_counts, '{}'::jsonb), null);
end $$;

revoke all on function public.kifaa_brief_due_rows() from public, anon, authenticated;
revoke all on function public.kifaa_brief_due() from public, anon, authenticated;
revoke all on function public.kifaa_brief_done(uuid, boolean, date, text, jsonb) from public, anon, authenticated;
grant execute on function public.kifaa_brief_due() to service_role;
grant execute on function public.kifaa_brief_done(uuid, boolean, date, text, jsonb) to service_role;

-- ------------------------------------------------------------------ cron
create or replace function public.kifaa_brief_call(p_body jsonb)
returns bigint language sql security definer set search_path = '' as $$
  select net.http_post(
    url := 'https://xbcaspaikjeovemvnhgm.supabase.co/functions/v1/kifaa-brief',
    body := p_body,
    headers := jsonb_build_object('Content-Type', 'application/json',
      'x-kifaa-cron', (select decrypted_secret from vault.decrypted_secrets where name = 'kifaa_watcher_secret')),
    timeout_milliseconds := 60000);
$$;
revoke all on function public.kifaa_brief_call(jsonb) from public, anon, authenticated;

create or replace function public.kifaa_brief_tick()
returns void language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.kifaa_brief_due_rows()) then
    perform public.kifaa_brief_call('{"action": "tick"}'::jsonb);
  end if;
end $$;
revoke all on function public.kifaa_brief_tick() from public, anon, authenticated;

select cron.unschedule('kifaa-morning-brief') where exists (select 1 from cron.job where jobname = 'kifaa-morning-brief');
select cron.schedule('kifaa-morning-brief', '* * * * *', 'select public.kifaa_brief_tick()');

-- ------------------------------------------------------------------ erase
create or replace function public.erase_user_data(p_user_id uuid)
returns void language plpgsql security definer set search_path = 'public' as $function$
begin
  alter table session_events disable trigger trg_events_append_only;
  alter table audit_log      disable trigger trg_audit_append_only;
  delete from session_events        where user_id = p_user_id;
  delete from audit_log             where user_id = p_user_id;
  delete from session_summaries     where user_id = p_user_id;
  delete from memory_candidates     where user_id = p_user_id;
  delete from travel_alerts         where user_id = p_user_id;
  delete from tasks                 where user_id = p_user_id;
  delete from travel_notices        where user_id = p_user_id;
  delete from compare_searches      where user_id = p_user_id;
  delete from listing_events        where user_id = p_user_id;
  delete from comparison_sets       where user_id = p_user_id;
  delete from goals                 where user_id = p_user_id;
  delete from action_executions     where user_id = p_user_id;
  delete from consent_requests      where user_id = p_user_id;
  delete from chat_conversations    where user_id = p_user_id;
  delete from kifaa_chat_access     where user_id = p_user_id;
  delete from calendar_oauth_states where user_id = p_user_id;
  delete from calendar_connections  where user_id = p_user_id;
  delete from brief_settings        where user_id = p_user_id;
  delete from sessions              where user_id = p_user_id;
  delete from user_preferences      where user_id = p_user_id;
  delete from user_vaults           where user_id = p_user_id;
  delete from user_places           where user_id = p_user_id;
  delete from telegram_links        where user_id = p_user_id;
  delete from telegram_link_codes   where user_id = p_user_id;
  delete from profiles              where user_id = p_user_id;
  alter table session_events enable trigger trg_events_append_only;
  alter table audit_log      enable trigger trg_audit_append_only;
end $function$;
