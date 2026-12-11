-- KIFAA judge test account: one shared account for championship judges,
-- with labelled sample data that resets every night and on request.
-- The account keeps its Google Calendar and Telegram connections across resets.

create table if not exists public.kifaa_demo_accounts (
  user_id       uuid primary key references auth.users(id) on delete cascade,
  added_by      uuid references auth.users(id) on delete set null,
  added_at      timestamptz not null default now(),
  last_reset_at timestamptz
);
alter table public.kifaa_demo_accounts enable row level security;
revoke all on public.kifaa_demo_accounts from anon, authenticated;

create or replace function public.kifaa_is_demo(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.kifaa_demo_accounts where user_id = p_user);
$$;
revoke all on function public.kifaa_is_demo(uuid) from public, anon, authenticated;

-- Wipe the account's activity and put the sample data back. Internal only.
create or replace function public.kifaa_demo_seed(p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  today date := (now() at time zone 'Asia/Dubai')::date;
  g uuid;
begin
  if not public.kifaa_is_demo(p_user) then
    raise exception 'not a demo account' using errcode = '42501';
  end if;

  -- Close open agent sessions so old tokens stop working.
  update public.sessions set status = 'closed', ended_at = coalesce(ended_at, now()), revoked_at = coalesce(revoked_at, now())
   where user_id = p_user and status = 'active';

  -- Activity from previous judges. Alerts go first so deleting tasks sends no
  -- "stopped tracking" messages. The audit log is kept.
  delete from public.travel_alerts      where user_id = p_user;
  delete from public.tasks              where user_id = p_user;
  delete from public.travel_notices     where user_id = p_user;
  delete from public.goals              where user_id = p_user;
  delete from public.session_summaries  where user_id = p_user;
  delete from public.memory_candidates  where user_id = p_user;
  delete from public.compare_searches   where user_id = p_user;
  delete from public.listing_events     where user_id = p_user;
  delete from public.comparison_sets    where user_id = p_user;
  delete from public.action_executions  where user_id = p_user;
  delete from public.consent_requests   where user_id = p_user;
  delete from public.reply_feedback     where user_id = p_user;
  delete from public.chat_conversations where user_id = p_user;

  -- Profile, places and preferences.
  insert into public.profiles (user_id, display_name, language, timezone)
  values (p_user, 'Judge (sample data)', 'en', 'Asia/Dubai')
  on conflict (user_id) do update
    set display_name = excluded.display_name, timezone = excluded.timezone;

  delete from public.user_places where user_id = p_user;
  insert into public.user_places (user_id, label, address) values
    (p_user, 'home', 'Dubai Internet City, Dubai'),
    (p_user, 'work', 'Dubai International Financial Centre, Dubai');

  -- Sample goal and tasks. Calendar events live in the demo Google Calendar.
  insert into public.goals (user_id, title, status, confirmed_by_user, user_wording, target_date)
  values (p_user, 'Run a 10K', 'active', true, 'I want to run a 10K by March.', make_date(extract(year from today)::int + case when extract(month from today) >= 3 then 1 else 0 end, 3, 31))
  returning id into g;

  insert into public.tasks (user_id, goal_id, title, status, priority, due_at, location, start_from, track_traffic) values
    (p_user, g,    'Evening run',              'todo', 3, (today + time '18:30') at time zone 'Asia/Dubai', 'Kite Beach, Dubai', 'work', false),
    (p_user, null, 'Dentist appointment',      'todo', 2, (today + 1 + time '16:00') at time zone 'Asia/Dubai', 'Dubai Healthcare City, Dubai', 'work', false),
    (p_user, null, 'Renew car registration',   'todo', 2, null, null, null, false),
    (p_user, null, 'Buy a birthday gift for Sara', 'todo', 3, null, null, null, false),
    (p_user, null, 'Send the quarterly report','todo', 1, (today + time '17:00') at time zone 'Asia/Dubai', null, null, false);

  update public.kifaa_demo_accounts set last_reset_at = now() where user_id = p_user;
  perform public.kifaa_audit(p_user, null, 'demo_reset', 'ok', '{}'::jsonb, null);
end $$;
revoke all on function public.kifaa_demo_seed(uuid) from public, anon, authenticated;

-- Page: is this the judge account?
create or replace function public.get_demo_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare r record;
begin
  if auth.uid() is null then raise exception 'not signed in' using errcode = '42501'; end if;
  select last_reset_at into r from public.kifaa_demo_accounts where user_id = auth.uid();
  if not found then return jsonb_build_object('is_demo', false); end if;
  return jsonb_build_object('is_demo', true, 'last_reset_at', r.last_reset_at);
end $$;
revoke all on function public.get_demo_status() from public, anon;
grant execute on function public.get_demo_status() to authenticated;

-- Page: a judge resets the sample data (at most once a minute).
create or replace function public.demo_reset()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare last timestamptz;
begin
  if auth.uid() is null then raise exception 'not signed in' using errcode = '42501'; end if;
  select last_reset_at into last from public.kifaa_demo_accounts where user_id = auth.uid() for update;
  if not found then raise exception 'not a demo account' using errcode = '42501'; end if;
  if last is not null and last > now() - interval '1 minute' then
    return jsonb_build_object('ok', false, 'reason', 'too_soon');
  end if;
  perform public.kifaa_demo_seed(auth.uid());
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.demo_reset() from public, anon;
grant execute on function public.demo_reset() to authenticated;

-- Admin: make an account the judge account (or stop). Taking it out of the
-- pilot keeps judges' use out of the pilot numbers.
create or replace function public.admin_demo_set(p_user uuid, p_on boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if not public.kifaa_is_admin(auth.uid()) then raise exception 'not an admin' using errcode = '42501'; end if;
  if p_user is null or not exists (select 1 from auth.users where id = p_user) then
    raise exception 'no such user' using errcode = '22023';
  end if;
  if public.kifaa_is_admin(p_user) then
    raise exception 'an admin account cannot be the judge account' using errcode = '22023';
  end if;
  if p_on then
    insert into public.kifaa_demo_accounts (user_id, added_by) values (p_user, auth.uid())
    on conflict (user_id) do nothing;
    delete from public.pilot_participants where user_id = p_user;
    insert into public.kifaa_chat_access (user_id, daily_limit) values (p_user, 15)
    on conflict (user_id) do update set daily_limit = 15;
    perform public.kifaa_demo_seed(p_user);
  else
    delete from public.kifaa_demo_accounts where user_id = p_user;
  end if;
  perform public.kifaa_audit(auth.uid(), null, 'demo_set', 'ok', jsonb_build_object('on', p_on), null);
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.admin_demo_set(uuid, boolean) from public, anon;
grant execute on function public.admin_demo_set(uuid, boolean) to authenticated;

-- Admin: list judge accounts and pilot participants that could become one.
create or replace function public.admin_demo_list()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.kifaa_is_admin(auth.uid()) then raise exception 'not an admin' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'user_id', d.user_id, 'email', u.email, 'last_reset_at', d.last_reset_at,
      'last_sign_in_at', u.last_sign_in_at,
      'calendar', exists (select 1 from public.calendar_connections c where c.user_id = d.user_id and c.status = 'active'),
      'telegram', exists (select 1 from public.telegram_links t where t.user_id = d.user_id)
    ) order by d.added_at)
    from public.kifaa_demo_accounts d join auth.users u on u.id = d.user_id), '[]'::jsonb);
end $$;
revoke all on function public.admin_demo_list() from public, anon;
grant execute on function public.admin_demo_list() to authenticated;

-- Nightly reset for every judge account, 03:07 Dubai time.
create or replace function public.kifaa_demo_nightly()
returns void language plpgsql security definer set search_path = '' as $$
declare r record;
begin
  for r in select user_id from public.kifaa_demo_accounts loop
    perform public.kifaa_demo_seed(r.user_id);
  end loop;
end $$;
revoke all on function public.kifaa_demo_nightly() from public, anon, authenticated;

select cron.unschedule('kifaa-demo-reset') where exists (select 1 from cron.job where jobname = 'kifaa-demo-reset');
select cron.schedule('kifaa-demo-reset', '7 23 * * *', $$select public.kifaa_demo_nightly()$$);

-- Erasing an account also removes its judge flag.
create or replace function public.erase_user_data(p_user_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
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
  delete from reply_feedback        where user_id = p_user_id;
  delete from weekly_checkins       where user_id = p_user_id;
  delete from chat_conversations    where user_id = p_user_id;
  delete from kifaa_chat_access     where user_id = p_user_id;
  delete from pilot_participants    where user_id = p_user_id;
  delete from kifaa_demo_accounts   where user_id = p_user_id;
  delete from kifaa_admins          where user_id = p_user_id;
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
