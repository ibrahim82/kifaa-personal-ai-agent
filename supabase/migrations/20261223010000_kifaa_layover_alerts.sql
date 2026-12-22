-- KIFAA layover alerts: one active layover per user, checked against live traffic, told on Telegram.
-- Only adds things. No existing table or function is changed, so appointment alerts work as before.
-- Deploy the kifaa-layover edge function BEFORE running this (the schedule at the end calls it).
--
-- To undo:
--   select cron.unschedule('kifaa-layover'); select cron.unschedule('kifaa-layover-retention');
--   drop trigger if exists trg_profiles_layover_erase on public.profiles;
--   drop table public.layover_trips cascade;
--   and drop the functions named *layover* below.

create table if not exists public.layover_trips (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null references auth.users(id) on delete cascade,
  land_at         timestamptz not null,
  depart_at       timestamptz not null,
  stops           text[] not null check (cardinality(stops) between 1 and 5
                    and stops <@ array['mall', 'burj', 'frame', 'museum', 'creek']),
  easy            boolean not null default false,
  bags            boolean not null default false,
  outside         boolean not null default false,
  delay_min       integer not null default 0 check (delay_min between 0 and 1440),
  gate_min        integer not null default 0 check (gate_min between 0 and 60),
  traffic_min     integer not null default 0,
  status          text not null default 'watching' check (status in ('watching', 'done', 'stopped', 'failed')),
  outcome         text,
  told_leave_by   timestamptz,
  told_stops      text[],
  soon_sent       boolean not null default false,
  now_sent        boolean not null default false,
  changes_sent    integer not null default 0,
  send_failures   integer not null default 0,
  last_message_at timestamptz,
  last_checked_at timestamptz,
  next_check_at   timestamptz not null default now(),
  version         integer not null default 1,
  created_at      timestamptz not null default now(),
  check (depart_at > land_at and depart_at <= land_at + interval '24 hours')
);
create unique index if not exists layover_trips_one_active on public.layover_trips (user_id) where status = 'watching';
create index if not exists layover_trips_due on public.layover_trips (next_check_at) where status = 'watching';
alter table public.layover_trips enable row level security;
revoke all on public.layover_trips from public, anon, authenticated;

-- ---------------------------------------------------------------- the app (signed-in user, own trip only)
create or replace function public.get_layover()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  return jsonb_build_object(
    'telegram_linked', exists (select 1 from public.telegram_links where user_id = v_user),
    'trip', (select jsonb_build_object('status', t.status, 'outcome', t.outcome, 'land_at', t.land_at,
               'depart_at', t.depart_at, 'stops', to_jsonb(coalesce(t.told_stops, t.stops)), 'leave_by', t.told_leave_by,
               'outside', t.outside, 'delay_min', t.delay_min, 'last_checked_at', t.last_checked_at)
               from public.layover_trips t where t.user_id = v_user and t.depart_at > now()
              order by t.created_at desc limit 1));
end $$;

create or replace function public.start_layover(p_land_at timestamptz, p_depart_at timestamptz, p_stops text[],
  p_easy boolean, p_bags boolean, p_entry_confirmed boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_entry_confirmed is not true then raise exception 'entry to the UAE is not confirmed' using errcode = '22023'; end if;
  if p_land_at is null or p_depart_at is null or p_depart_at <= p_land_at or p_depart_at > p_land_at + interval '24 hours'
     or p_depart_at <= now() or p_depart_at > now() + interval '60 days' then
    raise exception 'flight times are not valid' using errcode = '22023';
  end if;
  if not exists (select 1 from public.telegram_links where user_id = v_user) then
    raise exception 'telegram is not linked' using errcode = '55000';
  end if;
  if (select count(*) from public.layover_trips where user_id = v_user and created_at > now() - interval '1 day') >= 10 then
    raise exception 'too many layovers today' using errcode = '54000';
  end if;
  update public.layover_trips set status = 'stopped', outcome = 'replaced', version = version + 1
   where user_id = v_user and status = 'watching';
  insert into public.layover_trips (user_id, land_at, depart_at, stops, easy, bags)
  values (v_user, p_land_at, p_depart_at, p_stops, coalesce(p_easy, false), coalesce(p_bags, false));
  perform public.kifaa_audit(v_user, null, 'start_layover', 'ok', '{}'::jsonb);
  return public.get_layover();
end $$;

-- What the traveller tells KIFAA. The delay is the total against the timetable, not added up.
create or replace function public.update_layover(p_delay_min integer default null, p_gate_min integer default null,
  p_outside boolean default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  update public.layover_trips
     set delay_min = coalesce(p_delay_min, delay_min), gate_min = coalesce(p_gate_min, gate_min),
         outside = outside or coalesce(p_outside, false), next_check_at = now(), version = version + 1
   where user_id = v_user and status = 'watching';
  if not found then raise exception 'no active layover' using errcode = 'P0002'; end if;
  return public.get_layover();
end $$;

create or replace function public.stop_layover()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  delete from public.layover_trips where user_id = v_user; -- stopping also deletes the flight times
  perform public.kifaa_audit(v_user, null, 'stop_layover', 'ok', '{}'::jsonb);
  return public.get_layover();
end $$;

-- ---------------------------------------------------------------- the edge function (service role)
-- Take the trips that need a check. Each is held for 2 minutes so two runs can't message twice.
create or replace function public.kifaa_layover_claim()
returns jsonb language sql security definer set search_path = '' as $$
  with due as (
    select t.id from public.layover_trips t
     where t.status = 'watching' and t.next_check_at <= now() and t.depart_at > now()
       and exists (select 1 from public.telegram_links l where l.user_id = t.user_id)
     order by t.next_check_at limit 20 for update of t skip locked),
  held as (
    update public.layover_trips t set next_check_at = now() + interval '2 minutes'
      from due where t.id = due.id returning t.*)
  select coalesce(jsonb_agg(to_jsonb(h) || jsonb_build_object('chat_id', l.chat_id,
           'language', coalesce(p.language, 'en'))), '[]'::jsonb)
    from held h join public.telegram_links l on l.user_id = h.user_id
    left join public.profiles p on p.user_id = h.user_id;
$$;

create or replace function public.kifaa_layover_record(p_id uuid, p_version integer, p_kind text, p_sent boolean,
  p_done boolean, p_leave_by timestamptz, p_stops text[], p_traffic_min integer, p_next_check_at timestamptz)
returns void language plpgsql security definer set search_path = '' as $$
declare v_user uuid;
begin
  update public.layover_trips set
    traffic_min     = p_traffic_min,
    -- A stop that was cut never comes back by itself.
    stops           = case when p_sent and cardinality(p_stops) > 0 then p_stops else stops end,
    told_stops      = case when p_sent and cardinality(p_stops) > 0 then p_stops else told_stops end,
    told_leave_by   = case when p_sent then p_leave_by else told_leave_by end,
    soon_sent       = soon_sent or (p_sent and p_kind in ('soon', 'now')),
    now_sent        = now_sent or (p_sent and p_kind = 'now'),
    changes_sent    = changes_sent + (p_sent and p_kind = 'changed')::int,
    last_message_at = case when p_sent then now() else last_message_at end,
    send_failures   = case when p_sent then 0 else send_failures end,
    last_checked_at = now(),
    -- If the traveller changed something during this check, keep the trip open and check again at once.
    status          = case when p_done and version = p_version then 'done' else status end,
    outcome         = case when p_done and version = p_version then p_kind else outcome end,
    next_check_at   = case when version = p_version then p_next_check_at else now() end
   where id = p_id and status = 'watching'
  returning user_id into v_user;
  if v_user is not null and p_sent then
    perform public.kifaa_audit(v_user, null, 'layover_alert', 'ok', jsonb_build_object('kind', p_kind));
  end if;
end $$;

create or replace function public.kifaa_layover_send_failed(p_id uuid, p_gone boolean)
returns void language sql security definer set search_path = '' as $$
  update public.layover_trips
     set send_failures = send_failures + 1, next_check_at = now() + interval '1 minute',
         status = case when p_gone or send_failures + 1 >= 5 then 'failed' else status end,
         outcome = case when p_gone or send_failures + 1 >= 5 then 'telegram' else outcome end
   where id = p_id and status = 'watching';
$$;

-- ---------------------------------------------------------------- schedule, retention, erasure
create or replace function public.kifaa_layover_tick()
returns void language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.layover_trips t join public.telegram_links l on l.user_id = t.user_id
              where t.status = 'watching' and t.next_check_at <= now() and t.depart_at > now()) then
    perform net.http_post(
      url := 'https://xbcaspaikjeovemvnhgm.supabase.co/functions/v1/kifaa-layover',
      body := '{}'::jsonb,
      headers := jsonb_build_object('Content-Type', 'application/json',
        'x-kifaa-cron', (select decrypted_secret from vault.decrypted_secrets where name = 'kifaa_watcher_secret')),
      timeout_milliseconds := 30000);
  end if;
end $$;

create or replace function public.kifaa_layover_retention()
returns void language sql security definer set search_path = '' as $$
  delete from public.layover_trips where depart_at < now() - interval '1 day';
$$;

-- erase_user_data removes the profile; the layover goes with it without changing that function.
create or replace function public.kifaa_layover_erase()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  delete from public.layover_trips where user_id = old.user_id;
  return old;
end $$;
drop trigger if exists trg_profiles_layover_erase on public.profiles;
create trigger trg_profiles_layover_erase after delete on public.profiles
  for each row execute function public.kifaa_layover_erase();

revoke all on function public.get_layover() from public, anon;
revoke all on function public.start_layover(timestamptz, timestamptz, text[], boolean, boolean, boolean) from public, anon;
revoke all on function public.update_layover(integer, integer, boolean) from public, anon;
revoke all on function public.stop_layover() from public, anon;
revoke all on function public.kifaa_layover_claim() from public, anon, authenticated;
revoke all on function public.kifaa_layover_record(uuid, integer, text, boolean, boolean, timestamptz, text[], integer, timestamptz) from public, anon, authenticated;
revoke all on function public.kifaa_layover_send_failed(uuid, boolean) from public, anon, authenticated;
revoke all on function public.kifaa_layover_tick() from public, anon, authenticated;
revoke all on function public.kifaa_layover_retention() from public, anon, authenticated;
revoke all on function public.kifaa_layover_erase() from public, anon, authenticated;
grant execute on function public.get_layover() to authenticated;
grant execute on function public.start_layover(timestamptz, timestamptz, text[], boolean, boolean, boolean) to authenticated;
grant execute on function public.update_layover(integer, integer, boolean) to authenticated;
grant execute on function public.stop_layover() to authenticated;
grant execute on function public.kifaa_layover_claim() to service_role;
grant execute on function public.kifaa_layover_record(uuid, integer, text, boolean, boolean, timestamptz, text[], integer, timestamptz) to service_role;
grant execute on function public.kifaa_layover_send_failed(uuid, boolean) to service_role;

select cron.unschedule(jobid) from cron.job where jobname in ('kifaa-layover', 'kifaa-layover-retention');
select cron.schedule('kifaa-layover', '* * * * *', 'select public.kifaa_layover_tick()');
select cron.schedule('kifaa-layover-retention', '27 3 * * *', 'select public.kifaa_layover_retention()');
