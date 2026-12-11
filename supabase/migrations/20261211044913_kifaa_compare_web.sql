-- Compare on the page: the same compare logic, callable for a signed-in user by the kifaa-compare edge function.
-- The per-user logic moves into kifaa_cmp_* functions that take the user id (service_role only, like kifaa_chat_*).
-- The agent's gw_* functions keep their signatures and now resolve the token, then call the same functions,
-- so the agent and the page can never rank or record differently.

create or replace function public.kifaa_cmp_context(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare p public.user_preferences;
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  select * into p from public.user_preferences where user_id = p_user;
  return jsonb_build_object(
    'personalization', coalesce(p.compare_personalization, true),
    'recording',       coalesce(p.compare_recording, true),
    'events',          (select count(*) from public.listing_events where user_id = p_user),
    'venues', coalesce((
      select jsonb_object_agg(ref, round(w::numeric, 3)) from (
        select ref, sum(case kind when 'outcome' then 1.0 when 'save' then 0.6 when 'unsave' then -0.6
                                  when 'click' then 0.3 when 'compare' then 0.1 when 'not_for_me' then -1.0 end
                        * power(0.5, extract(epoch from now() - created_at) / 86400 / 90)) w
          from public.listing_events where user_id = p_user group by ref) v
       where abs(w) >= 0.05), '{}'::jsonb),
    'cuisines', coalesce((
      select jsonb_object_agg(cuisine, round(w::numeric, 3)) from (
        select cuisine, sum(case kind when 'outcome' then 1.0 when 'save' then 0.6 when 'unsave' then -0.6
                                      when 'click' then 0.3 when 'compare' then 0.1 when 'not_for_me' then 0 end
                            * power(0.5, extract(epoch from now() - created_at) / 86400 / 90)) w
          from public.listing_events where user_id = p_user and cuisine is not null group by cuisine) c
       where w >= 0.05), '{}'::jsonb));
end $$;

create or replace function public.kifaa_cmp_log_search(p_user uuid, p_session uuid, p_category text, p_query text,
                                                       p_filters jsonb, p_refs text[], p_source text default 'search_listings')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id bigint;
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  if not public.kifaa_valid_refs(p_refs) then raise exception 'bad listing reference' using errcode = '22023'; end if;
  if not coalesce((select compare_recording from public.user_preferences where user_id = p_user), true) then
    return jsonb_build_object('recorded', false);
  end if;
  insert into public.compare_searches (user_id, category, query, filters, result_refs)
  values (p_user, p_category, left(btrim(p_query), 300), coalesce(p_filters, '{}'), coalesce(p_refs, '{}'))
  returning id into v_id;
  perform public.kifaa_audit(p_user, p_session, p_source, 'ok',
    jsonb_build_object('category', p_category, 'results', cardinality(coalesce(p_refs, '{}'))));
  return jsonb_build_object('recorded', true, 'search_id', v_id);
end $$;

create or replace function public.kifaa_cmp_record_event(p_user uuid, p_session uuid, p_category text, p_ref text,
                                                         p_kind text, p_reason text default null, p_cuisine text default null,
                                                         p_source text default 'record_listing_event')
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  if p_kind <> 'not_for_me'
     and not coalesce((select compare_recording from public.user_preferences where user_id = p_user), true) then
    return jsonb_build_object('recorded', false, 'why', 'history recording is paused');
  end if;
  insert into public.listing_events (user_id, category, ref, kind, reason, cuisine)
  values (p_user, p_category, p_ref, p_kind, p_reason, p_cuisine);
  perform public.kifaa_audit(p_user, p_session, p_source, 'ok', jsonb_build_object('kind', p_kind));
  return jsonb_build_object('recorded', true);
end $$;

create or replace function public.kifaa_cmp_save(p_user uuid, p_session uuid, p_category text, p_refs text[],
                                                 p_title text default null, p_source text default 'save_comparison')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_id uuid;
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  if not public.kifaa_valid_refs(p_refs) then raise exception 'bad listing reference' using errcode = '22023'; end if;
  if (select count(*) from public.comparison_sets where user_id = p_user) >= 50 then
    raise exception 'You have 50 saved comparisons; delete one first' using errcode = '54000';
  end if;
  insert into public.comparison_sets (user_id, category, title, refs)
  values (p_user, p_category, nullif(btrim(p_title), ''), p_refs) returning id into v_id;
  perform public.kifaa_audit(p_user, p_session, p_source, 'ok', jsonb_build_object('items', cardinality(p_refs)));
  return jsonb_build_object('comparison_id', v_id);
end $$;

create or replace function public.kifaa_cmp_list(p_user uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('comparison_id', id, 'category', category, 'title', title,
                                    'items', cardinality(refs), 'created_at', created_at, 'opened_at', opened_at)
                                    order by created_at desc)
                     from public.comparison_sets where user_id = p_user), '[]'::jsonb);
end $$;

create or replace function public.kifaa_cmp_get(p_user uuid, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare c public.comparison_sets;
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  update public.comparison_sets set opened_at = now() where id = p_id and user_id = p_user returning * into c;
  if not found then raise exception 'No such comparison' using errcode = 'P0002'; end if;
  return jsonb_build_object('comparison_id', c.id, 'category', c.category, 'title', c.title, 'refs', to_jsonb(c.refs),
                            'created_at', c.created_at);
end $$;

create or replace function public.kifaa_cmp_delete(p_user uuid, p_session uuid, p_id uuid,
                                                   p_source text default 'delete_comparison')
returns jsonb language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null then raise exception 'no user' using errcode = '28000'; end if;
  delete from public.comparison_sets where id = p_id and user_id = p_user;
  if not found then raise exception 'No such comparison' using errcode = 'P0002'; end if;
  perform public.kifaa_audit(p_user, p_session, p_source, 'ok', '{}'::jsonb);
  return jsonb_build_object('deleted', true);
end $$;

-- The agent's functions now delegate (same signatures, same results, same audit tool names).
create or replace function public.gw_compare_context(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_context(s.user_id); end $$;

create or replace function public.gw_log_compare_search(p_token text, p_category text, p_query text, p_filters jsonb, p_refs text[])
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_log_search(s.user_id, s.id, p_category, p_query, p_filters, p_refs); end $$;

create or replace function public.gw_record_listing_event(p_token text, p_category text, p_ref text, p_kind text,
                                                          p_reason text default null, p_cuisine text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_record_event(s.user_id, s.id, p_category, p_ref, p_kind, p_reason, p_cuisine); end $$;

create or replace function public.gw_save_comparison(p_token text, p_category text, p_refs text[], p_title text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_save(s.user_id, s.id, p_category, p_refs, p_title); end $$;

create or replace function public.gw_list_comparisons(p_token text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_list(s.user_id); end $$;

create or replace function public.gw_get_comparison(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_get(s.user_id, p_id); end $$;

create or replace function public.gw_delete_comparison(p_token text, p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare s public.sessions := public.kifaa_resolve_session(p_token);
begin return public.kifaa_cmp_delete(s.user_id, s.id, p_id); end $$;

-- Grants: the new functions are for the edge functions only.
do $$
declare f text;
begin
  foreach f in array array[
    'public.kifaa_cmp_context(uuid)',
    'public.kifaa_cmp_log_search(uuid, uuid, text, text, jsonb, text[], text)',
    'public.kifaa_cmp_record_event(uuid, uuid, text, text, text, text, text, text)',
    'public.kifaa_cmp_save(uuid, uuid, text, text[], text, text)',
    'public.kifaa_cmp_list(uuid)',
    'public.kifaa_cmp_get(uuid, uuid)',
    'public.kifaa_cmp_delete(uuid, uuid, uuid, text)']
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $$;
