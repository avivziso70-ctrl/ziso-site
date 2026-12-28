-- One rule for goods that leave on an order (Aviv 17.12.2026: no goods leave without an invoice, and what leaves must match
-- what was bought; 22.12.2026, after an outside review: per ORDER LINE). Allowed out on a line = invoiced on that line
-- minus what already left on it. More left than was invoiced = a goods_out_match row, the same kind the document
-- comparison already uses, so nothing that reads the open loops has to change.
--
--   * The line's key is its "lid" in crm_deals.lines (8 characters, on every line, unique inside a deal, kept through
--     edits). Outside the deal it is written '<deal_no>:<lid>' (line_key). The screens send it on every invoice line that
--     comes from an order (sumit-docs keeps it as sent), and on what was taken (crm_takings.goods_items, crm_stock_moves.lid).
--   * Released on a line = delivered_qty on the line, less what physically came back on it (a return whose goods were
--     received). delivered_qty is the one number the order page, the till, the CRM chat, the staff connector and a
--     finished delivery all write. A credit invoice is NOT a return: it lowers what was invoiced, and the goods count as
--     out until someone records that they came back.
--   * The till, the chat and the connector never write delivered_qty themselves: crm_taking_mark_out does it in one locked
--     update, once per till row, so two screens can never overwrite each other's quantity.
--   * Invoiced on a line, from 1.2.2027 (SUMIT issues final documents): the books' function acc_invoiced_by_line(deal_no),
--     by line_key. It is read only while acc_settings.sumit_live_issuing is 'on' and that function exists; before that
--     every SUMIT document is a draft.
--   * Invoiced until then (January 2027, Priority is the legal system): Priority's invoice lines have no line key, only
--     the order number, the item code and the description. So a line that came from a Priority order is compared
--     cumulatively per order and item: everything invoiced on that order for that item, against everything that left on it.
--     When the order holds the same item code on lines with DIFFERENT descriptions (two shades, or the general item code),
--     each description is compared by itself: an invoice for one shade never covers goods that left on the other, and an
--     invoice line whose description fits none of them covers none of them.
--     Known limit: two lines with the same code and the very same description cannot be told apart in Priority's data.
--   * Goods taken outside any order have no line; they stay on the comparison with their own document (crm_goods_out.sql).
-- A warehouse "out" photo keeps its line too, as evidence; it is not counted as released a second time.
-- Prevention by the system, never a score for a person. No DROP, no DELETE.

alter table public.crm_stock_moves add column if not exists lid text;   -- the order line the goods left on, when known

-- True from the day SUMIT issues final documents AND the books give the invoiced quantity per line key.
create or replace function public.crm_sumit_lines_live() returns boolean
language sql stable security definer set search_path to 'public' as $$
  select coalesce((select s.value from acc_settings s where s.key = 'sumit_live_issuing'), 'off') = 'on'
     and to_regprocedure('public.acc_invoiced_by_line(text)') is not null
$$;
revoke all on function public.crm_sumit_lines_live() from public, anon;
grant execute on function public.crm_sumit_lines_live() to authenticated, service_role;

-- Invoiced per line key, from the books (SUMIT, final documents only). Empty until then.
-- The books' columns are read by name, so a change of their order does not break this.
create or replace function public.crm_invoiced_by_line(p_deal_no text) returns table (line_key text, invoiced numeric)
language plpgsql stable security definer set search_path to 'public' as $function$
begin
  if p_deal_no is null or not public.crm_sumit_lines_live() then return; end if;
  return query execute $q$
    select y.k, sum(y.q) from (
      select (to_jsonb(x) ->> 'line_key')::text k,
             coalesce(nullif(to_jsonb(x) ->> 'invoiced', '')::numeric, nullif(to_jsonb(x) ->> 'invoiced_qty', '')::numeric, nullif(to_jsonb(x) ->> 'qty', '')::numeric, 0) q
      from public.acc_invoiced_by_line($1) x) y where y.k is not null group by 1 $q$ using p_deal_no;
end $function$;
revoke all on function public.crm_invoiced_by_line(text) from public, anon, authenticated;

-- Every line of a deal: ordered, released, and invoiced from both sources.
--   delivered = delivered_qty on the line; returned = what physically came back on it; released = delivered - returned
--   inv_line = invoiced on this very line (SUMIT, by line key; 0 until SUMIT is final)
--   inv_grp  = invoiced in Priority on the line's group, all its invoices less its credits (shared by the lines of grp)
--   grp      = what the comparison runs on: '<order>:<item>' for a line of a Priority order; '<order>:<item>:<first line of
--              that description>' when the order has that item under several descriptions; else the line itself
--   basis    = 'priority' | 'sumit' | null (nothing to compare with yet: an order of our own in January; its document
--              is checked by its number, as before)
create or replace function public.crm_deal_lines_out_sys(p_deal bigint default null) returns table (
  deal_id bigint, deal_no text, customer text, tail9 text, at timestamptz, lid text, descr text, grp text, qty numeric, released numeric,
  inv_line numeric, inv_grp numeric, basis text, delivered numeric, returned numeric)
language sql stable security definer set search_path to 'public' as $$
  with live as (select public.crm_sumit_lines_live() v),
  l0 as (
    select d.id deal_id, d.deal_no, coalesce(nullif(btrim(d.customer_name), ''), 'לקוח') customer, d.customer_tail9 tail9, d.updated_at at,
           l.j ->> 'lid' lid, btrim(coalesce(l.j ->> 'desc', '') || ' ' || coalesce(l.j ->> 'size', '')) descr,
           lower(btrim(regexp_replace(coalesce(l.j ->> 'desc', ''), '\s+', ' ', 'g'))) dk,
           nullif(l.j ->> 'so', '') so, crm_code_norm(coalesce(nullif(l.j ->> 'sku', ''), l.j ->> 'item')) code,
           case when (l.j ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$' then (l.j ->> 'qty')::numeric else 0 end qty,
           case when (l.j ->> 'delivered_qty') ~ '^[0-9]+(\.[0-9]+)?$' then (l.j ->> 'delivered_qty')::numeric else 0 end delivered
    from crm_deals d, jsonb_array_elements(case when jsonb_typeof(d.lines) = 'array' then d.lines else '[]'::jsonb end) l(j)
    where d.cancelled_at is null and l.j ->> 'lid' is not null and l.j ->> 'cancelled_at' is null
      and (p_deal is not null and d.id = p_deal or p_deal is null and d.updated_at > now() - interval '180 days')),
  -- goods that physically came back on a line: a return whose goods were received (never one that only has a credit)
  rt as (
    select r.deal_id, x.j ->> 'lid' lid, sum((x.j ->> 'qty')::numeric) q
    from crm_returns r, jsonb_array_elements(case when jsonb_typeof(r.lines) = 'array' then r.lines else '[]'::jsonb end) x(j)
    where r.cancelled_at is null and r.goods_at is not null and r.goods_to <> 'none' and r.deal_id is not null
      and x.j ->> 'lid' is not null and (x.j ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$'
    group by 1, 2),
  ln as (
    select a.*, coalesce((select rt.q from rt where rt.deal_id = a.deal_id and rt.lid = a.lid), 0) returned,
           a.so is not null and nullif(a.code, '') is not null pri,
           min(a.dk) over (partition by a.deal_id, a.so, a.code) <> max(a.dk) over (partition by a.deal_id, a.so, a.code) split,
           min(a.lid) over (partition by a.deal_id, a.so, a.code, a.dk) lid1
    from l0 a),
  su as (select x.deal_no, i.line_key, i.invoiced from (select distinct ln.deal_no from ln, live where live.v) x, lateral crm_invoiced_by_line(x.deal_no) i),
  -- Priority: per order and item; where the order has that item under several descriptions, per description (dk not null)
  pr as (
    select g.so, g.code, g.dk, greatest(coalesce(sum(case when p.doc_type in ('invoice', 'invoice_receipt') then abs(p.qty)
                                                          when p.doc_type in ('credit_invoice', 'credit_invoice_receipt') then -abs(p.qty) end), 0), 0) qty
    from (select distinct ln.so, ln.code, case when ln.split then ln.dk end dk from ln where ln.pri) g
    left join priority_doc_lines p on p.order_no = g.so and crm_code_norm(p.sku) = g.code
      and (g.dk is null or lower(btrim(regexp_replace(coalesce(p.item, ''), '\s+', ' ', 'g'))) = g.dk)
    group by 1, 2, 3)
  select ln.deal_id, ln.deal_no, ln.customer, ln.tail9, ln.at, ln.lid, ln.descr,
         case when not ln.pri then ln.lid when ln.split then ln.so || ':' || ln.code || ':' || ln.lid1 else ln.so || ':' || ln.code end,
         ln.qty, greatest(ln.delivered - ln.returned, 0),
         coalesce((select su.invoiced from su where su.deal_no = ln.deal_no and su.line_key = ln.deal_no || ':' || ln.lid), 0),
         case when ln.pri then coalesce((select pr.qty from pr where pr.so = ln.so and pr.code = ln.code
                                           and pr.dk is not distinct from case when ln.split then ln.dk end), 0) else 0 end,
         case when ln.pri then 'priority' when (select v from live) then 'sumit' end,
         ln.delivered, ln.returned
  from ln
$$;
revoke all on function public.crm_deal_lines_out_sys(bigint) from public, anon, authenticated;
grant execute on function public.crm_deal_lines_out_sys(bigint) to service_role;

-- Staff: one deal, line by line, with how much may still leave now (never more than what is left on the order).
-- can_release is null where there is nothing to compare with yet.
create or replace function public.crm_deal_release(p_deal bigint) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $function$
begin
  if public.crm_me() is null and coalesce(auth.role(), '') <> 'service_role' then raise exception 'not allowed' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object('lid', x.lid, 'line_key', x.deal_no || ':' || x.lid, 'desc', x.descr, 'qty', x.qty, 'released', x.released,
             'delivered', x.delivered, 'returned', x.returned, 'invoiced', x.inv, 'basis', x.basis,
             'can_release', case when x.basis is null then null else greatest(least(x.qty - x.released, x.inv - x.rel_grp), 0) end))
    from (select o.*, sum(o.released) over (partition by o.grp) rel_grp,
                 sum(o.inv_line) over (partition by o.grp) + max(o.inv_grp) over (partition by o.grp) inv
          from public.crm_deal_lines_out_sys(p_deal) o) x), '[]'::jsonb);
end $function$;
revoke all on function public.crm_deal_release(bigint) from public, anon;
grant execute on function public.crm_deal_release(bigint) to authenticated, service_role;

-- What was taken on a till row is written on the order's lines HERE, in one locked update and once per row.
-- The till, the chat and the connector call this after the row is saved; none of them reads the lines and writes them
-- back (two screens doing that at the same moment lose one of the quantities). The lines come from the row itself
-- (goods_items entries that carry a lid); p_marks is read only for a row saved without them (a card made before the line
-- key was kept on the row). Runs with the caller's own rights: whoever may edit an order today, nobody else.
alter table public.crm_takings add column if not exists marked_at timestamptz;   -- when its goods were written on the order's lines
-- What the row said left and could NOT be written on a line (the line is not on the order any more, a quantity that is
-- not a number): kept here as it was said, and open for a person until closed with a word on what was done.
alter table public.crm_takings add column if not exists mark_miss jsonb;
alter table public.crm_takings add column if not exists mark_miss_done_at timestamptz;
alter table public.crm_takings add column if not exists mark_miss_done_by text;
alter table public.crm_takings add column if not exists mark_miss_note text;

create or replace function public.crm_taking_mark_out(p_taking bigint, p_marks jsonb default null) returns jsonb
language plpgsql set search_path to 'public' as $function$
declare t crm_takings; v_lines jsonb; src jsonb; new_lines jsonb; hit int; miss jsonb; over jsonb; ts timestamptz := now();
begin
  if public.crm_me() is null and coalesce(auth.role(), '') <> 'service_role' then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into t from crm_takings where id = p_taking for update;
  if t.id is null then return jsonb_build_object('ok', false, 'why', 'no_row'); end if;
  if t.marked_at is not null then return jsonb_build_object('ok', true, 'already', true); end if;   -- once per row, whoever asks again
  if t.deal_id is null or not coalesce(t.goods_taken, false) or t.cancelled_at is not null then return jsonb_build_object('ok', false, 'why', 'no_goods'); end if;
  src := case when jsonb_typeof(t.goods_items) = 'array' and exists (select 1 from jsonb_array_elements(t.goods_items) g where g ->> 'lid' is not null)
              then t.goods_items when jsonb_typeof(p_marks) = 'array' then p_marks end;
  if src is null then return jsonb_build_object('ok', false, 'why', 'no_lines'); end if;
  select d.lines into v_lines from crm_deals d where d.id = t.deal_id for update;
  if v_lines is null or jsonb_typeof(v_lines) <> 'array' then return jsonb_build_object('ok', false, 'why', 'no_deal'); end if;
  -- every entry that names a line must land on a line. One that cannot (no such line on the order now, a quantity that is
  -- not a positive number) is never dropped quietly: it is kept on the row, as it was said, with the reason.
  select jsonb_agg(g || jsonb_build_object('why', case when (g ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$' and (g ->> 'qty')::numeric > 0 then 'no_line' else 'bad_qty' end))
    into miss
    from jsonb_array_elements(src) g
   where g ->> 'lid' is not null
     and (not ((g ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$' and (g ->> 'qty')::numeric > 0)
          or not exists (select 1 from jsonb_array_elements(v_lines) l where l ->> 'lid' = g ->> 'lid'));
  with m as (
    select g ->> 'lid' lid, sum((g ->> 'qty')::numeric) q from jsonb_array_elements(src) g
    where g ->> 'lid' is not null and (g ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$' and (g ->> 'qty')::numeric > 0 group by 1),
  l as (
    select x.j, x.ord, m.q,
           case when (x.j ->> 'delivered_qty') ~ '^[0-9]+(\.[0-9]+)?$' then (x.j ->> 'delivered_qty')::numeric else 0 end was,
           case when (x.j ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$' then (x.j ->> 'qty')::numeric else 0 end qty
    from jsonb_array_elements(v_lines) with ordinality x(j, ord) left join m on m.lid = x.j ->> 'lid')
  select jsonb_agg(case when l.q is null then l.j
                        else l.j || jsonb_build_object('delivered_qty', l.was + l.q)
                             || case when l.was + l.q >= l.qty then jsonb_build_object('delivered_at', ts) else '{}'::jsonb end end order by l.ord),
         count(l.q),
         -- more left than the line holds: written as it was said (what left, left), and told to the caller; the open
         -- item for it comes from the line itself (crm_mark_loops), until the order or the quantity is put right
         jsonb_agg(jsonb_build_object('lid', l.j ->> 'lid', 'desc', l.j ->> 'desc', 'qty', l.qty, 'out', l.was + l.q)) filter (where l.q is not null and l.was + l.q > l.qty)
    into new_lines, hit, over from l;
  if coalesce(hit, 0) = 0 then
    update crm_takings set mark_miss = miss where id = t.id and miss is not null;   -- nothing could be written: the row says why, and stays open
    return jsonb_build_object('ok', false, 'why', 'no_match', 'missed', coalesce(jsonb_array_length(miss), 0));
  end if;
  update crm_deals set lines = new_lines, updated_at = ts where id = t.deal_id;
  update crm_takings set marked_at = ts, mark_miss = miss where id = t.id;
  return jsonb_build_object('ok', true, 'lines', hit, 'missed', coalesce(jsonb_array_length(miss), 0), 'over', coalesce(over, '[]'::jsonb));
end $function$;
revoke all on function public.crm_taking_mark_out(bigint, jsonb) from public, anon;
grant execute on function public.crm_taking_mark_out(bigint, jsonb) to authenticated, service_role;

-- A person looked at what could not be written on a line and says what was done about it. The entries stay on the row.
create or replace function public.crm_taking_miss_close(p_taking bigint, p_note text) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); t crm_takings; note text := left(btrim(coalesce(p_note, '')), 300);
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  select * into t from crm_takings where id = p_taking for update;
  if t.id is null or t.mark_miss is null then return jsonb_build_object('ok', false, 'error', 'אין מה לסגור ברישום הזה'); end if;
  if t.mark_miss_done_at is not null then return jsonb_build_object('ok', true, 'already', true); end if;
  if length(note) < 3 then return jsonb_build_object('ok', false, 'error', 'לכתוב בכמה מילים מה נעשה'); end if;
  update crm_takings set mark_miss_done_at = now(), mark_miss_done_by = me, mark_miss_note = note where id = t.id;
  insert into crm_audit (who, action, tail9, detail) values (me, 'mark_miss_close', t.tail9, jsonb_build_object('taking_id', t.id, 'deal_id', t.deal_id, 'miss', t.mark_miss, 'note', note));
  return jsonb_build_object('ok', true);
end $function$;
revoke all on function public.crm_taking_miss_close(bigint, text) from public, anon;
grant execute on function public.crm_taking_miss_close(bigint, text) to authenticated;

-- Three open items that never close by themselves:
--   1. goods a till row said left that could not be written on an order line, until a person closes it with a word;
--   2. a till row with goods of an order whose lines were never written (the write failed after the payment was saved, and
--      nobody tries it again alone; a person can, from the order page), for rows from 22.12.2026 10:00, when the lines
--      began to be written here;
--   3. a line with more out than it holds, until the order or the quantity is put right.
create or replace function public.crm_mark_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'goods_out_match'::text, 'קופה ← שורת הזמנה', 'goodsout:t' || t.id || ':miss',
         'הזמנה ' || d.deal_no || ' (' || coalesce(d.customer_name, t.payer_name) || '): נרשם בקופה שיצא '
           || (select string_agg(left(coalesce(g ->> 'desc', g ->> 'name', 'פריט'), 40) || ' × ' || coalesce(g ->> 'qty', '?'), ', ') from jsonb_array_elements(case when jsonb_typeof(t.mark_miss) = 'array' then t.mark_miss else '[]'::jsonb end) g)
           || ', וזה לא נכתב על שורה בהזמנה. לבדוק מה יצא ולעדכן את ההזמנה',
         null::numeric, 'משרד', t.at, t.at + interval '4 hours', t.at + interval '4 hours' < now(), t.tail9, 'order.html?d=' || t.deal_id
  from public.crm_takings t join public.crm_deals d on d.id = t.deal_id
  where t.mark_miss is not null and jsonb_typeof(t.mark_miss) = 'array' and jsonb_array_length(t.mark_miss) > 0
    and t.mark_miss_done_at is null and t.cancelled_at is null
  union all
  select 'goods_out_match', 'קופה ← שורת הזמנה', 'goodsout:t' || t.id || ':unmarked',
         'הזמנה ' || d.deal_no || ' (' || coalesce(d.customer_name, t.payer_name) || '): נרשם בקופה שיצאה סחורה (' || left(coalesce(t.goods, ''), 60) || '), ולא נכתב על שורות ההזמנה. לעדכן "נמסר" בהזמנה',
         null::numeric, 'משרד', t.at, t.at + interval '4 hours', t.at + interval '4 hours' < now(), t.tail9, 'order.html?d=' || t.deal_id
  from public.crm_takings t join public.crm_deals d on d.id = t.deal_id
  where t.marked_at is null and t.mark_miss is null and t.cancelled_at is null and coalesce(t.goods_taken, false)
    and t.at >= timestamptz '2026-12-22 10:00+02' and t.at < now() - interval '10 minutes'
    and exists (select 1 from jsonb_array_elements(case when jsonb_typeof(t.goods_items) = 'array' then t.goods_items else '[]'::jsonb end) g where g ->> 'lid' is not null)
  union all
  select 'goods_out_match', 'הזמנה ← מה שיצא', 'goodsout:d' || d.id || ':' || (l.j ->> 'lid') || ':over',
         'הזמנה ' || d.deal_no || ' (' || coalesce(d.customer_name, '') || '): ב' || left(coalesce(l.j ->> 'desc', 'שורה'), 50) || ' רשום שיצאו '
           || rtrim(to_char((l.j ->> 'delivered_qty')::numeric, 'FM999990.##'), '.') || ' מתוך ' || rtrim(to_char((l.j ->> 'qty')::numeric, 'FM999990.##'), '.')
           || '. לתקן את הכמות בהזמנה או את מה שנרשם שיצא',
         null::numeric, 'משרד', d.updated_at, d.updated_at + interval '4 hours', d.updated_at + interval '4 hours' < now(), d.customer_tail9, 'order.html?d=' || d.id
  from public.crm_deals d, jsonb_array_elements(case when jsonb_typeof(d.lines) = 'array' then d.lines else '[]'::jsonb end) l(j)
  where d.cancelled_at is null and l.j ->> 'lid' is not null
    and (l.j ->> 'delivered_qty') ~ '^[0-9]+(\.[0-9]+)?$' and (l.j ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$'
    and (l.j ->> 'delivered_qty')::numeric > (l.j ->> 'qty')::numeric + 0.001
$$;
revoke all on function public.crm_mark_loops() from public, anon, authenticated;

-- What this database can do, for the screens: each one asks once when it starts and stays on its old path when the
-- answer is missing (the page was published before the database was updated).
create or replace function public.crm_caps() returns jsonb
language sql stable set search_path to 'public' as $$
  -- Use catalog lookups that return NULL on a missing object, not casts that raise on an old database.
  with cols as (
    select attrelid, array_agg(attname::text) as names
      from pg_catalog.pg_attribute
     where attrelid in (to_regclass('public.crm_deals'), to_regclass('public.crm_takings'), to_regclass('public.crm_stock_moves'))
       and attnum > 0 and not attisdropped
     group by attrelid
  ), deps as (
    select
      coalesce((select names @> array['id','lines','updated_at'] from cols where attrelid = to_regclass('public.crm_deals')), false)
        and exists (select 1 from pg_catalog.pg_attribute where attrelid = to_regclass('public.crm_deals')
                     and attname = 'updated_at' and attnum > 0 and not attisdropped and attnotnull) as save_ok,
      coalesce((select names @> array['id','deal_id','goods_taken','goods_items','cancelled_at','marked_at']
                  from cols where attrelid = to_regclass('public.crm_takings')), false) as mark_cols,
      coalesce((select names @> array['mark_miss'] from cols where attrelid = to_regclass('public.crm_takings')), false) as miss_col,
      coalesce((select names @> array['mark_miss','mark_miss_done_at','mark_miss_done_by','mark_miss_note']
                  from cols where attrelid = to_regclass('public.crm_takings')), false) as miss_cols,
      to_regprocedure('public.crm_taking_mark_out(bigint,jsonb)') is not null as mark_rpc,
      -- v1 and v2 have the same signature; only v2 writes mark_miss. Do not advertise v1 if that write would fail.
      coalesce((select position('mark_miss' in prosrc) > 0 from pg_catalog.pg_proc
                 where oid = to_regprocedure('public.crm_taking_mark_out(bigint,jsonb)')), false) as mark_v2,
      coalesce((select names @> array['lid'] from cols where attrelid = to_regclass('public.crm_stock_moves')), false)
        and to_regprocedure('public.crm_deal_release(bigint)') is not null
        and to_regprocedure('public.crm_deal_lines_out_sys(bigint)') is not null
        and to_regprocedure('public.crm_sumit_lines_live()') is not null
        and to_regprocedure('public.crm_invoiced_by_line(text)') is not null
        and to_regprocedure('public.crm_line_release_loops()') is not null
        and coalesce((select position('public.crm_line_release_loops()' in prosrc) > 0 from pg_catalog.pg_proc
                       where oid = to_regprocedure('public.crm_open_loops()')), false) as release_ok,
      to_regclass('public.crm_journal') is not null
        and to_regprocedure('public.crm_deal_history(bigint,text,integer)') is not null
        and to_regprocedure('public.crm_journal_feed(bigint,integer,text,text,date)') is not null
        and to_regprocedure('public.crm_journal_show(jsonb)') is not null
        and exists (select 1 from pg_catalog.pg_trigger where tgrelid = to_regclass('public.crm_deals')
                     and tgname = 'crm_journal_trg' and tgfoid = to_regprocedure('public.crm_journal_row()') and tgenabled in ('O','A'))
        and (to_regclass('public.crm_takings') is null
          or exists (select 1 from pg_catalog.pg_trigger where tgrelid = to_regclass('public.crm_takings')
                      and tgname = 'crm_journal_trg' and tgfoid = to_regprocedure('public.crm_journal_row()') and tgenabled in ('O','A'))) as journal_ok
  )
  select jsonb_build_object(
    'mark_out', case when not (save_ok and mark_cols and mark_rpc) or (mark_v2 and not miss_col) then 0
                     when mark_v2 and miss_cols and to_regprocedure('public.crm_taking_miss_close(bigint,text)') is not null then 2
                     else 1 end,
    'line_release', case when release_ok then 2 else 0 end,
    'safe_save', case when save_ok then 1 else 0 end,
    'journal', case when journal_ok then 1 else 0 end)
  from deps
$$;
revoke all on function public.crm_caps() from public, anon;
grant execute on function public.crm_caps() to authenticated, service_role;

-- The loop: more left on a line (or on a Priority order and item) than was invoiced on it. The Priority data arrives twice
-- a day and a document may be issued a little after the goods, so the row is open at once and stuck after a day and a half.
create or replace function public.crm_line_release_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'goods_out_match'::text, 'מסמך ← מה שיצא', 'goodsout:d' || g.deal_id || ':' || g.grp,
         'הזמנה ' || g.deal_no || ' (' || g.customer || '): יצא ' || left(g.descr, 50) || ' × ' || rtrim(to_char(g.released, 'FM999990.##'), '.')
           || ', בחשבוניות ' || case when g.invoiced > 0 then rtrim(to_char(g.invoiced, 'FM999990.##'), '.') else 'לא מופיע' end,
         null::numeric, 'משרד', g.at, g.at + interval '36 hours', g.at + interval '36 hours' < now(), g.tail9, 'order.html?d=' || g.deal_id
  from (select o.deal_id, o.deal_no, o.customer, o.tail9, o.grp, max(o.at) at, min(o.descr) descr, sum(o.released) released,
               sum(o.inv_line) + max(o.inv_grp) invoiced
        from public.crm_deal_lines_out_sys(null) o where o.basis is not null group by 1, 2, 3, 4, 5) g
  where g.released > g.invoiced + 0.001
$$;
revoke all on function public.crm_line_release_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select g.* from public.crm_goods_out_loops() g'; mark text := 'returning id into v_move;';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_line_release_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops has no goods-out loops yet: apply crm_goods_out.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select lr.* from public.crm_line_release_loops() lr');
  end if;
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_mark_loops' in def) = 0 then
    execute replace(def, anchor, anchor || E'\n    union all select ml.* from public.crm_mark_loops() ml');
  end if;
  -- a warehouse "out" photo that was tied to an order keeps the line it was tied to (the n of the hit is D<deal>.<line number>)
  if to_regprocedure('public.crm_snap_confirm_sys(bigint,bigint,numeric,text,text,text)') is not null then
    def := pg_get_functiondef('public.crm_snap_confirm_sys(bigint,bigint,numeric,text,text,text)'::regprocedure);
    if position('set lid =' in def) = 0 and (length(def) - length(replace(def, mark, ''))) / length(mark) = 1 then
      execute replace(def, mark, mark || E'\n  if s.dir = ''out'' and v_deal is not null then\n    update crm_stock_moves set lid = (select l.j ->> ''lid'' from crm_deals d, jsonb_array_elements(d.lines) with ordinality l(j, ord)\n                                      where d.id = v_deal and ''D'' || d.id || ''.'' || l.ord = v_hit ->> ''n'') where id = v_move;\n  end if;');
    end if;
  end if;
end $do$;
