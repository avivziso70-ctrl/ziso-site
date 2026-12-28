-- No goods leave without a document (Aviv 17.12.2026: no goods may leave without an invoice, and what leaves must match
-- exactly what the customer took). Prevention by the system, never a score for a person.
--   * A till row where the customer took goods keeps an open loop until a goods document is known for it: a tax invoice,
--     an invoice-receipt or a delivery note. A plain receipt closes the money loop only, not this one.
--   * A warehouse "out" photo that is tied to no open order and has no document opens a task at once (crm_snaps.sql) and
--     stays an open loop until a document number is written on it.
--   * What was taken (item cards on the till row, the item of the out move) is compared with the lines of the document.
--     A difference is a question for the office, nothing is corrected by itself.
-- The document number is filled by itself when the document shows up in the Priority data (January 2027) or in the
-- SUMIT documents (from February 2027); a person can also write it (crm_goods_doc_set). No DROP, no DELETE.

alter table public.crm_takings add column if not exists goods_items jsonb;      -- [{item_id, code, name, qty}] picked from item cards
alter table public.crm_takings add column if not exists goods_doc text;
alter table public.crm_takings add column if not exists goods_doc_at timestamptz;
alter table public.crm_takings add column if not exists goods_doc_by text;
alter table public.crm_stock_moves add column if not exists doc_no text;
alter table public.crm_stock_moves add column if not exists doc_at timestamptz;
alter table public.crm_stock_moves add column if not exists doc_by text;

-- a document that can cover goods leaving: known to the Priority data or issued (not a draft) in SUMIT
create or replace function public.crm_goods_doc_known(p_doc text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select p_doc is not null and (
    exists (select 1 from priority_doc_lines l where l.doc = p_doc and l.doc_type in ('invoice', 'invoice_receipt', 'delivery'))
    or exists (select 1 from priority_invoices i where i.doc = p_doc)
    or exists (select 1 from acc_sales_docs s where s.sumit_document_number::text = p_doc and not coalesce(s.is_draft, false)))
$$;
revoke all on function public.crm_goods_doc_known(text) from public, anon, authenticated;

-- the task that was opened for a loop is done once the loop closed
create or replace function public.crm_goods_out_done(p_ref text) returns void
language sql security definer set search_path to 'public' as $$
  update crm_tasks t set done_at = now(), done_by = 'auto: יש מסמך'
  where t.done_at is null and t.id in (select a.task_id from crm_loop_alerts a where a.kind = 'goods_out_doc' and a.ref = p_ref)
$$;
revoke all on function public.crm_goods_out_done(text) from public, anon, authenticated;

-- hourly: the receipt of the till row is itself an invoice-receipt, or an invoice of the same customer, same amount, 0-5 days later
create or replace function public.crm_goods_doc_autofill() returns integer
language plpgsql security definer set search_path to 'public' as $$
declare n integer := 0; t record; d text;
begin
  for t in select * from crm_takings where goods_taken and cancelled_at is null and goods_doc is null order by at loop
    d := null;
    if t.doc_no is not null and crm_goods_doc_known(t.doc_no) then d := t.doc_no; end if;
    if d is null then
      select i.doc into d
      from priority_invoices i left join priority_customers c on c.cust_no = i.cust_no
      where i.amount = t.amount
        and i.date between (t.at at time zone 'Asia/Jerusalem')::date and (t.at at time zone 'Asia/Jerusalem')::date + 5
        and not exists (select 1 from crm_takings x where x.goods_doc = i.doc)
        and ((t.tail9 is not null and c.tail9 = t.tail9)
             or (length(trim(coalesce(t.payer_name, ''))) >= 2 and i.cust_name ilike '%' || trim(t.payer_name) || '%'))
      order by i.date limit 1;
    end if;
    if d is not null then
      update crm_takings set goods_doc = d, goods_doc_at = now(), goods_doc_by = 'auto' where id = t.id;
      perform crm_goods_out_done('goodsout:t' || t.id);
      n := n + 1;
    end if;
  end loop;
  return n;
end $$;
revoke all on function public.crm_goods_doc_autofill() from public, anon, authenticated;

-- a person writes the document number on a till row ('taking') or on a warehouse out move ('move')
create or replace function public.crm_goods_doc_set(p_what text, p_id bigint, p_doc text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare me text := lower(crm_me()); d text := upper(regexp_replace(coalesce(p_doc, ''), '\s', '', 'g'));
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if d !~ '^[A-Z0-9-]{4,20}$' then return jsonb_build_object('ok', false, 'error', 'מספר מסמך לא תקין'); end if;
  if p_what = 'taking' then
    update crm_takings set goods_doc = d, goods_doc_at = now(), goods_doc_by = me where id = p_id and goods_taken and cancelled_at is null;
    if not found then return jsonb_build_object('ok', false, 'error', 'הרישום לא נמצא'); end if;
    perform crm_goods_out_done('goodsout:t' || p_id);
  elsif p_what = 'move' then
    update crm_stock_moves set doc_no = d, doc_at = now(), doc_by = me where id = p_id and kind = 'out' and void_at is null;
    if not found then return jsonb_build_object('ok', false, 'error', 'התנועה לא נמצאה'); end if;
    perform crm_goods_out_done('goodsout:m' || p_id);
  else
    return jsonb_build_object('ok', false, 'error', 'לא נשמר');
  end if;
  insert into crm_audit (who, action, detail) values (me, 'goods_doc_set', jsonb_build_object('what', p_what, 'id', p_id, 'doc', d));
  return jsonb_build_object('ok', true, 'known', crm_goods_doc_known(d));
end $$;
revoke all on function public.crm_goods_doc_set(text, bigint, text) from public, anon;
grant execute on function public.crm_goods_doc_set(text, bigint, text) to authenticated;

-- the loops. goods_out_doc: goods left and no document. goods_out_match: the document does not say what left.
create or replace function public.crm_goods_out_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  with docsku as (select l.doc, crm_code_norm(l.sku) code, sum(l.qty) qty from priority_doc_lines l where l.doc_type in ('invoice', 'invoice_receipt', 'delivery') group by 1, 2),
  known as (select distinct code from docsku),
  took as (   -- every item that left with a document number on it
    select 'goodsout:t' || t.id ref, t.goods_doc doc, crm_code_norm(x.i ->> 'code') code, coalesce(x.i ->> 'name', x.i ->> 'code') nm, coalesce(nullif(x.i ->> 'qty', '')::numeric, 1) qty,
           t.goods_doc_at at, t.tail9, coalesce(nullif(trim(t.payer_name), ''), 'לקוח') who, 'kupa' link
    from crm_takings t, jsonb_array_elements(case when jsonb_typeof(t.goods_items) = 'array' then t.goods_items else '[]'::jsonb end) x(i)
    where t.goods_taken and t.cancelled_at is null and t.goods_doc is not null and x.i ->> 'code' is not null
    union all
    select 'goodsout:m' || m.id, m.doc_no, crm_code_norm(m.sku), m.descr, m.qty, m.doc_at, null, coalesce(nullif(trim(m.customer_name), ''), 'צילום מחסן'), null
    from crm_stock_moves m where m.kind = 'out' and m.dest = 'customer' and m.void_at is null and m.doc_no is not null and m.sku is not null)
  select 'goods_out_doc'::text, 'סחורה יצאה ← מסמך', 'goodsout:t' || t.id,
         'סחורה יצאה בלי מסמך: ' || coalesce(nullif(trim(t.payer_name), ''), 'לקוח') || ' לקח ' || left(coalesce(t.goods, 'סחורה'), 60), t.amount::numeric, 'משרד',
         t.at, t.at + interval '4 hours', t.at + interval '4 hours' < now(), t.tail9, 'kupa'
  from crm_takings t
  where t.goods_taken and t.cancelled_at is null and t.goods_doc is null and (t.method <> 'card_link' or t.paid_at is not null or t.closed_at is not null)
  union all
  select 'goods_out_doc', 'סחורה יצאה ← מסמך', 'goodsout:m' || m.id,
         'סחורה יצאה בלי מסמך: ' || left(m.descr, 60) || ' × ' || trim(to_char(m.qty, 'FM999990.##'), '.'), null, 'משרד',
         m.at, m.at, true, null, null
  from crm_stock_moves m
  where m.kind = 'out' and m.dest = 'customer' and m.void_at is null and m.deal_id is null and m.doc_no is null and m.at >= timestamptz '2026-12-17 00:00:00+02'
  union all
  -- the number that was written is not in the documents a day and a half later (the Priority data arrives twice a day)
  select 'goods_out_match', 'מסמך ← מה שיצא', d.ref || ':nodoc', 'מסמך ' || d.doc || ' (' || d.who || ') לא נמצא ברשימת המסמכים. לבדוק את המספר', null, 'משרד',
         d.at, d.at + interval '36 hours', d.at + interval '36 hours' < now(), d.tail9, d.link
  from (select 'goodsout:t' || t.id ref, t.goods_doc doc, coalesce(nullif(trim(t.payer_name), ''), 'לקוח') who, t.goods_doc_at at, t.tail9, 'kupa' link
        from crm_takings t where t.goods_taken and t.cancelled_at is null and t.goods_doc is not null and coalesce(t.goods_doc_by, '') <> 'auto'
        union all
        select 'goodsout:m' || m.id, m.doc_no, 'צילום מחסן', m.doc_at, null, null
        from crm_stock_moves m where m.kind = 'out' and m.void_at is null and m.doc_no is not null) d
  where not crm_goods_doc_known(d.doc)
  union all
  -- an item that left is missing from the document, or in a smaller quantity (only items the documents know by this code)
  select 'goods_out_match', 'מסמך ← מה שיצא', k.ref || ':' || k.code,
         'מסמך ' || k.doc || ' (' || k.who || '): יצא ' || left(k.nm, 50) || ' × ' || trim(to_char(k.qty, 'FM999990.##'), '.') || ', במסמך '
           || coalesce(trim(to_char(s.qty, 'FM999990.##'), '.'), 'לא מופיע'), null, 'משרד',
         k.at, k.at, true, k.tail9, k.link
  from took k left join docsku s on s.doc = k.doc and s.code = k.code
  where k.code in (select code from known) and exists (select 1 from docsku z where z.doc = k.doc) and coalesce(s.qty, 0) < k.qty
$$;
revoke all on function public.crm_goods_out_loops() from public, anon, authenticated;

-- join the general list of open loops (crm_loops.sql) without retyping it: add one line to the function as it is now
do $do$
declare def text; anchor text := 'union all select c.* from public.crm_cross_checks() c';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_goods_out_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops changed: add crm_goods_out_loops by hand'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select g.* from public.crm_goods_out_loops() g');
  end if;
end $do$;

select cron.schedule('crm-goods-out', '20 * * * *', 'select public.crm_goods_doc_autofill()');
