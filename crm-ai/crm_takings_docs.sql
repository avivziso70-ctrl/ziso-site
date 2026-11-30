-- 30.11.2026 (Aviv): "ברגע שלקוח שילם כסף, תוודא אם לקח סחורה... במידה ולא לקח סחורה - יש להוציא קבלה מייד. במידה ולקח סחורה,
-- להפיק חשבונית מס בהתאם לסחורה שלקח". The office task now says which documents are due: a receipt when nothing was taken,
-- a receipt for the money and a tax invoice for exactly the goods taken when something was. Same function as in
-- crm_takings_paid.sql, only the opening words of the task change.
create or replace function public.crm_takings_task() returns trigger language plpgsql set search_path to 'public' as $$
declare
  m text; who text; v_task bigint;
begin
  m := case new.method when 'cash' then 'במזומן' when 'cheque' then 'בצ׳ק' when 'transfer' then 'בהעברה או ביט'
       when 'card_terminal' then 'באשראי (חויב במסוף)' else 'באשראי (לינק תשלום, שולם ואושר בטרנזילה)' end
       || case when new.payments > 1 then ' ב-' || new.payments || ' תשלומים' else '' end;
  -- "by" is a reserved word: it must stay quoted inside plpgsql
  who := coalesce((select s.name from crm_staff s where lower(s.email) = lower(new."by") limit 1), new."by");
  if tg_op = 'INSERT' then
    if new.method = 'card_link' and new.paid_at is null then return new; end if; -- no receipt before the money arrives
    insert into crm_tasks (tail9, text, due, "by")
    values (new.tail9,
      case when new.goods_taken then 'דחוף, להוציא קבלה על הכסף וחשבונית מס על הסחורה שנלקחה: ' else 'דחוף, להוציא קבלה: ' end || who || ' קיבל ₪' || to_char(new.amount, 'FM999G999G990D00') || ' ' || m || ' מ' || btrim(new.payer_name)
      || '. סיבה: ' || btrim(new.reason)
      || '. סחורה שנלקחה: ' || case when new.goods_taken then btrim(new.goods) else 'לא נלקחה' end
      || '. להקליד בפריוריטי ולסגור כאן עם מספר המסמך.',
      now(), new."by")
    returning id into new.task_id;
    return new;
  end if;
  -- the link was paid: now the receipt task opens (unless an open one already exists from before this change)
  if new.paid_at is not null and old.paid_at is null and new.closed_at is null and new.cancelled_at is null
     and not exists (select 1 from crm_tasks k where k.id = new.task_id and k.done_at is null) then
    insert into crm_tasks (tail9, text, due, "by")
    values (new.tail9,
      case when new.goods_taken then 'דחוף, להוציא קבלה על הכסף וחשבונית מס על הסחורה שנלקחה: ' else 'דחוף, להוציא קבלה: ' end || who || ' קיבל ₪' || to_char(new.amount, 'FM999G999G990D00') || ' ' || m || ' מ' || btrim(new.payer_name)
      || '. סיבה: ' || btrim(new.reason)
      || '. סחורה שנלקחה: ' || case when new.goods_taken then btrim(new.goods) else 'לא נלקחה' end
      || '. להקליד בפריוריטי ולסגור כאן עם מספר המסמך.',
      now(), new."by")
    returning id into v_task;
    update crm_takings set task_id = v_task where id = new.id;
    return new;
  end if;
  if new.task_id is not null and ((new.closed_at is not null and old.closed_at is null) or (new.cancelled_at is not null and old.cancelled_at is null)) then
    update crm_tasks set done_at = now(), done_by = coalesce(new.closed_by, new.cancelled_by) where id = new.task_id and done_at is null;
  end if;
  return new;
end $$;
