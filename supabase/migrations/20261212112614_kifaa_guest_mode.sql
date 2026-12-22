-- KIFAA guest mode: "Try the real agent" with one tap, no sign-up, for championship judges and visitors.
--
-- The page signs in anonymously (Supabase anonymous sign-ins must be turned on in Auth settings) and calls
-- guest_start(). That gives this browser its own private account for 24 hours with:
--   - labelled sample data (profile, home and work, a goal, tasks),
--   - a SANDBOX calendar kept in this database, with a planned clash, so the whole loop works without
--     Google: list -> propose -> approve on the page -> the executor changes the sandbox calendar once,
--   - 10 chats a day and the usual per-conversation budget,
--   - no Telegram and no Google Calendar (both refused for guests), so nothing reaches the outside world.
-- At most 40 new guests an hour across the whole service. Expired guests are erased every hour,
-- including their conversations at Anthropic (queued through chat_purge_queue as for any user).
--
-- The sandbox speaks the same JSON as Google Calendar, so kifaa-mcp's calendar tools run unchanged:
-- gw_calendar_access / gw_calendar_begin answer "sandbox" for guests, and kifaa-mcp sends the calls to
-- gw_sandbox_call instead of Google. A write to the sandbox needs a running execution of an approved
-- consent request for that same event, so even the sandbox can't be changed without the user's approval.

-- ------------------------------------------------------------------ guests
create table if not exists public.kifaa_guest_accounts (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '24 hours'
);
create index if not exists kifaa_guest_accounts_created_idx on public.kifaa_guest_accounts (created_at);
alter table public.kifaa_guest_accounts enable row level security;
revoke all on public.kifaa_guest_accounts from public, anon, authenticated;

create or replace function public.kifaa_is_guest(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.kifaa_guest_accounts where user_id = p_user);
$$;

create or replace function public.kifaa_guest_hourly_cap() returns int language sql immutable as $$ select 40 $$;

-- ------------------------------------------------------------------ sandbox calendar
create table if not exists public.kifaa_sandbox_events (
  id          text primary key default ('sbx' || encode(extensions.gen_random_bytes(10), 'hex')),
  user_id     uuid not null references auth.users(id) on delete cascade,
  summary     text not null check (char_length(summary) between 1 and 200),
  location    text check (char_length(location) <= 300),
  description text check (char_length(description) <= 1000),
  all_day     boolean not null default false,
  start_at    timestamptz,
  end_at      timestamptz,
  start_date  date,
  end_date    date,
  timezone    text not null default 'Asia/Dubai',
  busy        boolean not null default true,
  organizer_self boolean not null default true,
  changed     boolean not null default false,     -- KIFAA changed it (after the user's approval)
  updated_at  timestamptz not null default now(),
  check ((all_day and start_date is not null and end_date > start_date)
      or (not all_day and start_at is not null and end_at > start_at))
);
create index if not exists kifaa_sandbox_events_user_idx on public.kifaa_sandbox_events (user_id, start_at);
alter table public.kifaa_sandbox_events enable row level security;
revoke all on public.kifaa_sandbox_events from public, anon, authenticated;

-- Google-shaped JSON for one sandbox event.
create or replace function public.kifaa_sandbox_json(e public.kifaa_sandbox_events)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_strip_nulls(jsonb_build_object(
    'id', e.id, 'status', 'confirmed', 'summary', e.summary, 'location', e.location, 'description', e.description,
    'start', case when e.all_day then jsonb_build_object('date', e.start_date::text)
                  else jsonb_build_object('dateTime', to_char(e.start_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'timeZone', e.timezone) end,
    'end',   case when e.all_day then jsonb_build_object('date', e.end_date::text)
                  else jsonb_build_object('dateTime', to_char(e.end_at at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), 'timeZone', e.timezone) end,
    'transparency', case when e.busy then null else 'transparent' end,
    'organizer', jsonb_build_object('self', e.organizer_self),
    'eventType', 'default'));
$$;

-- A Google time object -> timestamptz. "2026-12-14T10:30:00" is wall time in its timeZone.
create or replace function public.kifaa_sandbox_time(p jsonb)
returns timestamptz language plpgsql stable set search_path = '' as $$
declare s text := p ->> 'dateTime'; tz text := coalesce(p ->> 'timeZone', 'Asia/Dubai');
begin
  if s is null then return null; end if;
  if s ~ '(Z|[+-][0-9]{2}:[0-9]{2})$' then return s::timestamptz; end if;
  return (s::timestamp) at time zone tz;
end $$;

-- The one entry point kifaa-mcp uses for a guest's calendar (service role).
--   GET    list (p_from, p_to) or one event (p_event_id)
--   POST / PATCH / DELETE  only with p_exec: a running execution of an approved request for that event
create or replace function public.gw_sandbox_call(p_token text, p_method text, p_event_id text, p_from timestamptz,
                                                  p_to timestamptz, p_body jsonb, p_exec uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  e public.kifaa_sandbox_events;
  x public.action_executions;
  c public.consent_requests;
  v_start timestamptz; v_end timestamptz;
begin
  if not public.kifaa_is_guest(s.user_id) then
    return jsonb_build_object('error', 403, 'reason', 'not a guest account');
  end if;

  if p_method = 'GET' then
    if p_event_id is not null then
      select * into e from public.kifaa_sandbox_events where id = p_event_id and user_id = s.user_id;
      if not found then return jsonb_build_object('error', 404); end if;
      return public.kifaa_sandbox_json(e);
    end if;
    return jsonb_build_object('timeZone', 'Asia/Dubai', 'items', coalesce((
      select jsonb_agg(public.kifaa_sandbox_json(z) order by coalesce(z.start_at, z.start_date::timestamptz))
        from (select * from public.kifaa_sandbox_events
               where user_id = s.user_id
                 and coalesce(end_at, end_date::timestamptz) > p_from
                 and coalesce(start_at, start_date::timestamptz) < p_to
               order by coalesce(start_at, start_date::timestamptz) limit 100) z), '[]'::jsonb));
  end if;

  if p_method not in ('POST', 'PATCH', 'DELETE') then return jsonb_build_object('error', 400); end if;

  -- Writes: only as the effect of an approved, consumed consent request that is running right now.
  select * into x from public.action_executions
   where id = p_exec and user_id = s.user_id and outcome = 'running' and mode = 'real'
     and executed_at > now() - interval '5 minutes';
  if not found then return jsonb_build_object('error', 403, 'reason', 'no approved change is running'); end if;
  select * into c from public.consent_requests where id = x.consent_id;
  if c.status <> 'consumed'
     or (p_method = 'POST' and c.parameters ->> 'change' <> 'create')
     or (p_method = 'PATCH' and (c.parameters ->> 'change' <> 'update' or c.parameters ->> 'event_id' <> p_event_id))
     or (p_method = 'DELETE' and (c.parameters ->> 'change' <> 'delete' or c.parameters ->> 'event_id' <> p_event_id)) then
    return jsonb_build_object('error', 403, 'reason', 'this is not the approved change');
  end if;

  if p_method = 'DELETE' then
    delete from public.kifaa_sandbox_events where id = p_event_id and user_id = s.user_id;
    if not found then return jsonb_build_object('error', 404); end if;
    return jsonb_build_object('deleted', true);
  end if;

  if p_method = 'POST' then
    if (select count(*) from public.kifaa_sandbox_events where user_id = s.user_id) >= 60 then
      return jsonb_build_object('error', 400, 'reason', 'the sandbox calendar is full');
    end if;
    insert into public.kifaa_sandbox_events (user_id, summary, location, description, all_day, start_at, end_at, start_date, end_date, timezone)
    values (s.user_id, left(coalesce(p_body ->> 'summary', '(no title)'), 200), left(nullif(p_body ->> 'location', ''), 300),
            left(nullif(p_body ->> 'description', ''), 1000), p_body -> 'start' ? 'date',
            public.kifaa_sandbox_time(p_body -> 'start'), public.kifaa_sandbox_time(p_body -> 'end'),
            (p_body -> 'start' ->> 'date')::date, (p_body -> 'end' ->> 'date')::date,
            coalesce(p_body -> 'start' ->> 'timeZone', 'Asia/Dubai'))
    returning * into e;
    return public.kifaa_sandbox_json(e);
  end if;

  -- PATCH
  select * into e from public.kifaa_sandbox_events where id = p_event_id and user_id = s.user_id for update;
  if not found then return jsonb_build_object('error', 404); end if;
  if p_body ? 'summary' then e.summary := left(coalesce(nullif(p_body ->> 'summary', ''), e.summary), 200); end if;
  if p_body ? 'location' then e.location := left(nullif(p_body ->> 'location', ''), 300); end if;
  if p_body ? 'description' then e.description := left(nullif(p_body ->> 'description', ''), 1000); end if;
  if p_body ? 'start' then
    if p_body -> 'start' ? 'date' then
      e.all_day := true; e.start_at := null; e.end_at := null;
      e.start_date := (p_body -> 'start' ->> 'date')::date; e.end_date := (p_body -> 'end' ->> 'date')::date;
    else
      e.all_day := false; e.start_date := null; e.end_date := null;
      e.start_at := public.kifaa_sandbox_time(p_body -> 'start'); e.end_at := public.kifaa_sandbox_time(p_body -> 'end');
      e.timezone := coalesce(p_body -> 'start' ->> 'timeZone', e.timezone);
    end if;
  end if;
  update public.kifaa_sandbox_events
     set summary = e.summary, location = e.location, description = e.description, all_day = e.all_day,
         start_at = e.start_at, end_at = e.end_at, start_date = e.start_date, end_date = e.end_date,
         timezone = e.timezone, changed = true, updated_at = now()
   where id = e.id
  returning * into e;
  return public.kifaa_sandbox_json(e);
end $$;

-- ------------------------------------------------------------------ calendar access: guests get the sandbox
-- Same as 20261211052054_kifaa_calendar.sql, plus the guest branch.
create or replace function public.gw_calendar_access(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token); c public.calendar_connections; v text;
begin
  if public.kifaa_is_guest(s.user_id) then
    return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', true, 'status', 'active', 'sandbox', true);
  end if;
  select * into c from public.calendar_connections where user_id = s.user_id;
  if not found then return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', false); end if;
  if c.status <> 'active' then
    return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', true, 'status', c.status);
  end if;
  v := public.kifaa_cal_token(s.user_id);
  return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', true, 'status', 'active',
                            'refresh_token', v);
end $$;

-- Same as 20261211052054_kifaa_calendar.sql, except that a guest's "token" is the sandbox.
create or replace function public.gw_calendar_begin(p_token text, p_decision_id uuid, p_parameters jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s      public.sessions := public.kifaa_resolve_session(p_token);
  r      public.consent_requests;
  v_exec uuid;
  v_rt   text;
begin
  select * into r from public.consent_requests
   where decision_id = p_decision_id and user_id = s.user_id
   for update;
  if not found then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_calendar_change', 'refused', jsonb_build_object('reason', 'unknown decision_id'));
    return jsonb_build_object('outcome', 'refused', 'reason', 'unknown decision_id');
  end if;
  if r.action_type not in ('create_calendar_event', 'update_calendar_event', 'delete_calendar_event') then
    return jsonb_build_object('outcome', 'refused', 'reason', 'this approval is not for a calendar change');
  end if;
  if r.status = 'approved' and r.expires_at <= now() then
    update public.consent_requests set status = 'expired' where id = r.id returning * into r;
  end if;
  if r.status <> 'approved' then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_calendar_change', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'status ' || r.status));
    return jsonb_build_object('outcome', 'refused', 'reason', 'consent status is ' || r.status);
  end if;
  if p_parameters is null or public.compute_params_hash(r.action_type, p_parameters) <> r.params_hash then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_calendar_change', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'parameters differ'));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'parameters differ from the approved ones; a new consent request is required');
  end if;
  v_rt := case when public.kifaa_is_guest(s.user_id) then 'sandbox' else public.kifaa_cal_token(s.user_id) end;
  if v_rt is null then
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'Google Calendar is not connected (or needs reconnecting) in Settings; the approval is still unused');
  end if;

  insert into public.action_executions (consent_id, decision_id, user_id, params_hash, mode, outcome, result)
  values (r.id, r.decision_id, s.user_id, r.params_hash, 'real', 'running', '{}'::jsonb)
  returning id into v_exec;
  update public.consent_requests set status = 'consumed', consumed_at = now() where id = r.id;
  perform public.kifaa_audit(s.user_id, s.id, 'execute_calendar_change', 'running',
                             jsonb_build_object('request_id', r.id, 'execution_id', v_exec, 'action_type', r.action_type),
                             r.params_hash);
  return jsonb_build_object('outcome', 'go', 'execution_id', v_exec, 'action_type', r.action_type,
                            'parameters', r.parameters, 'refresh_token', v_rt, 'user_id', s.user_id);
end $$;

-- ------------------------------------------------------------------ guests can't reach the outside world
create or replace function public.kifaa_guest_refuse()
returns trigger language plpgsql set search_path = '' as $$
begin
  if public.kifaa_is_guest(new.user_id) then
    raise exception 'guest accounts can''t connect % (sign up for the real thing)', tg_argv[0] using errcode = '42501';
  end if;
  return new;
end $$;
drop trigger if exists trg_guest_no_telegram on public.telegram_links;
create trigger trg_guest_no_telegram before insert or update on public.telegram_links
  for each row execute function public.kifaa_guest_refuse('Telegram');
drop trigger if exists trg_guest_no_calendar on public.calendar_connections;
create trigger trg_guest_no_calendar before insert or update on public.calendar_connections
  for each row execute function public.kifaa_guest_refuse('Google Calendar');

-- ------------------------------------------------------------------ sample data
create or replace function public.kifaa_guest_seed(p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  today date := (now() at time zone 'Asia/Dubai')::date;
  d date;
  g uuid;
  at_ timestamptz;
begin
  -- If it's late in Dubai, put the sample day tomorrow so every event is still ahead.
  d := case when (now() at time zone 'Asia/Dubai')::time > time '15:00' then today + 1 else today end;

  insert into public.profiles (user_id, display_name, language, timezone)
  values (p_user, 'Guest (sample data)', 'en', 'Asia/Dubai')
  on conflict (user_id) do update set display_name = excluded.display_name, timezone = excluded.timezone;

  delete from public.user_places where user_id = p_user;
  insert into public.user_places (user_id, label, address) values
    (p_user, 'home', 'Dubai Internet City, Dubai'),
    (p_user, 'work', 'Dubai International Financial Centre, Dubai');

  insert into public.goals (user_id, title, status, confirmed_by_user, user_wording, target_date)
  values (p_user, 'Run a 10K', 'active', true, 'I want to run a 10K by March.',
          make_date(extract(year from today)::int + case when extract(month from today) >= 3 then 1 else 0 end, 3, 31))
  returning id into g;

  insert into public.tasks (user_id, goal_id, title, status, priority, due_at, location, start_from, track_traffic) values
    (p_user, g,    'Evening run',                  'todo', 3, (d + time '18:30') at time zone 'Asia/Dubai', 'Kite Beach, Dubai', 'work', false),
    (p_user, null, 'Dentist appointment',          'todo', 2, (d + time '16:00') at time zone 'Asia/Dubai', 'Dubai Healthcare City, Dubai', 'work', false),
    (p_user, null, 'Renew car registration',       'todo', 2, null, null, null, false),
    (p_user, null, 'Buy a birthday gift for Sara', 'todo', 3, null, null, null, false),
    (p_user, null, 'Send the quarterly report',    'todo', 1, (d + time '17:30') at time zone 'Asia/Dubai', null, null, false);

  -- The sandbox calendar: a normal day with one planned clash (the 10:00 supplier call sits inside the
  -- 09:30 team sync, which someone else organises) and a 15:00 review just before the 16:00 dentist across town.
  delete from public.kifaa_sandbox_events where user_id = p_user;
  insert into public.kifaa_sandbox_events (user_id, summary, location, start_at, end_at, organizer_self) values
    (p_user, 'Team sync',          'https://meet.google.com/sample', (d + time '09:30') at time zone 'Asia/Dubai', (d + time '10:30') at time zone 'Asia/Dubai', false),
    (p_user, 'Call with supplier', null,                             (d + time '10:00') at time zone 'Asia/Dubai', (d + time '10:30') at time zone 'Asia/Dubai', true),
    (p_user, 'Lunch with Omar',    'Dubai Mall, Dubai',              (d + time '13:00') at time zone 'Asia/Dubai', (d + time '14:00') at time zone 'Asia/Dubai', true),
    (p_user, 'Budget review',      null,                             (d + time '15:00') at time zone 'Asia/Dubai', (d + time '15:30') at time zone 'Asia/Dubai', true),
    (p_user, 'Gym',                'Kite Beach, Dubai',              (d + 1 + time '07:00') at time zone 'Asia/Dubai', (d + 1 + time '08:00') at time zone 'Asia/Dubai', true);
end $$;

-- ------------------------------------------------------------------ the page
-- Called once by an anonymous browser session. Safe to call again (returns the current state).
create or replace function public.guest_start()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := auth.uid(); g public.kifaa_guest_accounts;
begin
  if v_uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  select * into g from public.kifaa_guest_accounts where user_id = v_uid;
  if found then return jsonb_build_object('outcome', 'existing', 'expires_at', g.expires_at); end if;
  if coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) is not true then
    return jsonb_build_object('outcome', 'refused', 'reason', 'guest mode is only for a fresh anonymous visit');
  end if;
  -- Serialise the hourly cap check.
  perform pg_advisory_xact_lock(hashtext('kifaa_guest_start'));
  if (select count(*) from public.kifaa_guest_accounts where created_at > now() - interval '1 hour')
     >= public.kifaa_guest_hourly_cap() then
    return jsonb_build_object('outcome', 'busy');
  end if;
  insert into public.kifaa_guest_accounts (user_id) values (v_uid) returning * into g;
  insert into public.kifaa_chat_access (user_id, daily_limit) values (v_uid, 10)
  on conflict (user_id) do update set daily_limit = 10;
  perform public.kifaa_guest_seed(v_uid);
  perform public.kifaa_audit(v_uid, null, 'guest_start', 'ok', '{}'::jsonb);
  return jsonb_build_object('outcome', 'created', 'expires_at', g.expires_at);
end $$;

create or replace function public.get_guest_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare g public.kifaa_guest_accounts;
begin
  if auth.uid() is null then return jsonb_build_object('is_guest', false); end if;
  select * into g from public.kifaa_guest_accounts where user_id = auth.uid();
  if not found then return jsonb_build_object('is_guest', false); end if;
  return jsonb_build_object('is_guest', true, 'expires_at', g.expires_at,
    'events', (select count(*) from public.kifaa_sandbox_events where user_id = auth.uid()));
end $$;

-- The guest's sandbox calendar, so the page can show what KIFAA changed.
create or replace function public.get_sandbox_events()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.kifaa_is_guest(auth.uid()) then return '[]'::jsonb; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('id', id, 'title', summary, 'location', location,
      'start', start_at, 'end', end_at, 'changed', changed) order by start_at)
    from public.kifaa_sandbox_events where user_id = auth.uid() and not all_day), '[]'::jsonb);
end $$;

-- Put the sample data back (at most once a minute).
create or replace function public.guest_reset()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := auth.uid();
begin
  if not public.kifaa_is_guest(v_uid) then raise exception 'not a guest account' using errcode = '42501'; end if;
  if exists (select 1 from public.audit_log where user_id = v_uid and tool = 'guest_reset' and created_at > now() - interval '1 minute') then
    return jsonb_build_object('ok', false, 'reason', 'too_soon');
  end if;
  perform public.kifaa_chat_forget(v_uid);          -- conversation rows stay, so the daily limit still counts them
  update public.sessions set status = 'closed', ended_at = coalesce(ended_at, now()), revoked_at = coalesce(revoked_at, now())
   where user_id = v_uid and status = 'active';
  delete from public.travel_alerts      where user_id = v_uid;
  delete from public.tasks              where user_id = v_uid;
  delete from public.travel_notices     where user_id = v_uid;
  delete from public.goals              where user_id = v_uid;
  delete from public.session_summaries  where user_id = v_uid;
  delete from public.memory_candidates  where user_id = v_uid;
  delete from public.compare_searches   where user_id = v_uid;
  delete from public.listing_events     where user_id = v_uid;
  delete from public.comparison_sets    where user_id = v_uid;
  delete from public.action_executions  where user_id = v_uid;
  delete from public.consent_requests   where user_id = v_uid;
  delete from public.reply_feedback     where user_id = v_uid;
  perform public.kifaa_guest_seed(v_uid);
  perform public.kifaa_audit(v_uid, null, 'guest_reset', 'ok', '{}'::jsonb);
  return jsonb_build_object('ok', true);
end $$;

-- The guest ends early: the account is signed out on the page and erased by the next hourly clean-up.
create or replace function public.guest_end()
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  update public.kifaa_guest_accounts set expires_at = least(expires_at, now()) where user_id = auth.uid();
  if not found then return jsonb_build_object('ok', false); end if;
  perform public.kifaa_chat_forget(auth.uid());
  update public.sessions set status = 'closed', ended_at = coalesce(ended_at, now()), revoked_at = coalesce(revoked_at, now())
   where user_id = auth.uid() and status = 'active';
  return jsonb_build_object('ok', true);
end $$;

-- ------------------------------------------------------------------ hourly clean-up
create or replace function public.kifaa_guest_cleanup()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare u uuid; n int := 0; failed int := 0;
begin
  for u in select user_id from public.kifaa_guest_accounts where expires_at <= now() order by expires_at limit 200 loop
    begin
      perform public.kifaa_chat_forget(u);           -- queues the Anthropic sessions and vaults for deletion
      perform public.erase_user_data(u);
      delete from auth.users where id = u;           -- cascades the guest row, sandbox and suggestions
      n := n + 1;
    exception when others then
      failed := failed + 1;
      raise warning 'kifaa guest cleanup failed: %', left(sqlerrm, 200);
    end;
  end loop;
  return jsonb_build_object('erased', n, 'failed', failed);
end $$;

select cron.unschedule(jobid) from cron.job where jobname = 'kifaa-guest-cleanup';
select cron.schedule('kifaa-guest-cleanup', '41 * * * *', 'select public.kifaa_guest_cleanup()');

-- ------------------------------------------------------------------ grants
revoke all on function public.kifaa_is_guest(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_guest_hourly_cap() from public, anon, authenticated;
revoke all on function public.kifaa_sandbox_json(public.kifaa_sandbox_events) from public, anon, authenticated;
revoke all on function public.kifaa_sandbox_time(jsonb) from public, anon, authenticated;
revoke all on function public.gw_sandbox_call(text, text, text, timestamptz, timestamptz, jsonb, uuid) from public, anon, authenticated;
revoke all on function public.gw_calendar_access(text) from public, anon, authenticated;
revoke all on function public.gw_calendar_begin(text, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.kifaa_guest_refuse() from public, anon, authenticated;
revoke all on function public.kifaa_guest_seed(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_guest_cleanup() from public, anon, authenticated;
revoke all on function public.guest_start() from public, anon;
revoke all on function public.get_guest_status() from public, anon;
revoke all on function public.get_sandbox_events() from public, anon;
revoke all on function public.guest_reset() from public, anon;
revoke all on function public.guest_end() from public, anon;
grant execute on function public.gw_sandbox_call(text, text, text, timestamptz, timestamptz, jsonb, uuid),
  public.gw_calendar_access(text), public.gw_calendar_begin(text, uuid, jsonb) to service_role;
grant execute on function public.guest_start(), public.get_guest_status(), public.get_sandbox_events(), public.guest_reset(),
  public.guest_end() to authenticated;
