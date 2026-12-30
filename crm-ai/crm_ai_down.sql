-- One alert to Aviv when Claude stops answering in our systems (30.12.2026: the key was rejected from the morning and it was
-- found three hours later, after a staff member complained). One key feeds the staff's Claude, the CRM chat, lead scoring,
-- the site chat and the document readers, so one check covers them all.
--   - looks at what is already written: ai_ask_error in crm_audit, and the hourly lead scoring's answer in net._http_response;
--   - a rejected key or an empty balance: told at the first failure. Anything else: only after 5 failures in 30 minutes;
--   - ONE alert per outage: nothing more is sent until an answer has come back (Aviv 24.12.2026: too many alerts);
--   - 07:00 to 22:00 (winter time); what broke at night is told in the morning.
-- The alert is a push plus a line in the owner's CRM chat (crm_staff_alert_owner), neither of which needs Claude.
create or replace function public.crm_ai_down_check() returns text
language plpgsql security definer set search_path to 'public' as $$
declare last_ok timestamptz; told timestamptz; since timestamptz; k text; n int;
begin
  select max(at) into last_ok from crm_audit where action in ('ai_ask', 'ai_triage') and at > now() - interval '14 days';
  select max(at) into told from crm_audit where action = 'ai_down_alert' and at > now() - interval '14 days';
  if told > coalesce(last_ok, '-infinity') then return 'told'; end if;
  since := greatest(coalesce(last_ok, '-infinity'), now() - interval '14 hours');
  select case when e ~* 'credit balance|billing' then 'credit' else 'key' end into k from (
    select detail->>'error' e, at from crm_audit where action = 'ai_ask_error' and at > since
    union all
    select content, created from net._http_response where created > since and status_code = 200 and content like '{"ok":true,"n":%'
  ) x where e ~* 'invalid x-api-key|authentication_error|permission_error|credit balance is too low|billing_error' order by at desc limit 1;
  if k is null then
    select count(*) into n from crm_audit where action = 'ai_ask_error' and at > greatest(since, now() - interval '30 minutes');
    if n < 5 then return 'ok'; end if;
    k := 'other';
  end if;
  insert into crm_audit (who, action, detail) values ('system', 'ai_down_alert', jsonb_build_object('kind', k, 'last_ok', last_ok));
  perform crm_staff_alert_owner('הקלוד של הצוות לא עונה', case k
    when 'key' then 'המפתח של קלוד נדחה, וצריך להחליף אותו. לכתוב לקלוד בפרויקט "המפתח נדחה" ולקבל את הקישור.'
    when 'credit' then 'נגמרה היתרה בחשבון המפתח של קלוד. לכתוב לקלוד בפרויקט "נגמרה היתרה" ולקבל את הקישור.'
    else 'כמה שאלות ברצף נכשלו. לכתוב לקלוד בפרויקט "הקלוד לא עונה" והוא יבדוק.' end);
  return k;
end $$;
revoke all on function public.crm_ai_down_check() from public, anon, authenticated;
grant execute on function public.crm_ai_down_check() to service_role;
select cron.schedule('crm-ai-down', '*/5 5-19 * * *', 'select public.crm_ai_down_check()');
