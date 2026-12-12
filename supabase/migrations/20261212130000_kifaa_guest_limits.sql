-- KIFAA: close two gaps before guest sign-ins are turned on.
--
-- 1. Agent passes (start_agent_session) were open to any signed-in account, including a fresh
--    anonymous one that never started guest mode. A pass lets the holder call the gateway tools
--    directly, which skips the chat's daily limit and can use up the shared daily Places quota.
--    Now a pass needs chat access, guests and anonymous accounts get none, and one account can
--    hold at most 3 live passes and start at most 5 a day.
--
-- 2. Guest chats had a per-guest daily limit but no overall cap. Now all guest chats together
--    are capped per 24 hours (setting guest_daily_chat_cap, default 150), and kifaa_chat_begin
--    tells kifaa-chat when the account is a guest so it can use the smaller guest budget
--    (setting guest_chat_budget_cents, default 100 = $1, read by kifaa-chat).

insert into public.kifaa_settings (key, value) values
  ('guest_daily_chat_cap', '150'),
  ('guest_chat_budget_cents', '100')
on conflict (key) do nothing;

create or replace function public.kifaa_setting_int(p_key text, p_default integer)
returns integer
language sql
stable
security definer
set search_path to ''
as $$
  select coalesce(
    (select case when value ~ '^\s*[0-9]+\s*$' then trim(value)::integer end
       from public.kifaa_settings where key = p_key),
    p_default);
$$;
revoke all on function public.kifaa_setting_int(text, integer) from public, anon, authenticated;

create or replace function public.start_agent_session(p_anthropic_session_id text, p_channel text default 'text')
returns table(session_id uuid, agent_token text, valid_until timestamptz)
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_uid   uuid := auth.uid();
  v_token text := pg_catalog.encode(extensions.gen_random_bytes(32), 'hex');
  v_until timestamptz := now() + interval '12 hours';
  v_id    uuid;
begin
  if v_uid is null then
    raise exception 'not signed in' using errcode = '28000';
  end if;
  if coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false)
     or exists (select 1 from public.kifaa_guest_accounts where user_id = v_uid) then
    raise exception 'agent_pass_guest: guest accounts use the chat, not agent passes' using errcode = '42501';
  end if;
  if not exists (select 1 from public.kifaa_chat_access where user_id = v_uid) then
    raise exception 'agent_pass_no_access: this account has not been given access yet' using errcode = '42501';
  end if;
  -- (A refusal raises an error, which rolls back any audit row, so refusals are not logged here.)
  -- Serialise per user so two quick taps can't both pass the limits.
  perform pg_advisory_xact_lock(hashtext('kifaa_agent_pass:' || v_uid::text));
  if (select count(*) from public.sessions
       where user_id = v_uid and status = 'active' and expires_at > now()
         and anthropic_session_id like 'manual-%') >= 3
     or (select count(*) from public.sessions
       where user_id = v_uid and started_at > now() - interval '24 hours'
         and anthropic_session_id like 'manual-%') >= 5 then
    raise exception 'agent_pass_limit: too many agent passes, end one or try tomorrow' using errcode = '54000';
  end if;
  insert into public.sessions (user_id, anthropic_session_id, channel, status, token_hash, expires_at)
  values (v_uid,
          case when p_anthropic_session_id like 'manual-%' then p_anthropic_session_id
               else 'manual-' || coalesce(p_anthropic_session_id, '') end,
          coalesce(p_channel, 'text'), 'active', public.kifaa_token_hash(v_token), v_until)
  returning id into v_id;
  perform public.kifaa_audit(v_uid, v_id, 'start_agent_session', 'ok', jsonb_build_object('channel', p_channel));
  return query select v_id, v_token, v_until;
end $function$;

create or replace function public.kifaa_chat_begin(p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  v_limit integer;
  v_today integer;
  v_open  public.chat_conversations;
  v_token text := pg_catalog.encode(extensions.gen_random_bytes(32), 'hex');
  v_sess  uuid;
  v_conv  uuid;
  v_guest boolean := exists (select 1 from public.kifaa_guest_accounts where user_id = p_user);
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
  if v_guest then
    -- One overall cap for all guest chats together, serialised so a burst can't overshoot it.
    perform pg_advisory_xact_lock(hashtext('kifaa_guest_chat_cap'));
    if (select count(*) from public.chat_conversations c
          join public.kifaa_guest_accounts g on g.user_id = c.user_id
         where c.created_at > now() - interval '24 hours')
       >= public.kifaa_setting_int('guest_daily_chat_cap', 150) then
      perform public.kifaa_audit(p_user, null, 'chat_begin', 'refused', jsonb_build_object('reason', 'guest_busy'));
      return jsonb_build_object('outcome', 'guest_busy');
    end if;
  end if;

  insert into public.sessions (user_id, anthropic_session_id, channel, status, token_hash, expires_at)
  values (p_user, 'pending', 'text', 'active', public.kifaa_token_hash(v_token), now() + interval '12 hours')
  returning id into v_sess;
  insert into public.chat_conversations (user_id, agent_session_id) values (p_user, v_sess)
  returning id into v_conv;
  perform public.kifaa_audit(p_user, v_sess, 'chat_begin', 'ok', jsonb_build_object('conversation_id', v_conv, 'guest', v_guest));
  return jsonb_build_object('outcome', 'created', 'conversation_id', v_conv, 'agent_token', v_token,
                            'guest', v_guest,
                            'budget_cents', case when v_guest then public.kifaa_setting_int('guest_chat_budget_cents', 100) end,
                            'agent', (select value::jsonb from public.kifaa_settings where key = 'kifaa_agent'));
end $function$;
