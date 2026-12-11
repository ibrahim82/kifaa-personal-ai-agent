-- KIFAA travel watcher.
-- A task with a time (due_at) and a place (location) gets a Telegram travel alert one hour before it:
-- where you're going, when to leave and the ETA, from live traffic (Google Routes API). If traffic gets
-- worse after that, the user gets an update. The drive starts from the user's saved home or work address.
--
-- The database decides WHAT is due (kifaa_watcher_due_rows). A pg_cron job checks every minute and only
-- calls the kifaa-watcher edge function when something is due. The edge function calls Google and Telegram.
-- Secrets the database generates (cron and webhook secrets) live in Supabase Vault and are never printed.
-- Secrets the user supplies (GOOGLE_MAPS_API_KEY, TELEGRAM_BOT_TOKEN) are edge function secrets.

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

-- ---------------------------------------------------------------- settings and internal secrets
create table if not exists public.kifaa_settings (
  key        text primary key,
  value      text not null,
  updated_at timestamptz not null default now()
);
alter table public.kifaa_settings enable row level security;
revoke all on public.kifaa_settings from public, anon, authenticated;

do $$
begin
  if not exists (select 1 from vault.secrets where name = 'kifaa_watcher_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'kifaa_watcher_secret',
                                'KIFAA: cron -> kifaa-watcher edge function');
  end if;
  if not exists (select 1 from vault.secrets where name = 'kifaa_telegram_webhook_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(32), 'hex'), 'kifaa_telegram_webhook_secret',
                                'KIFAA: Telegram webhook secret_token');
  end if;
end $$;

-- Service role only: lets the edge function read the two generated secrets.
create or replace function public.kifaa_internal_secret(p_name text)
returns text
language plpgsql stable security definer
set search_path = ''
as $$
begin
  if p_name not in ('kifaa_watcher_secret', 'kifaa_telegram_webhook_secret') then
    raise exception 'unknown secret' using errcode = '42501';
  end if;
  return (select decrypted_secret from vault.decrypted_secrets where name = p_name);
end $$;

create or replace function public.kifaa_set_setting(p_key text, p_value text)
returns void
language sql security definer
set search_path = ''
as $$
  insert into public.kifaa_settings (key, value) values (p_key, p_value)
  on conflict (key) do update set value = excluded.value, updated_at = now();
$$;

-- ---------------------------------------------------------------- home / work addresses
create table if not exists public.user_places (
  user_id    uuid not null references auth.users(id) on delete cascade,
  label      text not null check (label in ('home', 'work')),
  address    text not null check (char_length(btrim(address)) between 3 and 300),
  updated_at timestamptz not null default now(),
  primary key (user_id, label)
);
alter table public.user_places enable row level security;
revoke all on public.user_places from public, anon, authenticated;
grant select on public.user_places to authenticated;
drop policy if exists user_places_select_own on public.user_places;
create policy user_places_select_own on public.user_places
  for select to authenticated using (user_id = (select auth.uid()));

-- App (signed-in user): save or clear an address. An empty address removes it.
create or replace function public.set_place(p_label text, p_address text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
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
  perform public.kifaa_audit(v_user, null, 'set_place', 'ok', jsonb_build_object('label', p_label, 'cleared', v_addr is null));
  return jsonb_build_object('label', p_label, 'saved', v_addr is not null);
end $$;

-- ---------------------------------------------------------------- Telegram link
create table if not exists public.telegram_links (
  user_id   uuid primary key references auth.users(id) on delete cascade,
  chat_id   bigint not null unique,
  linked_at timestamptz not null default now()
);
alter table public.telegram_links enable row level security;
revoke all on public.telegram_links from public, anon, authenticated;

create table if not exists public.telegram_link_codes (
  code_hash  text primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  expires_at timestamptz not null
);
alter table public.telegram_link_codes enable row level security;
revoke all on public.telegram_link_codes from public, anon, authenticated;

-- App: get a one-time code (15 minutes) for the Telegram deep link t.me/<bot>?start=<code>.
create or replace function public.start_telegram_link()
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  v_code text := encode(extensions.gen_random_bytes(12), 'hex');
  v_exp  timestamptz := now() + interval '15 minutes';
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  delete from public.telegram_link_codes where user_id = v_user or expires_at < now();
  insert into public.telegram_link_codes (code_hash, user_id, expires_at)
  values (public.kifaa_token_hash(v_code), v_user, v_exp);
  perform public.kifaa_audit(v_user, null, 'start_telegram_link', 'ok', '{}'::jsonb);
  return jsonb_build_object('code', v_code, 'expires_at', v_exp,
    'bot_username', (select value from public.kifaa_settings where key = 'telegram_bot_username'));
end $$;

create or replace function public.unlink_telegram()
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
  n integer;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  delete from public.telegram_links where user_id = v_user;
  get diagnostics n = row_count;
  delete from public.telegram_link_codes where user_id = v_user;
  perform public.kifaa_audit(v_user, null, 'unlink_telegram', 'ok', jsonb_build_object('removed', n));
  return jsonb_build_object('unlinked', n > 0);
end $$;

-- App: what the travel-alerts section shows.
create or replace function public.get_travel_settings()
returns jsonb
language plpgsql stable security definer
set search_path = ''
as $$
declare
  v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  return jsonb_build_object(
    'home', (select address from public.user_places where user_id = v_user and label = 'home'),
    'work', (select address from public.user_places where user_id = v_user and label = 'work'),
    'telegram_linked_at', (select linked_at from public.telegram_links where user_id = v_user),
    'bot_username', (select value from public.kifaa_settings where key = 'telegram_bot_username'));
end $$;

-- Edge function (service role): the user sent /start <code> to the bot.
create or replace function public.kifaa_complete_telegram_link(p_code text, p_chat_id bigint)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user uuid;
begin
  if p_code is null or p_code !~ '^[0-9a-f]{24}$' then
    return jsonb_build_object('outcome', 'invalid');
  end if;
  delete from public.telegram_link_codes
   where code_hash = public.kifaa_token_hash(p_code) and expires_at > now()
  returning user_id into v_user;
  if v_user is null then
    return jsonb_build_object('outcome', 'invalid');
  end if;
  delete from public.telegram_links where chat_id = p_chat_id and user_id <> v_user;
  insert into public.telegram_links (user_id, chat_id) values (v_user, p_chat_id)
  on conflict (user_id) do update set chat_id = excluded.chat_id, linked_at = now();
  perform public.kifaa_audit(v_user, null, 'telegram_linked', 'ok', '{}'::jsonb);
  return jsonb_build_object('outcome', 'linked',
    'language', (select language from public.profiles where user_id = v_user));
end $$;

-- Edge function: the user sent /stop to the bot.
create or replace function public.kifaa_unlink_telegram_chat(p_chat_id bigint)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_user uuid;
begin
  delete from public.telegram_links where chat_id = p_chat_id returning user_id into v_user;
  if v_user is not null then
    perform public.kifaa_audit(v_user, null, 'unlink_telegram', 'ok', '{"via": "telegram"}'::jsonb);
  end if;
  return jsonb_build_object('unlinked', v_user is not null);
end $$;

-- ---------------------------------------------------------------- tasks: where the drive starts
alter table public.tasks add column if not exists start_from text check (start_from in ('home', 'work'));

drop function if exists public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid);
create function public.gw_upsert_task(
  p_token text, p_title text, p_goal_id uuid default null, p_status text default null,
  p_priority smallint default null, p_due timestamptz default null, p_location text default null,
  p_task_id uuid default null, p_start_from text default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s    public.sessions := public.kifaa_resolve_session(p_token);
  v_id uuid;
begin
  if p_start_from is not null and p_start_from not in ('home', 'work') then
    raise exception 'start_from must be home or work' using errcode = '22023';
  end if;
  if p_task_id is null then
    insert into public.tasks (user_id, goal_id, title, status, priority, due_at, location, start_from)
    values (s.user_id, p_goal_id, p_title, coalesce(p_status, 'todo'), coalesce(p_priority, 3), p_due, p_location, p_start_from)
    returning id into v_id;
  else
    update public.tasks
       set goal_id = p_goal_id, title = p_title, status = coalesce(p_status, status),
           priority = coalesce(p_priority, priority), due_at = p_due, location = p_location,
           start_from = p_start_from
     where id = p_task_id and user_id = s.user_id
    returning id into v_id;
    if v_id is null then
      raise exception 'task not found' using errcode = 'P0002';
    end if;
  end if;
  perform public.kifaa_audit(s.user_id, s.id, 'upsert_task', 'ok', jsonb_build_object('task_id', v_id));
  return jsonb_build_object('task_id', v_id);
end $$;

create or replace function public.gw_list_tasks(p_token text, p_status text default null,
  p_from timestamptz default null, p_to timestamptz default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'status', t.status,
                                        'priority', t.priority, 'due_at', t.due_at, 'location', t.location,
                                        'start_from', t.start_from, 'goal_id', t.goal_id) order by t.due_at nulls last)
      from (select * from public.tasks
             where user_id = s.user_id and (p_status is null or status = p_status)
               and (p_from is null or due_at >= p_from) and (p_to is null or due_at < p_to)
             order by due_at nulls last limit 100) t), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------- alert state per task
create table if not exists public.travel_alerts (
  task_id             uuid primary key references public.tasks(id) on delete cascade,
  user_id             uuid not null references auth.users(id) on delete cascade,
  due_at              timestamptz not null,
  destination         text not null,
  start_from          text,
  status              text not null check (status in ('watching', 'done', 'no_origin', 'failed')),
  notified_duration_s integer,
  leave_by            timestamptz,
  last_checked_at     timestamptz,
  next_check_at       timestamptz,
  messages_sent       integer not null default 0,
  errors              integer not null default 0,
  updated_at          timestamptz not null default now()
);
alter table public.travel_alerts enable row level security;
revoke all on public.travel_alerts from public, anon, authenticated;

-- What needs a check right now. A task is watched from one hour before it until the leave-by time
-- the user was last told. A changed time, place or start point counts as a new alert.
create or replace function public.kifaa_watcher_due_rows()
returns table (
  task_id uuid, title text, due_at timestamptz, destination text, start_from text, origin_address text,
  chat_id bigint, timezone text, language text, alert_status text, notified_duration_s integer,
  leave_by timestamptz, messages_sent integer, errors integer)
language sql stable security definer
set search_path = ''
as $$
  select t.id, t.title, t.due_at, t.location, coalesce(t.start_from, 'home'), p.address,
         l.chat_id, coalesce(pr.timezone, 'Asia/Dubai'), coalesce(pr.language, 'en'),
         case when a.task_id is null or a.due_at <> t.due_at or a.destination <> t.location
                   or a.start_from is distinct from coalesce(t.start_from, 'home') then null
              else a.status end,
         a.notified_duration_s, a.leave_by, a.messages_sent, a.errors
    from public.tasks t
    join public.telegram_links l on l.user_id = t.user_id
    left join public.user_places p on p.user_id = t.user_id and p.label = coalesce(t.start_from, 'home')
    left join public.profiles pr on pr.user_id = t.user_id
    left join public.travel_alerts a on a.task_id = t.id
   where t.status in ('todo', 'doing')
     and t.location is not null and btrim(t.location) <> ''
     and t.due_at > now() and t.due_at <= now() + interval '60 minutes'
     and (a.task_id is null
          or a.due_at <> t.due_at or a.destination <> t.location
          or a.start_from is distinct from coalesce(t.start_from, 'home')
          or (a.status = 'watching' and coalesce(a.next_check_at, now()) <= now()
              and (a.leave_by is null or a.leave_by > now())))
   order by t.due_at
   limit 50;
$$;

create or replace function public.kifaa_watcher_due()
returns jsonb
language sql stable security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb) from public.kifaa_watcher_due_rows() r;
$$;

-- Edge function: record what happened for one task.
create or replace function public.kifaa_watcher_record(
  p_task_id uuid, p_status text, p_notified_duration_s integer default null, p_leave_by timestamptz default null,
  p_next_check_at timestamptz default null, p_message_sent boolean default false, p_error boolean default false,
  p_reset boolean default false)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  t public.tasks;
begin
  select * into t from public.tasks where id = p_task_id;
  if not found then return; end if;
  insert into public.travel_alerts as a (task_id, user_id, due_at, destination, start_from, status,
         notified_duration_s, leave_by, last_checked_at, next_check_at, messages_sent, errors)
  values (t.id, t.user_id, t.due_at, t.location, coalesce(t.start_from, 'home'), p_status,
          p_notified_duration_s, p_leave_by, now(), p_next_check_at,
          case when p_message_sent then 1 else 0 end, case when p_error then 1 else 0 end)
  on conflict (task_id) do update set
    due_at = excluded.due_at, destination = excluded.destination, start_from = excluded.start_from,
    status = excluded.status,
    notified_duration_s = coalesce(excluded.notified_duration_s, case when p_reset then null else a.notified_duration_s end),
    leave_by = coalesce(excluded.leave_by, case when p_reset then null else a.leave_by end),
    last_checked_at = now(), next_check_at = excluded.next_check_at,
    messages_sent = case when p_reset then 0 else a.messages_sent end + excluded.messages_sent,
    errors = case when p_reset then 0 else a.errors end + excluded.errors,
    updated_at = now();
  if p_message_sent then
    perform public.kifaa_audit(t.user_id, null, 'travel_alert', p_status,
                               jsonb_build_object('task_id', t.id, 'duration_s', p_notified_duration_s));
  end if;
end $$;

-- ---------------------------------------------------------------- the schedule
create or replace function public.kifaa_watcher_call(p_body jsonb)
returns bigint
language sql security definer
set search_path = ''
as $$
  select net.http_post(
    url := 'https://xbcaspaikjeovemvnhgm.supabase.co/functions/v1/kifaa-watcher',
    body := p_body,
    headers := jsonb_build_object('Content-Type', 'application/json',
      'x-kifaa-cron', (select decrypted_secret from vault.decrypted_secrets where name = 'kifaa_watcher_secret')),
    timeout_milliseconds := 30000);
$$;

create or replace function public.kifaa_watcher_tick()
returns void
language plpgsql security definer
set search_path = ''
as $$
begin
  if exists (select 1 from public.kifaa_watcher_due_rows()) then
    perform public.kifaa_watcher_call('{"action": "tick"}'::jsonb);
  end if;
end $$;

do $$
begin
  if exists (select 1 from cron.job where jobname = 'kifaa-travel-watcher') then
    perform cron.unschedule('kifaa-travel-watcher');
  end if;
  perform cron.schedule('kifaa-travel-watcher', '* * * * *', 'select public.kifaa_watcher_tick()');
end $$;

-- ---------------------------------------------------------------- erase covers the new tables
create or replace function public.erase_user_data(p_user_id uuid)
returns void
language plpgsql security definer
set search_path to 'public'
as $$
begin
  alter table session_events disable trigger trg_events_append_only;
  alter table audit_log      disable trigger trg_audit_append_only;
  delete from session_events      where user_id = p_user_id;
  delete from audit_log           where user_id = p_user_id;
  delete from session_summaries   where user_id = p_user_id;
  delete from memory_candidates   where user_id = p_user_id;
  delete from travel_alerts       where user_id = p_user_id;
  delete from tasks               where user_id = p_user_id;
  delete from goals               where user_id = p_user_id;
  delete from action_executions   where user_id = p_user_id;
  delete from consent_requests    where user_id = p_user_id;
  delete from sessions            where user_id = p_user_id;
  delete from user_preferences    where user_id = p_user_id;
  delete from user_vaults         where user_id = p_user_id;
  delete from user_places         where user_id = p_user_id;
  delete from telegram_links      where user_id = p_user_id;
  delete from telegram_link_codes where user_id = p_user_id;
  delete from profiles            where user_id = p_user_id;
  alter table session_events enable trigger trg_events_append_only;
  alter table audit_log      enable trigger trg_audit_append_only;
end $$;

-- ---------------------------------------------------------------- privileges
revoke all on function public.kifaa_internal_secret(text)                 from public, anon, authenticated;
revoke all on function public.kifaa_set_setting(text, text)               from public, anon, authenticated;
revoke all on function public.kifaa_complete_telegram_link(text, bigint)  from public, anon, authenticated;
revoke all on function public.kifaa_unlink_telegram_chat(bigint)          from public, anon, authenticated;
revoke all on function public.kifaa_watcher_due_rows()                    from public, anon, authenticated;
revoke all on function public.kifaa_watcher_due()                         from public, anon, authenticated;
revoke all on function public.kifaa_watcher_record(uuid, text, integer, timestamptz, timestamptz, boolean, boolean, boolean)
                                                                           from public, anon, authenticated;
revoke all on function public.kifaa_watcher_call(jsonb)                   from public, anon, authenticated, service_role;
revoke all on function public.kifaa_watcher_tick()                        from public, anon, authenticated, service_role;
revoke all on function public.erase_user_data(uuid)                       from public, anon, authenticated;
revoke all on function public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text)
                                                                           from public, anon, authenticated;
revoke all on function public.gw_list_tasks(text, text, timestamptz, timestamptz) from public, anon, authenticated;

grant execute on function public.kifaa_internal_secret(text)                to service_role;
grant execute on function public.kifaa_set_setting(text, text)              to service_role;
grant execute on function public.kifaa_complete_telegram_link(text, bigint) to service_role;
grant execute on function public.kifaa_unlink_telegram_chat(bigint)         to service_role;
grant execute on function public.kifaa_watcher_due()                        to service_role;
grant execute on function public.kifaa_watcher_record(uuid, text, integer, timestamptz, timestamptz, boolean, boolean, boolean)
                                                                             to service_role;
grant execute on function public.erase_user_data(uuid)                      to service_role;
grant execute on function public.gw_upsert_task(text, text, uuid, text, smallint, timestamptz, text, uuid, text) to service_role;
grant execute on function public.gw_list_tasks(text, text, timestamptz, timestamptz) to service_role;

revoke all on function public.set_place(text, text)    from public, anon;
revoke all on function public.start_telegram_link()    from public, anon;
revoke all on function public.unlink_telegram()        from public, anon;
revoke all on function public.get_travel_settings()    from public, anon;
grant execute on function public.set_place(text, text) to authenticated;
grant execute on function public.start_telegram_link() to authenticated;
grant execute on function public.unlink_telegram()     to authenticated;
grant execute on function public.get_travel_settings() to authenticated;
