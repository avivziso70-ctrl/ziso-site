-- Nightly self-test of the money flows (1.12.2026). There were no automated tests at all, so every night the system now
-- walks through its own money rules on the real database: a test order, a cash payment, a customer cheque, a duplicate
-- cheque, a cancelled payment, and a journal entry that must balance and can never be changed after posting.
-- Everything is written inside one inner block that ALWAYS ends with an exception, so every row is rolled back:
-- nothing stays in the tables, no alert goes out, and the order / journal numbers are not used up (they are given by hand).
-- Only the result is kept, as the heartbeat "selftest" in sys_beats; a failed night turns the health screen red.
-- Requires sys_health.sql. No DROP.

insert into public.sys_beats (key, title, max_age) values ('selftest', 'בדיקה עצמית לילית של זרימות הכסף', interval '26 hours')
on conflict (key) do nothing;

create or replace function public.sys_selftest() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  passed text[] := '{}'; step text := 'התחלה'; failed text;
  me text; did bigint; tid bigint; task bigint; j jsonb; jid bigint; a1 text; a2 text; refused boolean;
  chq jsonb;
begin
  select email into me from crm_staff where active and role = 'owner' order by created_at limit 1;
  begin
    perform set_config('request.jwt.claims', jsonb_build_object('email', me, 'role', 'authenticated')::text, true);

    step := 'זיהוי איש צוות';
    if public.crm_me() is distinct from me then raise exception 'המערכת לא מזהה את המשתמש'; end if;
    passed := passed || step;

    step := 'פתיחת הזמנה';
    insert into crm_deals (deal_no, customer_name, customer_tail9, total_sell, total_cost, "by", by_name)
    values ('TEST', 'בדיקה עצמית', '000000000', 1000, 600, me, 'בדיקה עצמית') returning id into did;
    passed := passed || step;

    step := 'תשלום במזומן פותח משימת קבלה';
    insert into crm_takings ("by", deal_id, amount, method, payer_name, tail9, reason, goods_taken)
    values (me, did, 100, 'cash', 'בדיקה עצמית', '000000000', 'בדיקה עצמית של המערכת', false) returning id, task_id into tid, task;
    if task is null then raise exception 'לא נפתחה משימה להוצאת קבלה'; end if;
    if public.crm_deal_paid(did) <> 100 then raise exception 'הסכום ששולם על ההזמנה לא נכון: %', public.crm_deal_paid(did); end if;
    passed := passed || step;

    step := 'התשלום מופיע ברשימת הדברים הפתוחים';
    if not exists (select 1 from crm_open_loops() l where l.ref like '%:' || tid and l.amount = 100) then raise exception 'תשלום בלי קבלה לא מופיע כמעגל פתוח'; end if;
    passed := passed || step;

    step := 'תשלום לא תקין נחסם';
    refused := false;
    begin
      insert into crm_takings ("by", amount, method, payer_name, reason, goods_taken) values (me, -5, 'cash', 'בדיקה עצמית', 'סכום שלילי', false);
    exception when others then refused := true;
    end;
    if not refused then raise exception 'סכום שלילי התקבל'; end if;
    refused := false;
    begin
      insert into crm_takings ("by", amount, method, payer_name, reason, goods_taken) values (me, 50, 'cash', 'בדיקה עצמית', 'סחורה בלי פירוט', true);
    exception when others then refused := true;
    end;
    if not refused then raise exception 'נרשם "נלקחה סחורה" בלי לציין מה'; end if;
    passed := passed || step;

    step := 'צ׳ק מלקוח נרשם יחד עם התשלום';
    chq := jsonb_build_object('direction', 'in', 'party_name', 'בדיקה עצמית', 'tail9', '000000000', 'deal_id', did,
      'cheques', jsonb_build_array(jsonb_build_object('amount', 200, 'due_date', current_date + 30, 'cheque_no', 'SELFTEST-1', 'bank', '99', 'account', '000000', 'image_path', 'selftest/none.jpg', 'read', '{}'::jsonb)));
    j := public.crm_cheques_save(chq);
    if (j ->> 'taking_id') is null then raise exception 'צ׳ק נרשם בלי שורת תשלום'; end if;
    if (select count(*) from crm_cheques where taking_id = (j ->> 'taking_id')::bigint) <> 1 then raise exception 'מספר הצ׳קים שנרשמו לא נכון'; end if;
    if public.crm_deal_paid(did) <> 300 then raise exception 'הסכום ששולם אחרי הצ׳ק לא נכון: %', public.crm_deal_paid(did); end if;
    passed := passed || step;

    step := 'צ׳ק כפול נחסם';
    refused := false;
    begin
      perform public.crm_cheques_save(chq);
    exception when others then refused := true;
    end;
    if not refused then raise exception 'אותו צ׳ק נרשם פעמיים'; end if;
    passed := passed || step;

    step := 'ביטול תשלום';
    j := public.crm_taking_cancel(tid, 'mistake', 'בדיקה עצמית');
    if not coalesce((j ->> 'ok')::boolean, false) then raise exception 'הביטול נכשל: %', j ->> 'error'; end if;
    if public.crm_deal_paid(did) <> 200 then raise exception 'הסכום ששולם אחרי הביטול לא נכון: %', public.crm_deal_paid(did); end if;
    if exists (select 1 from crm_tasks where id = task and done_at is null) then raise exception 'משימת הקבלה נשארה פתוחה אחרי ביטול התשלום'; end if;
    passed := passed || step;

    step := 'יומן: פקודה לא מאוזנת לא נרשמת';
    select min(code), max(code) into a1, a2 from acc_accounts;
    insert into acc_journal (je_no, je_date, source, memo, created_by) values ('SELFTEST', current_date, 'manual', 'בדיקה עצמית', 'selftest') returning id into jid;
    insert into acc_journal_lines (journal_id, line_no, account_code, debit, credit) values (jid, 1, a1, 100, 0), (jid, 2, a2, 0, 90);
    refused := false;
    begin
      update acc_journal set status = 'posted', posted_by = 'selftest' where id = jid;
    exception when others then refused := true;
    end;
    if not refused then raise exception 'פקודה לא מאוזנת נרשמה'; end if;
    passed := passed || step;

    step := 'יומן: פקודה שנרשמה לא ניתנת לשינוי או מחיקה';
    update acc_journal_lines set credit = 100 where journal_id = jid and line_no = 2;
    update acc_journal set status = 'posted', posted_by = 'selftest' where id = jid;
    refused := false;
    begin
      update acc_journal_lines set debit = 5 where journal_id = jid and line_no = 1;
    exception when others then refused := true;
    end;
    if not refused then raise exception 'שורה של פקודה רשומה שונתה'; end if;
    refused := false;
    begin
      delete from acc_journal_lines where journal_id = jid;
    exception when others then refused := true;
    end;
    if not refused then raise exception 'שורות של פקודה רשומה נמחקו'; end if;
    refused := false;
    begin
      delete from acc_journal where id = jid;
    exception when others then refused := true;
    end;
    if not refused then raise exception 'פקודה רשומה נמחקה'; end if;
    passed := passed || step;

    raise exception 'SELFTEST_ROLLBACK';
  exception when others then
    if sqlerrm <> 'SELFTEST_ROLLBACK' then failed := step || ': ' || sqlerrm; end if;
  end;
  perform public.sys_beat('selftest', failed is null,
    case when failed is null then array_length(passed, 1) || ' בדיקות עברו' else 'נכשל ב: ' || failed end);
  return jsonb_build_object('ok', failed is null, 'passed', to_jsonb(passed), 'failed', failed);
end $$;
revoke all on function public.sys_selftest() from public, anon, authenticated;

-- 01:10 UTC = 03:10 in winter, 04:10 in summer (Israel), when nobody works
do $$ begin
  if not exists (select 1 from cron.job where jobname = 'sys-selftest') then
    perform cron.schedule('sys-selftest', '10 1 * * *', 'select public.sys_selftest()');
  end if;
end $$;
