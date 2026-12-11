-- Read-only travel status for the KIFAA agent: only yes/no facts, never addresses or chat ids.
create or replace function public.gw_get_travel_status(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  s public.sessions := public.kifaa_resolve_session(p_token);
begin
  return jsonb_build_object(
    'telegram_alerts_available', exists (select 1 from public.kifaa_settings where key = 'telegram_bot_username'),
    'telegram_linked',           exists (select 1 from public.telegram_links where user_id = s.user_id),
    'home_address_saved',        exists (select 1 from public.user_places where user_id = s.user_id and label = 'home'),
    'work_address_saved',        exists (select 1 from public.user_places where user_id = s.user_id and label = 'work'));
end $$;
revoke all on function public.gw_get_travel_status(text) from public, anon, authenticated;
grant execute on function public.gw_get_travel_status(text) to service_role;
