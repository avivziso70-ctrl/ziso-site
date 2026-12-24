-- The customer's page shows every payment we recorded (Aviv 21.12.2026: "אז תתקן את הפער").
-- Until now /my listed as paid only payment links, and the balance came from Priority alone. A payment recorded at the till
-- or through a staff member's Claude (cash, cheque, bank transfer, card on the shop terminal) did not show until its receipt
-- reached Priority, so a customer could see a debt that was already paid.
-- 1. money.paid also lists the customer's crm_takings rows: not cancelled, and not a payment link (a paid link is already
--    listed from crm_pay_requests, so it is not shown twice). The label is the way of payment only; the staff member's own
--    free text (reason, goods) is never shown to the customer.
-- 2. money.pending = money received in the last 10 days that Priority does not show yet: a paid taking with no Priority
--    receipt of the same amount for this customer dated up to 5 days after it (the same match crm_takings_autoclose uses).
--    The page takes it off the balance and says so.
-- The function is patched in place; each step fails loudly if its text is not found. No DROP here.
do $$
declare d text; n text;
  old_paid text := 'from crm_pay_requests q where q.tail9 = d.customer_tail9 and q.status = ''paid'' and not coalesce(q.test, false) and q.paid_at > now() - interval ''180 days''';
  new_paid text := 'from (select pr.paid_sum, pr.amount, pr.description, pr.paid_at from crm_pay_requests pr
              where pr.tail9 = d.customer_tail9 and pr.status = ''paid'' and not coalesce(pr.test, false) and pr.paid_at > now() - interval ''180 days''
            union all
            select null, t.amount, case t.method when ''cash'' then ''במזומן'' when ''card_terminal'' then ''בכרטיס אשראי'' when ''cheque'' then ''צ׳ק שהתקבל'' when ''transfer'' then ''בהעברה בנקאית'' else ''תשלום'' end, coalesce(t.paid_at, t.at)
            from crm_takings t
            where (t.deal_id = d.id or t.tail9 = d.customer_tail9) and t.cancelled_at is null and t.method <> ''card_link'' and t.pay_pr_id is null
              and t.at > now() - interval ''180 days'') q';
  old_key text := '''paid'', (select coalesce(jsonb_agg(';
  new_key text := '''pending'', (select coalesce(sum(t.amount), 0) from crm_takings t
      where (t.deal_id = d.id or t.tail9 = d.customer_tail9) and t.cancelled_at is null
        and (t.method <> ''card_link'' or t.paid_at is not null)
        and coalesce(t.paid_at, t.at) > now() - interval ''10 days''
        and not exists (select 1 from priority_receipts r where r.cust_no = v_cust and r.amount = t.amount
          and r.date between (coalesce(t.paid_at, t.at) at time zone ''Asia/Jerusalem'')::date and (coalesce(t.paid_at, t.at) at time zone ''Asia/Jerusalem'')::date + 5)),
    ''paid'', (select coalesce(jsonb_agg(';
begin
  d := pg_get_functiondef('public.crm_my(text,text)'::regprocedure);
  if d not like '%crm_takings%' then
    n := replace(d, old_paid, new_paid);
    if n = d then raise exception 'crm_my paid list'; end if; d := n;
    n := replace(d, old_key, new_key);
    if n = d then raise exception 'crm_my pending'; end if;
    execute n;
  end if;
end $$;
