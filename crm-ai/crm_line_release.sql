-- One rule for goods that leave on an order (Aviv 17.12.2026: no goods leave without an invoice, and what leaves must match
-- what was bought; 22.12.2026, after an outside review: per ORDER LINE). Allowed out on a line = invoiced on that line
-- minus what already left on it. More left than was invoiced = a goods_out_match row, the same kind the document
-- comparison already uses, so nothing that reads the open loops has to change.
--
--   * The line's key is its "lid" in crm_deals.lines (8 characters, on every line, unique inside a deal, kept through
--     edits). Outside the deal it is written '<deal_no>:<lid>' (line_key). The screens send it on every invoice line that
--     comes from an order (sumit-docs keeps it as sent), and on what was taken (crm_takings.goods_items, crm_stock_moves.lid).
--   * Released on a line = delivered_qty on the line: the one number the order page, the till, the CRM chat, the staff
--     connector and a finished delivery all write.
--   * Invoiced on a line, from 1.2.2027 (SUMIT issues final documents): the books' function acc_invoiced_by_line(deal_no),
--     by line_key. It is read only while acc_settings.sumit_live_issuing is 'on' and that function exists; before that
--     every SUMIT document is a draft.
--   * Invoiced until then (January 2027, Priority is the legal system): Priority's invoice lines have no line key, only
--     the order number and the item. So a line that came from a Priority order is compared cumulatively per order and
--     item: everything invoiced on that order for that item, against everything that left on it.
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
--   inv_line = invoiced on this very line (SUMIT, by line key; 0 until SUMIT is final)
--   inv_grp  = invoiced on the line's Priority order and item, all its invoices less its credits (shared by the lines of grp)
--   grp      = what the comparison runs on: '<order>:<item>' for a line of a Priority order, else the line itself
--   basis    = 'priority' | 'sumit' | null (nothing to compare with yet: an order of our own in January; its document
--              is checked by its number, as before)
create or replace function public.crm_deal_lines_out_sys(p_deal bigint default null) returns table (
  deal_id bigint, deal_no text, customer text, tail9 text, at timestamptz, lid text, descr text, grp text, qty numeric, released numeric,
  inv_line numeric, inv_grp numeric, basis text)
language sql stable security definer set search_path to 'public' as $$
  with live as (select public.crm_sumit_lines_live() v),
  ln as (
    select d.id deal_id, d.deal_no, coalesce(nullif(btrim(d.customer_name), ''), 'לקוח') customer, d.customer_tail9 tail9, d.updated_at at,
           l.j ->> 'lid' lid, btrim(coalesce(l.j ->> 'desc', '') || ' ' || coalesce(l.j ->> 'size', '')) descr,
           nullif(l.j ->> 'so', '') so, crm_code_norm(coalesce(nullif(l.j ->> 'sku', ''), l.j ->> 'item')) code,
           case when (l.j ->> 'qty') ~ '^[0-9]+(\.[0-9]+)?$' then (l.j ->> 'qty')::numeric else 0 end qty,
           case when (l.j ->> 'delivered_qty') ~ '^[0-9]+(\.[0-9]+)?$' then (l.j ->> 'delivered_qty')::numeric else 0 end released
    from crm_deals d, jsonb_array_elements(case when jsonb_typeof(d.lines) = 'array' then d.lines else '[]'::jsonb end) l(j)
    where d.cancelled_at is null and l.j ->> 'lid' is not null and l.j ->> 'cancelled_at' is null
      and (p_deal is not null and d.id = p_deal or p_deal is null and d.updated_at > now() - interval '180 days')),
  su as (select x.deal_no, i.line_key, i.invoiced from (select distinct ln.deal_no from ln, live where live.v) x, lateral crm_invoiced_by_line(x.deal_no) i),
  pr as (
    select g.so, g.code, greatest(coalesce(sum(case when p.doc_type in ('invoice', 'invoice_receipt') then abs(p.qty)
                                                    when p.doc_type in ('credit_invoice', 'credit_invoice_receipt') then -abs(p.qty) end), 0), 0) qty
    from (select distinct ln.so, ln.code from ln where ln.so is not null and nullif(ln.code, '') is not null) g
    left join priority_doc_lines p on p.order_no = g.so and crm_code_norm(p.sku) = g.code
    group by 1, 2)
  select ln.deal_id, ln.deal_no, ln.customer, ln.tail9, ln.at, ln.lid, ln.descr,
         case when ln.so is not null and nullif(ln.code, '') is not null then ln.so || ':' || ln.code else ln.lid end,
         ln.qty, ln.released,
         coalesce((select su.invoiced from su where su.deal_no = ln.deal_no and su.line_key = ln.deal_no || ':' || ln.lid), 0),
         case when ln.so is not null and nullif(ln.code, '') is not null then coalesce((select pr.qty from pr where pr.so = ln.so and pr.code = ln.code), 0) else 0 end,
         case when ln.so is not null and nullif(ln.code, '') is not null then 'priority' when (select v from live) then 'sumit' end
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
             'invoiced', x.inv, 'basis', x.basis,
             'can_release', case when x.basis is null then null else greatest(least(x.qty - x.released, x.inv - x.rel_grp), 0) end))
    from (select o.*, sum(o.released) over (partition by o.grp) rel_grp,
                 sum(o.inv_line) over (partition by o.grp) + max(o.inv_grp) over (partition by o.grp) inv
          from public.crm_deal_lines_out_sys(p_deal) o) x), '[]'::jsonb);
end $function$;
revoke all on function public.crm_deal_release(bigint) from public, anon;
grant execute on function public.crm_deal_release(bigint) to authenticated, service_role;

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
  -- a warehouse "out" photo that was tied to an order keeps the line it was tied to (the n of the hit is D<deal>.<line number>)
  if to_regprocedure('public.crm_snap_confirm_sys(bigint,bigint,numeric,text,text,text)') is not null then
    def := pg_get_functiondef('public.crm_snap_confirm_sys(bigint,bigint,numeric,text,text,text)'::regprocedure);
    if position('set lid =' in def) = 0 and (length(def) - length(replace(def, mark, ''))) / length(mark) = 1 then
      execute replace(def, mark, mark || E'\n  if s.dir = ''out'' and v_deal is not null then\n    update crm_stock_moves set lid = (select l.j ->> ''lid'' from crm_deals d, jsonb_array_elements(d.lines) with ordinality l(j, ord)\n                                      where d.id = v_deal and ''D'' || d.id || ''.'' || l.ord = v_hit ->> ''n'') where id = v_move;\n  end if;');
    end if;
  end if;
end $do$;
