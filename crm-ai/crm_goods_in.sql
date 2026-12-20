-- Goods that came in with no purchase order, and an order that is past the date the supplier promised (20.12.2026).
-- Aviv 17.12.2026: "must not miss a single purchase order". Completeness from the other side: every supplier document that
-- is photographed at the door (crm/receive.html) must belong to an order. When it does not, the line stays open until a
-- person ties it to an order on that same screen (the existing "לשייך להזמנה"), or records the order that was closed outside
-- the system ("הזמנתי", crm_po_told.sql) and then ties it.
--   goods_in_nopo  ref goodsin:r<receipt id>   a delivery note / supplier invoice with no order, stuck after 24 hours
--   po_late        ref polate:<po id>          the supplier promised a date, it passed, and the goods were not received
-- Only documents photographed from 20.12.2026. Read only: nothing is written, nothing is sent to a supplier. No DROP.
-- Not here yet: a warehouse "in" photo with no order (the "נכנס" tile on the warehouse phone is still off).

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
$$;
revoke all on function public.crm_goods_in_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select t.* from public.crm_po_told_loops() t';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_goods_in_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops has no told loops yet: apply crm_po_told.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select gi.* from public.crm_goods_in_loops() gi');
  end if;
end $do$;

-- the daily picture: the purchasing loops belong with suppliers and goods
create or replace function public.crm_status_group(k text) returns text language sql immutable as $$
  select case
    when k in ('receipt', 'credit', 'proof', 'deal_invoice', 'doc_send', 'ret_money', 'ret_credit') or k like 'chq%' then 'money'
    when k in ('po_ack', 'po_cancel', 'po_goods', 'po_invoice', 'supinv', 'rc_count', 'ret_goods', 'ret_supplier',
               'po_draft', 'deal_nopo', 'goods_in_nopo', 'po_late') then 'buy'
    when k like 'dlv%' then 'dlv'
    else 'check' end
$$;
