create or replace function public.kifaa_sensitive_reason(p_text text)
returns text
language sql immutable
set search_path = ''
as $$
  select case
    when p_text is null then null
    when p_text ~* '\m(password|passcode|pin code|api[ _-]?key|access token|secret key|credit card|card number|cvv|iban|bank account|account number|routing number|passport|national id|emirates id|iqama|social security|ssn|diagnos\w*|medication|prescription|religion|religious|political party|sexual orientation)s?\M'
      then 'a sensitive category'
    when p_text ~ '(كلمة السر|كلمة المرور|رمز المرور|الرقم السري|رقم البطاقة|بطاقة ائتمان|بطاقة الائتمان|حساب بنكي|الحساب البنكي|رقم الحساب|آيبان|ايبان|جواز السفر|رقم الجواز|الهوية الوطنية|رقم الهوية|الضمان الاجتماعي|دواء|أدوية|ادوية|تشخيص|وصفة طبية|ديانة|حزب سياسي|الميول الجنسية)'
      then 'a sensitive category'
    when p_text ~ '[0-9٠-٩]{13,}'
      then 'a long number (possibly an account or card number)'
  end
$$;
revoke all on function public.kifaa_sensitive_reason(text) from public, anon, authenticated;
