-- The CRM side of the legal stock movement book (20.12.2026).
-- Aviv 20.12.2026: the legal book lives in SUMIT from 1.2.2027, strict rule: every item whose unit cost is 350 or more.
-- The CRM stays the working tool. Aviv, same day: "תייצר אצלך תור תנועות יומי, ותבצע בסאמית פעם ביום": the moves wait here
-- and go to SUMIT once a day, one document per batch (a supplier's goods of one day, the day's goods out, the day's fixes).
-- The books thread owns SUMIT (sumit-docs): it reads crm_stock_book_feed, creates the documents and writes back what it
-- did with crm_stock_book_mark_sys. Nothing here calls SUMIT, nothing is sent anywhere, Priority is never written.
--   key    'stock:<move id>' for a move, 'stock:<move id>:void' for the reversal of a move that a new count replaced.
--          Move ids are an identity column: never reused, rows never deleted.
--   cost   per unit before VAT, with its source: the supplier's document, the order's price, the price list (ILS only).
--          No cost = needs_cost; such a row is for the exceptions list, nobody guesses a cost.
-- Read only except the small "sent" record. No DROP, no DELETE.

create table if not exists public.crm_stock_book_conf (
  id int primary key check (id = 1),
  min_cost numeric not null default 350,
  live_from date not null default date '2027-02-01'
);
insert into public.crm_stock_book_conf (id) values (1) on conflict (id) do nothing;
alter table public.crm_stock_book_conf enable row level security;

create table if not exists public.crm_stock_book_sent (
  key text primary key,
  move_id bigint not null,
  batch text,
  state text not null check (state in ('draft', 'sent', 'skipped', 'failed')),
  sumit_doc_id text,
  sumit_doc_no text,
  note text,
  at timestamptz not null default now()
);
create index if not exists crm_stock_book_sent_move on public.crm_stock_book_sent (move_id);
alter table public.crm_stock_book_sent enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_stock_book_sent' and policyname = 'crm_stock_book_sent_read') then
    create policy crm_stock_book_sent_read on public.crm_stock_book_sent for select using (crm_me() is not null);
  end if;
end $$;
grant select on public.crm_stock_book_sent to authenticated;

-- the queue. p_from / p_to are days in Israel time (both optional).
create or replace function public.crm_stock_book_feed(p_from date default null, p_to date default null) returns table (
  key text, move_id bigint, batch text, ts timestamptz, dd date, dir text, qty numeric, unit text,
  item_id bigint, sku text, name text, unit_cost numeric, cost_src text, in_book boolean, needs_cost boolean,
  supplier_id uuid, supplier_name text, receipt_no text, supplier_doc_no text, po_no text, deal_no text, out_doc_no text,
  dest text, customer_name text, reason text, by_name text, voided boolean, sent_state text, sumit_doc_id text)
language sql stable security definer set search_path to 'public' as $$
  with mv as (
    select m.id, false as rev, m.at as ts, m.kind, m.qty, m.unit, m.item_id, m.sku, m.descr, m.supplier_id, m.receipt_id, m.po_id, m.deal_id,
           m.doc_no, m.dest, m.customer_name, m.note, m.by_name, m.void_at
      from crm_stock_moves m
    union all
    select m.id, true, m.void_at, m.kind, -m.qty, m.unit, m.item_id, m.sku, m.descr, m.supplier_id, m.receipt_id, m.po_id, m.deal_id,
           m.doc_no, m.dest, m.customer_name, m.note, coalesce(m.void_by, m.by_name), m.void_at
      from crm_stock_moves m where m.void_at is not null
  ), x as (
    select v.*, (v.ts at time zone 'Asia/Jerusalem')::date as dd, ci.id as c_item, coalesce(ci.code, v.sku) as c_sku, coalesce(ci.name, v.descr) as c_name,
           coalesce(v.supplier_id, ci.supplier_id) as c_sup,
           upper(regexp_replace(coalesce(v.sku, ci.code, ''), '\s', '', 'g')) as k_sku
      from mv v
      left join crm_items i on i.id = v.item_id
      left join crm_items ci on ci.id = coalesce(i.same_as, i.id)
  )
  select 'stock:' || x.id || case when x.rev then ':void' else '' end,
         x.id,
         x.kind || ':' || x.dd || case when x.kind = 'in' then ':' || coalesce(x.c_sup::text, '-') else '' end,
         x.ts, x.dd, x.kind, x.qty, x.unit, x.c_item, x.c_sku, x.c_name,
         c.cost, c.src, c.cost >= cf.min_cost, c.cost is null,
         x.c_sup, coalesce(sp.name, r.supplier_name), r.rc_no, r.doc_no, o.po_no, d.deal_no, x.doc_no,
         x.dest, x.customer_name,
         case when x.rev then 'ספירה חוזרת: התנועה בוטלה והוחלפה' when x.kind = 'fix' then nullif(btrim(coalesce(x.note, '')), '') end,
         x.by_name, x.void_at is not null, s.state, s.sumit_doc_id
  from x
  cross join (select min_cost from crm_stock_book_conf where id = 1) cf
  left join crm_receipts r on r.id = x.receipt_id
  left join crm_po o on o.id = x.po_id
  left join crm_deals d on d.id = x.deal_id
  left join sp_suppliers sp on sp.id = x.c_sup
  left join crm_stock_book_sent s on s.key = 'stock:' || x.id || case when x.rev then ':void' else '' end
  left join lateral (
    select q.cost, q.src from (
      select 1 as ord, round((l ->> 'doc_price')::numeric, 2) as cost, 'supplier_doc'::text as src
        from jsonb_array_elements(coalesce(r.result -> 'lines', '[]'::jsonb) || coalesce(r.result -> 'extras', '[]'::jsonb)) l
       where x.k_sku <> '' and jsonb_typeof(l -> 'doc_price') = 'number'
         and x.k_sku in (upper(regexp_replace(coalesce(l ->> 'sku', ''), '\s', '', 'g')), upper(regexp_replace(coalesce(l ->> 'doc_sku', ''), '\s', '', 'g')))
      union all
      select 2, round((l ->> 'price')::numeric, 2), 'po'
        from jsonb_array_elements(coalesce(o.lines, '[]'::jsonb)) l
       where x.k_sku <> '' and jsonb_typeof(l -> 'price') = 'number' and upper(regexp_replace(coalesce(l ->> 'sku', ''), '\s', '', 'g')) = x.k_sku
      union all
      select 3, round(case when p.vat_included then p.price / 1.18 else p.price end, 2), 'price_list'
        from sp_prices p
       where x.k_sku <> '' and p.supplier_id = x.c_sup and p.status = 'active' and p.price is not null and coalesce(p.currency, 'ILS') = 'ILS'
         and upper(regexp_replace(coalesce(p.supplier_code, ''), '\s', '', 'g')) = x.k_sku
    ) q where q.cost is not null and q.cost > 0 order by q.ord, q.cost desc limit 1
  ) c on true
  where (p_from is null or x.dd >= p_from) and (p_to is null or x.dd <= p_to)
  order by x.ts, x.id
$$;
revoke all on function public.crm_stock_book_feed(date, date) from public, anon, authenticated;
grant execute on function public.crm_stock_book_feed(date, date) to service_role;

-- the books side writes back what it did with each key (a repeat only updates the same row)
create or replace function public.crm_stock_book_mark_sys(p_keys text[], p_state text, p_batch text default null, p_doc_id text default null, p_doc_no text default null, p_note text default null)
returns int language plpgsql security definer set search_path to 'public' as $$
declare n int;
begin
  if p_state not in ('draft', 'sent', 'skipped', 'failed') then raise exception 'state'; end if;
  insert into crm_stock_book_sent (key, move_id, batch, state, sumit_doc_id, sumit_doc_no, note)
  select k, split_part(k, ':', 2)::bigint, p_batch, p_state, p_doc_id, p_doc_no, left(p_note, 300)
    from unnest(p_keys) k
   where k ~ '^stock:[0-9]+(:void)?$' and exists (select 1 from crm_stock_moves m where m.id = split_part(k, ':', 2)::bigint)
  on conflict (key) do update set state = excluded.state, batch = coalesce(excluded.batch, crm_stock_book_sent.batch),
     sumit_doc_id = coalesce(excluded.sumit_doc_id, crm_stock_book_sent.sumit_doc_id), sumit_doc_no = coalesce(excluded.sumit_doc_no, crm_stock_book_sent.sumit_doc_no),
     note = excluded.note, at = now()
   where crm_stock_book_sent.state <> 'sent';   -- a sent row is final: SUMIT documents are never deleted
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.crm_stock_book_mark_sys(text[], text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.crm_stock_book_mark_sys(text[], text, text, text, text, text) to service_role;

-- what the CRM says is on hand per item, for the daily compare against SUMIT's stock list
create or replace function public.crm_stock_book_balance() returns table (item_id bigint, sku text, name text, unit text, qty numeric, last_move timestamptz)
language sql stable security definer set search_path to 'public' as $$
  select ci.id, ci.code, ci.name, ci.unit, sum(case m.kind when 'out' then -m.qty else m.qty end), max(m.at)
  from crm_stock_moves m
  join crm_items i on i.id = m.item_id
  join crm_items ci on ci.id = coalesce(i.same_as, i.id)
  where m.void_at is null
  group by ci.id, ci.code, ci.name, ci.unit
$$;
revoke all on function public.crm_stock_book_balance() from public, anon, authenticated;
grant execute on function public.crm_stock_book_balance() to service_role;
