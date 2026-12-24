-- "הזמנתי": a supplier order that was closed outside the system (phone, WhatsApp, at the supplier) gets recorded.
-- Aviv 17.12.2026: Moshe closes with suppliers on WhatsApp and forgets to record; Shir and Eilat order in other ways too;
-- "רק חשוב שהם יגידו למערכת באיזושהי צורה. שהם הזמינו. מה הזמינו. בכמה כסף. שהכל יהיה מסודר מקטים מסודרים תהיה עקשן על זה";
-- "must not miss a single purchase order"; every order must be known to everyone.
--
-- Two steps, both from the chat ("תשאלו את קלוד") or from a staff member's own Claude:
--   1. The moment someone says they ordered, a line is kept in crm_po_drafts with what is still missing. It is visible to all
--      staff and stays in that person's open loops until the order is recorded in full (or they say it was a mistake).
--   2. With a supplier, real price-list items, quantities and prices, the person confirms ONE card and the order is written
--      to crm_po like every other purchase order (origin 'told', status 'confirmed': the supplier already agreed), so the
--      existing "order -> goods arrived" loop and the receiving screen work for it unchanged.
-- Nothing here sends anything to a supplier. No free-text items: every line is an sp_prices row. No DROP, no DELETE.

alter table public.crm_po add column if not exists placed_on date;     -- when it was closed with the supplier (told orders)
alter table public.crm_po add column if not exists promised_on date;   -- when the supplier said the goods come

create table if not exists public.crm_po_drafts (
  id bigserial primary key,
  email text not null,
  by_name text,
  supplier_name text,
  said text,                                  -- what the person said, short
  missing text[] not null default '{}',       -- what is still needed, in Hebrew, for the reminder
  state text not null default 'open' check (state in ('open', 'done', 'dropped')),
  po_id bigint,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists crm_po_drafts_open on public.crm_po_drafts (state, created_at desc);
alter table public.crm_po_drafts enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_po_drafts' and policyname = 'crm_po_drafts_read') then
    create policy crm_po_drafts_read on public.crm_po_drafts for select using (crm_me() is not null);
  end if;
end $$;
grant select on public.crm_po_drafts to authenticated;

-- Step 1 (server side, from the chat function): keep or refresh the open line for this person and supplier.
create or replace function public.crm_po_draft_note_sys(p_email text, p_supplier text, p_said text, p_missing text[]) returns bigint
language plpgsql security definer set search_path to 'public' as $$
declare v_id bigint; v_name text; sup text := nullif(left(btrim(coalesce(p_supplier, '')), 80), '');
begin
  select name into v_name from crm_staff where active and lower(email) = lower(p_email);
  if v_name is null then return null; end if;
  select id into v_id from crm_po_drafts
   where state = 'open' and email = lower(p_email) and created_at > now() - interval '3 days'
     and coalesce(supplier_name, '') = coalesce(sup, coalesce(supplier_name, ''))
   order by created_at desc limit 1;
  if v_id is null then
    insert into crm_po_drafts (email, by_name, supplier_name, said, missing)
    values (lower(p_email), v_name, sup, nullif(left(btrim(coalesce(p_said, '')), 300), ''), coalesce(p_missing, '{}'))
    returning id into v_id;
  else
    update crm_po_drafts set supplier_name = coalesce(sup, supplier_name), said = coalesce(nullif(left(btrim(coalesce(p_said, '')), 300), ''), said),
           missing = coalesce(p_missing, '{}'), updated_at = now() where id = v_id;
  end if;
  return v_id;
end $$;
revoke all on function public.crm_po_draft_note_sys(text, text, text, text[]) from public, anon, authenticated;
grant execute on function public.crm_po_draft_note_sys(text, text, text, text[]) to service_role;

-- "It was a mistake / I did not order": the person closes their own line. A reason is kept in said.
create or replace function public.crm_po_draft_drop_sys(p_email text, p_id bigint, p_why text) returns boolean
language plpgsql security definer set search_path to 'public' as $$
begin
  update crm_po_drafts set state = 'dropped', said = left(coalesce(said, '') || ' · נסגר: ' || coalesce(nullif(btrim(p_why), ''), 'לא הוזמן'), 400), updated_at = now()
   where id = p_id and state = 'open' and email = lower(p_email);
  return found;
end $$;
revoke all on function public.crm_po_draft_drop_sys(text, bigint, text) from public, anon, authenticated;
grant execute on function public.crm_po_draft_drop_sys(text, bigint, text) to service_role;

-- Step 2: write the order. p = { supplier_id, lines: [{price_id, qty, price?, lid?}], deal_id?, customer: {name, tail9} | {stock: true},
--   placed_on?, promised_on?, note?, draft_id? }. Prices are our cost before VAT per unit; a line with no price takes the price list.
create or replace function public.crm_po_told_core(p_email text, p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
#variable_conflict use_variable
declare
  v_name text; sup record; l jsonb; r record; lines jsonb := '[]'::jsonb; total numeric := 0; n int := 0;
  qty numeric; price numeric; v_id bigint; v_no text; deal_id bigint; deal_no text; deal_tail text; deal_cust text; deal_status text; stock boolean := coalesce((p -> 'customer' ->> 'stock')::boolean, false);
  cust text := nullif(left(btrim(coalesce(p -> 'customer' ->> 'name', '')), 80), ''); placed date; promised date; ls jsonb; today date := (now() at time zone 'Asia/Jerusalem')::date;
begin
  select name into v_name from crm_staff where active and lower(email) = lower(p_email);
  if v_name is null then return jsonb_build_object('ok', false, 'error', 'לא מורשה'); end if;
  select id, name, active into sup from sp_suppliers where id::text = p ->> 'supplier_id';
  if sup.id is null then return jsonb_build_object('ok', false, 'error', 'הספק לא נמצא'); end if;
  if jsonb_typeof(p -> 'lines') <> 'array' or jsonb_array_length(p -> 'lines') = 0 or jsonb_array_length(p -> 'lines') > 60 then
    return jsonb_build_object('ok', false, 'error', 'צריך בין שורה אחת ל-60 שורות');
  end if;
  if (p ->> 'deal_id') is not null then
    select d.id, d.deal_no, d.customer_name, d.customer_tail9, d.status into deal_id, deal_no, deal_cust, deal_tail, deal_status from crm_deals d where d.id = (p ->> 'deal_id')::bigint;
    if deal_id is null or deal_status = 'cancelled' then return jsonb_build_object('ok', false, 'error', 'הזמנת הלקוח לא נמצאה'); end if;
    cust := coalesce(cust, nullif(btrim(deal_cust), ''));
  end if;
  if cust is null and not stock then return jsonb_build_object('ok', false, 'error', 'צריך לקוח להזמנה, או לסמן שהיא למלאי'); end if;
  begin
    placed := coalesce((p ->> 'placed_on')::date, today); promised := (p ->> 'promised_on')::date;
  exception when others then return jsonb_build_object('ok', false, 'error', 'תאריך לא תקין'); end;
  if placed > today or placed < today - 60 then return jsonb_build_object('ok', false, 'error', 'תאריך ההזמנה צריך להיות ב-60 הימים האחרונים'); end if;
  if promised is not null and (promised < placed or promised > today + 365) then return jsonb_build_object('ok', false, 'error', 'תאריך האספקה לא הגיוני'); end if;
  for l in select * from jsonb_array_elements(p -> 'lines') loop
    begin qty := (l ->> 'qty')::numeric; price := (l ->> 'price')::numeric;
    exception when others then return jsonb_build_object('ok', false, 'error', 'כמות או מחיר לא תקינים'); end;
    select s.id, s.supplier_id, s.supplier_code, s.description, s.size, s.unit, s.status,
           round(case when s.vat_included then s.price / 1.18 else s.price end, 2) net
      into r from sp_prices s where s.id = (l ->> 'price_id')::bigint;
    if r.id is null or r.supplier_id <> sup.id then return jsonb_build_object('ok', false, 'error', 'פריט שלא שייך למחירון של הספק הזה'); end if;
    if coalesce(btrim(r.supplier_code), '') = '' then return jsonb_build_object('ok', false, 'error', 'לפריט "' || left(r.description, 40) || '" אין מק"ט במחירון. קודם להשלים מק"ט'); end if;
    if deal_id is not null and l ->> 'lid' is not null and exists (select 1 from crm_deals d, jsonb_array_elements(d.lines) g
         where d.id = deal_id and g ->> 'lid' = l ->> 'lid' and g ->> 'po_no' is not null) then
      return jsonb_build_object('ok', false, 'error', 'השורה הזו כבר הוזמנה מהספק');
    end if;
    if qty is null or qty <= 0 or qty > 100000 then return jsonb_build_object('ok', false, 'error', 'כמות לא תקינה'); end if;
    price := coalesce(price, r.net);
    if price is null or price < 0 or price > 1000000 then return jsonb_build_object('ok', false, 'error', 'חסר מחיר ל"' || left(r.description, 40) || '"'); end if;
    lines := lines || jsonb_build_object('price_id', r.id, 'sku', r.supplier_code, 'desc', r.description, 'size', r.size, 'unit', r.unit,
      'qty', qty, 'price', price, 'total', round(qty * price, 2), 'list', r.net) || case when l ->> 'lid' is not null then jsonb_build_object('lid', l ->> 'lid') else '{}'::jsonb end;
    total := total + round(qty * price, 2); n := n + 1;
  end loop;
  insert into crm_po (supplier_id, supplier_name, to_email, lines, total_cost, note, status, "by", by_name, sent_at, confirmed_at, channel, origin,
                      deal_id, customer_name, customer_tail9, placed_on, promised_on, summary)
  values (sup.id, sup.name, null, lines, total, nullif(left(btrim(coalesce(p ->> 'note', '')), 500), ''), 'confirmed', lower(p_email), v_name,
          placed::timestamp at time zone 'Asia/Jerusalem', now(), 'outside', 'told',
          deal_id, case when stock then null else cust end, case when stock then null else nullif(right(regexp_replace(coalesce(p -> 'customer' ->> 'tail9', deal_tail, ''), '\D', '', 'g'), 9), '') end,
          placed, promised, 'נסגר מול הספק מחוץ למערכת ונרשם על ידי ' || v_name)
  returning id, po_no into v_id, v_no;
  if deal_id is not null then
    select coalesce(jsonb_agg(case when x.l ->> 'lid' is not null and x.l ->> 'po_no' is null
             and exists (select 1 from jsonb_array_elements(lines) g where g ->> 'lid' = x.l ->> 'lid')
             then x.l || jsonb_build_object('po_id', v_id, 'po_no', v_no) else x.l end order by x.i), '[]'::jsonb)
      into ls from crm_deals d, jsonb_array_elements(d.lines) with ordinality x(l, i) where d.id = deal_id;
    update crm_deals set lines = ls, status = case when status = 'open' then 'ordered' else status end, updated_at = now() where id = deal_id;
  end if;
  update crm_po_drafts set state = 'done', po_id = v_id, missing = '{}', updated_at = now()
   where state = 'open' and email = lower(p_email)
     and (id = nullif(p ->> 'draft_id', '')::bigint or (created_at > now() - interval '3 days' and (supplier_name is null or sup.name ilike '%' || supplier_name || '%' or supplier_name ilike '%' || sup.name || '%')));
  insert into crm_audit (who, action, detail) values (lower(p_email), 'po_told', jsonb_build_object('po', v_no, 'supplier', sup.name, 'lines', n, 'deal', deal_no));
  return jsonb_build_object('ok', true, 'po_id', v_id, 'po_no', v_no, 'total', total);
end $$;
revoke all on function public.crm_po_told_core(text, jsonb) from public, anon, authenticated;

-- the signed-in staff member: the press on אשר in the CRM chat, or the same confirm inside their own Claude (their own sign-in)
create or replace function public.crm_po_told(p jsonb) returns jsonb
language sql security definer set search_path to 'public' as $$
  select case when public.crm_me() is null then jsonb_build_object('ok', false, 'error', 'לא מורשה') else public.crm_po_told_core(public.crm_me(), p) end
$$;
revoke all on function public.crm_po_told(jsonb) from public, anon;
grant execute on function public.crm_po_told(jsonb) to authenticated;
-- Open loops. po_draft: someone said they ordered and the order is not recorded in full yet (stuck two hours later).
-- deal_nopo: a customer order has lines that need a supplier order and none exists three days after the order was opened.
create or replace function public.crm_po_told_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'po_draft'::text, 'הזמנתי מספק ← רישום', 'podraft:' || d.id,
         coalesce(d.by_name, '') || ' · הזמנה מ' || coalesce(d.supplier_name, 'ספק') || ' עוד לא רשומה' ||
           case when cardinality(d.missing) > 0 then '. חסר: ' || array_to_string(d.missing, ', ') else '' end,
         null::numeric, coalesce(d.by_name, 'משרד'), d.created_at, d.created_at + interval '2 hours', d.created_at < now() - interval '2 hours', null::text, null::text
  from crm_po_drafts d where d.state = 'open' and d.created_at > now() - interval '45 days'
  union all
  select 'deal_nopo', 'שורת לקוח ← הזמנה מספק', 'dealnopo:' || d.id,
         d.deal_no || ' · ' || coalesce(d.customer_name, 'לקוח') || ' · ' || x.n || case when x.n = 1 then ' פריט שעוד לא הוזמן מהספק' else ' פריטים שעוד לא הוזמנו מהספק' end,
         null::numeric, coalesce(nullif(d.by_name, ''), 'משרד'), d.created_at, d.created_at + interval '3 days', d.created_at < now() - interval '3 days',
         d.customer_tail9, 'order.html?d=' || d.id
  from crm_deals d
  join lateral (select count(*) n from jsonb_array_elements(case when jsonb_typeof(d.lines) = 'array' then d.lines else '[]'::jsonb end) l
                where not coalesce((l ->> 'stock')::boolean, false) and l ->> 'po_no' is null and l ->> 'so' is null
                  and not coalesce((l ->> 'free')::boolean, false) and not coalesce((l ->> 'est')::boolean, false)
                  and l ->> 'supplier_id' is not null and l ->> 'price_id' is not null and coalesce((l ->> 'qty')::numeric, 0) > 0) x on x.n > 0
  where d.status in ('open', 'ordered') and d.created_at > now() - interval '90 days'
    and exists (select 1 from crm_takings t where t.deal_id = d.id and t.cancelled_at is null and not (t.method = 'card_link' and t.paid_at is null))
$$;
revoke all on function public.crm_po_told_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select w.* from public.crm_wh_count_loops() w';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_po_told_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops has no count loops yet: apply crm_warehouse.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select t.* from public.crm_po_told_loops() t');
  end if;
end $do$;

-- "What happened today" for every staff member's Claude: new customer orders, supplier orders, deliveries done, deals closed.
-- No payments and no bank. One line each.
create or replace function public.crm_today_feed_sys(p_day date default null) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  with d as (select coalesce(p_day, (now() at time zone 'Asia/Jerusalem')::date) as dd),
  ev as (
    select x.created_at as ts, 'הזמנת לקוח חדשה' as what, x.deal_no || ' · ' || coalesce(x.customer_name, 'לקוח') || coalesce(' · ' || nullif(x.by_name, ''), '') as line
      from crm_deals x, d where (x.created_at at time zone 'Asia/Jerusalem')::date = d.dd and x.status <> 'cancelled'
    union all
    select x.created_at, case when x.origin = 'told' then 'הזמנה מספק (נסגרה בטלפון ונרשמה)' else 'הזמנה מספק' end,
           x.po_no || ' · ' || coalesce(x.supplier_name, 'ספק') || ' · ' || jsonb_array_length(x.lines) || ' שורות' ||
           coalesce(' · עבור ' || nullif(x.customer_name, ''), ' · למלאי') || coalesce(' · ' || nullif(x.by_name, ''), '')
      from crm_po x, d where (x.created_at at time zone 'Asia/Jerusalem')::date = d.dd and x.status <> 'cancelled'
    union all
    select x.done_at, case x.kind when 'install' then 'התקנה בוצעה' else 'סחורה נמסרה ללקוח' end,
           coalesce((select y.deal_no || ' · ' || coalesce(y.customer_name, 'לקוח') from crm_deals y where y.id = x.deal_id), 'הזמנה')
      from crm_deliveries x, d where x.done_at is not null and (x.done_at at time zone 'Asia/Jerusalem')::date = d.dd
    union all
    select x.created_at, 'אמרו שהזמינו, עוד לא רשום', coalesce(x.by_name, '') || ' · ' || coalesce(x.supplier_name, 'ספק') ||
           case when cardinality(x.missing) > 0 then ' · חסר: ' || array_to_string(x.missing, ', ') else '' end
      from crm_po_drafts x, d where x.state = 'open' and (x.created_at at time zone 'Asia/Jerusalem')::date = d.dd
  )
  select jsonb_build_object('day', (select dd from d),
    'events', coalesce((select jsonb_agg(jsonb_build_object('at', to_char(ev.ts at time zone 'Asia/Jerusalem', 'HH24:MI'), 'what', ev.what, 'line', ev.line) order by ev.ts) from ev), '[]'::jsonb))
$$;
revoke all on function public.crm_today_feed_sys(date) from public, anon, authenticated;
grant execute on function public.crm_today_feed_sys(date) to service_role;
