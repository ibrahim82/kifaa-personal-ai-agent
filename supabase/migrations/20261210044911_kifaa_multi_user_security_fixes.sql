-- KIFAA multi-user: security fixes, 2026-12-10.
--
-- Fixes found in the review of this project:
--   1. compute_params_hash failed inside the gateway functions (digest lives in the extensions schema).
--   2. Users could approve a consent request, and write its decision_id, directly through the REST API.
--   3. Approvals never expired, could be reused, and nothing executed them.
--   4. Every gw_* function trusted a caller-supplied p_user_id.
--   5. anon/authenticated had full table privileges (including TRUNCATE); two SECURITY DEFINER
--      functions were callable by anon; five functions had a mutable search_path.
--
-- After this migration:
--   * The app (signed-in user) starts an agent session and receives a token shown once.
--   * The agent's gateway calls gw_* with that token; the database works out the user from it.
--   * Only the app can approve, deny or revoke consent and confirm memories, through functions that
--     check the parameter hash and generate decision_id on the server.
--   * Approved actions run once, as a simulation only.

-- ---------------------------------------------------------------------------------------------------
-- 1. Pin search paths and fix the hash function
-- ---------------------------------------------------------------------------------------------------

create or replace function public.compute_params_hash(p_action text, p_params jsonb)
returns text
language sql immutable
set search_path = ''
as $$
  select pg_catalog.encode(extensions.digest(p_action || ':' || p_params::text, 'sha256'), 'hex')
$$;

alter function public.set_updated_at()        set search_path = '';
alter function public.check_task_goal_owner() set search_path = '';
alter function public.block_mutation()        set search_path = '';

create or replace function public.kifaa_token_hash(p_token text)
returns text
language sql immutable strict
set search_path = ''
as $$
  select pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(p_token, 'UTF8')), 'hex')
$$;

-- ---------------------------------------------------------------------------------------------------
-- 2. Schema changes
-- ---------------------------------------------------------------------------------------------------

-- Agent sessions: a session row now carries the hash of the agent's token.
alter table public.sessions
  add column if not exists token_hash text unique,
  add column if not exists expires_at timestamptz,
  add column if not exists revoked_at timestamptz;

-- Consent: trust assessment, one-time use, allowed actions and statuses.
alter table public.consent_requests
  add column if not exists trust_assessment jsonb,
  add column if not exists consumed_at timestamptz;

do $$
declare
  c text;
begin
  for c in
    select conname from pg_constraint
     where conrelid = 'public.consent_requests'::regclass and contype = 'c'
       and pg_get_constraintdef(oid) like '%status%'
  loop
    execute format('alter table public.consent_requests drop constraint %I', c);
  end loop;
end $$;

alter table public.consent_requests
  add constraint consent_requests_status_check
    check (status in ('pending', 'approved', 'denied', 'expired', 'revoked', 'consumed')),
  add constraint consent_requests_action_type_check
    check (action_type in ('send_message', 'send_email', 'create_calendar_event', 'update_calendar_event',
                           'delete_calendar_event', 'book_service', 'purchase', 'payment', 'share_data',
                           'delete_data', 'change_account', 'set_alarm')),
  add constraint consent_requests_trust_assessment_check
    check (trust_assessment is not null and jsonb_typeof(trust_assessment) = 'object') not valid,
  add constraint consent_requests_parameters_check
    check (jsonb_typeof(parameters) = 'object') not valid;
-- The table is empty, so validating now is instant.
alter table public.consent_requests validate constraint consent_requests_trust_assessment_check;
alter table public.consent_requests validate constraint consent_requests_parameters_check;

-- Goals: keep the user's own confirming words.
alter table public.goals
  add column if not exists user_wording text check (char_length(user_wording) <= 1000);

-- Tasks: a destination, for traffic-aware planning (§15).
alter table public.tasks
  add column if not exists location text check (char_length(location) <= 300);

-- Audit: structured details.
alter table public.audit_log
  add column if not exists details jsonb not null default '{}'::jsonb;

-- Simulated executions: one per approval, simulation only.
create table if not exists public.action_executions (
  id          uuid primary key default gen_random_uuid(),
  consent_id  uuid not null unique references public.consent_requests (id),
  decision_id uuid not null,
  user_id     uuid not null references auth.users (id),
  params_hash text not null,
  mode        text not null default 'simulation' check (mode = 'simulation'),
  outcome     text not null check (outcome in ('simulated', 'failed')),
  result      jsonb not null default '{}'::jsonb,
  executed_at timestamptz not null default now()
);
alter table public.action_executions enable row level security;
create index if not exists action_executions_user_id_idx on public.action_executions (user_id);
create index if not exists sessions_user_id_idx on public.sessions (user_id);
create index if not exists consent_requests_user_status_idx on public.consent_requests (user_id, status);
create index if not exists consent_requests_decision_id_idx on public.consent_requests (decision_id);

-- ---------------------------------------------------------------------------------------------------
-- 3. Consent guard: hash computed by the database; everything the user approves is frozen
-- ---------------------------------------------------------------------------------------------------

create or replace function public.guard_consent_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    new.params_hash := public.compute_params_hash(new.action_type, new.parameters);
    new.status      := 'pending';
    new.decision_id := null;
    new.decided_at  := null;
    new.consumed_at := null;
    return new;
  end if;

  if (new.user_id, new.session_id, new.action_type, new.parameters, new.params_hash, new.summary,
      new.risk, new.trust_assessment, new.created_at, new.expires_at)
     is distinct from
     (old.user_id, old.session_id, old.action_type, old.parameters, old.params_hash, old.summary,
      old.risk, old.trust_assessment, old.created_at, old.expires_at) then
    raise exception 'consent requests cannot be edited; create a new request instead' using errcode = '42501';
  end if;

  if old.decision_id is not null and new.decision_id is distinct from old.decision_id then
    raise exception 'decision_id cannot change' using errcode = '42501';
  end if;

  if new.status is distinct from old.status and not (
       (old.status = 'pending'  and new.status in ('approved', 'denied', 'expired'))
    or (old.status = 'approved' and new.status in ('consumed', 'revoked', 'expired'))
  ) then
    raise exception 'consent status cannot change from % to %', old.status, new.status using errcode = '42501';
  end if;

  if new.status = 'approved' and new.decision_id is null then
    raise exception 'an approval needs a decision_id' using errcode = '42501';
  end if;
  return new;
end $$;

drop trigger if exists trg_consent_guard on public.consent_requests;
create trigger trg_consent_guard
  before insert or update on public.consent_requests
  for each row execute function public.guard_consent_update();

drop trigger if exists trg_audit_no_truncate on public.audit_log;
create trigger trg_audit_no_truncate
  before truncate on public.audit_log
  for each statement execute function public.block_mutation();

-- ---------------------------------------------------------------------------------------------------
-- 4. Row-level security and table privileges for the app
-- ---------------------------------------------------------------------------------------------------

-- Approval and memory confirmation now go through functions, not direct updates.
drop policy if exists consent_decide on public.consent_requests;
drop policy if exists memory_review  on public.memory_candidates;

drop policy if exists executions_select on public.action_executions;
create policy executions_select on public.action_executions for select to authenticated
  using (user_id = (select auth.uid()));

revoke all on public.profiles, public.user_vaults, public.user_preferences, public.sessions,
              public.session_events, public.session_summaries, public.memory_candidates, public.goals,
              public.tasks, public.consent_requests, public.audit_log, public.action_executions
  from anon, authenticated;

grant select, update                 on public.profiles, public.user_preferences             to authenticated;
grant select                         on public.user_vaults, public.sessions, public.session_events,
                                        public.session_summaries, public.consent_requests,
                                        public.audit_log, public.action_executions            to authenticated;
grant select, delete                 on public.memory_candidates                             to authenticated;
grant select, insert, update, delete on public.goals, public.tasks                           to authenticated;

-- ---------------------------------------------------------------------------------------------------
-- 5. Internal helpers
-- ---------------------------------------------------------------------------------------------------

create or replace function public.kifaa_audit(
  p_user uuid, p_session uuid, p_tool text, p_status text,
  p_details jsonb default '{}'::jsonb, p_input_hash text default null
) returns void
language sql
set search_path = ''
as $$
  insert into public.audit_log (user_id, session_id, tool, input_hash, result_status, details)
  values (p_user, p_session, p_tool, p_input_hash, p_status, coalesce(p_details, '{}'::jsonb));
$$;

create or replace function public.kifaa_resolve_session(p_token text)
returns public.sessions
language plpgsql stable
set search_path = ''
as $$
declare
  s public.sessions;
begin
  if p_token is null or p_token !~ '^[0-9a-f]{64}$' then
    raise exception 'invalid agent session' using errcode = '28000';
  end if;
  select * into s from public.sessions
   where token_hash = public.kifaa_token_hash(p_token)
     and status = 'active' and revoked_at is null and expires_at > now();
  if not found then
    raise exception 'invalid or expired agent session' using errcode = '28000';
  end if;
  return s;
end $$;

-- Account erase and export also cover executions, and never export token hashes.
create or replace function public.erase_user_data(p_user_id uuid)
returns void
language plpgsql security definer
set search_path to 'public'
as $$
begin
  alter table session_events disable trigger trg_events_append_only;
  alter table audit_log      disable trigger trg_audit_append_only;
  delete from session_events    where user_id = p_user_id;
  delete from audit_log         where user_id = p_user_id;
  delete from session_summaries where user_id = p_user_id;
  delete from memory_candidates where user_id = p_user_id;
  delete from tasks             where user_id = p_user_id;
  delete from goals             where user_id = p_user_id;
  delete from action_executions where user_id = p_user_id;
  delete from consent_requests  where user_id = p_user_id;
  delete from sessions          where user_id = p_user_id;
  delete from user_preferences  where user_id = p_user_id;
  delete from user_vaults       where user_id = p_user_id;
  delete from profiles          where user_id = p_user_id;
  alter table session_events enable trigger trg_events_append_only;
  alter table audit_log      enable trigger trg_audit_append_only;
end $$;

create or replace function public.export_user_data(p_user_id uuid)
returns jsonb
language sql stable security definer
set search_path to 'public'
as $$
  select jsonb_build_object(
    'profile',     (select to_jsonb(x) from profiles x where user_id = p_user_id),
    'preferences', (select to_jsonb(x) from user_preferences x where user_id = p_user_id),
    'sessions',    coalesce((select jsonb_agg(to_jsonb(x) - 'token_hash') from sessions x where user_id = p_user_id), '[]'),
    'events',      coalesce((select jsonb_agg(to_jsonb(x)) from session_events x where user_id = p_user_id), '[]'),
    'summaries',   coalesce((select jsonb_agg(to_jsonb(x)) from session_summaries x where user_id = p_user_id), '[]'),
    'memories',    coalesce((select jsonb_agg(to_jsonb(x)) from memory_candidates x where user_id = p_user_id), '[]'),
    'goals',       coalesce((select jsonb_agg(to_jsonb(x)) from goals x where user_id = p_user_id), '[]'),
    'tasks',       coalesce((select jsonb_agg(to_jsonb(x)) from tasks x where user_id = p_user_id), '[]'),
    'consents',    coalesce((select jsonb_agg(to_jsonb(x)) from consent_requests x where user_id = p_user_id), '[]'),
    'executions',  coalesce((select jsonb_agg(to_jsonb(x)) from action_executions x where user_id = p_user_id), '[]'),
    'audit',       coalesce((select jsonb_agg(to_jsonb(x)) from audit_log x where user_id = p_user_id), '[]')
  )
$$;

-- ---------------------------------------------------------------------------------------------------
-- 6. App functions (the signed-in user; the agent never holds a user login)
-- ---------------------------------------------------------------------------------------------------

create or replace function public.start_agent_session(p_anthropic_session_id text, p_channel text default 'text')
returns table (session_id uuid, agent_token text, valid_until timestamptz)
language plpgsql security definer
set search_path = ''
as $$
declare
  v_uid   uuid := auth.uid();
  v_token text := pg_catalog.encode(extensions.gen_random_bytes(32), 'hex');
  v_until timestamptz := now() + interval '12 hours';
  v_id    uuid;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  insert into public.sessions (user_id, anthropic_session_id, channel, status, token_hash, expires_at)
  values (v_uid, p_anthropic_session_id, coalesce(p_channel, 'text'), 'active',
          public.kifaa_token_hash(v_token), v_until)
  returning id into v_id;
  perform public.kifaa_audit(v_uid, v_id, 'start_agent_session', 'ok', jsonb_build_object('channel', p_channel));
  return query select v_id, v_token, v_until;
end $$;

create or replace function public.end_agent_session(p_session_id uuid default null)
returns integer
language plpgsql security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_n   integer;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  update public.sessions
     set status = 'closed', ended_at = now(), revoked_at = now()
   where user_id = v_uid and status = 'active'
     and (p_session_id is null or id = p_session_id);
  get diagnostics v_n = row_count;
  perform public.kifaa_audit(v_uid, p_session_id, 'end_agent_session', 'ok', jsonb_build_object('closed', v_n));
  return v_n;
end $$;

-- p_params_hash is the hash the app displayed. If it differs, the user approved something else.
create or replace function public.approve_consent(p_request_id uuid, p_params_hash text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  r     public.consent_requests;
  v_dec uuid;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  select * into r from public.consent_requests
   where id = p_request_id and user_id = v_uid
   for update;
  if not found then
    raise exception 'consent request not found' using errcode = 'P0002';
  end if;
  if r.status <> 'pending' then
    raise exception 'consent request is %', r.status using errcode = '55000';
  end if;
  if r.expires_at <= now() then
    update public.consent_requests set status = 'expired', decided_at = now() where id = r.id;
    perform public.kifaa_audit(v_uid, r.session_id, 'approve_consent', 'expired', jsonb_build_object('request_id', r.id));
    return jsonb_build_object('status', 'expired');
  end if;
  if p_params_hash is distinct from r.params_hash then
    raise exception 'the request changed since it was shown; review it again' using errcode = '22023';
  end if;
  v_dec := gen_random_uuid();
  update public.consent_requests
     set status = 'approved', decision_id = v_dec, decided_at = now()
   where id = r.id;
  perform public.kifaa_audit(v_uid, r.session_id, 'approve_consent', 'approved',
                             jsonb_build_object('request_id', r.id, 'decision_id', v_dec), r.params_hash);
  return jsonb_build_object('status', 'approved', 'decision_id', v_dec);
end $$;

create or replace function public.deny_consent(p_request_id uuid)
returns text
language plpgsql security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_ses uuid;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  update public.consent_requests set status = 'denied', decided_at = now()
   where id = p_request_id and user_id = v_uid and status = 'pending'
  returning session_id into v_ses;
  if not found then
    raise exception 'no pending consent request with that id' using errcode = 'P0002';
  end if;
  perform public.kifaa_audit(v_uid, v_ses, 'deny_consent', 'denied', jsonb_build_object('request_id', p_request_id));
  return 'denied';
end $$;

create or replace function public.revoke_consent(p_request_id uuid)
returns text
language plpgsql security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_ses uuid;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  update public.consent_requests set status = 'revoked', decided_at = now()
   where id = p_request_id and user_id = v_uid and status = 'approved'
  returning session_id into v_ses;
  if not found then
    raise exception 'no approved, unused consent with that id' using errcode = 'P0002';
  end if;
  perform public.kifaa_audit(v_uid, v_ses, 'revoke_consent', 'revoked', jsonb_build_object('request_id', p_request_id));
  return 'revoked';
end $$;

create or replace function public.review_memory(p_memory_id uuid, p_confirm boolean)
returns text
language plpgsql security definer
set search_path = ''
as $$
declare
  v_uid    uuid := auth.uid();
  v_status text;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  if p_confirm is null then
    raise exception 'choose confirm or reject' using errcode = '22023';
  end if;
  v_status := case when p_confirm then 'confirmed' else 'rejected' end;
  update public.memory_candidates set status = v_status, reviewed_at = now()
   where id = p_memory_id and user_id = v_uid and status = 'pending';
  if not found then
    raise exception 'no pending memory with that id' using errcode = 'P0002';
  end if;
  perform public.kifaa_audit(v_uid, null, 'review_memory', v_status, jsonb_build_object('memory_id', p_memory_id));
  return v_status;
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 7. Gateway functions (service role only; the user comes from the agent token, never a parameter)
-- ---------------------------------------------------------------------------------------------------

drop function if exists public.gw_create_consent_request(uuid, uuid, text, jsonb, text, text);
drop function if exists public.gw_get_consent_status(uuid, uuid, text);
drop function if exists public.gw_get_recent_summaries(uuid, integer);
drop function if exists public.gw_get_user_context(uuid);
drop function if exists public.gw_list_goals(uuid, text);
drop function if exists public.gw_list_tasks(uuid, text);
drop function if exists public.gw_propose_memory(uuid, uuid, text, text);
drop function if exists public.gw_save_session_summary(uuid, uuid, text, jsonb);
drop function if exists public.gw_upsert_goal(uuid, uuid, text, text, text, boolean, date);
drop function if exists public.gw_upsert_task(uuid, uuid, uuid, text, text, smallint, timestamptz);

create or replace function public.gw_get_user_context(p_token text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return jsonb_build_object(
    'channel', s.channel,
    'profile', (select jsonb_build_object('display_name', p.display_name, 'language', p.language,
                                          'timezone', p.timezone)
                  from public.profiles p where p.user_id = s.user_id),
    'preferences', (select jsonb_build_object('channel_pref', u.channel_pref, 'format_prefs', u.format_prefs)
                      from public.user_preferences u where u.user_id = s.user_id),
    'memories', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'content', m.content,
                                                               'category', m.category) order by m.created_at)
                            from public.memory_candidates m
                           where m.user_id = s.user_id and m.status = 'confirmed'), '[]'::jsonb));
end $$;

create or replace function public.gw_get_recent_summaries(p_token text, p_limit integer default 3)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('summary', x.summary, 'open_items', x.open_items,
                                        'created_at', x.created_at) order by x.created_at desc)
      from (select ss.summary, ss.open_items, ss.created_at
              from public.session_summaries ss
             where ss.user_id = s.user_id
             order by ss.created_at desc
             limit least(greatest(coalesce(p_limit, 3), 1), 10)) x), '[]'::jsonb);
end $$;

create or replace function public.gw_list_goals(p_token text, p_status text default null)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', g.id, 'title', g.title, 'description', g.description,
                                        'status', g.status, 'confirmed', g.confirmed_by_user,
                                        'target_date', g.target_date) order by g.created_at desc)
      from (select * from public.goals
             where user_id = s.user_id and (p_status is null or status = p_status)
             order by created_at desc limit 50) g), '[]'::jsonb);
end $$;

create or replace function public.gw_list_tasks(
  p_token text, p_status text default null, p_from timestamptz default null, p_to timestamptz default null
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object('id', t.id, 'title', t.title, 'status', t.status,
                                        'priority', t.priority, 'due_at', t.due_at, 'location', t.location,
                                        'goal_id', t.goal_id) order by t.due_at nulls last)
      from (select * from public.tasks
             where user_id = s.user_id and (p_status is null or status = p_status)
               and (p_from is null or due_at >= p_from) and (p_to is null or due_at < p_to)
             order by due_at nulls last limit 100) t), '[]'::jsonb);
end $$;

-- Saved only with the user's own confirming words (prompt §0 and §12).
create or replace function public.gw_upsert_goal(
  p_token text, p_title text, p_user_wording text, p_description text default null,
  p_status text default null, p_target date default null, p_goal_id uuid default null
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s    public.sessions := public.kifaa_resolve_session(p_token);
  v_id uuid;
begin
  if coalesce(char_length(btrim(p_user_wording)), 0) = 0 then
    raise exception 'a goal is saved only after the user confirms it in their own words' using errcode = '22023';
  end if;
  if p_goal_id is null then
    insert into public.goals (user_id, title, description, status, confirmed_by_user, user_wording, target_date)
    values (s.user_id, p_title, p_description, coalesce(p_status, 'active'), true, p_user_wording, p_target)
    returning id into v_id;
  else
    update public.goals
       set title = p_title, description = p_description, status = coalesce(p_status, status),
           target_date = p_target, confirmed_by_user = true, user_wording = p_user_wording
     where id = p_goal_id and user_id = s.user_id
    returning id into v_id;
    if v_id is null then
      raise exception 'goal not found' using errcode = 'P0002';
    end if;
  end if;
  perform public.kifaa_audit(s.user_id, s.id, 'upsert_goal', 'ok', jsonb_build_object('goal_id', v_id));
  return jsonb_build_object('goal_id', v_id, 'confirmed', true);
end $$;

create or replace function public.gw_upsert_task(
  p_token text, p_title text, p_goal_id uuid default null, p_status text default null,
  p_priority smallint default null, p_due timestamptz default null, p_location text default null,
  p_task_id uuid default null
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s    public.sessions := public.kifaa_resolve_session(p_token);
  v_id uuid;
begin
  -- check_task_goal_owner refuses a goal that belongs to another user.
  if p_task_id is null then
    insert into public.tasks (user_id, goal_id, title, status, priority, due_at, location)
    values (s.user_id, p_goal_id, p_title, coalesce(p_status, 'todo'), coalesce(p_priority, 3), p_due, p_location)
    returning id into v_id;
  else
    update public.tasks
       set goal_id = p_goal_id, title = p_title, status = coalesce(p_status, status),
           priority = coalesce(p_priority, priority), due_at = p_due, location = p_location
     where id = p_task_id and user_id = s.user_id
    returning id into v_id;
    if v_id is null then
      raise exception 'task not found' using errcode = 'P0002';
    end if;
  end if;
  perform public.kifaa_audit(s.user_id, s.id, 'upsert_task', 'ok', jsonb_build_object('task_id', v_id));
  return jsonb_build_object('task_id', v_id);
end $$;

create or replace function public.gw_save_session_summary(
  p_token text, p_summary text, p_open_items jsonb default '[]'::jsonb
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s    public.sessions := public.kifaa_resolve_session(p_token);
  v_id uuid;
begin
  insert into public.session_summaries (session_id, user_id, summary, open_items)
  values (s.id, s.user_id, p_summary, coalesce(p_open_items, '[]'::jsonb))
  returning id into v_id;
  perform public.kifaa_audit(s.user_id, s.id, 'save_session_summary', 'ok', jsonb_build_object('summary_id', v_id));
  return jsonb_build_object('summary_id', v_id);
end $$;

create or replace function public.gw_propose_memory(p_token text, p_content text, p_category text)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s    public.sessions := public.kifaa_resolve_session(p_token);
  v_id uuid;
begin
  select m.id into v_id from public.memory_candidates m
   where m.user_id = s.user_id and m.status in ('pending', 'confirmed') and m.content = p_content
   limit 1;
  if v_id is not null then
    return jsonb_build_object('memory_id', v_id, 'status', 'already_exists');
  end if;
  if (select count(*) from public.memory_candidates m
       where m.user_id = s.user_id and m.status = 'pending') >= 50 then
    raise exception 'too many memories are waiting for review' using errcode = '54000';
  end if;
  insert into public.memory_candidates (user_id, content, category, status, source_session_id)
  values (s.user_id, p_content, p_category, 'pending', s.id)
  returning id into v_id;
  perform public.kifaa_audit(s.user_id, s.id, 'propose_memory', 'ok', jsonb_build_object('memory_id', v_id));
  return jsonb_build_object('memory_id', v_id, 'status', 'pending');
end $$;

-- Requires the Trust and Consent assessment; a BLOCK is refused and the refusal audited.
create or replace function public.gw_create_consent_request(
  p_token text, p_action_type text, p_parameters jsonb, p_summary text, p_trust_assessment jsonb,
  p_risk text default 'medium', p_ttl_minutes integer default 1440
) returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s   public.sessions := public.kifaa_resolve_session(p_token);
  rec text := upper(coalesce(p_trust_assessment ->> 'recommendation', ''));
  r   public.consent_requests;
begin
  if rec = 'BLOCK' then
    perform public.kifaa_audit(s.user_id, s.id, 'create_consent_request', 'refused_block',
                               jsonb_build_object('action_type', p_action_type));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'the Trust and Consent assessment is BLOCK; this action cannot be requested');
  end if;
  if rec not in ('ALLOW', 'ASK_USER') then
    raise exception 'a Trust and Consent assessment with recommendation ALLOW or ASK_USER is required'
      using errcode = '22023';
  end if;
  insert into public.consent_requests
    (user_id, session_id, action_type, parameters, params_hash, summary, risk, trust_assessment, expires_at)
  values
    (s.user_id, s.id, p_action_type, p_parameters, '', p_summary, coalesce(p_risk, 'medium'), p_trust_assessment,
     now() + make_interval(mins => least(greatest(coalesce(p_ttl_minutes, 1440), 5), 10080)))
  returning * into r;
  perform public.kifaa_audit(s.user_id, s.id, 'create_consent_request', 'ok',
                             jsonb_build_object('request_id', r.id, 'action_type', r.action_type), r.params_hash);
  return jsonb_build_object('outcome', 'created', 'request_id', r.id, 'status', r.status,
                            'params_hash', r.params_hash, 'expires_at', r.expires_at);
end $$;

-- decision_id is returned only for an approved, unexpired request.
create or replace function public.gw_get_consent_status(p_token text, p_request_id uuid)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
  r public.consent_requests;
begin
  select * into r from public.consent_requests
   where id = p_request_id and user_id = s.user_id
   for update;
  if not found then
    raise exception 'consent request not found' using errcode = 'P0002';
  end if;
  if r.status in ('pending', 'approved') and r.expires_at <= now() then
    update public.consent_requests set status = 'expired', decided_at = now() where id = r.id
    returning * into r;
    perform public.kifaa_audit(s.user_id, s.id, 'get_consent_status', 'expired', jsonb_build_object('request_id', r.id));
  end if;
  return jsonb_build_object(
    'request_id', r.id, 'status', r.status, 'action_type', r.action_type, 'parameters', r.parameters,
    'params_hash', r.params_hash, 'expires_at', r.expires_at, 'decided_at', r.decided_at,
    'decision_id', case when r.status = 'approved' then r.decision_id end);
end $$;

-- The simulation worker. Refusals are returned (not raised) so their audit records are kept.
create or replace function public.gw_execute_simulated_action(p_token text, p_decision_id uuid, p_parameters jsonb)
returns jsonb
language plpgsql security definer
set search_path = ''
as $$
declare
  s      public.sessions := public.kifaa_resolve_session(p_token);
  r      public.consent_requests;
  v_exec uuid;
  v_note constant text := 'Simulation only. Nothing was sent, booked, set or paid.';
begin
  select * into r from public.consent_requests
   where decision_id = p_decision_id and user_id = s.user_id
   for update;
  if not found then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'refused',
                               jsonb_build_object('reason', 'unknown decision_id'));
    return jsonb_build_object('outcome', 'refused', 'reason', 'unknown decision_id');
  end if;
  if r.status = 'approved' and r.expires_at <= now() then
    update public.consent_requests set status = 'expired' where id = r.id
    returning * into r;
  end if;
  if r.status <> 'approved' then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'status ' || r.status));
    return jsonb_build_object('outcome', 'refused', 'reason', 'consent status is ' || r.status);
  end if;
  if p_parameters is null or public.compute_params_hash(r.action_type, p_parameters) <> r.params_hash then
    perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'parameters differ'));
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'parameters differ from the approved ones; a new consent request is required');
  end if;

  insert into public.action_executions (consent_id, decision_id, user_id, params_hash, mode, outcome, result)
  values (r.id, r.decision_id, s.user_id, r.params_hash, 'simulation', 'simulated', jsonb_build_object('note', v_note))
  returning id into v_exec;
  update public.consent_requests set status = 'consumed', consumed_at = now() where id = r.id;
  perform public.kifaa_audit(s.user_id, s.id, 'execute_simulated_action', 'simulated',
                             jsonb_build_object('request_id', r.id, 'execution_id', v_exec), r.params_hash);
  return jsonb_build_object('outcome', 'simulated', 'mode', 'simulation', 'execution_id', v_exec, 'note', v_note);
end $$;

-- ---------------------------------------------------------------------------------------------------
-- 8. Function privileges
-- ---------------------------------------------------------------------------------------------------

do $$
declare
  f regprocedure;
begin
  -- Gateway: service role only (the gateway edge function).
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public' and p.proname like 'gw\_%'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;

  -- Internal helpers, triggers and admin functions: nobody calls these through the API.
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public'
              and p.proname in ('kifaa_audit', 'kifaa_resolve_session', 'kifaa_token_hash', 'compute_params_hash',
                                'guard_consent_update', 'block_mutation', 'set_updated_at', 'check_task_goal_owner',
                                'handle_new_user', 'rls_auto_enable', 'erase_user_data', 'export_user_data')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;

  -- App functions: signed-in users only.
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
            where n.nspname = 'public'
              and p.proname in ('start_agent_session', 'end_agent_session', 'approve_consent', 'deny_consent',
                                'revoke_consent', 'review_memory')
  loop
    execute format('revoke all on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;
