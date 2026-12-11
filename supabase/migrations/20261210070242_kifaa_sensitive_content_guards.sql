-- KIFAA multi-user: refuse sensitive content at the database (prompt §0 and §7).
-- Applies to every way in (HTTP gateway and MCP server), because it runs as triggers.
-- It is a keyword and pattern screen: it catches obvious cases, not every sensitive sentence.

create or replace function public.kifaa_sensitive_reason(p_text text)
returns text
language sql immutable
set search_path = ''
as $$
  select case
    when p_text is null then null
    when p_text ~* '\m(password|passcode|pin code|api[ _-]?key|access token|secret key|credit card|card number|cvv|iban|bank account|account number|routing number|passport|national id|emirates id|iqama|social security|ssn|diagnos\w*|medication|prescription|religion|religious|political party|sexual orientation)s?\M'
      then 'a sensitive category'
    -- Arabic: substring match, because Arabic words take attached prefixes (ال، و، ب).
    when p_text ~ '(كلمة السر|كلمة المرور|رمز المرور|الرقم السري|رقم البطاقة|بطاقة ائتمان|بطاقة الائتمان|حساب بنكي|الحساب البنكي|رقم الحساب|آيبان|ايبان|جواز السفر|رقم الجواز|الهوية الوطنية|رقم الهوية|الضمان الاجتماعي|دواء|أدوية|ادوية|تشخيص|وصفة طبية|ديانة|حزب سياسي|الميول الجنسية)'
      then 'a sensitive category'
    when p_text ~ '[0-9٠-٩]{13,}'
      then 'a long number (possibly an account or card number)'
  end
$$;

create or replace function public.kifaa_guard_memory_content()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v text := public.kifaa_sensitive_reason(new.content);
begin
  if v is not null then
    raise exception 'memory refused: it contains %. Leave sensitive details out (prompt §7).', v using errcode = '22023';
  end if;
  return new;
end $$;

create or replace function public.kifaa_guard_summary_content()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v text := coalesce(public.kifaa_sensitive_reason(new.summary), public.kifaa_sensitive_reason(new.open_items::text));
begin
  if v is not null then
    raise exception 'summary refused: it contains %. Keep summaries free of sensitive details (prompt §0).', v using errcode = '22023';
  end if;
  return new;
end $$;

create or replace function public.kifaa_guard_consent_parameters()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.parameters::text ~* '"[^"]*(password|passcode|secret|token|api[_ -]?key|authorization|cookie|cvv|card_?number|iban)[^"]*"\s*:' then
    raise exception 'consent request refused: parameters contain a credential or payment field' using errcode = '22023';
  end if;
  return new;
end $$;

drop trigger if exists trg_memory_sensitive on public.memory_candidates;
create trigger trg_memory_sensitive before insert on public.memory_candidates
  for each row execute function public.kifaa_guard_memory_content();

drop trigger if exists trg_summary_sensitive on public.session_summaries;
create trigger trg_summary_sensitive before insert on public.session_summaries
  for each row execute function public.kifaa_guard_summary_content();

drop trigger if exists trg_consent_sensitive on public.consent_requests;
create trigger trg_consent_sensitive before insert on public.consent_requests
  for each row execute function public.kifaa_guard_consent_parameters();

revoke all on function public.kifaa_sensitive_reason(text)         from public, anon, authenticated;
revoke all on function public.kifaa_guard_memory_content()         from public, anon, authenticated;
revoke all on function public.kifaa_guard_summary_content()        from public, anon, authenticated;
revoke all on function public.kifaa_guard_consent_parameters()     from public, anon, authenticated;
