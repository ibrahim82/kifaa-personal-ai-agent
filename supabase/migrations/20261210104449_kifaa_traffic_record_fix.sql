create or replace function public.kifaa_watcher_record(
  p_task_id uuid, p_status text, p_notified_duration_s integer default null, p_leave_by timestamptz default null,
  p_next_check_at timestamptz default null, p_message_kind text default null, p_error boolean default false,
  p_reset boolean default false, p_state text default null, p_delay_s integer default null)
returns void language plpgsql security definer set search_path = '' as $$
declare
  t      public.tasks;
  v_sent boolean := p_message_kind is not null;
  v_alert boolean := coalesce(p_message_kind in ('worse', 'late'), false);
begin
  if p_message_kind is not null
     and p_message_kind not in ('plan', 'nudge', 'worse', 'late', 'good', 'no_origin', 'failed') then
    raise exception 'unknown message kind' using errcode = '22023';
  end if;
  select * into t from public.tasks where id = p_task_id;
  if not found then return; end if;
  insert into public.travel_alerts as a (task_id, user_id, due_at, destination, start_from, status,
         notified_duration_s, leave_by, last_checked_at, next_check_at, messages_sent, errors,
         notified_state, notified_delay_s, nudge_sent, good_sent, alerts_sent, last_message_at)
  values (t.id, t.user_id, t.due_at, t.location, coalesce(t.start_from, 'home'), p_status,
          p_notified_duration_s, p_leave_by, now(), p_next_check_at,
          case when v_sent then 1 else 0 end, case when p_error then 1 else 0 end,
          case when v_sent then p_state end, case when v_sent then p_delay_s end,
          coalesce(p_message_kind = 'nudge' or (p_message_kind = 'plan' and p_state in ('tight', 'late')), false),
          coalesce(p_message_kind = 'good', false), case when v_alert then 1 else 0 end,
          case when v_sent then now() end)
  on conflict (task_id) do update set
    due_at = excluded.due_at, destination = excluded.destination, start_from = excluded.start_from,
    status = excluded.status,
    notified_duration_s = coalesce(excluded.notified_duration_s, case when p_reset then null else a.notified_duration_s end),
    leave_by = coalesce(excluded.leave_by, case when p_reset then null else a.leave_by end),
    last_checked_at = now(), next_check_at = excluded.next_check_at,
    messages_sent = case when p_reset then 0 else a.messages_sent end + excluded.messages_sent,
    errors = case when p_reset then 0 else a.errors end + excluded.errors,
    notified_state = case when v_sent then p_state when p_reset then null else a.notified_state end,
    notified_delay_s = case when v_sent then p_delay_s when p_reset then null else a.notified_delay_s end,
    nudge_sent = (not p_reset and a.nudge_sent) or excluded.nudge_sent,
    good_sent = (not p_reset and a.good_sent) or excluded.good_sent,
    alerts_sent = case when p_reset then 0 else a.alerts_sent end + excluded.alerts_sent,
    last_message_at = case when v_sent then now() when p_reset then null else a.last_message_at end,
    updated_at = now();
  if v_sent then
    perform public.kifaa_audit(t.user_id, null, 'travel_alert', coalesce(p_message_kind, p_status),
                               jsonb_build_object('task_id', t.id, 'duration_s', p_notified_duration_s,
                                                  'state', p_state));
  end if;
end $$;
