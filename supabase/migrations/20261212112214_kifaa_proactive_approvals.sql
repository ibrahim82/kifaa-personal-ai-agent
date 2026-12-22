-- KIFAA proactive approvals: KIFAA notices a calendar problem on its own and asks, in Telegram, before fixing it.
--
-- Two places propose a fix (edge functions, service role only):
--   kifaa-watcher  a traffic alert says the user must leave during one of their own meetings
--   kifaa-brief    the morning brief sees two meetings that overlap
-- Each proposal becomes an ordinary consent_requests row (update_calendar_event), so the gateway trust
-- policy trigger, the 25-pending limit, the params_hash and the web approval page all apply unchanged.
--
-- Deciding:
--   Telegram   Approve -> "Yes, move it" (two taps, like the web's two-step confirm) -> runs once.
--              The buttons carry the request id and the first 8 characters of params_hash, and the chat
--              must be the one linked to the request's owner. Only proactive requests can be decided here.
--   Web page   approve_consent as today; the watcher's next tick runs approved proactive requests.
-- Running uses the same one-shot rule as gw_calendar_begin: the approval is consumed before Google is called.
--
-- Nothing here stores event titles or times outside consent_requests, which already holds them.

-- ------------------------------------------------------------------ which consent requests KIFAA started
create table if not exists public.kifaa_proactive (
  request_id  uuid primary key references public.consent_requests(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  origin      text not null check (origin in ('watcher', 'brief')),
  event_id    text not null,
  step        text not null default 'asked' check (step in ('asked', 'confirm')),
  chat_id     bigint,
  message_id  bigint,
  created_at  timestamptz not null default now()
);
create index if not exists kifaa_proactive_user_idx on public.kifaa_proactive (user_id, created_at desc);
alter table public.kifaa_proactive enable row level security;
revoke all on public.kifaa_proactive from public, anon, authenticated;

-- At most this many suggestions per user per rolling 24 hours, so KIFAA never nags.
create or replace function public.kifaa_proactive_daily_cap() returns int language sql immutable as $$ select 4 $$;

-- ------------------------------------------------------------------ propose (service role)
create or replace function public.kifaa_proactive_consent(
  p_user uuid, p_origin text, p_parameters jsonb, p_summary text, p_ttl_minutes int default 180)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_sess uuid;
  v_event text := p_parameters ->> 'event_id';
  r public.consent_requests;
begin
  if p_origin not in ('watcher', 'brief') then raise exception 'bad origin' using errcode = '22023'; end if;
  if p_parameters ->> 'calendar' is distinct from 'primary' or p_parameters ->> 'change' is distinct from 'update'
     or v_event is null or v_event !~ '^[A-Za-z0-9_-]+$' or length(v_event) not between 5 and 1024 or jsonb_typeof(p_parameters -> 'set') <> 'object' then
    return jsonb_build_object('outcome', 'refused', 'reason', 'only a time change to one calendar event can be suggested');
  end if;
  if not exists (select 1 from public.calendar_connections where user_id = p_user and status = 'active') then
    return jsonb_build_object('outcome', 'refused', 'reason', 'calendar not connected');
  end if;
  if not exists (select 1 from public.telegram_links where user_id = p_user) then
    return jsonb_build_object('outcome', 'refused', 'reason', 'telegram not linked');
  end if;
  -- One open suggestion per event.
  if exists (select 1 from public.kifaa_proactive k join public.consent_requests c on c.id = k.request_id
              where k.user_id = p_user and k.event_id = v_event
                and c.status in ('pending', 'approved') and c.expires_at > now()) then
    return jsonb_build_object('outcome', 'duplicate');
  end if;
  if (select count(*) from public.kifaa_proactive where user_id = p_user and created_at > now() - interval '24 hours')
     >= public.kifaa_proactive_daily_cap() then
    return jsonb_build_object('outcome', 'limit');
  end if;

  -- consent_requests needs a session; proactive requests share one closed system session per user,
  -- which no agent token can ever use (status closed, token unknown).
  select id into v_sess from public.sessions
   where user_id = p_user and anthropic_session_id = 'kifaa-proactive' limit 1;
  if v_sess is null then
    insert into public.sessions (user_id, anthropic_session_id, channel, status, token_hash, expires_at)
    values (p_user, 'kifaa-proactive', 'text', 'closed',
            public.kifaa_token_hash(encode(extensions.gen_random_bytes(32), 'hex')), now())
    returning id into v_sess;
  end if;

  begin
    insert into public.consent_requests
      (user_id, session_id, action_type, parameters, params_hash, summary, risk, trust_assessment, expires_at)
    values
      (p_user, v_sess, 'update_calendar_event', p_parameters, '', left(p_summary, 1000), 'medium',
       jsonb_build_object('recommendation', 'ASK_USER',
                          'rationale', 'KIFAA suggested this on its own (' || p_origin || '); only the user can approve it.'),
       now() + make_interval(mins => least(greatest(coalesce(p_ttl_minutes, 180), 15), 720)))
    returning * into r;
  exception when others then
    -- The trust policy trigger refused it (BLOCK, or too many pending requests).
    perform public.kifaa_audit(p_user, v_sess, 'proactive_suggest', 'refused', jsonb_build_object('origin', p_origin));
    return jsonb_build_object('outcome', 'refused', 'reason', left(sqlerrm, 200));
  end;

  insert into public.kifaa_proactive (request_id, user_id, origin, event_id) values (r.id, p_user, p_origin, v_event);
  perform public.kifaa_audit(p_user, v_sess, 'proactive_suggest', 'ok',
                             jsonb_build_object('request_id', r.id, 'origin', p_origin), r.params_hash);
  return jsonb_build_object('outcome', 'created', 'request_id', r.id, 'params_hash', r.params_hash,
                            'expires_at', r.expires_at,
                            'chat_id', (select chat_id from public.telegram_links where user_id = p_user),
                            'language', coalesce((select language from public.profiles where user_id = p_user), 'en'));
end $$;

-- The Telegram message that carries the buttons, so a web decision can update it later.
create or replace function public.kifaa_proactive_message(p_request_id uuid, p_chat_id bigint, p_message_id bigint)
returns void language sql security definer set search_path = '' as $$
  update public.kifaa_proactive set chat_id = p_chat_id, message_id = p_message_id where request_id = p_request_id;
$$;

-- Nothing was sent (Telegram down): withdraw the suggestion so it doesn't wait unseen.
create or replace function public.kifaa_proactive_withdraw(p_request_id uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare r public.consent_requests;
begin
  update public.consent_requests c set status = 'expired', decided_at = now()
    from public.kifaa_proactive k
   where c.id = p_request_id and k.request_id = c.id and c.status = 'pending'
  returning c.* into r;
  if found then
    perform public.kifaa_audit(r.user_id, r.session_id, 'proactive_suggest', 'withdrawn', jsonb_build_object('request_id', r.id));
  end if;
end $$;

-- ------------------------------------------------------------------ consume an approval and hand back what to run
-- Shared by the Telegram path and the web path. Caller holds the row lock.
create or replace function public.kifaa_proactive_begin(r public.consent_requests, p_by text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_exec uuid; v_rt text := public.kifaa_cal_token(r.user_id);
begin
  if v_rt is null then
    return jsonb_build_object('outcome', 'refused', 'reason', 'Google Calendar is not connected (or needs reconnecting) in KIFAA Settings.');
  end if;
  insert into public.action_executions (consent_id, decision_id, user_id, params_hash, mode, outcome, result)
  values (r.id, r.decision_id, r.user_id, r.params_hash, 'real', 'running', '{}'::jsonb)
  returning id into v_exec;
  update public.consent_requests set status = 'consumed', consumed_at = now() where id = r.id;
  perform public.kifaa_audit(r.user_id, r.session_id, 'execute_calendar_change', 'running',
                             jsonb_build_object('request_id', r.id, 'execution_id', v_exec, 'action_type', r.action_type,
                                                'approved_in', p_by), r.params_hash);
  return jsonb_build_object('outcome', 'go', 'execution_id', v_exec, 'user_id', r.user_id,
                            'parameters', r.parameters, 'refresh_token', v_rt);
end $$;

-- ------------------------------------------------------------------ Telegram taps (service role, from the webhook)
create or replace function public.kifaa_tg_decide(p_chat_id bigint, p_request_id uuid, p_hash8 text, p_step text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid;
  v_lang text;
  r public.consent_requests;
  k public.kifaa_proactive;
  v jsonb;
begin
  if p_step not in ('a', 'y', 'n') or p_hash8 !~ '^[0-9a-f]{8}$' then
    return jsonb_build_object('outcome', 'refused', 'reason', 'bad button');
  end if;
  select user_id into v_user from public.telegram_links where chat_id = p_chat_id;
  if v_user is null then return jsonb_build_object('outcome', 'unlinked'); end if;
  v_lang := coalesce((select language from public.profiles where user_id = v_user), 'en');

  select * into r from public.consent_requests where id = p_request_id and user_id = v_user for update;
  select * into k from public.kifaa_proactive where request_id = p_request_id and user_id = v_user;
  if r.id is null or k.request_id is null then
    -- Unknown, someone else's, or not a KIFAA suggestion: agent requests are decided on the web page only.
    perform public.kifaa_audit(v_user, null, 'proactive_decide', 'refused', jsonb_build_object('reason', 'not found'));
    return jsonb_build_object('outcome', 'refused', 'reason', 'not found', 'language', v_lang);
  end if;
  if left(r.params_hash, 8) <> p_hash8 then
    perform public.kifaa_audit(v_user, r.session_id, 'proactive_decide', 'refused',
                               jsonb_build_object('request_id', r.id, 'reason', 'stale button'));
    return jsonb_build_object('outcome', 'refused', 'reason', 'this button is out of date', 'language', v_lang);
  end if;
  if r.status = 'pending' and r.expires_at <= now() then
    update public.consent_requests set status = 'expired', decided_at = now() where id = r.id;
    return jsonb_build_object('outcome', 'expired', 'language', v_lang);
  end if;
  if r.status <> 'pending' then
    return jsonb_build_object('outcome', case when r.status = 'expired' then 'expired' else 'used' end, 'language', v_lang);
  end if;

  if p_step = 'n' then
    update public.consent_requests set status = 'denied', decided_at = now() where id = r.id;
    perform public.kifaa_audit(v_user, r.session_id, 'deny_consent', 'denied',
                               jsonb_build_object('request_id', r.id, 'via', 'telegram'));
    return jsonb_build_object('outcome', 'declined', 'language', v_lang);
  end if;
  if p_step = 'a' then
    update public.kifaa_proactive set step = 'confirm' where request_id = r.id;
    return jsonb_build_object('outcome', 'confirm', 'params_hash', r.params_hash, 'language', v_lang);
  end if;
  -- p_step = 'y': only after the first tap.
  if k.step <> 'confirm' then
    return jsonb_build_object('outcome', 'refused', 'reason', 'tap Approve first', 'language', v_lang);
  end if;
  if public.kifaa_cal_token(v_user) is null then
    return jsonb_build_object('outcome', 'refused', 'language', v_lang,
                              'reason', 'Google Calendar is not connected (or needs reconnecting) in KIFAA Settings.');
  end if;
  update public.consent_requests set status = 'approved', decision_id = gen_random_uuid(), decided_at = now()
   where id = r.id returning * into r;
  perform public.kifaa_audit(v_user, r.session_id, 'approve_consent', 'approved',
                             jsonb_build_object('request_id', r.id, 'decision_id', r.decision_id, 'via', 'telegram'), r.params_hash);
  v := public.kifaa_proactive_begin(r, 'telegram');
  return v || jsonb_build_object('language', v_lang);
end $$;

-- ------------------------------------------------------------------ web approvals (watcher tick)
-- Proactive requests the user approved on the web page are run by the watcher, once.
create or replace function public.kifaa_proactive_take()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  r public.consent_requests;
  k public.kifaa_proactive;
  v jsonb;
  out jsonb := '[]'::jsonb;
begin
  for r in
    select c.* from public.consent_requests c join public.kifaa_proactive p on p.request_id = c.id
     where c.status = 'approved' and c.expires_at > now()
     order by c.decided_at limit 20
     for update of c skip locked
  loop
    v := public.kifaa_proactive_begin(r, 'web');
    if v ->> 'outcome' = 'go' then
      select * into k from public.kifaa_proactive where request_id = r.id;
      out := out || jsonb_build_array(v || jsonb_build_object('request_id', r.id, 'chat_id', k.chat_id, 'message_id', k.message_id,
        'language', coalesce((select language from public.profiles where user_id = r.user_id), 'en')));
    end if;
  end loop;
  return out;
end $$;

-- Is there anything for kifaa_proactive_take? Used by the cron tick so it only calls the watcher when needed.
create or replace function public.kifaa_proactive_waiting()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.consent_requests c join public.kifaa_proactive p on p.request_id = c.id
                  where c.status = 'approved' and c.expires_at > now());
$$;


-- ------------------------------------------------------------------ watcher helpers
-- For a watched task: the owner and their calendar refresh token, only if a suggestion could be sent now.
create or replace function public.kifaa_proactive_context(p_task_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_user uuid; v_rt text;
begin
  select user_id into v_user from public.tasks where id = p_task_id;
  if v_user is null then return null; end if;
  if (select count(*) from public.kifaa_proactive where user_id = v_user and created_at > now() - interval '24 hours')
     >= public.kifaa_proactive_daily_cap() then return null; end if;
  v_rt := public.kifaa_cal_token(v_user);
  if v_rt is null then return null; end if;
  return jsonb_build_object('user_id', v_user, 'refresh_token', v_rt);
end $$;

-- The per-minute cron tick also wakes the watcher when a web-approved suggestion is waiting to run.
create or replace function public.kifaa_watcher_tick()
returns void language plpgsql security definer set search_path = '' as $$
begin
  if exists (select 1 from public.kifaa_watcher_due_rows())
     or exists (select 1 from public.kifaa_watcher_estimate_rows())
     or exists (select 1 from public.kifaa_watcher_notice_rows())
     or public.kifaa_proactive_waiting() then
    perform public.kifaa_watcher_call('{"action": "tick"}'::jsonb);
  end if;
end $$;

-- ------------------------------------------------------------------ grants
revoke all on function public.kifaa_proactive_daily_cap() from public, anon, authenticated;
revoke all on function public.kifaa_proactive_consent(uuid, text, jsonb, text, int) from public, anon, authenticated;
revoke all on function public.kifaa_proactive_message(uuid, bigint, bigint) from public, anon, authenticated;
revoke all on function public.kifaa_proactive_withdraw(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_proactive_begin(public.consent_requests, text) from public, anon, authenticated, service_role;
revoke all on function public.kifaa_tg_decide(bigint, uuid, text, text) from public, anon, authenticated;
revoke all on function public.kifaa_proactive_take() from public, anon, authenticated;
revoke all on function public.kifaa_proactive_waiting() from public, anon, authenticated;
revoke all on function public.kifaa_proactive_context(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_watcher_tick() from public, anon, authenticated;
grant execute on function public.kifaa_proactive_consent(uuid, text, jsonb, text, int), public.kifaa_proactive_message(uuid, bigint, bigint),
  public.kifaa_proactive_withdraw(uuid), public.kifaa_tg_decide(bigint, uuid, text, text), public.kifaa_proactive_take(),
  public.kifaa_proactive_waiting(), public.kifaa_proactive_context(uuid)
  to service_role;
