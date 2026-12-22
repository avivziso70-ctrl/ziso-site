-- A payment is closed only with a document that is really in Priority, for the same sum (Aviv 22.12.2026, "כן להכל").
-- Before this file any signed-in screen could write closed_at / doc_no straight into crm_takings, with any text as the number.
-- 1. crm_takings_guard(): a page may not write the closing fields, the paid stamp, or cancel a paid link by a direct update.
--    crm_taking_doc, crm_taking_cancel, the autoclose, the cloud functions (service role) and the triggers are not affected:
--    they do not run as the signed-in page user.
-- 2. The same trigger stamps paid_at on a link row that is written after the customer already paid (the request was 'paid' first).
-- 3. One receipt for several payments of the same customer (cash + card on one receipt): the payments together must equal it.
-- Additive, no DROP. Running it again changes nothing. Undo: crm_taking_doc from crm_pay_papers.sql, and
-- `alter table crm_takings disable trigger crm_takings_a_guard`.

create or replace function public.crm_takings_guard() returns trigger
language plpgsql set search_path = public as $$
declare page boolean := current_user in ('authenticated', 'anon');
begin
  if page and tg_op = 'INSERT' and (new.closed_at is not null or new.closed_by is not null or new.doc_no is not null or new.paid_at is not null) then
    raise exception 'תשלום נרשם פתוח, ונסגר רק עם מסמך שנמצא בפריוריטי' using errcode = 'P0001';
  end if;
  if page and tg_op = 'UPDATE' then
    if (new.closed_at, new.closed_by, new.doc_no, new.paid_at) is distinct from (old.closed_at, old.closed_by, old.doc_no, old.paid_at) then
      raise exception 'תשלום נסגר רק עם מסמך שנמצא בפריוריטי. לרענן את הדף ולנסות שוב' using errcode = 'P0001';
    end if;
    if new.cancelled_at is not null and old.cancelled_at is null and old.method = 'card_link' and old.paid_at is not null then
      raise exception 'תשלום באשראי שאושר בטרנזילה מבטלים בהחזר לכרטיס, במסך הקופה' using errcode = 'P0001';
    end if;
  end if;
  if tg_op = 'INSERT' and new.method = 'card_link' and new.paid_at is null and new.pay_pr_id is not null then
    select coalesce(q.paid_at, now()) into new.paid_at from crm_pay_requests q where q.pr_id = new.pay_pr_id and q.status = 'paid' limit 1;
  end if;
  return new;
end $$;
do $t$ begin
  -- "a_" on purpose: it runs before crm_takings_task_ins, which opens the receipt task by paid_at
  if not exists (select 1 from pg_trigger where tgrelid = 'public.crm_takings'::regclass and tgname = 'crm_takings_a_guard') then
    create trigger crm_takings_a_guard before insert or update on public.crm_takings for each row execute function public.crm_takings_guard();
  end if;
end $t$;

-- the same payer: the same order, the same phone, or the same name when one of them has no phone
create or replace function public.crm_taking_same_payer(a public.crm_takings, b public.crm_takings) returns boolean
language sql immutable set search_path = public as $$
  select coalesce(a.deal_id = b.deal_id, false) or coalesce(a.tail9 = b.tail9, false)
      or ((a.tail9 is null or b.tail9 is null) and length(btrim(coalesce(a.payer_name, ''))) >= 2 and btrim(a.payer_name) = btrim(b.payer_name));
$$;
revoke all on function public.crm_taking_same_payer(public.crm_takings, public.crm_takings) from public, anon, authenticated;

create or replace function public.crm_taking_doc(p_taking bigint, p_doc text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare who text := crm_me(); t crm_takings; d text := upper(regexp_replace(coalesce(p_doc, ''), '\s', '', 'g')); r priority_receipts;
  bad boolean; others numeric; total numeric; miss numeric; f text := 'FM999G999G990D00';
begin
  if who is null then raise exception 'staff only'; end if;
  if d !~ '^[A-Z]{2}[0-9]{6,12}$' then raise exception 'מספר המסמך לא נראה תקין (למשל RC269001075)'; end if;
  perform pg_advisory_xact_lock(hashtext('taking_doc:' || d));   -- two people naming the same receipt at once
  select * into t from crm_takings where id = p_taking for update;
  if not found or t.cancelled_at is not null then raise exception 'התשלום לא נמצא או בוטל'; end if;
  if t.closed_at is not null then return jsonb_build_object('ok', true, 'closed', true, 'doc', t.doc_no, 'already', true); end if;
  if t.method = 'card_link' and t.paid_at is null then raise exception 'הקישור לתשלום עוד לא שולם'; end if;
  select coalesce(sum(x.amount), 0), coalesce(bool_or(not crm_taking_same_payer(x, t) or abs(extract(epoch from x.at - t.at)) > 14 * 86400), false)
    into others, bad from crm_takings x where x.id <> t.id and x.doc_no = d and x.cancelled_at is null;
  if bad then raise exception 'המסמך % כבר רשום על תשלום אחר', d; end if;
  total := t.amount + others;
  select * into r from priority_receipts x where x.doc = d;
  if found then
    miss := r.amount - total;
    if miss < 0 then raise exception 'המסמך % בפריוריטי הוא על ₪%, והתשלומים שרשומים עליו הם ₪%. לבדוק את המספר', d, trim(to_char(r.amount, f)), trim(to_char(total, f)); end if;
    -- less than the receipt: fine only when the rest is recorded too, as another open payment of the same customer
    if miss > 0 and not exists (select 1 from crm_takings x where x.id <> t.id and x.cancelled_at is null and x.closed_at is null and x.doc_no is null and x.amount <= miss
         and (x.method <> 'card_link' or x.paid_at is not null) and crm_taking_same_payer(x, t) and abs(extract(epoch from x.at - t.at)) <= 14 * 86400) then
      raise exception 'המסמך % בפריוריטי הוא על ₪%, והתשלום הוא ₪%. לבדוק את המספר, או לרשום קודם את התשלום הנוסף', d, trim(to_char(r.amount, f)), trim(to_char(total, f));
    end if;
  end if;
  update crm_takings set doc_no = d where id = t.id;
  if miss = 0 then update crm_takings set closed_at = now(), closed_by = who where doc_no = d and closed_at is null and cancelled_at is null; end if;
  insert into crm_audit (who, action, tail9, detail) values (who, 'taking_doc', t.tail9, jsonb_build_object('taking', t.id, 'doc', d, 'seen', r.doc is not null, 'missing', miss));
  return jsonb_build_object('ok', true, 'closed', coalesce(miss = 0, false), 'doc', d, 'cust', r.cust_name) || case when miss > 0 then jsonb_build_object('missing', miss) else '{}'::jsonb end;
end $$;
revoke all on function public.crm_taking_doc(bigint, text) from public, anon, authenticated;
grant execute on function public.crm_taking_doc(bigint, text) to authenticated;

-- the hourly autoclose: a document named by a person closes when the payments named on it equal it (was: one payment, one document)
do $patch$
declare f text := pg_get_functiondef('public.crm_takings_autoclose()'::regprocedure); a text; b text;
begin
  if position('payments named on it' in f) = 0 then
    a := 'from priority_receipts r where r.doc = k.doc_no and r.amount = k.amount and k.closed_at is null and k.cancelled_at is null and (k.method <> ''card_link'' or k.paid_at is not null);';
    b := E'from priority_receipts r where r.doc = k.doc_no and k.closed_at is null and k.cancelled_at is null and (k.method <> ''card_link'' or k.paid_at is not null)\n     and r.amount = (select sum(x.amount) from crm_takings x where x.doc_no = k.doc_no and x.cancelled_at is null);   -- the payments named on it, together';
    if position(a in f) = 0 then raise exception 'crm_takings_guard: anchor in crm_takings_autoclose'; end if;
    execute replace(f, a, b);
  end if;
end $patch$;
