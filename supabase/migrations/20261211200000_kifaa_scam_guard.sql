-- Scam protection for KIFAA: a per-user switch and an optional trusted person (a name and a relationship
-- only: no phone number, email or link is stored). KIFAA reads it through get_user_context.

create table if not exists public.safety_prefs (
  user_id uuid primary key references auth.users(id) on delete cascade,
  scam_guard boolean not null default false,
  trusted_name text check (trusted_name is null or char_length(trusted_name) between 1 and 60),
  trusted_relation text check (trusted_relation is null or char_length(trusted_relation) between 1 and 40),
  updated_at timestamptz not null default now()
);
alter table public.safety_prefs enable row level security;
revoke all on public.safety_prefs from anon, authenticated, public;

create or replace function public.get_safety_prefs()
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare uid uuid := auth.uid(); r public.safety_prefs;
begin
  if uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  select * into r from public.safety_prefs where user_id = uid;
  return jsonb_build_object('scam_guard', coalesce(r.scam_guard, false),
                            'trusted_name', r.trusted_name, 'trusted_relation', r.trusted_relation);
end $$;

create or replace function public.set_safety_prefs(p_scam_guard boolean, p_trusted_name text, p_trusted_relation text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  uid uuid := auth.uid();
  n text := nullif(btrim(coalesce(p_trusted_name, '')), '');
  rel text := nullif(btrim(coalesce(p_trusted_relation, '')), '');
begin
  if uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if p_scam_guard is null then raise exception 'invalid setting' using errcode = '22023'; end if;
  if n is not null and (char_length(n) > 60 or n ~ '[0-9٠-٩]{4,}' or n ~ '[@/:]' or n ~* 'www\.|https?') then
    raise exception 'trusted person: a name only, no numbers or links' using errcode = '22023';
  end if;
  if rel is not null and (char_length(rel) > 40 or rel ~ '[0-9٠-٩]{4,}' or rel ~ '[@/:]') then
    raise exception 'invalid relationship' using errcode = '22023';
  end if;
  if rel is not null and n is null then rel := null; end if;
  insert into public.safety_prefs (user_id, scam_guard, trusted_name, trusted_relation, updated_at)
  values (uid, p_scam_guard, n, rel, now())
  on conflict (user_id) do update set scam_guard = excluded.scam_guard, trusted_name = excluded.trusted_name,
    trusted_relation = excluded.trusted_relation, updated_at = now();
  perform public.kifaa_audit(uid, null, 'safety_prefs_set', 'ok',
    jsonb_build_object('scam_guard', p_scam_guard, 'trusted_person', n is not null));
  return public.get_safety_prefs();
end $$;

revoke all on function public.get_safety_prefs() from public, anon;
revoke all on function public.set_safety_prefs(boolean, text, text) from public, anon;
grant execute on function public.get_safety_prefs() to authenticated;
grant execute on function public.set_safety_prefs(boolean, text, text) to authenticated;

-- KIFAA sees the switch and the trusted person's name in get_user_context.
create or replace function public.gw_get_user_context(p_token text)
 returns jsonb language plpgsql security definer set search_path to '' as $function$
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
    'safety', coalesce((select jsonb_build_object('scam_guard', sp.scam_guard,
                                                  'trusted_person', case when sp.trusted_name is null then null
                                                    else jsonb_build_object('name', sp.trusted_name, 'relation', sp.trusted_relation) end)
                          from public.safety_prefs sp where sp.user_id = s.user_id),
                       jsonb_build_object('scam_guard', false, 'trusted_person', null)),
    'memories', coalesce((select jsonb_agg(jsonb_build_object('id', m.id, 'content', m.content,
                                                               'category', m.category) order by m.created_at)
                            from public.memory_candidates m
                           where m.user_id = s.user_id and m.status = 'confirmed'), '[]'::jsonb));
end $function$;

-- Erase removes the scam-protection settings too.
CREATE OR REPLACE FUNCTION public.erase_user_data(p_user_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  delete from reply_feedback        where user_id = p_user_id;
  delete from weekly_checkins       where user_id = p_user_id;
  insert into chat_purge_queue (anthropic_session_id, vault_id) select anthropic_session_id, vault_id from chat_conversations where user_id = p_user_id and (anthropic_session_id is not null or vault_id is not null);
  delete from chat_conversations    where user_id = p_user_id;
  delete from kifaa_chat_access     where user_id = p_user_id;
  delete from pilot_participants    where user_id = p_user_id;
  delete from kifaa_demo_accounts   where user_id = p_user_id;
  delete from kifaa_admins          where user_id = p_user_id;
  delete from calendar_oauth_states where user_id = p_user_id;
  delete from calendar_connections  where user_id = p_user_id;
  delete from brief_settings        where user_id = p_user_id;
  delete from sessions              where user_id = p_user_id;
  delete from safety_prefs          where user_id = p_user_id;
  delete from user_preferences      where user_id = p_user_id;
  delete from user_vaults           where user_id = p_user_id;
  delete from user_places           where user_id = p_user_id;
  delete from telegram_links        where user_id = p_user_id;
  delete from telegram_link_codes   where user_id = p_user_id;
  delete from profiles              where user_id = p_user_id;
  alter table session_events enable trigger trg_events_append_only;
  alter table audit_log      enable trigger trg_audit_append_only;
end $function$;
