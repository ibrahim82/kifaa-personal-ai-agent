-- KIFAA chat: the approval page talks to the KIFAA agent through the kifaa-chat edge function.
-- The edge function holds the Anthropic API key; these tables only hold IDs, never message text.
-- Access is an allowlist, so open sign-ups can't spend the owner's Anthropic budget.

create table if not exists public.kifaa_chat_access (
  user_id     uuid primary key references auth.users(id) on delete cascade,
  daily_limit integer not null default 5 check (daily_limit between 1 and 50),
  added_at    timestamptz not null default now()
);
alter table public.kifaa_chat_access enable row level security;
revoke all on public.kifaa_chat_access from anon, authenticated;

create table if not exists public.chat_conversations (
  id                   uuid primary key default gen_random_uuid(),
  user_id              uuid not null references auth.users(id) on delete cascade,
  agent_session_id     uuid not null references public.sessions(id),
  anthropic_session_id text,
  vault_id             text,
  status               text not null default 'starting' check (status in ('starting','active','ended','failed')),
  created_at           timestamptz not null default now(),
  last_message_at      timestamptz,
  ended_at             timestamptz
);
create index if not exists chat_conversations_user_idx on public.chat_conversations (user_id, created_at desc);
create unique index if not exists chat_conversations_one_open
  on public.chat_conversations (user_id) where status in ('starting','active');
alter table public.chat_conversations enable row level security;
revoke all on public.chat_conversations from anon, authenticated;

-- Every existing user (today: the owner) may chat. Others are added by the owner with SQL.
insert into public.kifaa_chat_access (user_id) select id from auth.users on conflict do nothing;

-- Which agent the chat uses; changed with SQL when a new agent version is published.
insert into public.kifaa_settings (key, value)
values ('kifaa_agent', '{"agent_id":"agent_01GzdYaHmyHfPzdF29UxmGeC","version":3,"environment_id":"env_01EyajcJTXe2vWnDjfaEaKmd"}')
on conflict (key) do nothing;

-- Open conversations whose agent token expired or was revoked count as ended.
create or replace function public.kifaa_chat_close_stale(p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.chat_conversations c
     set status = case when c.status = 'starting' then 'failed' else 'ended' end,
         ended_at = coalesce(c.ended_at, now())
    from public.sessions s
   where c.user_id = p_user and c.status in ('starting','active') and s.id = c.agent_session_id
     and (s.status <> 'active' or s.revoked_at is not null or s.expires_at <= now()
          or (c.status = 'starting' and c.created_at < now() - interval '5 minutes'));
end $$;

-- Starts a conversation: checks access and limits, creates the per-conversation agent token.
-- Returns the token once, for the edge function to put in an Anthropic vault.
create or replace function public.kifaa_chat_begin(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_limit integer;
  v_today integer;
  v_open  public.chat_conversations;
  v_token text := pg_catalog.encode(extensions.gen_random_bytes(32), 'hex');
  v_sess  uuid;
  v_conv  uuid;
begin
  select daily_limit into v_limit from public.kifaa_chat_access where user_id = p_user;
  if v_limit is null then
    return jsonb_build_object('outcome', 'no_access');
  end if;
  perform public.kifaa_chat_close_stale(p_user);
  select * into v_open from public.chat_conversations
   where user_id = p_user and status in ('starting','active') limit 1;
  if found then
    return jsonb_build_object('outcome', 'open_exists', 'conversation_id', v_open.id, 'status', v_open.status);
  end if;
  select count(*) into v_today from public.chat_conversations
   where user_id = p_user and created_at > now() - interval '24 hours';
  if v_today >= v_limit then
    perform public.kifaa_audit(p_user, null, 'chat_begin', 'refused', jsonb_build_object('reason', 'daily_limit'));
    return jsonb_build_object('outcome', 'daily_limit', 'limit', v_limit);
  end if;

  insert into public.sessions (user_id, anthropic_session_id, channel, status, token_hash, expires_at)
  values (p_user, 'pending', 'text', 'active', public.kifaa_token_hash(v_token), now() + interval '12 hours')
  returning id into v_sess;
  insert into public.chat_conversations (user_id, agent_session_id) values (p_user, v_sess)
  returning id into v_conv;
  perform public.kifaa_audit(p_user, v_sess, 'chat_begin', 'ok', jsonb_build_object('conversation_id', v_conv));
  return jsonb_build_object('outcome', 'created', 'conversation_id', v_conv, 'agent_token', v_token,
                            'agent', (select value::jsonb from public.kifaa_settings where key = 'kifaa_agent'));
end $$;

create or replace function public.kifaa_chat_bind(p_conversation uuid, p_anthropic_session_id text, p_vault_id text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_sess uuid;
begin
  if p_anthropic_session_id !~ '^sesn_[A-Za-z0-9]{8,64}$' or p_vault_id !~ '^vlt_[A-Za-z0-9]{8,64}$' then
    raise exception 'bad ids' using errcode = '22023';
  end if;
  update public.chat_conversations
     set status = 'active', anthropic_session_id = p_anthropic_session_id, vault_id = p_vault_id
   where id = p_conversation and status = 'starting'
  returning agent_session_id into v_sess;
  if v_sess is null then
    raise exception 'conversation is not starting' using errcode = '55000';
  end if;
  update public.sessions set anthropic_session_id = p_anthropic_session_id where id = v_sess;
end $$;

-- Marks a start as failed and revokes its token.
create or replace function public.kifaa_chat_fail(p_conversation uuid, p_error text)
returns void language plpgsql security definer set search_path = '' as $$
declare v_row public.chat_conversations;
begin
  update public.chat_conversations set status = 'failed', ended_at = now()
   where id = p_conversation and status in ('starting','active')
  returning * into v_row;
  if found then
    update public.sessions set status = 'closed', ended_at = now(), revoked_at = now() where id = v_row.agent_session_id;
    perform public.kifaa_audit(v_row.user_id, v_row.agent_session_id, 'chat_begin', 'error',
                               jsonb_build_object('error', left(coalesce(p_error, ''), 200)));
  end if;
end $$;

-- The caller's open conversation, or a specific one they own (any status).
create or replace function public.kifaa_chat_get(p_user uuid, p_conversation uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_row public.chat_conversations;
begin
  perform public.kifaa_chat_close_stale(p_user);
  if p_conversation is null then
    select * into v_row from public.chat_conversations
     where user_id = p_user and status in ('starting','active') order by created_at desc limit 1;
  else
    select * into v_row from public.chat_conversations where id = p_conversation and user_id = p_user;
  end if;
  if not found then
    return null;
  end if;
  return jsonb_build_object('conversation_id', v_row.id, 'status', v_row.status,
                            'anthropic_session_id', v_row.anthropic_session_id,
                            'created_at', v_row.created_at, 'ended_at', v_row.ended_at,
                            'timezone', coalesce((select timezone from public.profiles where user_id = p_user), 'Asia/Dubai'),
                            'has_access', exists (select 1 from public.kifaa_chat_access where user_id = p_user));
end $$;

create or replace function public.kifaa_chat_touch(p_user uuid, p_conversation uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update public.chat_conversations set last_message_at = now()
   where id = p_conversation and user_id = p_user and status = 'active';
  return found;
end $$;

-- Ends a conversation: revokes its token. Returns the vault id for the edge function to delete.
create or replace function public.kifaa_chat_end(p_user uuid, p_conversation uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_row public.chat_conversations;
begin
  select * into v_row from public.chat_conversations where id = p_conversation and user_id = p_user;
  if not found then
    return jsonb_build_object('outcome', 'not_found');
  end if;
  update public.chat_conversations set status = case when status = 'starting' then 'failed' else 'ended' end,
         ended_at = coalesce(ended_at, now())
   where id = v_row.id and status in ('starting','active');
  update public.sessions set status = 'closed', ended_at = coalesce(ended_at, now()), revoked_at = coalesce(revoked_at, now())
   where id = v_row.agent_session_id;
  perform public.kifaa_audit(p_user, v_row.agent_session_id, 'chat_end', 'ok', jsonb_build_object('conversation_id', v_row.id));
  return jsonb_build_object('outcome', 'ended', 'vault_id', v_row.vault_id);
end $$;

-- Erasing a user also removes their chat rows.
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

revoke all on function public.kifaa_chat_close_stale(uuid)          from public, anon, authenticated;
revoke all on function public.kifaa_chat_begin(uuid)                from public, anon, authenticated;
revoke all on function public.kifaa_chat_bind(uuid, text, text)     from public, anon, authenticated;
revoke all on function public.kifaa_chat_fail(uuid, text)           from public, anon, authenticated;
revoke all on function public.kifaa_chat_get(uuid, uuid)            from public, anon, authenticated;
revoke all on function public.kifaa_chat_touch(uuid, uuid)          from public, anon, authenticated;
revoke all on function public.kifaa_chat_end(uuid, uuid)            from public, anon, authenticated;
revoke all on function public.erase_user_data(uuid)                 from public, anon, authenticated;
grant execute on function public.kifaa_chat_begin(uuid)             to service_role;
grant execute on function public.kifaa_chat_bind(uuid, text, text)  to service_role;
grant execute on function public.kifaa_chat_fail(uuid, text)        to service_role;
grant execute on function public.kifaa_chat_get(uuid, uuid)         to service_role;
grant execute on function public.kifaa_chat_touch(uuid, uuid)       to service_role;
grant execute on function public.kifaa_chat_end(uuid, uuid)         to service_role;
grant execute on function public.erase_user_data(uuid)              to service_role;
