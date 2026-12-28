-- crm_receipt_now.sql (22.12.2026)
-- Aviv 22.12.2026, when real charging was opened to the whole staff: "רק שים לב שאתה רושם קבלות וחשבוניות במידת הצורך
-- בפריוריטי... שלא נעשה עבירות על אף חוק". Every payment has its legal document, the same day.
-- The open item "תשלום ← קבלה" already closes only when the document shows up. Three things change in it:
--   it is stuck after 3 hours and not after a day (Priority's receipts arrive here about every hour in the day);
--   it goes to the person who took the money, and not only to the office (the owner is never chased by crm_chase_run, so
--   what was recorded in the owner's name stays with the office);
--   while SUMIT is not the legal system (acc_settings.sumit_live_issuing), it says that the document is typed in Priority.
-- One patch of crm_open_loops, by its own text; running it again changes nothing. Additive, no DROP.
do $patch$
declare
  src text := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  was text := $a$select 'receipt'::text, 'תשלום ← קבלה', 'taking:' || t.id, 'קבלה ל' || coalesce(nullif(trim(t.payer_name), ''), 'לקוח'), t.amount::numeric, 'משרד',
           coalesce(t.paid_at, t.at), coalesce(t.paid_at, t.at) + interval '24 hours', coalesce(t.paid_at, t.at) + interval '24 hours' < now(), t.tail9, 'kupa'$a$;
  now_ text := $a$select 'receipt'::text, 'תשלום ← קבלה', 'taking:' || t.id, 'קבלה ל' || coalesce(nullif(trim(t.payer_name), ''), 'לקוח')
             || case when exists (select 1 from acc_settings z where z.key = 'sumit_live_issuing' and z.value = 'on') then '' else ': להוציא בפריוריטי' || case when t.goods_taken then ', עם חשבונית מס על הסחורה שנלקחה' else '' end end,
           t.amount::numeric, coalesce((select s.name from crm_staff s where s.active and s.role <> 'owner' and lower(s.email) = lower(t."by") limit 1), 'משרד'),
           coalesce(t.paid_at, t.at), coalesce(t.paid_at, t.at) + interval '3 hours', coalesce(t.paid_at, t.at) + interval '3 hours' < now(), t.tail9, 'kupa'$a$;
begin
  if position('להוציא בפריוריטי' in src) > 0 then return; end if;
  if position(was in src) = 0 then raise exception 'crm_receipt_now: the text of crm_open_loops is not the expected one'; end if;
  execute replace(src, was, now_);
end $patch$;
