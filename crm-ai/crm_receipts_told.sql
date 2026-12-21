-- A supplier document recorded from a staff member's own Claude (Aviv 21.12.2026: "שאילת יכולה להעלות תמונה של חשבונית בדואט
-- שלה, והוא מבין"). A connector call carries text only, so her Claude reads the picture and sends what is written on it; the
-- receipt is recorded and matched like any other, with no file yet (files = []). The original must still be kept: the row
-- stays in the open loops ("doc_no_orig") until the photo itself is added on receive.html, and then the document is read
-- again from the original, which wins. No DROP.
alter table public.crm_receipts add column if not exists told jsonb;   -- { text, at }: what the person's Claude sent, as sent

create or replace function public.crm_goods_in_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'goods_in_nopo'::text, 'סחורה נכנסה ← הזמנה מספק', 'goodsin:r' || r.id,
         r.rc_no || ' · ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || ': הגיעה סחורה ואין לה הזמנה רשומה. לשייך להזמנה, או לרשום את ההזמנה שנסגרה מול הספק',
         r.doc_total, coalesce(r.by_name, 'משרד'), r.created_at, r.created_at + interval '24 hours', r.created_at + interval '24 hours' < now(), null::text, 'receive'
  from crm_receipts r
  where r.po_id is null and r.dup_of is null and r.status in ('ok', 'gap', 'check')
    and r.doc_type in ('delivery_note', 'tax_invoice', 'invoice_receipt')
    and r.created_at >= timestamptz '2026-12-20 00:00+02' and r.created_at > now() - interval '90 days'
  union all
  select 'po_late', 'הזמנת רכש ← התאריך שהספק הבטיח', 'polate:' || o.id,
         o.po_no || ' · ' || coalesce(o.supplier_name, 'ספק') || ' הבטיח עד ' || to_char(o.promised_on, 'DD.MM') || ' והסחורה עוד לא נקלטה. לברר מולו',
         o.total_cost, coalesce(o.by_name, 'משרד'), (o.promised_on + 1)::timestamp at time zone 'Asia/Jerusalem', (o.promised_on + 1)::timestamp at time zone 'Asia/Jerusalem',
         true, o.customer_tail9, 'prices'
  from crm_po o
  where o.promised_on is not null and o.promised_on < (now() at time zone 'Asia/Jerusalem')::date
    and o.confirmed_at is not null and o.received_at is null and o.cancelled_at is null and o.status <> 'cancelled'
  union all
  select 'doc_no_orig', 'מסמך ספק נרשם ← צילום המקור', 'docorig:r' || r.id,
         r.rc_no || ' · ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || coalesce(' · ' || r.doc_no, '') || ': נרשם מתוך Claude בלי הצילום עצמו. לצלם את המקור ולצרף',
         r.doc_total, coalesce(r.by_name, 'משרד'), r.created_at, r.created_at + interval '24 hours', r.created_at + interval '24 hours' < now(), null::text, 'receive'
  from crm_receipts r
  where r.told is not null and jsonb_array_length(r.files) = 0 and r.dup_of is null and r.status in ('ok', 'gap', 'check')
    and r.created_at > now() - interval '90 days'
$$;
revoke all on function public.crm_goods_in_loops() from public, anon, authenticated;

create or replace function public.crm_status_group(k text) returns text language sql immutable as $$
  select case
    when k in ('receipt', 'credit', 'proof', 'deal_invoice', 'doc_send', 'ret_money', 'ret_credit') or k like 'chq%' then 'money'
    when k in ('po_ack', 'po_cancel', 'po_goods', 'po_invoice', 'supinv', 'rc_count', 'ret_goods', 'ret_supplier',
               'po_draft', 'deal_nopo', 'goods_in_nopo', 'po_late', 'doc_no_orig') then 'buy'
    when k like 'dlv%' then 'dlv'
    else 'check' end
$$;
