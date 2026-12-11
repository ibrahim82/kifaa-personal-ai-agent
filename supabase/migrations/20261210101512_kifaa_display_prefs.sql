-- Display and plain-language preferences, saved per user so they follow the user to any device.
-- format_prefs is read by KIFAA (gw_get_user_context), so only a fixed set of keys and values is allowed:
-- nothing a user writes here can become free text in KIFAA's context.
create or replace function public.kifaa_valid_format_prefs(p jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select jsonb_typeof(p) = 'object'
     and not exists (select 1 from jsonb_object_keys(p) k
                     where k not in ('text_size', 'contrast', 'spacing', 'plain_language'))
     and coalesce(p->>'text_size', 'normal') in ('normal', 'large', 'xlarge')
     and coalesce(p->>'contrast', 'normal') in ('normal', 'high')
     and coalesce(p->>'spacing', 'normal') in ('normal', 'wide')
     and (not (p ? 'plain_language') or jsonb_typeof(p->'plain_language') = 'boolean');
$$;

update public.user_preferences set format_prefs = '{}'::jsonb
 where format_prefs is null or not public.kifaa_valid_format_prefs(format_prefs);

alter table public.user_preferences
  drop constraint if exists user_preferences_format_prefs_check,
  add constraint user_preferences_format_prefs_check check (public.kifaa_valid_format_prefs(format_prefs));

-- The page saves through this function (it creates the row if a user has none yet).
create or replace function public.set_format_prefs(p_prefs jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare uid uuid := auth.uid(); out jsonb;
begin
  if uid is null then raise exception 'not signed in' using errcode = '28000'; end if;
  if not public.kifaa_valid_format_prefs(p_prefs) then
    raise exception 'invalid display preferences' using errcode = '22023';
  end if;
  insert into public.user_preferences (user_id, format_prefs) values (uid, p_prefs)
  on conflict (user_id) do update set format_prefs = excluded.format_prefs
  returning format_prefs into out;
  return out;
end $$;

revoke all on function public.set_format_prefs(jsonb) from public, anon;
grant execute on function public.set_format_prefs(jsonb) to authenticated;
revoke all on function public.kifaa_valid_format_prefs(jsonb) from public, anon;
grant execute on function public.kifaa_valid_format_prefs(jsonb) to authenticated, service_role;
