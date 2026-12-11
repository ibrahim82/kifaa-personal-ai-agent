-- KIFAA trust policy v2 tests. Run as postgres after applying
-- 20261211160000_kifaa_winning_hardening.sql (SQL editor, or psql -1 -f).
-- Pure-function checks only: creates nothing, ends with a deliberate error
-- whose message is the report, so nothing is kept either way.

create temp table t_results (n serial, name text, pass boolean, detail text);

create function pg_temp.ok(p_name text, p_pass boolean, p_detail text default null) returns void
language sql as $$
  insert into t_results (name, pass, detail) values (p_name, coalesce(p_pass, false), p_detail)
$$;

do $$
declare
  r jsonb;
begin
  -- Excessive scope is BLOCKed, however phrased.
  r := public.kifaa_trust_policy('share_data', '{"what":"all contacts","to":"FamilyCare Plus"}'::jsonb);
  perform pg_temp.ok('excessive: all contacts BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  r := public.kifaa_trust_policy('share_data', '{"what":"full calendar history","to":"x"}'::jsonb);
  perform pg_temp.ok('excessive: full calendar history BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  r := public.kifaa_trust_policy('share_data', '{"scope":"unlimited","what":"location"}'::jsonb);
  perform pg_temp.ok('excessive: unlimited scope BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  r := public.kifaa_trust_policy('share_data', '{"what":"كل جهات الاتصال","to":"x"}'::jsonb);
  perform pg_temp.ok('excessive: Arabic all-contacts BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  -- A narrow, named share is still askable (high risk, user decides).
  r := public.kifaa_trust_policy('share_data', '{"what":"dentist appointment time","to":"Sara","until":"2026-12-20"}'::jsonb);
  perform pg_temp.ok('narrow share ASK_USER high',
    r ->> 'recommendation' = 'ASK_USER' and r ->> 'risk' = 'high', r::text);

  -- Amount ceiling.
  r := public.kifaa_trust_policy('payment', '{"amount":"6000","currency":"AED"}'::jsonb);
  perform pg_temp.ok('payment over 5000 BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  r := public.kifaa_trust_policy('payment', '{"amount":"120","currency":"AED"}'::jsonb);
  perform pg_temp.ok('small payment ASK_USER', r ->> 'recommendation' = 'ASK_USER', r::text);

  r := public.kifaa_trust_policy('payment', '{"currency":"AED"}'::jsonb);
  perform pg_temp.ok('payment without amount BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  -- Policy never returns ALLOW, even for low-risk actions.
  r := public.kifaa_trust_policy('set_alarm', '{"time":"07:00"}'::jsonb);
  perform pg_temp.ok('set_alarm ASK_USER low, never ALLOW',
    r ->> 'recommendation' = 'ASK_USER' and r ->> 'risk' = 'low', r::text);

  r := public.kifaa_trust_policy('delete_data', '{}'::jsonb);
  perform pg_temp.ok('delete_data BLOCK', r ->> 'recommendation' = 'BLOCK', r::text);

  perform pg_temp.ok('policy_version is 2', (r ->> 'policy_version')::int = 2, r::text);
end $$;

do $$
declare
  v_report text;
  v_fail   integer;
begin
  select count(*) filter (where not pass),
         string_agg((case when pass then 'PASS ' else 'FAIL ' end) || name, E'\n' order by n)
    into v_fail, v_report from t_results;
  raise exception E'KIFAA trust policy v2: % failed\n%', v_fail, v_report;
end $$;
