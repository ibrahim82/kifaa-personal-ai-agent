-- KIFAA pilot: invite links that survive being sent in a chat app.
--
-- Supabase sign-in links work once and expire after about an hour, and chat apps that fetch link previews
-- can use them up before the person taps. Instead, an invite is now a page link with a random code
-- (?invite=...). Nothing happens when the page is merely fetched: the person taps Continue, and only then
-- does kifaa-admin exchange the code for a fresh Supabase sign-in link. A code is valid for 7 days, works
-- once, and making a new link for the same person cancels their older unused ones. Only a hash is stored.

create table if not exists public.pilot_invite_codes (
  code_hash  text primary key,
  user_id    uuid not null references auth.users(id) on delete cascade,
  created_by uuid,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  claimed_at timestamptz
);
create index if not exists pilot_invite_codes_user_idx on public.pilot_invite_codes (user_id);
alter table public.pilot_invite_codes enable row level security;
revoke all on public.pilot_invite_codes from public, anon, authenticated;

-- New code for a pilot participant or the judge account. Returns the code itself (shown once, never stored).
create or replace function public.kifaa_invite_code_create(p_admin uuid, p_user uuid)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_code text := pg_catalog.encode(extensions.gen_random_bytes(16), 'hex');
begin
  if not exists (select 1 from public.kifaa_admins where user_id = p_admin) then
    raise exception 'not an admin' using errcode = '42501';
  end if;
  if not (exists (select 1 from public.pilot_participants where user_id = p_user and removed_at is null)
          or exists (select 1 from public.kifaa_demo_accounts where user_id = p_user)) then
    raise exception 'not a participant' using errcode = '22023';
  end if;
  delete from public.pilot_invite_codes where user_id = p_user and claimed_at is null;
  delete from public.pilot_invite_codes where expires_at < now() - interval '30 days';
  insert into public.pilot_invite_codes (code_hash, user_id, created_by, expires_at)
  values (public.kifaa_token_hash(v_code), p_user, p_admin, now() + interval '7 days');
  perform public.kifaa_audit(p_user, null, 'invite_code_create', 'ok', jsonb_build_object('by_admin', true));
  return v_code;
end $$;

-- Use a code: returns the user it belongs to, or null if it is unknown, used, expired or no longer allowed.
create or replace function public.kifaa_invite_code_claim(p_code text)
returns uuid language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid;
begin
  if p_code is null or p_code !~ '^[0-9a-f]{32}$' then return null; end if;
  update public.pilot_invite_codes c set claimed_at = now()
   where c.code_hash = public.kifaa_token_hash(p_code) and c.claimed_at is null and c.expires_at > now()
     and (exists (select 1 from public.pilot_participants p where p.user_id = c.user_id and p.removed_at is null)
          or exists (select 1 from public.kifaa_demo_accounts d where d.user_id = c.user_id))
  returning c.user_id into v_user;
  if v_user is not null then
    perform public.kifaa_audit(v_user, null, 'invite_code_claim', 'ok', '{}'::jsonb);
  end if;
  return v_user;
end $$;

revoke all on function public.kifaa_invite_code_create(uuid, uuid) from public, anon, authenticated;
revoke all on function public.kifaa_invite_code_claim(text) from public, anon, authenticated;
grant execute on function public.kifaa_invite_code_create(uuid, uuid) to service_role;
grant execute on function public.kifaa_invite_code_claim(text) to service_role;
