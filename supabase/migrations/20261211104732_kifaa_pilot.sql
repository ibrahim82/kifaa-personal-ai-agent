-- KIFAA pilot: invited participants, feedback, chat counters and an admin-only metrics dashboard.
--
-- * kifaa_admins: who may invite people and see the dashboard (the owner).
-- * pilot_participants: invited accounts. An invite also grants chat access (3 new chats a day).
-- * reply_feedback: a thumbs up or down on one KIFAA reply (by position; the text is never stored).
-- * weekly_checkins: "How much did KIFAA help this week?" (1-5) and rough minutes saved.
-- * chat_conversations gains counters (messages, gaze and voice messages) and the session's cost.
-- The dashboard returns totals and weekly counts only; the participant list (emails) is for managing
-- invites and is shown to admins only.

create table if not exists public.kifaa_admins (
  user_id  uuid primary key references auth.users (id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table public.kifaa_admins enable row level security;
revoke all on public.kifaa_admins from public, anon, authenticated;
-- The owner is the only account today (and the only one with chat access).
insert into public.kifaa_admins (user_id) select user_id from public.kifaa_chat_access on conflict do nothing;

create table if not exists public.pilot_participants (
  user_id    uuid primary key references auth.users (id) on delete cascade,
  invited_by uuid references auth.users (id) on delete set null,
  invited_at timestamptz not null default now(),
  removed_at timestamptz
);
alter table public.pilot_participants enable row level security;
revoke all on public.pilot_participants from public, anon, authenticated;

create table if not exists public.reply_feedback (
  user_id         uuid not null references auth.users (id) on delete cascade,
  conversation_id uuid not null references public.chat_conversations (id) on delete cascade,
  reply_index     int  not null check (reply_index between 0 and 10000),
  rating          smallint not null check (rating in (-1, 1)),
  created_at      timestamptz not null default now(),
  primary key (user_id, conversation_id, reply_index)
);
alter table public.reply_feedback enable row level security;
revoke all on public.reply_feedback from public, anon, authenticated;

create table if not exists public.weekly_checkins (
  user_id       uuid not null references auth.users (id) on delete cascade,
  week_start    date not null,
  helpfulness   smallint check (helpfulness between 1 and 5),
  minutes_saved smallint check (minutes_saved between 0 and 600),
  skipped       boolean not null default false,
  created_at    timestamptz not null default now(),
  primary key (user_id, week_start),
  check (skipped or helpfulness is not null)
);
alter table public.weekly_checkins enable row level security;
revoke all on public.weekly_checkins from public, anon, authenticated;

alter table public.chat_conversations
  add column if not exists messages       int not null default 0,
  add column if not exists gaze_messages  int not null default 0,
  add column if not exists voice_messages int not null default 0,
  add column if not exists cost_usd       numeric(8, 4);

-- ------------------------------------------------------------------ chat counters (service role)
drop function if exists public.kifaa_chat_touch(uuid, uuid);
create or replace function public.kifaa_chat_touch(p_user uuid, p_conversation uuid,
                                                   p_channel text default null, p_input text default null)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update public.chat_conversations
     set last_message_at = now(),
         messages        = messages + 1,
         gaze_messages   = gaze_messages + (coalesce(p_channel, '') = 'gaze')::int,
         voice_messages  = voice_messages + (coalesce(p_input, '') = 'voice')::int
   where id = p_conversation and user_id = p_user and status = 'active';
  return found;
end $$;
revoke all on function public.kifaa_chat_touch(uuid, uuid, text, text) from public, anon, authenticated;
grant execute on function public.kifaa_chat_touch(uuid, uuid, text, text) to service_role;

create or replace function public.kifaa_chat_cost(p_user uuid, p_conversation uuid, p_cost numeric)
returns void language sql security definer set search_path = '' as $$
  update public.chat_conversations
     set cost_usd = greatest(coalesce(cost_usd, 0), least(p_cost, 1000))
   where id = p_conversation and user_id = p_user and p_cost is not null and p_cost >= 0;
$$;
revoke all on function public.kifaa_chat_cost(uuid, uuid, numeric) from public, anon, authenticated;
grant execute on function public.kifaa_chat_cost(uuid, uuid, numeric) to service_role;

-- ------------------------------------------------------------------ helpers
create or replace function public.kifaa_is_admin(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.kifaa_admins where user_id = p_user);
$$;
revoke all on function public.kifaa_is_admin(uuid) from public, anon, authenticated;
grant execute on function public.kifaa_is_admin(uuid) to service_role;

create or replace function public.kifaa_user_tz(p_user uuid)
returns text language sql stable security definer set search_path = '' as $$
  select coalesce((select timezone from public.profiles where user_id = p_user), 'Asia/Dubai');
$$;
revoke all on function public.kifaa_user_tz(uuid) from public, anon, authenticated;

create or replace function public.kifaa_week_start(p_user uuid)
returns date language plpgsql stable security definer set search_path = '' as $$
declare tz text := public.kifaa_user_tz(p_user);
begin
  begin
    return date_trunc('week', now() at time zone tz)::date;
  exception when others then
    return date_trunc('week', now() at time zone 'Asia/Dubai')::date;
  end;
end $$;
revoke all on function public.kifaa_week_start(uuid) from public, anon, authenticated;

-- ------------------------------------------------------------------ page: reply ratings
create or replace function public.rate_reply(p_conversation uuid, p_index int, p_rating int)
returns int language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid();
begin
  if uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_index is null or p_index < 0 or p_index > 10000 or p_rating not in (-1, 0, 1) then
    raise exception 'invalid rating' using errcode = '22023';
  end if;
  if not exists (select 1 from public.chat_conversations where id = p_conversation and user_id = uid) then
    raise exception 'conversation not found' using errcode = 'P0002';
  end if;
  if p_rating = 0 then
    delete from public.reply_feedback where user_id = uid and conversation_id = p_conversation and reply_index = p_index;
  else
    insert into public.reply_feedback (user_id, conversation_id, reply_index, rating)
    values (uid, p_conversation, p_index, p_rating)
    on conflict (user_id, conversation_id, reply_index) do update set rating = excluded.rating, created_at = now();
  end if;
  return p_rating;
end $$;

create or replace function public.get_reply_ratings(p_conversation uuid)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_object_agg(reply_index::text, rating), '{}'::jsonb)
    from public.reply_feedback
   where user_id = auth.uid() and conversation_id = p_conversation;
$$;

-- ------------------------------------------------------------------ page: weekly check-in
-- Due for active pilot participants who joined at least 2 days ago and haven't answered (or skipped) this week.
create or replace function public.get_checkin()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := auth.uid(); wk date;
begin
  if uid is null then return jsonb_build_object('due', false); end if;
  wk := public.kifaa_week_start(uid);
  return jsonb_build_object(
    'due', exists (select 1 from public.pilot_participants p
                    where p.user_id = uid and p.removed_at is null and p.invited_at < now() - interval '2 days')
           and not exists (select 1 from public.weekly_checkins c where c.user_id = uid and c.week_start = wk),
    'week_start', wk);
end $$;

create or replace function public.submit_checkin(p_helpfulness int, p_minutes int)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); wk date;
begin
  if uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_helpfulness is null or p_helpfulness not between 1 and 5 or p_minutes is null or p_minutes not between 0 and 600 then
    raise exception 'invalid check-in' using errcode = '22023';
  end if;
  wk := public.kifaa_week_start(uid);
  insert into public.weekly_checkins (user_id, week_start, helpfulness, minutes_saved, skipped)
  values (uid, wk, p_helpfulness, p_minutes, false)
  on conflict (user_id, week_start) do update
    set helpfulness = excluded.helpfulness, minutes_saved = excluded.minutes_saved, skipped = false, created_at = now();
  return jsonb_build_object('saved', true, 'week_start', wk);
end $$;

create or replace function public.skip_checkin()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); wk date;
begin
  if uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  wk := public.kifaa_week_start(uid);
  insert into public.weekly_checkins (user_id, week_start, skipped) values (uid, wk, true)
  on conflict (user_id, week_start) do nothing;
  return jsonb_build_object('skipped', true, 'week_start', wk);
end $$;

-- ------------------------------------------------------------------ invites (called by the kifaa-admin function)
create or replace function public.kifaa_pilot_add(p_admin uuid, p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare existed boolean;
begin
  if not public.kifaa_is_admin(p_admin) then raise exception 'not an admin' using errcode = '42501'; end if;
  select true into existed from public.pilot_participants where user_id = p_user;
  insert into public.pilot_participants (user_id, invited_by) values (p_user, p_admin)
  on conflict (user_id) do update set removed_at = null;
  insert into public.kifaa_chat_access (user_id, daily_limit) values (p_user, 3)
  on conflict (user_id) do nothing;              -- an existing (larger) limit is kept
  perform public.kifaa_audit(p_admin, null, 'pilot_invite', 'ok', jsonb_build_object('again', coalesce(existed, false)), null);
  return jsonb_build_object('participant', true, 'again', coalesce(existed, false));
end $$;
revoke all on function public.kifaa_pilot_add(uuid, uuid) from public, anon, authenticated;
grant execute on function public.kifaa_pilot_add(uuid, uuid) to service_role;

create or replace function public.kifaa_pilot_is_participant(p_user uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.pilot_participants where user_id = p_user and removed_at is null);
$$;
revoke all on function public.kifaa_pilot_is_participant(uuid) from public, anon, authenticated;
grant execute on function public.kifaa_pilot_is_participant(uuid) to service_role;

-- ------------------------------------------------------------------ page: admin
create or replace function public.admin_is()
returns boolean language sql stable security definer set search_path = '' as $$
  select public.kifaa_is_admin(auth.uid());
$$;

create or replace function public.admin_pilot_list()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.kifaa_is_admin(auth.uid()) then raise exception 'not an admin' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'user_id', p.user_id, 'email', u.email, 'invited_at', p.invited_at, 'removed_at', p.removed_at,
      'last_sign_in_at', u.last_sign_in_at,
      'chats_7d', (select count(*) from public.chat_conversations c where c.user_id = p.user_id and c.created_at > now() - interval '7 days'),
      'last_active', (select max(c.last_message_at) from public.chat_conversations c where c.user_id = p.user_id)
    ) order by p.invited_at desc)
    from public.pilot_participants p join auth.users u on u.id = p.user_id), '[]'::jsonb);
end $$;

create or replace function public.admin_pilot_remove(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid();
begin
  if not public.kifaa_is_admin(uid) then raise exception 'not an admin' using errcode = '42501'; end if;
  update public.pilot_participants set removed_at = now() where user_id = p_user and removed_at is null;
  if not found then return jsonb_build_object('removed', false); end if;
  if not public.kifaa_is_admin(p_user) then delete from public.kifaa_chat_access where user_id = p_user; end if;
  perform public.kifaa_audit(uid, null, 'pilot_remove', 'ok', '{}'::jsonb, null);
  return jsonb_build_object('removed', true);
end $$;

-- Totals and weekly counts for the pilot population (participants; optionally the admins too).
-- Weeks start on Monday, Dubai time.
create or replace function public.admin_pilot_metrics(p_weeks int default 6, p_include_admins boolean default false)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  n int := least(greatest(coalesce(p_weeks, 6), 1), 26);
  this_week date := date_trunc('week', now() at time zone 'Asia/Dubai')::date;
  pop uuid[];
  totals jsonb; weeks jsonb;
begin
  if not public.kifaa_is_admin(auth.uid()) then raise exception 'not an admin' using errcode = '42501'; end if;
  select array_agg(distinct x) into pop from (
    select user_id x from public.pilot_participants
    union select user_id from public.kifaa_admins where p_include_admins) s;
  pop := coalesce(pop, '{}');

  with
  wk as (select (this_week - 7 * g)::date ws from generate_series(0, n - 1) g),
  act as (   -- user-initiated activity only (not messages KIFAA's watchers sent)
    select user_id, created_at at time zone 'Asia/Dubai' t from public.chat_conversations where user_id = any(pop)
    union all select user_id, last_message_at at time zone 'Asia/Dubai' from public.chat_conversations where user_id = any(pop) and last_message_at is not null
    union all select user_id, created_at at time zone 'Asia/Dubai' from public.audit_log
      where user_id = any(pop) and tool not in ('travel_alert', 'morning_brief', 'pilot_invite', 'pilot_remove')
    union all select user_id, created_at at time zone 'Asia/Dubai' from public.listing_events where user_id = any(pop)
    union all select user_id, created_at at time zone 'Asia/Dubai' from public.reply_feedback where user_id = any(pop)
  ),
  per_week as (
    select w.ws,
      (select count(distinct a.user_id) from act a where a.t >= w.ws and a.t < w.ws + 7) active_users,
      (select count(*) from public.chat_conversations c where c.user_id = any(pop)
          and (c.created_at at time zone 'Asia/Dubai') >= w.ws and (c.created_at at time zone 'Asia/Dubai') < w.ws + 7) chats,
      (select coalesce(sum(c.messages), 0) from public.chat_conversations c where c.user_id = any(pop)
          and (c.created_at at time zone 'Asia/Dubai') >= w.ws and (c.created_at at time zone 'Asia/Dubai') < w.ws + 7) messages,
      (select coalesce(sum(c.gaze_messages), 0) from public.chat_conversations c where c.user_id = any(pop)
          and (c.created_at at time zone 'Asia/Dubai') >= w.ws and (c.created_at at time zone 'Asia/Dubai') < w.ws + 7) gaze_messages,
      (select coalesce(sum(c.voice_messages), 0) from public.chat_conversations c where c.user_id = any(pop)
          and (c.created_at at time zone 'Asia/Dubai') >= w.ws and (c.created_at at time zone 'Asia/Dubai') < w.ws + 7) voice_messages,
      (select count(*) from public.consent_requests r where r.user_id = any(pop) and r.decided_at is not null
          and r.status in ('approved', 'consumed', 'denied', 'revoked')
          and (r.decided_at at time zone 'Asia/Dubai') >= w.ws and (r.decided_at at time zone 'Asia/Dubai') < w.ws + 7) decisions,
      (select count(*) from public.action_executions e where e.user_id = any(pop) and e.mode = 'real'
          and (e.executed_at at time zone 'Asia/Dubai') >= w.ws and (e.executed_at at time zone 'Asia/Dubai') < w.ws + 7) real_actions,
      (select count(*) from public.audit_log l where l.user_id = any(pop) and l.tool = 'morning_brief' and l.result_status = 'sent'
          and (l.created_at at time zone 'Asia/Dubai') >= w.ws and (l.created_at at time zone 'Asia/Dubai') < w.ws + 7) briefs,
      (select count(*) from public.audit_log l where l.user_id = any(pop) and l.tool = 'travel_alert'
          and (l.created_at at time zone 'Asia/Dubai') >= w.ws and (l.created_at at time zone 'Asia/Dubai') < w.ws + 7) travel_alerts,
      (select count(*) from public.compare_searches s where s.user_id = any(pop)
          and (s.created_at at time zone 'Asia/Dubai') >= w.ws and (s.created_at at time zone 'Asia/Dubai') < w.ws + 7) compare_searches,
      (select count(*) filter (where f.rating = 1) from public.reply_feedback f where f.user_id = any(pop)
          and (f.created_at at time zone 'Asia/Dubai') >= w.ws and (f.created_at at time zone 'Asia/Dubai') < w.ws + 7) thumbs_up,
      (select count(*) filter (where f.rating = -1) from public.reply_feedback f where f.user_id = any(pop)
          and (f.created_at at time zone 'Asia/Dubai') >= w.ws and (f.created_at at time zone 'Asia/Dubai') < w.ws + 7) thumbs_down,
      (select count(*) from public.weekly_checkins k where k.user_id = any(pop) and not k.skipped and k.week_start = w.ws) checkins,
      (select round(avg(k.helpfulness), 2) from public.weekly_checkins k where k.user_id = any(pop) and not k.skipped and k.week_start = w.ws) avg_helpfulness,
      (select coalesce(sum(k.minutes_saved), 0) from public.weekly_checkins k where k.user_id = any(pop) and not k.skipped and k.week_start = w.ws) minutes_saved,
      (select round(coalesce(sum(c.cost_usd), 0), 2) from public.chat_conversations c where c.user_id = any(pop)
          and (c.created_at at time zone 'Asia/Dubai') >= w.ws and (c.created_at at time zone 'Asia/Dubai') < w.ws + 7) cost_usd
    from wk w
  )
  select jsonb_agg(to_jsonb(p) order by p.ws desc) into weeks from per_week p;

  select jsonb_build_object(
    'population', cardinality(pop),
    'invited', (select count(*) from public.pilot_participants),
    'joined', (select count(*) from public.pilot_participants p join auth.users u on u.id = p.user_id where u.last_sign_in_at is not null),
    'removed', (select count(*) from public.pilot_participants where removed_at is not null),
    'active_7d', (select count(distinct a.user_id) from (
        select user_id from public.chat_conversations where user_id = any(pop) and coalesce(last_message_at, created_at) > now() - interval '7 days'
        union select user_id from public.audit_log where user_id = any(pop) and created_at > now() - interval '7 days'
          and tool not in ('travel_alert', 'morning_brief', 'pilot_invite', 'pilot_remove')
        union select user_id from public.listing_events where user_id = any(pop) and created_at > now() - interval '7 days'
        union select user_id from public.reply_feedback where user_id = any(pop) and created_at > now() - interval '7 days') a),
    'returning_users', (select count(*) from (
        select c.user_id from public.chat_conversations c where c.user_id = any(pop)
         group by c.user_id having count(distinct date_trunc('week', c.created_at at time zone 'Asia/Dubai')) >= 2) r),
    'chats', (select count(*) from public.chat_conversations where user_id = any(pop)),
    'messages', (select coalesce(sum(messages), 0) from public.chat_conversations where user_id = any(pop)),
    'gaze_messages', (select coalesce(sum(gaze_messages), 0) from public.chat_conversations where user_id = any(pop)),
    'voice_messages', (select coalesce(sum(voice_messages), 0) from public.chat_conversations where user_id = any(pop)),
    'decisions', (select count(*) from public.consent_requests where user_id = any(pop) and decided_at is not null
                    and status in ('approved', 'consumed', 'denied', 'revoked')),
    'approved', (select count(*) from public.consent_requests where user_id = any(pop) and status in ('approved', 'consumed')),
    'real_actions', (select count(*) from public.action_executions where user_id = any(pop) and mode = 'real'),
    'briefs', (select count(*) from public.audit_log where user_id = any(pop) and tool = 'morning_brief' and result_status = 'sent'),
    'brief_users', (select count(*) from public.brief_settings where user_id = any(pop) and enabled),
    'travel_alerts', (select count(*) from public.audit_log where user_id = any(pop) and tool = 'travel_alert'),
    'calendar_users', (select count(*) from public.calendar_connections where user_id = any(pop) and status = 'active'),
    'telegram_users', (select count(*) from public.telegram_links where user_id = any(pop)),
    'compare_searches', (select count(*) from public.compare_searches where user_id = any(pop)),
    'thumbs_up', (select count(*) from public.reply_feedback where user_id = any(pop) and rating = 1),
    'thumbs_down', (select count(*) from public.reply_feedback where user_id = any(pop) and rating = -1),
    'checkins', (select count(*) from public.weekly_checkins where user_id = any(pop) and not skipped),
    'avg_helpfulness', (select round(avg(helpfulness), 2) from public.weekly_checkins where user_id = any(pop) and not skipped),
    'minutes_saved', (select coalesce(sum(minutes_saved), 0) from public.weekly_checkins where user_id = any(pop) and not skipped),
    'cost_usd', (select round(coalesce(sum(cost_usd), 0), 2) from public.chat_conversations where user_id = any(pop)),
    'generated_at', now()
  ) into totals;

  return jsonb_build_object('totals', totals, 'weeks', coalesce(weeks, '[]'::jsonb), 'include_admins', coalesce(p_include_admins, false));
end $$;

revoke all on function public.rate_reply(uuid, int, int) from public, anon;
revoke all on function public.get_reply_ratings(uuid) from public, anon;
revoke all on function public.get_checkin() from public, anon;
revoke all on function public.submit_checkin(int, int) from public, anon;
revoke all on function public.skip_checkin() from public, anon;
revoke all on function public.admin_is() from public, anon;
revoke all on function public.admin_pilot_list() from public, anon;
revoke all on function public.admin_pilot_remove(uuid) from public, anon;
revoke all on function public.admin_pilot_metrics(int, boolean) from public, anon;
grant execute on function public.rate_reply(uuid, int, int), public.get_reply_ratings(uuid), public.get_checkin(),
  public.submit_checkin(int, int), public.skip_checkin(), public.admin_is(), public.admin_pilot_list(),
  public.admin_pilot_remove(uuid), public.admin_pilot_metrics(int, boolean) to authenticated;

-- ------------------------------------------------------------------ erase also removes pilot data
create or replace function public.erase_user_data(p_user_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $$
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
end $$;
