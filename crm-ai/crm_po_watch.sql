-- No supplier order is missed, from two more sides (Aviv 21.12.2026: "למה מחר. תבנה"; 17.12: "must not miss a single
-- purchase order"). Until now an order closed outside the system was known only when the person said "הזמנתי".
--   1. The business WhatsApp (the 050) is read: when our side closes an order with a supplier there, an open line
--      ("po_draft") is kept for the person in charge of purchasing, who says yes (and records it with "הזמנתי") or no.
--      Only chats with known supplier numbers on the business line. Personal phones are never read, and nothing is ever
--      sent to a supplier. Edge function crm-po-watch (crm-ai/powatch), every 20 minutes in working hours; it calls the
--      model only when a supplier chat has new messages.
--   2. sup_inv_nopo: a supplier's goods invoice (Priority, from 21.12.2026) with no purchase order recorded for that
--      supplier in the 60 days before it. One line per supplier, for the office. Service suppliers are left out by
--      sp_suppliers.no_goods.
-- No DROP, no DELETE.

alter table public.crm_po_drafts add column if not exists origin text not null default 'said';   -- said | wa | mail
alter table public.crm_po_drafts add column if not exists src_ref text;                          -- wa:<tail9>:<time> / mail:<id>
create unique index if not exists crm_po_drafts_src_ref on public.crm_po_drafts (src_ref) where src_ref is not null;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'crm_po_drafts_origin_check') then
    alter table public.crm_po_drafts add constraint crm_po_drafts_origin_check check (origin in ('said', 'wa', 'mail'));
  end if;
end $$;

alter table public.crm_ai_settings add column if not exists po_watch_on boolean not null default true;
alter table public.sp_suppliers add column if not exists no_goods boolean not null default false;   -- a service supplier: no purchase orders expected
update public.sp_suppliers set no_goods = true where priority_sup in ('300014', '200069', '300070') and not no_goods;   -- clearing, financing, air conditioning

-- who gets the line for an order seen on the business WhatsApp or in the business mailbox: the person in charge of purchasing
insert into public.crm_chase_kind (kind, email)
select 'po_watch', lower(s.email) from public.crm_staff s where s.active and s.name = 'משה'
on conflict (kind) do nothing;

-- how far each supplier chat was read
create table if not exists public.crm_po_watch_seen (
  tail9 text primary key check (tail9 ~ '^[0-9]{9}$'),
  last_ts timestamptz not null,
  updated_at timestamptz not null default now()
);
alter table public.crm_po_watch_seen enable row level security;   -- service role only

-- An order seen from outside (WhatsApp, mail) becomes an open line. Nothing is kept when the same source was already kept,
-- when the supplier already has an open line from the last 3 days, or when an order for that supplier was recorded in the
-- last 2 days (then it is most likely the same order).
create or replace function public.crm_po_draft_seen_sys(p_origin text, p_ref text, p_supplier text, p_said text) returns bigint
language plpgsql security definer set search_path to 'public' as $$
declare v_id bigint; v_email text; v_name text; sup text := nullif(left(btrim(coalesce(p_supplier, '')), 80), '');
  v_said text := nullif(left(btrim(coalesce(p_said, '')), 300), '');
begin
  if p_origin not in ('wa', 'mail') or sup is null or v_said is null or coalesce(btrim(p_ref), '') = '' then return null; end if;
  if exists (select 1 from crm_po_drafts where src_ref = p_ref) then return null; end if;
  if exists (select 1 from crm_po_drafts where state = 'open' and supplier_name = sup and created_at > now() - interval '3 days') then return null; end if;
  if exists (select 1 from crm_po o where o.supplier_name = sup and o.cancelled_at is null and o.created_at > now() - interval '2 days') then return null; end if;
  select lower(s.email), s.name into v_email, v_name
    from crm_chase_kind k join crm_staff s on lower(s.email) = lower(k.email) and s.active where k.kind = 'po_watch';
  if v_email is null then
    select lower(s.email), s.name into v_email, v_name from crm_staff s where s.active and s.role = 'owner' order by s.created_at limit 1;
  end if;
  if v_email is null then return null; end if;
  insert into crm_po_drafts (email, by_name, supplier_name, said, missing, origin, src_ref)
  values (v_email, v_name, sup, v_said,
          array[case p_origin when 'wa' then 'לאשר שבאמת הוזמן (נקרא מהוואטסאפ העסקי)' else 'לאשר שבאמת הוזמן (נקרא מהמייל העסקי)' end, 'פריטים מהמחירון, כמויות ומחיר'],
          p_origin, p_ref)
  returning id into v_id;
  insert into crm_audit (who, action, detail) values ('system', 'po_seen', jsonb_build_object('draft', v_id, 'origin', p_origin, 'supplier', sup, 'for', v_email));
  return v_id;
end $$;
revoke all on function public.crm_po_draft_seen_sys(text, text, text, text) from public, anon, authenticated;
grant execute on function public.crm_po_draft_seen_sys(text, text, text, text) to service_role;

-- sup_inv_nopo: one line per supplier whose goods invoices have no purchase order behind them.
create or replace function public.crm_sup_inv_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'sup_inv_nopo'::text, 'חשבונית ספק ← הזמנה מספק', 'supinv:' || x.sup,
         x.name || ': ' || case when x.n = 1 then 'חשבונית מ-' || to_char(x.d0, 'DD.MM') else x.n || ' חשבוניות מאז ' || to_char(x.d0, 'DD.MM') end ||
           ' בלי הזמנה רשומה. לרשום את ההזמנה שנסגרה מול הספק ("הזמנתי"), או לצלם את החשבונית ולשייך',
         x.amt, 'משרד'::text, (x.d0 + 1)::timestamp at time zone 'Asia/Jerusalem', (x.d0 + 4)::timestamp at time zone 'Asia/Jerusalem',
         (x.d0 + 4)::timestamp at time zone 'Asia/Jerusalem' < now(), null::text, 'prices'::text
  from (
    select a.sup, max(s.name) as name, count(*) as n, min(a.doc_date) as d0, sum(a.doc_amount) as amt
    from priority_supplier_aging a
    join sp_suppliers s on s.priority_sup = a.sup and s.active and not s.no_goods
    where a.type in ('חס', 'חסמ') and a.doc_amount > 0
      and a.doc_date >= date '2026-12-21' and a.doc_date > current_date - 90
      and not exists (select 1 from crm_po o where o.supplier_id::text = s.id::text and o.cancelled_at is null and o.status <> 'cancelled'
                        and coalesce(o.placed_on, (o.created_at at time zone 'Asia/Jerusalem')::date) between a.doc_date - 60 and a.doc_date + 7)
      and not exists (select 1 from crm_receipts r where r.supplier_id::text = s.id::text and r.po_id is not null and r.dup_of is null
                        and nullif(btrim(r.doc_no), '') is not null and btrim(r.doc_no) = btrim(coalesce(a.sup_doc, '')))
    group by a.sup
  ) x
$$;
revoke all on function public.crm_sup_inv_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select gi.* from public.crm_goods_in_loops() gi';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_sup_inv_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops has no goods-in loops yet: apply crm_goods_in.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select si.* from public.crm_sup_inv_loops() si');
  end if;
  def := pg_get_functiondef('public.crm_status_group(text)'::regprocedure);
  if position('sup_inv_nopo' in def) = 0 then
    if position('''po_late'',' in def) = 0 then raise exception 'crm_status_group: po_late not found'; end if;
    execute replace(def, '''po_late'',', '''po_late'', ''sup_inv_nopo'',');
  end if;
end $do$;

-- every 20 minutes in working hours (08:00-19:40 in winter), Sunday to Friday; the function itself does nothing when no supplier chat has news
select cron.schedule($j$crm-po-watch$j$, $c$*/20 6-17 * * 0-5$c$, $q$select net.http_post(url := $u$https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-po-watch$u$, headers := jsonb_build_object($h$content-type$h$, $h$application/json$h$, $h$x-hook-token$h$, (select hook_token from public.crm_push_keys where id = 1)), body := $b${}$b$::jsonb, timeout_milliseconds := 120000)$q$);
