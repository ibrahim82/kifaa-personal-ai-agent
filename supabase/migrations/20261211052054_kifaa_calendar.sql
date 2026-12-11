-- Google Calendar for KIFAA.
--  * A user connects their own Google Calendar from Settings (OAuth with PKCE, handled by the kifaa-calendar
--    edge function). The refresh token is kept in Supabase Vault (encrypted at rest); the table keeps only
--    the vault secret's id. Nothing here is readable by the browser except a connected/not-connected status.
--  * The agent reads events through kifaa-mcp (service role) for its own session's user only.
--  * Calendar changes are KIFAA's first REAL actions: create/update/delete an event in the user's own
--    primary calendar, and only after the user approved that exact change (same consent flow, same params
--    hash). gw_calendar_begin consumes the approval before Google is called, so one approval = one run.
-- Audit rows never contain event titles, times, places or tokens.

-- ------------------------------------------------------------------ tables
create table if not exists public.calendar_connections (
  user_id         uuid primary key references auth.users(id) on delete cascade,
  provider        text not null default 'google' check (provider = 'google'),
  vault_secret_id uuid not null,
  scope           text not null,
  status          text not null default 'active' check (status in ('active', 'needs_reconnect')),
  connected_at    timestamptz not null default now(),
  last_used_at    timestamptz,
  last_error      text check (char_length(last_error) <= 200)
);
alter table public.calendar_connections enable row level security;
revoke all on public.calendar_connections from public, anon, authenticated;

create table if not exists public.calendar_oauth_states (
  state_hash    text primary key check (state_hash ~ '^[0-9a-f]{64}$'),
  user_id       uuid not null references auth.users(id) on delete cascade,
  code_verifier text not null check (char_length(code_verifier) between 43 and 128),
  return_url    text not null check (char_length(return_url) <= 300),
  expires_at    timestamptz not null default now() + interval '10 minutes'
);
alter table public.calendar_oauth_states enable row level security;
revoke all on public.calendar_oauth_states from public, anon, authenticated;

-- Executions can now be real (calendar only) and record the provider's id of what was changed.
alter table public.action_executions drop constraint if exists action_executions_mode_check;
alter table public.action_executions add constraint action_executions_mode_check check (mode in ('simulation', 'real'));
alter table public.action_executions drop constraint if exists action_executions_outcome_check;
alter table public.action_executions add constraint action_executions_outcome_check
  check (outcome in ('simulated', 'failed', 'running', 'done'));
alter table public.action_executions add column if not exists external_ref text check (char_length(external_ref) <= 300);

-- ------------------------------------------------------------------ OAuth state (service role)
create or replace function public.kifaa_cal_state_create(p_user uuid, p_state_hash text, p_verifier text, p_return_url text)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null then raise exception 'not signed in' using errcode = '28000'; end if;
  delete from public.calendar_oauth_states where expires_at < now() or user_id = p_user;
  insert into public.calendar_oauth_states (state_hash, user_id, code_verifier, return_url)
  values (p_state_hash, p_user, p_verifier, p_return_url);
end $$;

create or replace function public.kifaa_cal_state_take(p_state_hash text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.calendar_oauth_states;
begin
  delete from public.calendar_oauth_states where state_hash = p_state_hash returning * into s;
  if not found or s.expires_at < now() then return null; end if;
  return jsonb_build_object('user_id', s.user_id, 'code_verifier', s.code_verifier, 'return_url', s.return_url);
end $$;

-- ------------------------------------------------------------------ token storage (service role)
create or replace function public.kifaa_cal_store(p_user uuid, p_refresh_token text, p_scope text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if p_user is null or coalesce(p_refresh_token, '') = '' then
    raise exception 'missing user or token' using errcode = '22023';
  end if;
  select vault_secret_id into v_id from public.calendar_connections where user_id = p_user;
  if v_id is not null and exists (select 1 from vault.secrets where id = v_id) then
    perform vault.update_secret(v_id, p_refresh_token);
  else
    v_id := vault.create_secret(p_refresh_token, 'kifaa_cal_rt_' || p_user::text || '_' || extract(epoch from now())::bigint,
                                'KIFAA Google Calendar refresh token');
  end if;
  insert into public.calendar_connections (user_id, vault_secret_id, scope, status, connected_at, last_error)
  values (p_user, v_id, p_scope, 'active', now(), null)
  on conflict (user_id) do update
    set vault_secret_id = excluded.vault_secret_id, scope = excluded.scope, status = 'active',
        connected_at = now(), last_error = null;
  perform public.kifaa_audit(p_user, null, 'calendar_connect', 'ok', jsonb_build_object('provider', 'google'));
end $$;

-- Returns the refresh token for the user's active connection, or null.
create or replace function public.kifaa_cal_token(p_user uuid)
returns text language plpgsql security definer set search_path = '' as $$
declare v text;
begin
  select d.decrypted_secret into v
    from public.calendar_connections c join vault.decrypted_secrets d on d.id = c.vault_secret_id
   where c.user_id = p_user and c.status = 'active';
  return v;
end $$;

create or replace function public.kifaa_cal_mark(p_user uuid, p_ok boolean, p_error text default null)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.calendar_connections
     set last_used_at = case when p_ok then now() else last_used_at end,
         status       = case when p_error = 'needs_reconnect' then 'needs_reconnect' else status end,
         last_error   = case when p_ok then null else left(p_error, 200) end
   where user_id = p_user;
end $$;

create or replace function public.kifaa_cal_disconnect(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c public.calendar_connections;
begin
  delete from public.calendar_connections where user_id = p_user returning * into c;
  if not found then return jsonb_build_object('disconnected', false); end if;
  delete from public.calendar_oauth_states where user_id = p_user;
  perform public.kifaa_audit(p_user, null, 'calendar_disconnect', 'ok', '{}'::jsonb);
  return jsonb_build_object('disconnected', true);
end $$;

-- ------------------------------------------------------------------ page status (signed-in user)
create or replace function public.get_calendar_status()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := auth.uid(); c public.calendar_connections;
begin
  if v_uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  select * into c from public.calendar_connections where user_id = v_uid;
  if not found then return jsonb_build_object('connected', false); end if;
  return jsonb_build_object('connected', true, 'status', c.status, 'connected_at', c.connected_at,
                            'last_used_at', c.last_used_at);
end $$;

-- ------------------------------------------------------------------ agent access (service role)
-- Resolves the agent session and returns the user's refresh token (or a reason it can't).
create or replace function public.gw_calendar_access(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token); c public.calendar_connections; v text;
begin
  select * into c from public.calendar_connections where user_id = s.user_id;
  if not found then return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', false); end if;
  if c.status <> 'active' then
    return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', true, 'status', c.status);
  end if;
  v := public.kifaa_cal_token(s.user_id);
  return jsonb_build_object('user_id', s.user_id, 'session_id', s.id, 'connected', true, 'status', 'active',
                            'refresh_token', v);
end $$;

-- Read-only use, for the audit log (no event data).
create or replace function public.kifaa_cal_audit_read(p_user uuid, p_session uuid, p_status text, p_count int)
returns void language plpgsql security definer set search_path = '' as $$
begin
  perform public.kifaa_audit(p_user, p_session, 'list_calendar_events', p_status,
                             jsonb_build_object('events', coalesce(p_count, 0)));
end $$;

-- ------------------------------------------------------------------ real execution of an approved change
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
  v_rt := public.kifaa_cal_token(s.user_id);
  if v_rt is null then
    return jsonb_build_object('outcome', 'refused',
                              'reason', 'Google Calendar is not connected (or needs reconnecting) in Settings; the approval is still unused');
  end if;

  -- Consume first: one approval runs at most once, even if Google is slow or the call is repeated.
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

create or replace function public.kifaa_cal_finish(p_exec uuid, p_ok boolean, p_external_ref text, p_note text)
returns void language plpgsql security definer set search_path = '' as $$
declare e public.action_executions;
begin
  update public.action_executions
     set outcome = case when p_ok then 'done' else 'failed' end,
         external_ref = left(p_external_ref, 300),
         result = jsonb_build_object('note', left(coalesce(p_note, ''), 300)),
         executed_at = now()
   where id = p_exec and outcome = 'running'
  returning * into e;
  if found then
    perform public.kifaa_audit(e.user_id, null, 'execute_calendar_change', case when p_ok then 'done' else 'failed' end,
                               jsonb_build_object('execution_id', e.id, 'request_id', e.consent_id));
  end if;
end $$;

-- ------------------------------------------------------------------ grants
revoke all on function public.kifaa_cal_state_create(uuid, text, text, text) from public, anon, authenticated;
revoke all on function public.kifaa_cal_state_take(text) from public, anon, authenticated;
revoke all on function public.kifaa_cal_store(uuid, text, text) from public, anon, authenticated;
revoke all on function public.kifaa_cal_token(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_cal_mark(uuid, boolean, text) from public, anon, authenticated;
revoke all on function public.kifaa_cal_disconnect(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_cal_audit_read(uuid, uuid, text, int) from public, anon, authenticated;
revoke all on function public.gw_calendar_access(text) from public, anon, authenticated;
revoke all on function public.gw_calendar_begin(text, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.kifaa_cal_finish(uuid, boolean, text, text) from public, anon, authenticated;
grant execute on function public.kifaa_cal_state_create(uuid, text, text, text), public.kifaa_cal_state_take(text),
  public.kifaa_cal_store(uuid, text, text), public.kifaa_cal_token(uuid), public.kifaa_cal_mark(uuid, boolean, text),
  public.kifaa_cal_disconnect(uuid), public.kifaa_cal_audit_read(uuid, uuid, text, int),
  public.gw_calendar_access(text), public.gw_calendar_begin(text, uuid, jsonb),
  public.kifaa_cal_finish(uuid, boolean, text, text) to service_role;
revoke all on function public.get_calendar_status() from public, anon;
grant execute on function public.get_calendar_status() to authenticated;

-- When a connection row goes (disconnect, account deletion cascade), its vault secret goes too.
create or replace function public.kifaa_cal_drop_secret()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  delete from vault.secrets where id = old.vault_secret_id;
  return old;
end $$;
revoke all on function public.kifaa_cal_drop_secret() from public, anon, authenticated;
drop trigger if exists trg_cal_drop_secret on public.calendar_connections;
create trigger trg_cal_drop_secret after delete on public.calendar_connections
  for each row execute function public.kifaa_cal_drop_secret();
