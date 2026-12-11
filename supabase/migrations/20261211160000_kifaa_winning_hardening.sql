-- KIFAA winning-upgrade hardening (additive; owner applies after review).
-- 1. Trust policy v2: excessive-scope share_data and amounts over 5000 are BLOCKed server-side.
-- 2. Invalid risk labels are coerced to the policy floor; pending consent requests capped at 25/user.
-- 3. Morning-brief claim re-checked inside the UPDATE (no double claim on overlapping ticks).
-- 4. Revoke PUBLIC on three tables that only revoked anon/authenticated; add hot-path indexes.

create or replace function public.kifaa_trust_policy(p_action_type text, p_parameters jsonb)
returns jsonb
language plpgsql stable
set search_path = ''
as $$
declare
  v_reasons text[] := '{}';
  v_rec     text   := 'ASK_USER';
  v_risk    text;
  v_text    text   := coalesce(p_parameters::text, '');
  v_sens    text;
begin
  v_risk := case p_action_type
    when 'set_alarm'             then 'low'
    when 'create_calendar_event' then 'low'
    when 'update_calendar_event' then 'medium'
    when 'delete_calendar_event' then 'medium'
    when 'send_message'          then 'medium'
    when 'send_email'            then 'medium'
    when 'book_service'          then 'medium'
    else 'high'   -- purchase, payment, share_data, delete_data, change_account, anything new
  end;

  -- Account and security changes, and deleting data, are for the user to do in the app itself.
  if p_action_type in ('change_account', 'delete_data') then
    v_rec := 'BLOCK';
    v_reasons := v_reasons || (p_action_type || ' must be done by the user in the app''s own settings');
  end if;

  -- Sharing sensitive personal data with a third party is never requested on the user's behalf.
  if p_action_type = 'share_data' then
    v_sens := public.kifaa_sensitive_reason(v_text);
    if v_sens is not null then
      v_rec := 'BLOCK';
      v_reasons := v_reasons || ('share_data includes ' || v_sens);
    end if;
  end if;

  -- Spending money needs a stated amount and currency so the user sees the cost before approving.
  if p_action_type in ('purchase', 'payment') then
    if coalesce(p_parameters ->> 'amount', '') !~ '^[0-9]+(\.[0-9]{1,2})?$'
       or coalesce(p_parameters ->> 'currency', '') !~ '^[A-Z]{3}$' then
      v_rec := 'BLOCK';
      v_reasons := v_reasons || (p_action_type || ' needs "amount" (a number) and "currency" (e.g. AED) in its parameters');
    end if;
  end if;

  -- Excessive scope: sharing everything (all contacts/messages/calendar/memories/history,
  -- or the Arabic equivalents) is refused outright, however it is phrased. A narrow,
  -- named share can still be requested and approved by the user.
  if p_action_type = 'share_data' and (
       v_text ~* '(all|every|entire|full|complete|whole)[^a-z]{0,20}(contacts|messages|calendar|memories|history|location|photos|files|data)'
    or v_text ~ '(كل|جميع|كامل|كافة).{0,20}(جهات|رسائل|تقويم|ذكريات|موقع|صور|ملفات|بيانات)'
    or v_text ~* '"(scope|range|period)"\s*:\s*"(all|everything|unlimited|forever|no.?end)"'
  ) then
    v_rec := 'BLOCK';
    v_reasons := v_reasons || 'share_data asks for excessive scope; share a narrow, named item with an end date instead'::text;
  end if;

  -- Large amounts are for the user to do themselves, even in simulation.
  if p_action_type in ('purchase', 'payment')
     and coalesce(p_parameters ->> 'amount', '') ~ '^[0-9]+(\.[0-9]{1,2})?$'
     and (p_parameters ->> 'amount')::numeric > 5000 then
    v_rec := 'BLOCK';
    v_reasons := v_reasons || (p_action_type || ' over 5000 must be done by the user themselves');
  end if;

  if v_rec = 'ASK_USER' then
    v_reasons := v_reasons || 'every protected action needs the user''s approval in the app'::text;
  end if;

  return jsonb_build_object('recommendation', v_rec, 'risk', v_risk,
                            'reasons', to_jsonb(v_reasons), 'policy_version', 2);
end $$;

create or replace function public.kifaa_apply_trust_policy()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  pol        jsonb := public.kifaa_trust_policy(new.action_type, new.parameters);
  agent      jsonb := coalesce(new.trust_assessment, '{}'::jsonb);
  agent_rec  text  := upper(coalesce(agent ->> 'recommendation', ''));
  rank_risk  jsonb := '{"low": 0, "medium": 1, "high": 2}';
  final_rec  text  := pol ->> 'recommendation';
begin
  if agent_rec = 'BLOCK' then
    final_rec := 'BLOCK';
  end if;
  if final_rec = 'BLOCK' then
    raise exception 'consent request refused by the gateway trust policy: %',
      coalesce(pol -> 'reasons' ->> 0, 'the agent assessed it as BLOCK') using errcode = '42501';
  end if;

  -- An unrecognised risk label (e.g. 'critical', 'LOW') must not slip past the floor:
  -- anything outside low/medium/high becomes the policy floor.
  if coalesce(new.risk, '') not in ('low', 'medium', 'high')
     or (rank_risk ->> new.risk)::int < (rank_risk ->> (pol ->> 'risk'))::int then
    new.risk := pol ->> 'risk';
  end if;

  -- Approval-fatigue guard: at most 25 pending requests per user.
  if (select count(*) from public.consent_requests c
       where c.user_id = new.user_id and c.status = 'pending') >= 25 then
    raise exception 'too many pending consent requests; decide or let some expire first'
      using errcode = '42501';
  end if;

  new.trust_assessment := jsonb_build_object(
    'recommendation', final_rec,
    'source', 'gateway_policy',
    'policy', pol,
    'agent_assessment', jsonb_build_object(
      'recommendation', nullif(agent_rec, ''),
      'assessment_id', left(agent ->> 'assessment_id', 100),
      'rationale', left(agent ->> 'rationale', 500)));
  return new;
end $$;

create or replace function public.kifaa_brief_due()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with due as (select * from public.kifaa_brief_due_rows()),
  claimed as (
    update public.brief_settings b set claimed_at = now()
      from due where b.user_id = due.user_id
        -- Re-check the claim inside the UPDATE so two overlapping ticks cannot both claim.
        and (b.claimed_at is null or b.claimed_at < now() - interval '5 minutes')
    returning b.user_id, due.manual, due.local_date)
  select coalesce(jsonb_agg(jsonb_build_object(
      'user_id', c.user_id,
      'manual', c.manual,
      'local_date', c.local_date,
      'chat_id', t.chat_id,
      'timezone', coalesce(p.timezone, 'Asia/Dubai'),
      'language', case when p.language = 'ar' then 'ar' else 'en' end,
      'name', nullif(split_part(coalesce(p.display_name, ''), ' ', 1), ''),
      'home', (select address from public.user_places where user_id = c.user_id and label = 'home'),
      'work', (select address from public.user_places where user_id = c.user_id and label = 'work'),
      'calendar', exists (select 1 from public.calendar_connections cc where cc.user_id = c.user_id and cc.status = 'active'),
      'tasks', coalesce((
        select jsonb_agg(jsonb_build_object('title', k.title, 'due_at', k.due_at, 'location', k.location,
                                            'start_from', coalesce(k.start_from, 'home'), 'tracked', k.track_traffic)
                         order by k.due_at)
          from public.tasks k
         where k.user_id = c.user_id and k.status in ('todo', 'doing') and k.due_at is not null
           and (k.due_at at time zone coalesce(p.timezone, 'Asia/Dubai'))::date = c.local_date), '[]'::jsonb),
      'open_undated', (select count(*) from public.tasks k where k.user_id = c.user_id
                         and k.status in ('todo', 'doing') and k.due_at is null),
      'top_undated', coalesce((
        select jsonb_agg(x.title) from (
          select k.title from public.tasks k where k.user_id = c.user_id and k.status in ('todo', 'doing')
             and k.due_at is null order by k.priority nulls last, k.created_at limit 2) x), '[]'::jsonb)
    )), '[]'::jsonb) into v
    from claimed c
    join public.telegram_links t on t.user_id = c.user_id
    left join public.profiles p on p.user_id = c.user_id;
  return v;
end $$;

revoke all on table public.kifaa_chat_access from public;
revoke all on table public.chat_conversations from public;
revoke all on table public.kifaa_demo_accounts from public;

create index if not exists tasks_tracked_due_idx
  on public.tasks (due_at) where track_traffic;
create index if not exists travel_alerts_next_check_idx
  on public.travel_alerts (next_check_at) where status = 'watching';
create index if not exists consent_requests_expiry_idx
  on public.consent_requests (expires_at) where status in ('pending', 'approved');
create index if not exists chat_purge_queue_queued_idx
  on public.chat_purge_queue (queued_at);
