-- Cross-check at every step (Aviv 30.11.2026): "המעגל הוא לא רק לצ׳קים - הוא גם להזמנות רכש - שהחשבונית ספק שמגיעה - יש לה הזמנת רכש
-- פתוחה עם המקט הנכון. שהמחירים תואמים. בכל שלב צריך להיות cross check. שהכל תקין."
-- crm_cross_checks() lists everything that does not agree, each row with the exact difference and who has to look. The rows join
-- crm_open_loops(), so the home screens, the hourly job (one task per row) and the chat all see them with no new screen.
--   rc_check     a photographed supplier document that does not stand on an order, or differs from it (item, quantity, price)
--   inv_over     three-way: the supplier invoiced more units than the delivery notes of that order show
--   supinv_check a supplier invoice waiting for approval that has no order, a wrong order, more money than the order, or a gap
--   po_check     an order to a supplier whose line has no item code, or a price that is not the price-list price
--   doc_send     a receipt / invoice sent to a customer on WhatsApp from the chat that did not go out
--   deal_check   a customer order (from 30.11.2026 on) with a line without an item code, a cost that is not the price-list cost,
--                a sale under the floor, more money taken than the order, or goods taken beyond what was paid
-- Read only. Staff only. No DROP. The ledger thread owns acc_*: it calls crm_supinv_check(id) before an approval.

-- what is wrong with one supplier invoice (empty = all agrees)
create or replace function public.crm_supinv_check(p_id bigint) returns text[]
language plpgsql stable security definer set search_path to 'public' as $$
declare v acc_supplier_invoices; o crm_po; rc record; out text[] := '{}'; pid bigint; billed numeric; goods boolean := true; f text := 'FM999,999,990.00';
begin
  if public.crm_me() is null and session_user <> 'postgres' and coalesce(auth.role(), '') <> 'service_role' then raise exception 'staff only'; end if;
  select * into v from acc_supplier_invoices where id = p_id;
  if v.id is null then return out; end if;
  -- an invoice that staff marked as not goods (rent, electricity, a service: po_no '-') has no order to stand on; only its photo is compared
  goods := btrim(coalesce(v.po_no, '')) <> '-';
  if goods then pid := v.po_id; end if;
  if goods and pid is null and v.po_no is not null then select id into pid from crm_po where po_no = upper(btrim(v.po_no)); end if;
  if goods and pid is null then
    select r.po_id into pid from crm_receipts r
    where r.po_id is not null and (r.id = v.receipt_id or r.id in (select receipt_id from acc_supinv_receipts where invoice_id = v.id)) limit 1;
  end if;
  if not goods then null;
  elsif pid is null then
    if v.doc_type <> 'credit' then out := out || 'אין הזמנת רכש במערכת לחשבונית הזאת'::text; end if;
  else
    select * into o from crm_po where id = pid;
    if o.id is null then out := out || ('הזמנת הרכש ' || coalesce(v.po_no, pid::text) || ' לא נמצאה');
    else
      if o.supplier_id is not null and o.supplier_id::text <> v.supplier_id then out := out || ('ההזמנה ' || o.po_no || ' היא של ספק אחר (' || coalesce(o.supplier_name, '?') || ')'); end if;
      if o.cancelled_at is not null then out := out || ('ההזמנה ' || o.po_no || ' בוטלה'); end if;
      if o.cancelled_at is null and o.received_at is null and v.doc_type <> 'credit' then out := out || ('הסחורה של הזמנה ' || o.po_no || ' עוד לא נקלטה במערכת'); end if;
      select coalesce(sum(case when x.doc_type = 'credit' then -x.net else x.net end), 0) into billed
      from acc_supplier_invoices x
      where x.status <> 'rejected' and (x.po_id = o.id or upper(btrim(coalesce(x.po_no, ''))) = o.po_no
        or exists (select 1 from crm_receipts r where r.po_id = o.id and (r.id = x.receipt_id or r.id in (select receipt_id from acc_supinv_receipts where invoice_id = x.id))));
      if billed > o.total_cost + greatest(1, o.total_cost * 0.005) then
        out := out || ('סך החשבוניות על הזמנה ' || o.po_no || ' ₪' || to_char(billed, f) || ' לפני מע״מ, ההזמנה ₪' || to_char(o.total_cost, f) || ': ₪' || to_char(billed - o.total_cost, f) || ' יותר');
      end if;
    end if;
  end if;
  for rc in select r.* from crm_receipts r
            where r.dup_of is null and (r.id = v.receipt_id or r.id in (select receipt_id from acc_supinv_receipts where invoice_id = v.id)) loop
    if rc.status = 'gap' then out := out || ('בצילום ' || rc.rc_no || ' נמצאו הבדלים מההזמנה: ' || left(coalesce(rc.summary, ''), 200)); end if;
    if rc.id = v.receipt_id and rc.doc_total is not null and abs(rc.doc_total - v.net) > 1 then
      out := out || ('הוקלד ₪' || to_char(v.net, f) || ' לפני מע״מ, בצילום ' || rc.rc_no || ' כתוב ₪' || to_char(rc.doc_total, f));
    end if;
  end loop;
  return out;
end $$;
revoke all on function public.crm_supinv_check(bigint) from public, anon;
grant execute on function public.crm_supinv_check(bigint) to authenticated;

create or replace function public.crm_cross_checks() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select * from (
    -- a goods document that needs a person, until its task is done
    select 'rc_check'::text, 'סחורה ← בדיקה מול ההזמנה', 'rc:' || r.id, r.rc_no || ' · ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || ': ' || left(coalesce(r.summary, 'לבדוק'), 240),
           r.doc_total, coalesce(r.by_name, 'משרד'), r.created_at, r.created_at + interval '48 hours', r.created_at + interval '48 hours' < now(), null::text, 'receive'
    from crm_receipts r
    where r.status in ('gap', 'check') and r.dup_of is null
      and (r.task_id is null or exists (select 1 from crm_tasks t where t.id = r.task_id and t.done_at is null))
    union all
    -- three-way: invoiced units against delivered units, per order line
    select 'inv_over', 'חשבונית ספק ← סחורה שהגיעה', 'invover:' || o.id || ':' || x.i,
           o.po_no || ' · ' || coalesce(o.supplier_name, 'ספק') || ' · שורה ' || x.i || ' ' || left(coalesce(o.lines -> (x.i - 1) ->> 'desc', ''), 60)
             || ': חויבנו על ' || trim(to_char(x.inv, 'FM999,990.##'), '.') || ', בתעודות המשלוח הגיעו ' || trim(to_char(coalesce(x.dn, 0), 'FM999,990.##'), '.'),
           round((x.inv - coalesce(x.dn, 0)) * coalesce(nullif(o.lines -> (x.i - 1) ->> 'price', '')::numeric, 0), 2), 'משרד', x.at, x.at, true, o.customer_tail9, 'receive'
    from crm_po o cross join lateral (
      select l.i, sum(l.got) filter (where r.doc_type in ('tax_invoice', 'invoice_receipt')) inv,
             sum(l.got) filter (where r.doc_type = 'delivery_note') dn,
             count(*) filter (where r.doc_type = 'delivery_note') n_dn, max(r.created_at) at
      from crm_receipts r cross join lateral jsonb_to_recordset(coalesce(r.result -> 'lines', '[]'::jsonb)) as l(i int, got numeric)
      where r.po_id = o.id and r.dup_of is null and r.status in ('ok', 'gap', 'check') and r.result ->> 'basis' = 'order'
      group by l.i) x
    where o.cancelled_at is null and x.n_dn > 0 and x.inv > coalesce(x.dn, 0) + 0.001
    union all
    -- a supplier invoice waiting for approval that does not agree with its order
    select 'supinv_check', 'חשבונית ספק ← הזמנת רכש', 'supinvchk:' || v.id,
           coalesce(sp.name, 'ספק') || ' · חשבונית ' || v.inv_no || ': ' || array_to_string(c.p, ' · '), v.total,
           coalesce((select s.name from crm_staff s where lower(s.email) = lower(v.entered_by) limit 1), 'משרד'), v.entered_at, v.entered_at, true, null::text, 'invoices'
    from acc_supplier_invoices v left join sp_suppliers sp on sp.id::text = v.supplier_id
      cross join lateral (select public.crm_supinv_check(v.id) p) c
    where v.status = 'draft' and cardinality(c.p) > 0
    union all
    -- an order to a supplier: every line carries an item code and the price-list price
    select 'po_check', 'הזמנת רכש ← מחירון ספק', 'pochk:' || o.id, o.po_no || ' · ' || coalesce(o.supplier_name, 'ספק') || ': ' || string_agg(x.p, ' · ' order by x.n),
           o.total_cost, coalesce(o.by_name, 'משרד'), o.created_at, o.created_at, true, o.customer_tail9, 'prices'
    from crm_po o cross join lateral (
      select e.n, case
          when coalesce(btrim(e.l ->> 'sku'), '') = '' then 'שורה ' || e.n || ' בלי מק״ט'
          when p.id is not null and abs((e.l ->> 'price')::numeric - lp.v) > greatest(0.05, lp.v * 0.005)
            then 'שורה ' || e.n || ' (' || (e.l ->> 'sku') || '): בהזמנה ₪' || to_char((e.l ->> 'price')::numeric, 'FM999,990.00') || ', במחירון ₪' || to_char(lp.v, 'FM999,990.00')
        end p
      from jsonb_array_elements(o.lines) with ordinality e(l, n)
        left join sp_prices p on p.id = nullif(e.l ->> 'price_id', '')::bigint and p.price is not null and coalesce(p.currency, 'ILS') = 'ILS'
        left join lateral (select round(case when p.vat_included then p.price / 1.18 else p.price end, 2) v) lp on true) x
    where o.cancelled_at is null and o.received_at is null and x.p is not null
    group by o.id
    union all
    -- a customer order entered from 30.11.2026 on
    select 'deal_check', 'הזמנת לקוח ← בדיקה', 'dealchk:' || d.id, d.deal_no || ' · ' || coalesce(d.customer_name, 'לקוח') || ': ' || array_to_string(q.p, ' · '),
           d.total_sell, coalesce(d.by_name, 'משרד'), d.updated_at, d.updated_at, true, d.customer_tail9, 'deal'
    from crm_deals d cross join lateral (
      select array_remove(array_cat(
        (select array_agg(x.p order by x.n) from (
          select e.n, case
              when coalesce(nullif(btrim(e.l ->> 'sku'), ''), case when btrim(e.l ->> 'item') !~ '^0*$' and btrim(e.l ->> 'item') <> btrim(coalesce(e.l ->> 'desc', '')) then btrim(e.l ->> 'item') end, '') = '' then 'שורה ' || e.n || ' בלי מק״ט'
              when p.id is not null and nullif(e.l ->> 'cost', '') is not null and abs((e.l ->> 'cost')::numeric - lp.v) > greatest(0.05, lp.v * 0.005)
                then 'שורה ' || e.n || ' (' || (e.l ->> 'sku') || '): עלות בהזמנה ₪' || to_char((e.l ->> 'cost')::numeric, 'FM999,990.00') || ', במחירון הספק ₪' || to_char(lp.v, 'FM999,990.00')
              when coalesce(nullif(e.l ->> 'cost', '')::numeric, 0) > 0 and coalesce(nullif(e.l ->> 'sell', '')::numeric, 0) / 1.18 < (e.l ->> 'cost')::numeric * 1.25
                then 'שורה ' || e.n || ' נמכרת ברווח של ' || round(((e.l ->> 'sell')::numeric / 1.18 / (e.l ->> 'cost')::numeric - 1) * 100) || '% על העלות (הרצפה 25%)'
              when coalesce(nullif(e.l ->> 'delivered_qty', '')::numeric, 0) > coalesce(nullif(e.l ->> 'qty', '')::numeric, 0) + 0.001
                then 'שורה ' || e.n || ': נמסרו ' || (e.l ->> 'delivered_qty') || ', הוזמנו ' || (e.l ->> 'qty')
            end p
          from jsonb_array_elements(d.lines) with ordinality e(l, n)
            left join sp_prices p on p.id = nullif(e.l ->> 'price_id', '')::bigint and p.price is not null and coalesce(p.currency, 'ILS') = 'ILS'
            left join lateral (select round(case when p.vat_included then p.price / 1.18 else p.price end, 2) v) lp on true) x where x.p is not null),
        array[
          case when m.paid > d.total_sell + 1 then 'שולם ₪' || to_char(m.paid, 'FM999,999,990') || ' על הזמנה של ₪' || to_char(d.total_sell, 'FM999,999,990') end,
          case when m.taken > m.paid + 1 then 'הלקוח לקח סחורה ב-₪' || to_char(m.taken, 'FM999,999,990') || ' ושילם ₪' || to_char(m.paid, 'FM999,999,990') || ': חסר ₪' || to_char(m.taken - m.paid, 'FM999,999,990') end
        ]), null) p
      from (select
          coalesce((select sum(t.amount) from crm_takings t where t.deal_id = d.id and t.cancelled_at is null and (t.method <> 'card_link' or t.paid_at is not null)), 0) paid,
          coalesce((select sum(least(coalesce(nullif(e ->> 'delivered_qty', '')::numeric, 0), coalesce(nullif(e ->> 'qty', '')::numeric, 0)) * coalesce(nullif(e ->> 'sell', '')::numeric, 0))
                    from jsonb_array_elements(d.lines) e), 0) taken) m) q
    where d.status in ('open', 'ordered') and d.cancelled_at is null and jsonb_typeof(d.lines) = 'array'
      and d.created_at >= timestamptz '2026-11-29 22:00:00+00' and cardinality(q.p) > 0
    union all
    -- a document a staff member sent to a customer on WhatsApp from the chat that did not go out (last 3 days)
    select 'doc_send', 'מסמך ללקוח ← נשלח בוואטסאפ', 'docsend:' || q.id,
           case q.kind when 'receipt' then 'קבלה ' else 'חשבונית ' end || q.doc || ' לא נשלחה ללקוח: ' ||
             case when q.status = 'skipped' then 'עוד לא הודפסה בפריוריטי. להדפיס שם ולשלוח מכרטיס הלקוח'
                  when q.status = 'failed' then 'הרובוט לא הצליח להפיק העתק' || coalesce(' (' || left(q.note, 80) || ')', '')
                  when q.status = 'queued' then 'הרובוט במשרד עוד לא הפיק את ההעתק'
                  when q.delivery_error = 'window_expired' or q.delivery_error ilike '%re-engage%' then 'הלקוח לא כתב לנו ב-24 השעות האחרונות, וואטסאפ חסם את השליחה'
                  else 'השליחה נכשלה (' || left(coalesce(q.delivery_error, '?'), 80) || ')' end,
           null::numeric, coalesce((select s.name from crm_staff s where lower(s.email) = lower(q.requested_by) limit 1), 'משרד'),
           q.requested_at, q.requested_at + interval '30 minutes', true, q.tail9, null::text
    from crm_doc_requests q
    where q.channel = 'wa-bot' and q.requested_by not like 'bot:%' and q.requested_by not like 'agent%' and q.delivered_at is null
      and q.requested_at > now() - interval '3 days'
      and (q.status in ('skipped', 'failed') or (q.status = 'queued' and q.requested_at < now() - interval '30 minutes') or (q.status = 'done' and coalesce(q.delivery_error, 'sending') <> 'sending'))
      and not exists (select 1 from crm_doc_requests z where z.doc = q.doc and z.id > q.id and (z.delivered_at is not null or z.status = 'queued'))
  ) x(kind, label, ref, title, amount, owner, opened_at, due_at, stuck, tail9, link)
  where public.crm_me() is not null or session_user = 'postgres' or coalesce(auth.role(), '') = 'service_role'  -- the chat function reads with the service key
$$;
revoke all on function public.crm_cross_checks() from public, anon;
grant execute on function public.crm_cross_checks() to authenticated;

-- join the open loops: the same list, the same hourly task, no new screen. Done once, on the function as it is in the database.
do $$
declare def text; anchor text := ') x(kind, label, ref, title, amount, owner, opened_at, due_at, stuck, tail9, link)';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_cross_checks' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops: anchor not found'; end if;
    execute replace(def, anchor, 'union all select c.* from public.crm_cross_checks() c' || E'\n  ' || anchor);
  end if;
end $$;

-- the chat function (crm-ask, tool open_checks) reads the list with the service key
do $$
declare def text; g text := 'where public.crm_me() is not null or session_user = ''postgres''';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('service_role' in def) = 0 then
    if position(g in def) = 0 then raise exception 'crm_open_loops: guard not found'; end if;
    execute replace(def, g, g || ' or coalesce(auth.role(), '''') = ''service_role''');
  end if;
end $$;
