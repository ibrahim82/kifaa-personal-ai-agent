-- KIFAA search and compare (spec phases 1 and 2), KIFAA multi-user project.
--
-- Google Places content (names, ratings, addresses, hours) is never stored: Google allows only place IDs
-- to be kept. So listings are referenced as "<source>:<id>" strings and fetched live. What is stored is the
-- user's own activity: searches (90 days), feedback events (12 or 24 months), saved comparisons.

-- ---------------------------------------------------------------- settings and preferences
alter table public.user_preferences add column if not exists compare_personalization boolean not null default true;
alter table public.user_preferences add column if not exists compare_recording boolean not null default true;

insert into public.kifaa_settings (key, value, updated_at) values ('places_daily_cap', '100', now())
on conflict (key) do nothing;

-- ---------------------------------------------------------------- tables
create table if not exists public.compare_searches (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  category    text not null check (category in ('product', 'restaurant', 'hotel')),
  query       text not null check (length(query) between 1 and 300),
  filters     jsonb not null default '{}',
  result_refs text[] not null default '{}',
  created_at  timestamptz not null default now()
);
create index if not exists compare_searches_user_idx on public.compare_searches (user_id, created_at desc);

create table if not exists public.listing_events (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  category   text not null check (category in ('product', 'restaurant', 'hotel')),
  ref        text not null check (ref ~ '^(google_places|amazon_ae|noon_ae|talabat_ae|booking):[A-Za-z0-9_-]{3,255}$'),
  kind       text not null check (kind in ('click', 'save', 'unsave', 'compare', 'outcome', 'not_for_me')),
  reason     text check (reason in ('price', 'brand', 'too_far', 'cuisine', 'quality', 'other')),
  cuisine    text check (cuisine ~ '^[a-z_]{2,30}$'),   -- KIFAA's own label, e.g. lebanese
  created_at timestamptz not null default now()
);
create index if not exists listing_events_user_idx on public.listing_events (user_id, created_at desc);

create table if not exists public.comparison_sets (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  category   text not null check (category in ('product', 'restaurant', 'hotel')),
  title      text check (length(title) <= 120),
  refs       text[] not null check (cardinality(refs) between 2 and 4),
  created_at timestamptz not null default now(),
  opened_at  timestamptz
);
create index if not exists comparison_sets_user_idx on public.comparison_sets (user_id, created_at desc);

create table if not exists public.places_usage (
  day      date primary key,
  requests integer not null default 0
);

alter table public.compare_searches enable row level security;
alter table public.listing_events  enable row level security;
alter table public.comparison_sets enable row level security;
alter table public.places_usage    enable row level security;
revoke all on public.compare_searches, public.listing_events, public.comparison_sets, public.places_usage
  from public, anon, authenticated;

-- ---------------------------------------------------------------- helpers
create or replace function public.kifaa_valid_refs(p_refs text[])
returns boolean language sql immutable set search_path = '' as $$
  select coalesce(bool_and(r ~ '^(google_places|amazon_ae|noon_ae|talabat_ae|booking):[A-Za-z0-9_-]{3,255}$'), true)
    from unnest(p_refs) r;
$$;

-- Reserve n Google Places requests for today (Dubai time). False when the daily cap would be passed.
create or replace function public.kifaa_places_take(p_n integer)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  v_cap integer := coalesce((select value::integer from public.kifaa_settings where key = 'places_daily_cap'), 100);
  v_day date := (now() at time zone 'Asia/Dubai')::date;
  v_used integer;
begin
  if p_n is null or p_n < 1 or p_n > 10 then raise exception 'bad request count' using errcode = '22023'; end if;
  insert into public.places_usage as u (day, requests) values (v_day, p_n)
  on conflict (day) do update set requests = u.requests + p_n
  returning requests into v_used;
  if v_used > v_cap then
    update public.places_usage set requests = requests - p_n where day = v_day;
    return false;
  end if;
  return true;
end $$;

-- ---------------------------------------------------------------- agent tools (gw_*)
-- Ranking inputs: decayed weights per venue and per cuisine (half-life 90 days), plus the switches.
create or replace function public.gw_compare_context(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  p public.user_preferences;
begin
  select * into p from public.user_preferences where user_id = s.user_id;
  return jsonb_build_object(
    'personalization', coalesce(p.compare_personalization, true),
    'recording',       coalesce(p.compare_recording, true),
    'events',          (select count(*) from public.listing_events where user_id = s.user_id),
    'venues', coalesce((
      select jsonb_object_agg(ref, round(w::numeric, 3)) from (
        select ref, sum(case kind when 'outcome' then 1.0 when 'save' then 0.6 when 'unsave' then -0.6
                                  when 'click' then 0.3 when 'compare' then 0.1 when 'not_for_me' then -1.0 end
                        * power(0.5, extract(epoch from now() - created_at) / 86400 / 90)) w
          from public.listing_events where user_id = s.user_id group by ref) v
       where abs(w) >= 0.05), '{}'::jsonb),
    'cuisines', coalesce((
      select jsonb_object_agg(cuisine, round(w::numeric, 3)) from (
        select cuisine, sum(case kind when 'outcome' then 1.0 when 'save' then 0.6 when 'unsave' then -0.6
                                      when 'click' then 0.3 when 'compare' then 0.1 when 'not_for_me' then 0 end
                            * power(0.5, extract(epoch from now() - created_at) / 86400 / 90)) w
          from public.listing_events where user_id = s.user_id and cuisine is not null group by cuisine) c
       where w >= 0.05), '{}'::jsonb));
end $$;

create or replace function public.gw_log_compare_search(p_token text, p_category text, p_query text,
                                                        p_filters jsonb, p_refs text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  v_id bigint;
begin
  if not public.kifaa_valid_refs(p_refs) then raise exception 'bad listing reference' using errcode = '22023'; end if;
  if not coalesce((select compare_recording from public.user_preferences where user_id = s.user_id), true) then
    return jsonb_build_object('recorded', false);
  end if;
  insert into public.compare_searches (user_id, category, query, filters, result_refs)
  values (s.user_id, p_category, left(btrim(p_query), 300), coalesce(p_filters, '{}'), coalesce(p_refs, '{}'))
  returning id into v_id;
  perform public.kifaa_audit(s.user_id, s.id, 'search_listings', 'ok',
    jsonb_build_object('category', p_category, 'results', cardinality(coalesce(p_refs, '{}'))));
  return jsonb_build_object('recorded', true, 'search_id', v_id);
end $$;

create or replace function public.gw_record_listing_event(p_token text, p_category text, p_ref text, p_kind text,
                                                          p_reason text default null, p_cuisine text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  -- Paused recording still takes explicit corrections ("not for me").
  if p_kind <> 'not_for_me'
     and not coalesce((select compare_recording from public.user_preferences where user_id = s.user_id), true) then
    return jsonb_build_object('recorded', false, 'why', 'history recording is paused');
  end if;
  insert into public.listing_events (user_id, category, ref, kind, reason, cuisine)
  values (s.user_id, p_category, p_ref, p_kind, p_reason, p_cuisine);
  perform public.kifaa_audit(s.user_id, s.id, 'record_listing_event', 'ok', jsonb_build_object('kind', p_kind));
  return jsonb_build_object('recorded', true);
end $$;

create or replace function public.gw_save_comparison(p_token text, p_category text, p_refs text[], p_title text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  v_id uuid;
begin
  if not public.kifaa_valid_refs(p_refs) then raise exception 'bad listing reference' using errcode = '22023'; end if;
  if (select count(*) from public.comparison_sets where user_id = s.user_id) >= 50 then
    raise exception 'You have 50 saved comparisons; delete one first' using errcode = '54000';
  end if;
  insert into public.comparison_sets (user_id, category, title, refs)
  values (s.user_id, p_category, nullif(btrim(p_title), ''), p_refs) returning id into v_id;
  perform public.kifaa_audit(s.user_id, s.id, 'save_comparison', 'ok', jsonb_build_object('items', cardinality(p_refs)));
  return jsonb_build_object('comparison_id', v_id);
end $$;

create or replace function public.gw_list_comparisons(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return coalesce((select jsonb_agg(jsonb_build_object('comparison_id', id, 'category', category, 'title', title,
                                    'items', cardinality(refs), 'created_at', created_at, 'opened_at', opened_at)
                                    order by created_at desc)
                     from public.comparison_sets where user_id = s.user_id), '[]'::jsonb);
end $$;

create or replace function public.gw_get_comparison(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  c public.comparison_sets;
begin
  update public.comparison_sets set opened_at = now() where id = p_id and user_id = s.user_id returning * into c;
  if not found then raise exception 'No such comparison' using errcode = 'P0002'; end if;
  return jsonb_build_object('comparison_id', c.id, 'category', c.category, 'title', c.title, 'refs', to_jsonb(c.refs),
                            'created_at', c.created_at);
end $$;

create or replace function public.gw_delete_comparison(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin
  delete from public.comparison_sets where id = p_id and user_id = s.user_id;
  if not found then raise exception 'No such comparison' using errcode = 'P0002'; end if;
  perform public.kifaa_audit(s.user_id, s.id, 'delete_comparison', 'ok', '{}'::jsonb);
  return jsonb_build_object('deleted', true);
end $$;

create or replace function public.gw_set_compare_prefs(p_token text, p_personalization boolean default null,
                                                       p_recording boolean default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  p public.user_preferences;
begin
  insert into public.user_preferences (user_id) values (s.user_id) on conflict (user_id) do nothing;
  update public.user_preferences
     set compare_personalization = coalesce(p_personalization, compare_personalization),
         compare_recording = coalesce(p_recording, compare_recording), updated_at = now()
   where user_id = s.user_id returning * into p;
  perform public.kifaa_audit(s.user_id, s.id, 'set_compare_prefs', 'ok',
    jsonb_build_object('personalization', p.compare_personalization, 'recording', p.compare_recording));
  return jsonb_build_object('personalization', p.compare_personalization, 'recording', p.compare_recording);
end $$;

-- ---------------------------------------------------------------- page RPCs (signed-in user)
create or replace function public.get_compare_prefs()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_user uuid := auth.uid(); p public.user_preferences;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  select * into p from public.user_preferences where user_id = v_user;
  return jsonb_build_object(
    'personalization', coalesce(p.compare_personalization, true),
    'recording', coalesce(p.compare_recording, true),
    'searches', (select count(*) from public.compare_searches where user_id = v_user),
    'events', (select count(*) from public.listing_events where user_id = v_user),
    'comparisons', (select count(*) from public.comparison_sets where user_id = v_user));
end $$;

create or replace function public.set_compare_prefs(p_personalization boolean, p_recording boolean)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid();
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_personalization is null or p_recording is null then raise exception 'both values are required' using errcode = '22023'; end if;
  insert into public.user_preferences (user_id, compare_personalization, compare_recording)
  values (v_user, p_personalization, p_recording)
  on conflict (user_id) do update set compare_personalization = excluded.compare_personalization,
                                      compare_recording = excluded.compare_recording, updated_at = now();
  perform public.kifaa_audit(v_user, null, 'set_compare_prefs', 'ok',
    jsonb_build_object('personalization', p_personalization, 'recording', p_recording));
  return jsonb_build_object('personalization', p_personalization, 'recording', p_recording);
end $$;

-- Deletes the history behind recommendations. Saved comparisons stay (the user deletes those one by one).
create or replace function public.delete_compare_history()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid := auth.uid(); n_s integer; n_e integer;
begin
  if v_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  delete from public.compare_searches where user_id = v_user;
  get diagnostics n_s = row_count;
  delete from public.listing_events where user_id = v_user;
  get diagnostics n_e = row_count;
  perform public.kifaa_audit(v_user, null, 'delete_compare_history', 'ok', jsonb_build_object('searches', n_s, 'events', n_e));
  return jsonb_build_object('searches', n_s, 'events', n_e);
end $$;

-- ---------------------------------------------------------------- retention
create or replace function public.kifaa_compare_retention()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare a integer; b integer; c integer;
begin
  delete from public.compare_searches where created_at < now() - interval '90 days';
  get diagnostics a = row_count;
  delete from public.listing_events
   where (kind in ('click', 'save', 'unsave', 'compare') and created_at < now() - interval '12 months')
      or (kind in ('outcome', 'not_for_me') and created_at < now() - interval '24 months');
  get diagnostics b = row_count;
  delete from public.places_usage where day < (now() at time zone 'Asia/Dubai')::date - 30;
  get diagnostics c = row_count;
  return jsonb_build_object('searches', a, 'events', b, 'usage_days', c);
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
  delete from compare_searches    where user_id = p_user_id;
  delete from listing_events      where user_id = p_user_id;
  delete from comparison_sets     where user_id = p_user_id;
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
revoke all on function public.kifaa_valid_refs(text[]) from public, anon, authenticated;
revoke all on function public.kifaa_places_take(integer) from public, anon, authenticated;
revoke all on function public.gw_compare_context(text) from public, anon, authenticated;
revoke all on function public.gw_log_compare_search(text, text, text, jsonb, text[]) from public, anon, authenticated;
revoke all on function public.gw_record_listing_event(text, text, text, text, text, text) from public, anon, authenticated;
revoke all on function public.gw_save_comparison(text, text, text[], text) from public, anon, authenticated;
revoke all on function public.gw_list_comparisons(text) from public, anon, authenticated;
revoke all on function public.gw_get_comparison(text, uuid) from public, anon, authenticated;
revoke all on function public.gw_delete_comparison(text, uuid) from public, anon, authenticated;
revoke all on function public.gw_set_compare_prefs(text, boolean, boolean) from public, anon, authenticated;
revoke all on function public.kifaa_compare_retention() from public, anon, authenticated;
revoke all on function public.get_compare_prefs() from public, anon;
revoke all on function public.set_compare_prefs(boolean, boolean) from public, anon;
revoke all on function public.delete_compare_history() from public, anon;
grant execute on function public.kifaa_places_take(integer) to service_role;
grant execute on function public.gw_compare_context(text) to service_role;
grant execute on function public.gw_log_compare_search(text, text, text, jsonb, text[]) to service_role;
grant execute on function public.gw_record_listing_event(text, text, text, text, text, text) to service_role;
grant execute on function public.gw_save_comparison(text, text, text[], text) to service_role;
grant execute on function public.gw_list_comparisons(text) to service_role;
grant execute on function public.gw_get_comparison(text, uuid) to service_role;
grant execute on function public.gw_delete_comparison(text, uuid) to service_role;
grant execute on function public.gw_set_compare_prefs(text, boolean, boolean) to service_role;
grant execute on function public.get_compare_prefs() to authenticated;
grant execute on function public.set_compare_prefs(boolean, boolean) to authenticated;
grant execute on function public.delete_compare_history() to authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'kifaa-compare-retention';
select cron.schedule('kifaa-compare-retention', '27 3 * * *', 'select public.kifaa_compare_retention()');
