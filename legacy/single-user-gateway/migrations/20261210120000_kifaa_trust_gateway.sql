-- KIFAA Trust Gateway: tables, row-level security, app functions and agent gateway functions.
-- Target: a dedicated Supabase project on Postgres 15 or later.
--
-- Two kinds of caller, kept apart:
--   * The user's app signs in with Supabase Auth (role "authenticated"). Row-level security limits it
--     to the user's own rows. Only the app can approve consent, confirm memories and start agent sessions.
--   * The KIFAA agent never holds a Supabase login. It holds a short-lived agent session token that the
--     app minted for one user. It reaches the database only through the "gateway" functions, which work
--     out the user from the token. No gateway function accepts a user id.

-- ---------------------------------------------------------------------------------------------------
-- 0. Extensions, schemas, roles
-- ---------------------------------------------------------------------------------------------------

create extension if not exists pgcrypto with schema extensions;

create schema if not exists private;   -- helpers and agent sessions; never exposed through the API
create schema if not exists gateway;   -- agent-facing functions; never exposed through the API
revoke all on schema private from public;
revoke all on schema gateway from public;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'kifaa_gateway') then
    create role kifaa_gateway nologin noinherit;
  end if;
end $$;
grant usage on schema gateway to kifaa_gateway;
grant usage on schema public to kifaa_gateway;   -- to name the enum types; it gets no table privileges
-- The gateway edge function connects as a login role that is a member of kifaa_gateway.
-- Create it outside this migration so its password never lands in version control (see DESIGN.md).

-- ---------------------------------------------------------------------------------------------------
-- 1. Types
-- ---------------------------------------------------------------------------------------------------

create type public.kifaa_channel    as enum ('text', 'voice', 'gaze', 'pointer');
create type public.kifaa_actor      as enum ('agent', 'user', 'system');
create type public.memory_category  as enum ('preference', 'format', 'routine', 'project', 'decision', 'context');
create type public.memory_status    as enum ('pending', 'confirmed', 'rejected');
create type public.item_status      as enum ('active', 'done', 'cancelled');
create type public.consent_status   as enum ('pending', 'approved', 'denied', 'revoked', 'expired', 'consumed');
create type public.protected_action as enum (
  'send_message', 'send_email', 'calendar_create', 'calendar_change', 'calendar_cancel',
  'booking', 'purchase', 'payment', 'share_data', 'delete_data', 'account_change', 'set_alarm'
);

-- ---------------------------------------------------------------------------------------------------
-- 2. Helpers
-- ---------------------------------------------------------------------------------------------------

create or replace function private.touch_updated_at() returns trigger
language plpgsql set search_path = '' as $$
begin
  new.updated_at := now();
  return new;
end $$;

-- Canonical hash of action parameters. jsonb's text form is deterministic for equal values
-- (keys are sorted and whitespace normalised), so equal parameters always give the same hash.
create or replace function private.params_hash(p jsonb) returns text
language sql immutable strict set search_path = '' as $$
  select encode(sha256(convert_to(p::text, 'UTF8')), 'hex')
$$;

create or replace function private.token_hash(p_token text) returns text
language sql immutable strict set search_path = '' as $$
  select encode(sha256(convert_to(p_token, 'UTF8')), 'hex')
$$;

create or replace function private.check_timezone() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.timezone is not null
     and not exists (select 1 from pg_catalog.pg_timezone_names where name = new.timezone) then
    raise exception 'unknown timezone: %', new.timezone using errcode = '22023';
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 3. Tables
-- ---------------------------------------------------------------------------------------------------

create table public.profiles (
  user_id            uuid primary key references auth.users (id) on delete cascade,
  display_name       text check (char_length(display_name) <= 80),
  preferred_language text not null default 'ar' check (preferred_language in ('ar', 'en')),
  timezone           text check (char_length(timezone) <= 64),
  format_prefs       jsonb not null default '{}'::jsonb check (jsonb_typeof(format_prefs) = 'object'),
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

create table public.saved_places (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  label      text not null check (label in ('home', 'work', 'other')),
  name       text check (char_length(name) <= 80),
  address    text check (char_length(address) <= 300),
  created_at timestamptz not null default now()
);

-- Memories the agent proposes stay pending until the user confirms them in the app.
-- Categories are a fixed, low-sensitivity list; there is deliberately no health, finance or identity category.
create table public.memories (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references auth.users (id) on delete cascade,
  category    public.memory_category not null,
  content     text not null check (char_length(content) between 1 and 500),
  status      public.memory_status not null default 'pending',
  proposed_by public.kifaa_actor not null default 'agent',
  created_at  timestamptz not null default now(),
  reviewed_at timestamptz,
  constraint memories_review_consistent check ((status = 'pending') = (reviewed_at is null))
);

create table public.goals (
  id           uuid primary key default gen_random_uuid(),
  user_id      uuid not null default auth.uid() references auth.users (id) on delete cascade,
  title        text not null check (char_length(title) between 1 and 200),
  description  text check (char_length(description) <= 2000),
  confirmed    boolean not null default false,
  user_wording text check (char_length(user_wording) <= 1000),   -- the user's own words confirming the goal
  status       public.item_status not null default 'active',
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  unique (id, user_id),
  constraint goals_confirmed_needs_wording
    check (not confirmed or coalesce(char_length(btrim(user_wording)), 0) > 0)
);

create table public.tasks (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  goal_id    uuid,
  title      text not null check (char_length(title) between 1 and 200),
  notes      text check (char_length(notes) <= 2000),
  due_at     timestamptz,
  location   text check (char_length(location) <= 300),
  status     public.item_status not null default 'active',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  -- A task can only point at a goal of the same user.
  foreign key (goal_id, user_id) references public.goals (id, user_id) on delete set null (goal_id)
);

create table public.session_summaries (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users (id) on delete cascade,
  channel    public.kifaa_channel not null default 'text',
  summary    text not null check (char_length(summary) between 1 and 2000),
  open_items text check (char_length(open_items) <= 1000),
  created_at timestamptz not null default now()
);

-- Agent session tokens. Only a hash is stored; the token itself is shown once, to the app.
create table private.agent_sessions (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users (id) on delete cascade,
  token_hash text not null unique,
  channel    public.kifaa_channel not null default 'text',
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  revoked_at timestamptz
);

create table public.consent_requests (
  id               uuid primary key default gen_random_uuid(),
  user_id          uuid not null references auth.users (id) on delete cascade,
  agent_session_id uuid references private.agent_sessions (id) on delete set null,
  action_type      public.protected_action not null,
  params           jsonb not null check (jsonb_typeof(params) = 'object'),
  params_hash      text not null,
  summary          text not null check (char_length(summary) between 1 and 1000),  -- plain-language read-back
  cost_text        text check (char_length(cost_text) <= 200),
  deadline         timestamptz,
  risk_notes       text check (char_length(risk_notes) <= 1000),
  trust_assessment jsonb not null,   -- advisory record of the Trust and Consent Agent; never authorization
  status           public.consent_status not null default 'pending',
  created_at       timestamptz not null default now(),
  expires_at       timestamptz not null,
  decided_at       timestamptz,
  constraint consent_expiry_after_creation check (expires_at > created_at)
);

-- One execution per approval. mode can only be 'simulation': enabling real execution needs a new,
-- separately reviewed migration, as the system prompt's §6 requires.
create table public.action_executions (
  id          uuid primary key default gen_random_uuid(),
  consent_id  uuid not null unique references public.consent_requests (id) on delete cascade,
  user_id     uuid not null references auth.users (id) on delete cascade,
  params_hash text not null,
  mode        text not null default 'simulation' check (mode = 'simulation'),
  outcome     text not null check (outcome in ('simulated', 'failed')),
  result      jsonb not null default '{}'::jsonb,
  executed_at timestamptz not null default now()
);

-- Append-only. No foreign key, so the record of what happened survives account deletion until a
-- deliberate retention job removes it.
create table public.audit_log (
  id         bigint generated always as identity primary key,
  user_id    uuid not null,
  actor      public.kifaa_actor not null,
  event      text not null check (char_length(event) <= 64),
  ref_id     uuid,
  details    jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

create index on public.saved_places (user_id);
create index on public.memories (user_id, status);
create index on public.goals (user_id, status);
create index on public.tasks (user_id, due_at);
create index on public.tasks (goal_id);
create index on public.session_summaries (user_id, created_at desc);
create index on private.agent_sessions (user_id);
create index on public.consent_requests (user_id, status);
create index on public.consent_requests (agent_session_id);
create index on public.action_executions (user_id);
create index on public.audit_log (user_id, created_at desc);

-- ---------------------------------------------------------------------------------------------------
-- 4. Triggers
-- ---------------------------------------------------------------------------------------------------

create trigger profiles_touch before update on public.profiles
  for each row execute function private.touch_updated_at();
create trigger profiles_timezone before insert or update of timezone on public.profiles
  for each row execute function private.check_timezone();
create trigger goals_touch before update on public.goals
  for each row execute function private.touch_updated_at();
create trigger tasks_touch before update on public.tasks
  for each row execute function private.touch_updated_at();

create or replace function private.handle_new_user() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles (user_id) values (new.id) on conflict (user_id) do nothing;
  return new;
end $$;

create trigger on_auth_user_created_kifaa after insert on auth.users
  for each row execute function private.handle_new_user();

-- Consent requests: the hash is computed here, never supplied by a caller. Everything the user approves
-- is frozen; only status and decided_at may change, and only along allowed transitions.
create or replace function private.consent_guard() returns trigger
language plpgsql set search_path = '' as $$
begin
  if tg_op = 'INSERT' then
    new.params_hash := private.params_hash(new.params);
    new.status      := 'pending';
    new.decided_at  := null;
    return new;
  end if;

  if (new.user_id, new.agent_session_id, new.action_type, new.params, new.params_hash, new.summary,
      new.cost_text, new.deadline, new.risk_notes, new.trust_assessment, new.created_at, new.expires_at)
     is distinct from
     (old.user_id, old.agent_session_id, old.action_type, old.params, old.params_hash, old.summary,
      old.cost_text, old.deadline, old.risk_notes, old.trust_assessment, old.created_at, old.expires_at)
     -- agent_session_id may only go to null, when the session row is removed
     and not (new.agent_session_id is null
              and (new.user_id, new.action_type, new.params, new.params_hash, new.summary, new.cost_text,
                   new.deadline, new.risk_notes, new.trust_assessment, new.created_at, new.expires_at)
                  is not distinct from
                  (old.user_id, old.action_type, old.params, old.params_hash, old.summary, old.cost_text,
                   old.deadline, old.risk_notes, old.trust_assessment, old.created_at, old.expires_at)) then
    raise exception 'consent requests cannot be edited; create a new request instead' using errcode = '42501';
  end if;

  if new.status is distinct from old.status and not (
       (old.status = 'pending'  and new.status in ('approved', 'denied', 'expired'))
    or (old.status = 'approved' and new.status in ('consumed', 'revoked', 'expired'))
  ) then
    raise exception 'consent status cannot change from % to %', old.status, new.status using errcode = '42501';
  end if;
  return new;
end $$;

create trigger consent_requests_guard before insert or update on public.consent_requests
  for each row execute function private.consent_guard();

create or replace function private.audit_append_only() returns trigger
language plpgsql set search_path = '' as $$
begin
  raise exception 'audit_log is append-only' using errcode = '42501';
end $$;

create trigger audit_log_no_update_delete before update or delete on public.audit_log
  for each row execute function private.audit_append_only();
create trigger audit_log_no_truncate before truncate on public.audit_log
  for each statement execute function private.audit_append_only();

create or replace function private.audit(
  p_user uuid, p_actor public.kifaa_actor, p_event text, p_ref uuid, p_details jsonb default '{}'::jsonb
) returns void
language sql set search_path = '' as $$
  insert into public.audit_log (user_id, actor, event, ref_id, details)
  values (p_user, p_actor, p_event, p_ref, coalesce(p_details, '{}'::jsonb));
$$;

-- ---------------------------------------------------------------------------------------------------
-- 5. Row-level security and table privileges (the user's app)
-- ---------------------------------------------------------------------------------------------------

alter table public.profiles          enable row level security;
alter table public.saved_places      enable row level security;
alter table public.memories          enable row level security;
alter table public.goals             enable row level security;
alter table public.tasks             enable row level security;
alter table public.session_summaries enable row level security;
alter table public.consent_requests  enable row level security;
alter table public.action_executions enable row level security;
alter table public.audit_log         enable row level security;
alter table private.agent_sessions   enable row level security;   -- no policies: unreachable from the API

-- Start from nothing, then grant only what each table needs. TRUNCATE in particular ignores RLS.
revoke all on public.profiles, public.saved_places, public.memories, public.goals, public.tasks,
              public.session_summaries, public.consent_requests, public.action_executions, public.audit_log
  from anon, authenticated;

grant select, update                 on public.profiles                                   to authenticated;
grant select, insert, update, delete on public.saved_places, public.goals, public.tasks   to authenticated;
grant select, delete                 on public.memories, public.session_summaries          to authenticated;
grant select                         on public.consent_requests, public.action_executions,
                                        public.audit_log                                   to authenticated;

create policy profiles_select on public.profiles for select to authenticated
  using (user_id = (select auth.uid()));
create policy profiles_update on public.profiles for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy saved_places_own on public.saved_places for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy goals_own on public.goals for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy tasks_own on public.tasks for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy memories_select on public.memories for select to authenticated
  using (user_id = (select auth.uid()));
create policy memories_delete on public.memories for delete to authenticated
  using (user_id = (select auth.uid()));
create policy summaries_select on public.session_summaries for select to authenticated
  using (user_id = (select auth.uid()));
create policy summaries_delete on public.session_summaries for delete to authenticated
  using (user_id = (select auth.uid()));

create policy consent_select on public.consent_requests for select to authenticated
  using (user_id = (select auth.uid()));
create policy executions_select on public.action_executions for select to authenticated
  using (user_id = (select auth.uid()));
create policy audit_select on public.audit_log for select to authenticated
  using (user_id = (select auth.uid()));

-- ---------------------------------------------------------------------------------------------------
-- 6. App functions (called by the signed-in user; the agent cannot call these)
-- ---------------------------------------------------------------------------------------------------

create or replace function public.start_agent_session(p_channel public.kifaa_channel default 'text')
returns table (agent_token text, valid_until timestamptz)
language plpgsql security definer set search_path = '' as $$
declare
  v_uid   uuid := auth.uid();
  v_token text;
  v_until timestamptz := now() + interval '12 hours';
  v_id    uuid;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  v_token := encode(extensions.gen_random_bytes(32), 'hex');
  insert into private.agent_sessions (user_id, token_hash, channel, expires_at)
  values (v_uid, private.token_hash(v_token), p_channel, v_until)
  returning id into v_id;
  perform private.audit(v_uid, 'user', 'agent_session_started', v_id, jsonb_build_object('channel', p_channel));
  return query select v_token, v_until;
end $$;

create or replace function public.end_agent_sessions()
returns integer
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  v_n   integer;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  update private.agent_sessions set revoked_at = now()
   where user_id = v_uid and revoked_at is null and expires_at > now();
  get diagnostics v_n = row_count;
  perform private.audit(v_uid, 'user', 'agent_sessions_ended', null, jsonb_build_object('count', v_n));
  return v_n;
end $$;

-- p_params_hash is the hash the app displayed with the request. If it does not match, the user approved
-- something other than what is stored, so nothing is approved.
create or replace function public.approve_consent(p_consent_id uuid, p_params_hash text)
returns public.consent_status
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
  r     public.consent_requests;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  select * into r from public.consent_requests
   where id = p_consent_id and user_id = v_uid
   for update;
  if not found then
    raise exception 'consent request not found' using errcode = 'P0002';
  end if;
  if r.status <> 'pending' then
    raise exception 'consent request is %', r.status using errcode = '55000';
  end if;
  if r.expires_at <= now() then
    update public.consent_requests set status = 'expired', decided_at = now() where id = r.id;
    perform private.audit(v_uid, 'system', 'consent_expired', r.id);
    return 'expired';
  end if;
  if p_params_hash is distinct from r.params_hash then
    raise exception 'the request changed since it was shown; review it again' using errcode = '22023';
  end if;
  update public.consent_requests set status = 'approved', decided_at = now() where id = r.id;
  perform private.audit(v_uid, 'user', 'consent_approved', r.id, jsonb_build_object('params_hash', r.params_hash));
  return 'approved';
end $$;

create or replace function public.deny_consent(p_consent_id uuid)
returns public.consent_status
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  update public.consent_requests set status = 'denied', decided_at = now()
   where id = p_consent_id and user_id = v_uid and status = 'pending';
  if not found then
    raise exception 'no pending consent request with that id' using errcode = 'P0002';
  end if;
  perform private.audit(v_uid, 'user', 'consent_denied', p_consent_id);
  return 'denied';
end $$;

create or replace function public.revoke_consent(p_consent_id uuid)
returns public.consent_status
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  update public.consent_requests set status = 'revoked', decided_at = now()
   where id = p_consent_id and user_id = v_uid and status = 'approved';
  if not found then
    raise exception 'no approved, unused consent with that id' using errcode = 'P0002';
  end if;
  perform private.audit(v_uid, 'user', 'consent_revoked', p_consent_id);
  return 'revoked';
end $$;

create or replace function public.review_memory(p_memory_id uuid, p_confirm boolean)
returns public.memory_status
language plpgsql security definer set search_path = '' as $$
declare
  v_uid    uuid := auth.uid();
  v_status public.memory_status := case when p_confirm then 'confirmed' else 'rejected' end;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  if p_confirm is null then
    raise exception 'choose confirm or reject' using errcode = '22023';
  end if;
  update public.memories set status = v_status, reviewed_at = now()
   where id = p_memory_id and user_id = v_uid and status = 'pending';
  if not found then
    raise exception 'no pending memory with that id' using errcode = 'P0002';
  end if;
  perform private.audit(v_uid, 'user', 'memory_' || v_status::text, p_memory_id);
  return v_status;
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 7. Gateway functions (called only by the gateway edge function, as kifaa_gateway)
--    Each one resolves the user from the agent session token. None takes a user id.
-- ---------------------------------------------------------------------------------------------------

create or replace function private.resolve_agent(p_token text) returns private.agent_sessions
language plpgsql stable set search_path = '' as $$
declare
  s private.agent_sessions;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then
    raise exception 'invalid agent session' using errcode = '28000';
  end if;
  select * into s from private.agent_sessions
   where token_hash = private.token_hash(p_token)
     and revoked_at is null
     and expires_at > now();
  if not found then
    raise exception 'invalid or expired agent session' using errcode = '28000';
  end if;
  return s;
end $$;

create or replace function gateway.get_user_context(p_token text)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s private.agent_sessions := private.resolve_agent(p_token);
begin
  return jsonb_build_object(
    'channel', s.channel,
    'profile', (
      select jsonb_build_object('display_name', p.display_name, 'preferred_language', p.preferred_language,
                                'timezone', p.timezone, 'format_prefs', p.format_prefs)
        from public.profiles p where p.user_id = s.user_id),
    'saved_places', coalesce((
      select jsonb_agg(jsonb_build_object('label', sp.label, 'name', sp.name, 'address', sp.address)
                       order by sp.label, sp.created_at)
        from public.saved_places sp where sp.user_id = s.user_id), '[]'::jsonb),
    'confirmed_memories', coalesce((
      select jsonb_agg(jsonb_build_object('id', m.id, 'category', m.category, 'content', m.content)
                       order by m.created_at)
        from public.memories m where m.user_id = s.user_id and m.status = 'confirmed'), '[]'::jsonb)
  );
end $$;

create or replace function gateway.get_recent_summaries(p_token text, p_limit integer default 5)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s private.agent_sessions := private.resolve_agent(p_token);
begin
  return coalesce((
    select jsonb_agg(x.item order by x.created_at desc)
      from (select ss.created_at,
                   jsonb_build_object('created_at', ss.created_at, 'channel', ss.channel,
                                      'summary', ss.summary, 'open_items', ss.open_items) as item
              from public.session_summaries ss
             where ss.user_id = s.user_id
             order by ss.created_at desc
             limit greatest(1, least(coalesce(p_limit, 5), 10))) x), '[]'::jsonb);
end $$;

create or replace function gateway.list_goals(p_token text, p_include_closed boolean default false)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s private.agent_sessions := private.resolve_agent(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', g.id, 'title', g.title, 'description', g.description,
                                        'confirmed', g.confirmed, 'status', g.status,
                                        'updated_at', g.updated_at) order by g.created_at)
      from public.goals g
     where g.user_id = s.user_id
       and (coalesce(p_include_closed, false) or g.status = 'active')), '[]'::jsonb);
end $$;

create or replace function gateway.list_tasks(
  p_token text, p_from timestamptz default null, p_to timestamptz default null,
  p_include_closed boolean default false
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s private.agent_sessions := private.resolve_agent(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'notes', t.notes, 'due_at', t.due_at,
                                        'location', t.location, 'goal_id', t.goal_id, 'status', t.status)
                     order by t.due_at nulls last, t.created_at)
      from public.tasks t
     where t.user_id = s.user_id
       and (coalesce(p_include_closed, false) or t.status = 'active')
       and (p_from is null or t.due_at >= p_from)
       and (p_to   is null or t.due_at <  p_to)), '[]'::jsonb);
end $$;

-- A goal is saved only with the user's own confirming words (§0 and §12 of the prompt).
create or replace function gateway.upsert_goal(
  p_token text, p_title text, p_user_wording text, p_description text default null,
  p_status public.item_status default 'active', p_goal_id uuid default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s    private.agent_sessions := private.resolve_agent(p_token);
  v_id uuid;
begin
  if coalesce(char_length(btrim(p_user_wording)), 0) = 0 then
    raise exception 'a goal is saved only after the user confirms it in their own words' using errcode = '22023';
  end if;
  if p_goal_id is null then
    insert into public.goals (user_id, title, description, confirmed, user_wording, status)
    values (s.user_id, p_title, p_description, true, p_user_wording, coalesce(p_status, 'active'))
    returning id into v_id;
  else
    update public.goals
       set title = p_title, description = p_description, confirmed = true,
           user_wording = p_user_wording, status = coalesce(p_status, status)
     where id = p_goal_id and user_id = s.user_id
     returning id into v_id;
    if v_id is null then
      raise exception 'goal not found' using errcode = 'P0002';
    end if;
  end if;
  perform private.audit(s.user_id, 'agent', 'goal_saved', v_id);
  return jsonb_build_object('goal_id', v_id, 'confirmed', true);
end $$;

create or replace function gateway.upsert_task(
  p_token text, p_title text, p_due_at timestamptz default null, p_location text default null,
  p_notes text default null, p_goal_id uuid default null, p_status public.item_status default 'active',
  p_task_id uuid default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s    private.agent_sessions := private.resolve_agent(p_token);
  v_id uuid;
begin
  -- goal_id is checked against this user by the (goal_id, user_id) foreign key.
  if p_task_id is null then
    insert into public.tasks (user_id, goal_id, title, notes, due_at, location, status)
    values (s.user_id, p_goal_id, p_title, p_notes, p_due_at, p_location, coalesce(p_status, 'active'))
    returning id into v_id;
  else
    update public.tasks
       set goal_id = p_goal_id, title = p_title, notes = p_notes, due_at = p_due_at,
           location = p_location, status = coalesce(p_status, status)
     where id = p_task_id and user_id = s.user_id
     returning id into v_id;
    if v_id is null then
      raise exception 'task not found' using errcode = 'P0002';
    end if;
  end if;
  perform private.audit(s.user_id, 'agent', 'task_saved', v_id);
  return jsonb_build_object('task_id', v_id);
end $$;

create or replace function gateway.save_session_summary(
  p_token text, p_summary text, p_open_items text default null
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s    private.agent_sessions := private.resolve_agent(p_token);
  v_id uuid;
begin
  insert into public.session_summaries (user_id, channel, summary, open_items)
  values (s.user_id, s.channel, p_summary, p_open_items)
  returning id into v_id;
  perform private.audit(s.user_id, 'agent', 'session_summary_saved', v_id);
  return jsonb_build_object('summary_id', v_id);
end $$;

create or replace function gateway.propose_memory(
  p_token text, p_category public.memory_category, p_content text
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s    private.agent_sessions := private.resolve_agent(p_token);
  v_id uuid;
begin
  select m.id into v_id from public.memories m
   where m.user_id = s.user_id and m.status in ('pending', 'confirmed') and m.content = p_content
   limit 1;
  if v_id is not null then
    return jsonb_build_object('memory_id', v_id, 'status', 'already_exists');
  end if;
  if (select count(*) from public.memories m where m.user_id = s.user_id and m.status = 'pending') >= 50 then
    raise exception 'too many memories are waiting for review' using errcode = '54000';
  end if;
  insert into public.memories (user_id, category, content, status, proposed_by)
  values (s.user_id, p_category, p_content, 'pending', 'agent')
  returning id into v_id;
  perform private.audit(s.user_id, 'agent', 'memory_proposed', v_id);
  return jsonb_build_object('memory_id', v_id, 'status', 'pending');
end $$;

-- The trust assessment is required, and a BLOCK recommendation is refused here. The refusal is returned
-- rather than raised so that its audit record is kept.
create or replace function gateway.create_consent_request(
  p_token text, p_action_type public.protected_action, p_params jsonb, p_summary text,
  p_trust_assessment jsonb, p_cost_text text default null, p_deadline timestamptz default null,
  p_risk_notes text default null, p_ttl_minutes integer default 1440
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s   private.agent_sessions := private.resolve_agent(p_token);
  r   public.consent_requests;
  rec text := upper(coalesce(p_trust_assessment ->> 'recommendation', ''));
begin
  if rec = 'BLOCK' then
    perform private.audit(s.user_id, 'agent', 'consent_request_refused_block', null,
                          jsonb_build_object('action_type', p_action_type));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'the Trust and Consent assessment is BLOCK; this action cannot be requested');
  end if;
  if rec not in ('ALLOW', 'ASK_USER') then
    raise exception 'a Trust and Consent assessment with recommendation ALLOW or ASK_USER is required'
      using errcode = '22023';
  end if;
  insert into public.consent_requests
    (user_id, agent_session_id, action_type, params, params_hash, summary, cost_text, deadline, risk_notes,
     trust_assessment, expires_at)
  values
    (s.user_id, s.id, p_action_type, p_params, '', p_summary, p_cost_text, p_deadline, p_risk_notes,
     p_trust_assessment, now() + make_interval(mins => greatest(5, least(coalesce(p_ttl_minutes, 1440), 10080))))
  returning * into r;
  perform private.audit(s.user_id, 'agent', 'consent_requested', r.id,
                        jsonb_build_object('action_type', r.action_type, 'params_hash', r.params_hash));
  return jsonb_build_object('consent_id', r.id, 'status', r.status, 'params_hash', r.params_hash,
                            'expires_at', r.expires_at);
end $$;

-- decision_id is returned only for an approved, unexpired request. It is the only decision_id
-- that execute_simulated_action accepts.
create or replace function gateway.get_consent_status(p_token text, p_consent_id uuid)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s private.agent_sessions := private.resolve_agent(p_token);
  r public.consent_requests;
begin
  select * into r from public.consent_requests
   where id = p_consent_id and user_id = s.user_id
   for update;
  if not found then
    raise exception 'consent request not found' using errcode = 'P0002';
  end if;
  if r.status in ('pending', 'approved') and r.expires_at <= now() then
    update public.consent_requests set status = 'expired', decided_at = now() where id = r.id
    returning * into r;
    perform private.audit(s.user_id, 'system', 'consent_expired', r.id);
  end if;
  return jsonb_build_object(
    'consent_id', r.id, 'status', r.status, 'action_type', r.action_type, 'params', r.params,
    'params_hash', r.params_hash, 'expires_at', r.expires_at, 'decided_at', r.decided_at,
    'decision_id', case when r.status = 'approved' then r.id end);
end $$;

-- The simulation worker. Refusals are returned (not raised) so that the audit record of the refusal is kept.
create or replace function gateway.execute_simulated_action(p_token text, p_decision_id uuid, p_params jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  s      private.agent_sessions := private.resolve_agent(p_token);
  r      public.consent_requests;
  v_exec uuid;
  v_note constant text := 'Simulation only. Nothing was sent, booked, set or paid.';
begin
  select * into r from public.consent_requests
   where id = p_decision_id and user_id = s.user_id
   for update;
  if not found then
    perform private.audit(s.user_id, 'agent', 'execution_refused', p_decision_id,
                          jsonb_build_object('reason', 'unknown decision_id'));
    return jsonb_build_object('outcome', 'refused', 'reason', 'unknown decision_id');
  end if;
  if r.status = 'approved' and r.expires_at <= now() then
    update public.consent_requests set status = 'expired', decided_at = now() where id = r.id
    returning * into r;
    perform private.audit(s.user_id, 'system', 'consent_expired', r.id);
  end if;
  if r.status <> 'approved' then
    perform private.audit(s.user_id, 'agent', 'execution_refused', r.id,
                          jsonb_build_object('reason', 'status ' || r.status::text));
    return jsonb_build_object('outcome', 'refused', 'reason', 'consent status is ' || r.status::text);
  end if;
  if p_params is null or private.params_hash(p_params) <> r.params_hash then
    perform private.audit(s.user_id, 'agent', 'execution_refused', r.id,
                          jsonb_build_object('reason', 'parameters differ from the approved ones'));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'parameters differ from the approved ones; a new consent request is required');
  end if;

  insert into public.action_executions (consent_id, user_id, params_hash, mode, outcome, result)
  values (r.id, s.user_id, r.params_hash, 'simulation', 'simulated', jsonb_build_object('note', v_note))
  returning id into v_exec;
  update public.consent_requests set status = 'consumed' where id = r.id;
  perform private.audit(s.user_id, 'agent', 'action_simulated', r.id,
                        jsonb_build_object('execution_id', v_exec, 'action_type', r.action_type));
  return jsonb_build_object('outcome', 'simulated', 'mode', 'simulation', 'execution_id', v_exec, 'note', v_note);
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 8. Function privileges
-- ---------------------------------------------------------------------------------------------------

revoke all on all functions in schema private from public, anon, authenticated;
revoke all on all functions in schema gateway from public, anon, authenticated;
grant execute on all functions in schema gateway to kifaa_gateway;

revoke all on function public.start_agent_session(public.kifaa_channel) from public, anon;
revoke all on function public.end_agent_sessions()                      from public, anon;
revoke all on function public.approve_consent(uuid, text)               from public, anon;
revoke all on function public.deny_consent(uuid)                        from public, anon;
revoke all on function public.revoke_consent(uuid)                      from public, anon;
revoke all on function public.review_memory(uuid, boolean)              from public, anon;
grant execute on function public.start_agent_session(public.kifaa_channel) to authenticated;
grant execute on function public.end_agent_sessions()                      to authenticated;
grant execute on function public.approve_consent(uuid, text)               to authenticated;
grant execute on function public.deny_consent(uuid)                        to authenticated;
grant execute on function public.revoke_consent(uuid)                      to authenticated;
grant execute on function public.review_memory(uuid, boolean)              to authenticated;
