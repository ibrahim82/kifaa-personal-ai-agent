-- Delete chat history: a user can permanently delete their past KIFAA conversations, here and at Anthropic.
--
-- Conversation text lives only at Anthropic (Managed Agents sessions); KIFAA keeps the session id, a vault id and
-- counts. Deleting history moves those ids into chat_purge_queue and clears them from the conversation rows, so
-- nothing here can reach the text any more. The kifaa-chat function then deletes each session and vault at
-- Anthropic and removes it from the queue; anything that fails stays queued and is retried later.
-- Counts and costs stay (pilot metrics), without any content.
--
-- The judge reset and account erasure also queue their conversations now, instead of dropping the ids.

create table if not exists public.chat_purge_queue (
  id bigint generated always as identity primary key,
  anthropic_session_id text,
  vault_id text,
  queued_at timestamptz not null default now(),
  attempts integer not null default 0,
  last_error text,
  check (anthropic_session_id is not null or vault_id is not null)
);
alter table public.chat_purge_queue enable row level security;
revoke all on table public.chat_purge_queue from public, anon, authenticated;

alter table public.chat_conversations add column if not exists history_deleted_at timestamptz;

-- Queue a user's conversations for deletion at Anthropic and clear their ids here. Ends an open conversation first.
create or replace function public.kifaa_chat_forget(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_count integer; v_items jsonb;
begin
  if p_user is null then raise exception 'user required' using errcode = '22023'; end if;
  update public.sessions s set status = 'closed', ended_at = coalesce(s.ended_at, now()), revoked_at = coalesce(s.revoked_at, now())
   where s.id in (select c.agent_session_id from public.chat_conversations c
                   where c.user_id = p_user and c.status in ('starting', 'active'));
  with gone as (
    update public.chat_conversations c
       set status = case when c.status = 'starting' then 'failed' when c.status = 'active' then 'ended' else c.status end,
           ended_at = coalesce(c.ended_at, now()),
           anthropic_session_id = null, vault_id = null, history_deleted_at = now()
      from (select id, anthropic_session_id, vault_id from public.chat_conversations
             where user_id = p_user and (anthropic_session_id is not null or vault_id is not null) for update) prev
     where c.id = prev.id
    returning prev.anthropic_session_id, prev.vault_id
  ), queued as (
    insert into public.chat_purge_queue (anthropic_session_id, vault_id)
    select anthropic_session_id, vault_id from gone
    returning id, anthropic_session_id, vault_id
  )
  select count(*), coalesce(jsonb_agg(jsonb_build_object('id', id, 'session', anthropic_session_id, 'vault', vault_id)), '[]')
    into v_count, v_items from queued;
  perform public.kifaa_audit(p_user, null, 'chat_history_delete', 'ok', jsonb_build_object('conversations', v_count));
  return jsonb_build_object('conversations', v_count, 'items', v_items);
end $$;

-- Oldest queued items for a retry (other users' leftovers included; only ids, never content).
create or replace function public.kifaa_chat_purge_take(p_n integer)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  with picked as (
    select id from public.chat_purge_queue
     where attempts < 10 and queued_at < now() - interval '1 minute'
     order by queued_at limit least(greatest(coalesce(p_n, 3), 1), 20) for update skip locked
  ), bumped as (
    update public.chat_purge_queue q set attempts = q.attempts + 1 from picked where q.id = picked.id
    returning q.id, q.anthropic_session_id, q.vault_id
  )
  select coalesce(jsonb_agg(jsonb_build_object('id', id, 'session', anthropic_session_id, 'vault', vault_id)), '[]') into v from bumped;
  return v;
end $$;

-- Record the outcome: done items leave the queue; failed ones keep a short error code for the next retry.
create or replace function public.kifaa_chat_purge_done(p_done bigint[], p_failed bigint[], p_error text default null)
returns void language sql security definer set search_path = '' as $$
  delete from public.chat_purge_queue where id = any(coalesce(p_done, '{}'));
  update public.chat_purge_queue set last_error = left(coalesce(p_error, 'failed'), 60)
   where id = any(coalesce(p_failed, '{}'));
$$;

revoke all on function public.kifaa_chat_forget(uuid) from public, anon, authenticated;
revoke all on function public.kifaa_chat_purge_take(integer) from public, anon, authenticated;
revoke all on function public.kifaa_chat_purge_done(bigint[], bigint[], text) from public, anon, authenticated;
grant execute on function public.kifaa_chat_forget(uuid) to service_role;
grant execute on function public.kifaa_chat_purge_take(integer) to service_role;
grant execute on function public.kifaa_chat_purge_done(bigint[], bigint[], text) to service_role;

-- The judge reset and account erasure: queue the Anthropic ids before the rows go.
do $$
declare d text; old text; new text;
begin
  d := pg_get_functiondef('public.kifaa_demo_seed'::regproc);
  old := 'delete from public.chat_conversations where user_id = p_user;';
  new := 'insert into public.chat_purge_queue (anthropic_session_id, vault_id) select anthropic_session_id, vault_id from public.chat_conversations where user_id = p_user and (anthropic_session_id is not null or vault_id is not null);' || E'\n  ' || old;
  if position(old in d) = 0 then raise exception 'kifaa_demo_seed: expected text not found'; end if;
  if position('chat_purge_queue' in d) = 0 then execute replace(d, old, new); end if;

  d := pg_get_functiondef('public.erase_user_data'::regproc);
  old := 'delete from chat_conversations    where user_id = p_user_id;';
  new := 'insert into chat_purge_queue (anthropic_session_id, vault_id) select anthropic_session_id, vault_id from chat_conversations where user_id = p_user_id and (anthropic_session_id is not null or vault_id is not null);' || E'\n  ' || old;
  if position(old in d) = 0 then raise exception 'erase_user_data: expected text not found'; end if;
  if position('chat_purge_queue' in d) = 0 then execute replace(d, old, new); end if;
end $$;
