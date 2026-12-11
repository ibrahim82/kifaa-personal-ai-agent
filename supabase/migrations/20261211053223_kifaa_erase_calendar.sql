-- Erasing a user also removes their Google Calendar connection (its trigger deletes the Vault secret)
-- and any half-finished connect attempt.
create or replace function public.erase_user_data(p_user_id uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
begin
  alter table session_events disable trigger trg_events_append_only;
  alter table audit_log      disable trigger trg_audit_append_only;
  delete from session_events        where user_id = p_user_id;
  delete from audit_log             where user_id = p_user_id;
  delete from session_summaries     where user_id = p_user_id;
  delete from memory_candidates     where user_id = p_user_id;
  delete from travel_alerts         where user_id = p_user_id;
  delete from tasks                 where user_id = p_user_id;
  delete from travel_notices        where user_id = p_user_id;
  delete from compare_searches      where user_id = p_user_id;
  delete from listing_events        where user_id = p_user_id;
  delete from comparison_sets       where user_id = p_user_id;
  delete from goals                 where user_id = p_user_id;
  delete from action_executions     where user_id = p_user_id;
  delete from consent_requests      where user_id = p_user_id;
  delete from chat_conversations    where user_id = p_user_id;
  delete from kifaa_chat_access     where user_id = p_user_id;
  delete from calendar_oauth_states where user_id = p_user_id;
  delete from calendar_connections  where user_id = p_user_id;
  delete from sessions              where user_id = p_user_id;
  delete from user_preferences      where user_id = p_user_id;
  delete from user_vaults           where user_id = p_user_id;
  delete from user_places           where user_id = p_user_id;
  delete from telegram_links        where user_id = p_user_id;
  delete from telegram_link_codes   where user_id = p_user_id;
  delete from profiles              where user_id = p_user_id;
  alter table session_events enable trigger trg_events_append_only;
  alter table audit_log      enable trigger trg_audit_append_only;
end $function$;
