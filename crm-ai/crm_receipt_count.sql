-- Counting the goods themselves (Aviv 30.11.2026: "קליטת סחורה בצילום של הסחורה ושל הניירת, עם מלאי"; unclear is flagged, never guessed).
-- The supplier's document says what should have arrived; a person counts what really arrived. receive.html shows the lines of
-- the document with the document's quantity already filled in, the staff fix only what differs and press once. Photos of the
-- goods are kept with the receipt and read by crm-receive as a hint for the person counting ("seen / not seen / unclear").
--   crm_receipts.goods_files / goods     photos of the goods and what was seen in them (written by crm-receive)
--   crm_receipts.count / counted_at ...  the count a person confirmed
--   crm_stock_moves                      our own record of what came in and where it went (stock or a customer's order).
--                                        Rows are never deleted or changed: a new count voids the old rows and writes new ones.
-- Loops (join crm_open_loops): rc_count = goods arrived and nobody counted them; rc_diff = the count differs from the delivery
-- note; inv_count = a supplier invoice charges for more than was counted; rc_item = goods came in without an item (2.12.2026).
-- Priority is never written. Staff only. No DROP.

alter table public.crm_receipts
  add column if not exists goods_files jsonb,
  add column if not exists goods jsonb,
  add column if not exists count jsonb,
  add column if not exists counted_at timestamptz,
  add column if not exists counted_by text,
  add column if not exists count_state text,
  add column if not exists count_task_id bigint;

create table if not exists public.crm_stock_moves (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  "by" text,
  by_name text,
  kind text not null check (kind in ('in', 'out', 'fix')),
  receipt_id bigint references public.crm_receipts(id),
  line_no int,
  po_id bigint,
  deal_id bigint,
  supplier_id uuid,
  sku text,
  descr text not null,
  qty numeric not null,
  unit text,
  dest text not null check (dest in ('stock', 'customer')),
  customer_name text,
  note text,
  void_at timestamptz,
  void_by text
);
create unique index if not exists crm_stock_moves_rc_line on public.crm_stock_moves (receipt_id, line_no) where void_at is null and receipt_id is not null;
create index if not exists crm_stock_moves_sku on public.crm_stock_moves (sku) where void_at is null;
alter table public.crm_stock_moves enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'crm_stock_moves' and policyname = 'crm_stock_moves_staff') then
    create policy crm_stock_moves_staff on public.crm_stock_moves for select using (public.crm_me() is not null);
  end if;
end $$;

-- the lines a person has to count for one receipt: the lines of its document (L1, L2 ... in the order of the comparison,
-- which for an order is the order's own line order) and the lines that came without being ordered (X1 ...).
-- doc_qty null = the quantity could not be read on the document.
create or replace function public.crm_receipt_sheet(p_id bigint) returns table (n text, sku text, descr text, unit text, doc_qty numeric, ordered numeric)
language sql stable security invoker set search_path to 'public' as $$
  select 'L' || x.ord, nullif(x.l ->> 'sku', ''), coalesce(nullif(x.l ->> 'desc', ''), nullif(x.l ->> 'sku', ''), 'פריט'), nullif(x.l ->> 'unit', ''),
         nullif(x.l ->> 'got', '')::numeric, case when r.result ->> 'basis' = 'order' then nullif(x.l ->> 'ordered', '')::numeric end
  from crm_receipts r cross join lateral jsonb_array_elements(coalesce(r.result -> 'lines', '[]'::jsonb)) with ordinality x(l, ord)
  where r.id = p_id
  union all
  select 'X' || x.ord, nullif(x.l ->> 'sku', ''), coalesce(nullif(x.l ->> 'desc', ''), nullif(x.l ->> 'sku', ''), 'פריט'), nullif(x.l ->> 'unit', ''),
         nullif(x.l ->> 'got', '')::numeric, null::numeric
  from crm_receipts r cross join lateral jsonb_array_elements(coalesce(r.result -> 'extras', '[]'::jsonb)) with ordinality x(l, ord)
  where r.id = p_id
$$;
revoke all on function public.crm_receipt_sheet(bigint) from public, anon;
grant execute on function public.crm_receipt_sheet(bigint) to authenticated, service_role;

-- does this document stand for goods that have to be counted? An invoice for an order that already has a delivery note is
-- paperwork for goods that came with the note, so it is not counted again.
create or replace function public.crm_receipt_needs_count(p_id bigint) returns boolean
language sql stable security invoker set search_path to 'public' as $$
  select coalesce((
    select r.status in ('ok', 'gap', 'check') and r.dup_of is null and r.doc_type in ('delivery_note', 'tax_invoice', 'invoice_receipt')
       and jsonb_array_length(coalesce(r.result -> 'lines', '[]'::jsonb)) + jsonb_array_length(coalesce(r.result -> 'extras', '[]'::jsonb)) > 0
       and not (r.doc_type <> 'delivery_note' and r.po_id is not null and exists (
         select 1 from crm_receipts d where d.po_id = r.po_id and d.id <> r.id and d.doc_type = 'delivery_note' and d.dup_of is null and d.status in ('ok', 'gap', 'check')))
    from crm_receipts r where r.id = p_id), false)
$$;
revoke all on function public.crm_receipt_needs_count(bigint) from public, anon;
grant execute on function public.crm_receipt_needs_count(bigint) to authenticated, service_role;

-- a person confirms what arrived. p_lines = [{n, got, note}] for EVERY line of the sheet.
create or replace function public.crm_receipt_count(p_id bigint, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  who text := public.crm_me(); nm text;
  r crm_receipts; po crm_po; s record;
  got numeric; note text; cnt jsonb := '[]'::jsonb; k int := 0; diff int := 0; said text := ''; dest text; v_task bigint; moved int;
  pick bigint; mknew boolean; it bigint; auto bigint; c text;   -- the item of each line (crm_items_in.sql)
begin
  if who is null then raise exception 'RC: הכניסה פגה. לרענן את הדף ולהיכנס שוב'; end if;
  select name into nm from crm_staff where email = who;
  select * into r from crm_receipts where id = p_id for update;
  if not found then raise exception 'RC: המסמך לא נמצא'; end if;
  if r.counted_at is null and not public.crm_receipt_needs_count(p_id) then
    raise exception 'RC: את המסמך הזה לא סופרים: או שהוא לא נקרא, או שהסחורה כבר נספרה בתעודת המשלוח של אותה הזמנה';
  end if;
  if r.po_id is not null then select * into po from crm_po where id = r.po_id; end if;
  dest := case when po.id is not null and (po.deal_id is not null or nullif(btrim(coalesce(po.customer_name, '')), '') is not null) then 'customer' else 'stock' end;
  for s in select * from public.crm_receipt_sheet(p_id) loop
    k := k + 1; got := null; note := null;
    pick := null; mknew := false;
    select nullif(e ->> 'got', '')::numeric, nullif(btrim(coalesce(e ->> 'note', '')), ''), nullif(e ->> 'item_id', '')::bigint, coalesce((e ->> 'new')::boolean, false)
      into got, note, pick, mknew
      from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) e where e ->> 'n' = s.n limit 1;
    if got is null then raise exception 'RC: חסרה כמות לשורה: %', left(s.descr, 60); end if;
    if got < 0 or got > 100000 then raise exception 'RC: כמות לא תקינה בשורה: %', left(s.descr, 60); end if;
    if s.doc_qty is null or abs(got - s.doc_qty) > 0.001 or note is not null then
      diff := diff + 1;
      if diff <= 4 then
        said := said || case when said = '' then '' else '; ' end || left(s.descr, 50) || ': נספרו ' || trim(to_char(got, 'FM999,990.##'), '.')
          || case when s.doc_qty is null then ' (במסמך הכמות לא ברורה)' when abs(got - s.doc_qty) > 0.001 then ', במסמך ' || trim(to_char(s.doc_qty, 'FM999,990.##'), '.') else '' end
          || case when note is not null then ' (' || left(note, 60) || ')' else '' end;
      end if;
    end if;
    -- the item: what the person tapped, else what the code says for certain, else a new card only when the person said so.
    -- A line is never blocked here; a move without an item is reported by the daily check.
    it := null; auto := public.crm_item_for_line_sys(r.supplier_id, s.sku);
    if pick is not null then select coalesce(i.same_as, i.id) into it from crm_items i where i.id = pick; end if;
    if it is null then it := auto; end if;
    if it is null and mknew then
      -- the new card carries the supplier's code; when that code is already another supplier's card (another product),
      -- the supplier's name is added so the two never share a card
      c := nullif(btrim(s.sku), '');
      if c is null then c := r.rc_no || '-' || s.n;
      elsif exists (select 1 from crm_items i where i.code = c and i.supplier_id is distinct from r.supplier_id) then
        c := c || ' · ' || left(coalesce(nullif(btrim(r.supplier_name), ''), r.rc_no), 24);
      end if;
      select coalesce(i.same_as, i.id) into it from crm_items i where i.code = c;
      if it is null then
        insert into crm_items (code, name, unit, supplier_id, src, created_by) values (c, left(s.descr, 200), s.unit, r.supplier_id, 'staff', who) returning id into it;
      end if;
    end if;
    -- remembered for this supplier's code; without a known supplier nothing is remembered (a code alone is not an identity)
    if it is not null and it is distinct from auto and r.supplier_id is not null and nullif(btrim(s.sku), '') is not null then
      insert into crm_item_alias (supplier_id, code, item_id, created_by) values (r.supplier_id, btrim(s.sku), it, who)
        on conflict (coalesce(supplier_id, '00000000-0000-0000-0000-000000000000'::uuid), code_norm) do update set item_id = excluded.item_id, created_by = excluded.created_by, created_at = now();
    end if;
    cnt := cnt || jsonb_build_object('n', s.n, 'sku', s.sku, 'desc', s.descr, 'unit', s.unit, 'doc_qty', s.doc_qty, 'got', got, 'note', note, 'item_id', it);
  end loop;
  if k = 0 then raise exception 'RC: אין שורות לספור במסמך הזה'; end if;

  -- what came in: an earlier count of the same document is voided, never deleted
  update crm_stock_moves set void_at = now(), void_by = who where receipt_id = p_id and void_at is null;
  insert into crm_stock_moves ("by", by_name, kind, receipt_id, line_no, po_id, deal_id, supplier_id, sku, descr, qty, unit, dest, customer_name, note, item_id)
  select who, nm, 'in', p_id, e.ord, r.po_id, po.deal_id, r.supplier_id, e.l ->> 'sku', e.l ->> 'desc', (e.l ->> 'got')::numeric, e.l ->> 'unit', dest,
         nullif(btrim(coalesce(po.customer_name, '')), ''), e.l ->> 'note', nullif(e.l ->> 'item_id', '')::bigint
  from jsonb_array_elements(cnt) with ordinality e(l, ord) where (e.l ->> 'got')::numeric > 0;
  get diagnostics moved = row_count;

  -- a difference is the office's to close with the supplier: one task, replaced on a new count
  if r.count_task_id is not null then
    update crm_tasks set done_at = now(), done_by = 'ספירה חוזרת' where id = r.count_task_id and done_at is null;
  end if;
  if diff > 0 then
    insert into crm_tasks (tail9, text, due, "by") values (null,
      'ספירת סחורה ' || r.rc_no || ' מ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || ': ' || said || case when diff > 4 then ' ועוד ' || (diff - 4) || ' שורות' else '' end
      || '. לברר מול הספק: השלמה או זיכוי. הפרטים ב-CRM > קבלת סחורה.', now(), 'קבלת סחורה') returning id into v_task;
  end if;
  update crm_receipts set count = cnt, counted_at = now(), counted_by = coalesce(nm, who), count_state = case when diff > 0 then 'diff' else 'match' end,
    count_task_id = v_task, updated_at = now() where id = p_id;
  insert into crm_audit (who, action, detail) values (who, 'receipt_count', jsonb_build_object('id', p_id, 'lines', k, 'diff', diff, 'dest', dest));
  return jsonb_build_object('id', p_id, 'state', case when diff > 0 then 'diff' else 'match' end, 'diff', diff, 'lines', k, 'moved', moved, 'dest', dest,
    'customer', nullif(btrim(coalesce(po.customer_name, '')), ''));
end $$;
revoke all on function public.crm_receipt_count(bigint, jsonb) from public, anon;
grant execute on function public.crm_receipt_count(bigint, jsonb) to authenticated;

-- the loops. Only documents photographed from the day this went live: older ones are not asked for a count.
create or replace function public.crm_receipt_count_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security invoker set search_path to 'public' as $$
  select 'rc_count'::text, 'סחורה ← ספירה', 'rccount:' || r.id, r.rc_no || ' · ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || ': הסחורה הגיעה ועוד לא נספרה',
         r.doc_total, coalesce(r.by_name, 'משרד'), r.created_at, r.created_at + interval '24 hours', r.created_at + interval '24 hours' < now(), null::text, 'receive'
  from crm_receipts r
  where r.counted_at is null and r.created_at >= timestamptz '2026-11-30 00:00+02' and public.crm_receipt_needs_count(r.id)
  union all
  select 'rc_diff', 'ספירה ← תעודת משלוח', 'rcdiff:' || r.id,
         r.rc_no || ' · ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || ': הספירה שונה מתעודת המשלוח, לסגור מול הספק',
         null::numeric, 'משרד', r.counted_at, r.counted_at + interval '72 hours', r.counted_at + interval '72 hours' < now(), null::text, 'receive'
  from crm_receipts r
  where r.count_state = 'diff' and r.doc_type = 'delivery_note' and r.dup_of is null
    and exists (select 1 from crm_tasks t where t.id = r.count_task_id and t.done_at is null)
  union all
  -- paying only for what was counted: invoiced units of an order line against the units a person counted for that line
  select 'inv_count', 'חשבונית ספק ← ספירה', 'invcount:' || o.id || ':' || x.i,
         o.po_no || ' · ' || coalesce(o.supplier_name, 'ספק') || ' · שורה ' || x.i || ' ' || left(coalesce(o.lines -> (x.i - 1) ->> 'desc', ''), 60)
           || ': חויבנו על ' || trim(to_char(x.inv, 'FM999,990.##'), '.') || ', נספרו ' || trim(to_char(x.cnt, 'FM999,990.##'), '.'),
         round((x.inv - x.cnt) * coalesce(nullif(o.lines -> (x.i - 1) ->> 'price', '')::numeric, 0), 2), 'משרד', x.at, x.at, true, o.customer_tail9, 'receive'
  from crm_po o cross join lateral (
    select i.i, i.inv, c.cnt, greatest(i.at, c.at) at
    from (select l.i, sum(l.got) inv, max(r.created_at) at
          from crm_receipts r cross join lateral jsonb_to_recordset(coalesce(r.result -> 'lines', '[]'::jsonb)) as l(i int, got numeric)
          where r.po_id = o.id and r.dup_of is null and r.status in ('ok', 'gap', 'check') and r.result ->> 'basis' = 'order' and r.doc_type in ('tax_invoice', 'invoice_receipt')
          group by l.i) i
    join (select substring(c.n from 2)::int i, sum(c.got) cnt, max(r.counted_at) at
          from crm_receipts r cross join lateral jsonb_to_recordset(coalesce(r.count, '[]'::jsonb)) as c(n text, got numeric)
          where r.po_id = o.id and r.dup_of is null and r.counted_at is not null and r.result ->> 'basis' = 'order' and c.n like 'L%'
          group by 1) c on c.i = i.i
    where i.inv > c.cnt + 0.001) x
  where o.cancelled_at is null
  union all
  -- every move of goods is tied to an item (Aviv 2.12.2026, crm_items_in.sql). The count screen does not let an arrived line
  -- through without a product, so a row here means an old cached page or a load that failed: counting again closes it.
  select 'rc_item', 'סחורה ← מוצר', 'rcitem:' || r.id,
         r.rc_no || ' · ' || coalesce(r.supplier_name, 'ספק לא מזוהה') || ': ' || case when m.n = 1 then 'שורה אחת נכנסה' else m.n || ' שורות נכנסו' end
           || ' בלי מוצר מזוהה. לפתוח "לספור שוב" ולבחור את המוצר',
         null::numeric, coalesce(r.counted_by, 'משרד'), r.counted_at, r.counted_at + interval '24 hours', r.counted_at + interval '24 hours' < now(), null::text, 'receive'
  from crm_receipts r
  join lateral (select count(*) n from crm_stock_moves s where s.receipt_id = r.id and s.void_at is null and s.item_id is null) m on m.n > 0
  where r.counted_at is not null
$$;
revoke all on function public.crm_receipt_count_loops() from public, anon;
grant execute on function public.crm_receipt_count_loops() to authenticated, service_role;

-- join the open loops
do $$
declare src text := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
begin
  if position('crm_receipt_count_loops' in src) = 0 then
    execute replace(src, 'union all select c.* from public.crm_cross_checks() c',
      'union all select k.* from public.crm_receipt_count_loops() k' || E'\n    ' || 'union all select c.* from public.crm_cross_checks() c');
  end if;
end $$;

-- the daily picture: an uncounted delivery belongs with suppliers and goods (the two differences fall under "does not agree")
create or replace function public.crm_status_group(k text) returns text language sql immutable as $$
  select case
    when k in ('receipt', 'credit', 'proof', 'deal_invoice', 'doc_send') or k like 'chq%' then 'money'
    when k in ('po_ack', 'po_cancel', 'po_goods', 'po_invoice', 'supinv', 'rc_count') then 'buy'
    when k like 'dlv%' then 'dlv'
    else 'check' end
$$;
