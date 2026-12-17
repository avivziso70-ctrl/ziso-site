-- Warehouse photos (Aviv 10.12.2026): the warehouse worker photographs every item that comes in or goes out; the system
-- suggests the item, a person confirms with one tap, and the confirmed photo teaches the system that item's packaging.
-- Goods only, never people. The edge function crm-snap (crm-ai/snap/index.ts) stores the photo and asks the model; these
-- tables and rpcs keep the result. A confirmed photo writes one row in crm_stock_moves (in = to stock, out = to a customer).
-- Goods that leave with no open customer order open a task for the office.

create table if not exists public.crm_snaps (
  id bigserial primary key,
  dir text not null check (dir in ('in', 'out')),
  path text not null,                      -- bucket goods-receipts, snap/YYYY-MM/<uuid>.jpg (never changed)
  read jsonb,                              -- what the model read on the package (codes, brand, description)
  cands jsonb not null default '[]'::jsonb,-- the suggestions shown, best first
  status text not null default 'guessed' check (status in ('guessed', 'confirmed', 'unknown', 'failed')),
  item_id bigint references public.crm_items(id),
  qty numeric,
  move_id bigint,
  deal_id bigint,
  po_id bigint,
  task_id bigint,
  by text,
  by_name text,
  created_at timestamptz not null default now(),
  done_at timestamptz
);
create index if not exists crm_snaps_open on public.crm_snaps (created_at desc) where status in ('guessed', 'unknown');
alter table public.crm_snaps enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_snaps' and policyname = 'crm_snaps_staff') then
    create policy crm_snaps_staff on public.crm_snaps for select to authenticated using (public.crm_me() is not null);
  end if;
end $$;

-- Reference photos per item: every confirmed photo, so the next photo of the same packaging is recognised faster.
create table if not exists public.crm_item_photos (
  id bigserial primary key,
  item_id bigint not null references public.crm_items(id),
  path text not null,
  snap_id bigint unique references public.crm_snaps(id),
  created_at timestamptz not null default now()
);
create index if not exists crm_item_photos_item on public.crm_item_photos (item_id, created_at desc);
alter table public.crm_item_photos enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_item_photos' and policyname = 'crm_item_photos_staff') then
    create policy crm_item_photos_staff on public.crm_item_photos for select to authenticated using (public.crm_me() is not null);
  end if;
end $$;

-- The item a code points to for a supplier: its own card, or what a person once chose for that code (crm_item_alias).
create or replace function public.crm_snap_item_of(p_supplier uuid, p_code text)
returns bigint language sql stable set search_path = public as $$
  select coalesce(
    (select coalesce(i.same_as, i.id) from crm_items i where i.code_norm = crm_code_norm(p_code) and length(crm_code_norm(p_code)) >= 2
       and (i.supplier_id = p_supplier or (p_supplier is null and i.supplier_id is null)) order by i.same_as nulls first, i.id limit 1),
    (select a.item_id from crm_item_alias a where a.code_norm = crm_code_norm(p_code) and a.supplier_id is not distinct from p_supplier order by a.id desc limit 1),
    (select coalesce(i.same_as, i.id) from crm_items i where i.code_norm = crm_code_norm(p_code) and length(crm_code_norm(p_code)) >= 2 and i.supplier_id is null limit 1));
$$;

-- What is expected to move: for 'in' the lines of supplier orders not fully received, for 'out' the lines of open customer
-- orders. n is a short key the model answers with. No customer names or phones (the model does not need them).
create or replace function public.crm_snap_pool_sys(p_dir text)
returns jsonb language sql stable security definer set search_path = public as $$
  with l as (
    select 'P' || o.id || '.' || x.ord n, o.id po_id, null::bigint deal_id, o.supplier_id, o.supplier_name sup, x.l->>'sku' sku, x.l->>'desc' descr,
           nullif(x.l->>'qty', '')::numeric qty, o.created_at
    from crm_po o, jsonb_array_elements(o.lines) with ordinality x(l, ord)
    where p_dir = 'in' and o.status in ('sent', 'confirmed', 'attention') and coalesce(o.receive_state, '') <> 'full' and o.created_at > now() - interval '180 days'
    union all
    select 'D' || d.id || '.' || x.ord, null, d.id, nullif(x.l->>'supplier_id', '')::uuid, null, coalesce(x.l->>'sku', x.l->>'item'), x.l->>'desc',
           nullif(x.l->>'qty', '')::numeric, d.created_at
    from crm_deals d, jsonb_array_elements(d.lines) with ordinality x(l, ord)
    where p_dir = 'out' and d.status = 'open' and d.created_at > now() - interval '240 days'
  )
  select coalesce(jsonb_agg(jsonb_build_object('n', n, 'po_id', po_id, 'deal_id', deal_id, 'supplier_id', supplier_id, 'sup', sup, 'sku', sku,
           'descr', descr, 'qty', qty, 'item_id', crm_snap_item_of(supplier_id, sku)) order by created_at desc), '[]'::jsonb)
  from (select * from l where coalesce(sku, descr) is not null order by created_at desc limit 80) l;
$$;
revoke all on function public.crm_snap_pool_sys(text) from public, anon, authenticated;
grant execute on function public.crm_snap_pool_sys(text) to service_role;

-- A person confirmed the item (or said what it is). Writes the stock move, keeps the photo as a reference picture, and for goods
-- that leave with no open customer order of that item opens a task. Called by crm-snap with the service role only.
create or replace function public.crm_snap_confirm_sys(p_snap bigint, p_item bigint, p_qty numeric, p_who text, p_who_name text, p_hint text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare s crm_snaps; it crm_items; v_item bigint; v_qty numeric; v_deal bigint; v_po bigint; v_move bigint; v_task bigint; v_pool jsonb; v_hit jsonb;
begin
  select * into s from crm_snaps where id = p_snap for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'הצילום לא נמצא'); end if;
  if s.status = 'confirmed' then return jsonb_build_object('ok', true, 'already', true, 'move_id', s.move_id); end if;
  select coalesce(same_as, id) into v_item from crm_items where id = p_item;
  if v_item is null then return jsonb_build_object('ok', false, 'error', 'הפריט לא נמצא'); end if;
  select * into it from crm_items where id = v_item;
  v_qty := coalesce(p_qty, 1);
  if v_qty <= 0 or v_qty > 10000 then return jsonb_build_object('ok', false, 'error', 'כמות לא תקינה'); end if;

  -- the expected line of this item: the one the suggestion came from (p_hint = its n), else the newest
  v_pool := crm_snap_pool_sys(s.dir);
  select e into v_hit from jsonb_array_elements(v_pool) e where (e->>'item_id')::bigint = v_item order by (e->>'n') = p_hint desc limit 1;
  v_deal := (v_hit->>'deal_id')::bigint; v_po := (v_hit->>'po_id')::bigint;

  insert into crm_stock_moves (by, by_name, kind, po_id, deal_id, supplier_id, sku, descr, qty, unit, dest, note, item_id)
  values (p_who, p_who_name, s.dir, v_po, v_deal, it.supplier_id, it.code, it.name, v_qty, it.unit,
          case when s.dir = 'in' then 'stock' else 'customer' end, 'צילום מחסן #' || s.id, v_item)
  returning id into v_move;

  insert into crm_item_photos (item_id, path, snap_id) values (v_item, s.path, s.id) on conflict (snap_id) do nothing;

  if s.dir = 'out' and v_deal is null then
    insert into crm_tasks (text, due, by, at)
    values ('סחורה יצאה בלי מסמך: ' || it.name || ' (' || it.code || ') × ' || v_qty || '. יצאה מהמחסן בלי הזמנת לקוח פתוחה. לבדוק למי זה יצא ולהוציא חשבונית.',
            now(), 'צילום מחסן', now())
    returning id into v_task;
    -- the same open loop as crm_goods_out.sql: it stays open until a document number is written on the move
    insert into crm_loop_alerts (kind, ref, task_id) values ('goods_out_doc', 'goodsout:m' || v_move, v_task);
  end if;

  update crm_snaps set status = 'confirmed', item_id = v_item, qty = v_qty, move_id = v_move, deal_id = v_deal, po_id = v_po, task_id = v_task, done_at = now()
  where id = s.id;
  return jsonb_build_object('ok', true, 'move_id', v_move, 'deal_id', v_deal, 'po_id', v_po, 'task', v_task is not null, 'name', it.name);
end $$;
revoke all on function public.crm_snap_confirm_sys(bigint, bigint, numeric, text, text, text) from public, anon, authenticated;
grant execute on function public.crm_snap_confirm_sys(bigint, bigint, numeric, text, text, text) to service_role;

-- "I don't know what this is": the photo waits for the office, one task a day collects them.
create or replace function public.crm_snap_unknown_sys(p_snap bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v_task bigint;
begin
  update crm_snaps set status = 'unknown' where id = p_snap and status = 'guessed';
  if not found then return jsonb_build_object('ok', false, 'error', 'הצילום לא נמצא'); end if;
  if not exists (select 1 from crm_tasks where by = 'צילום מחסן' and done_at is null and text like 'פריטים שצולמו במחסן ולא זוהו%') then
    insert into crm_tasks (text, due, by, at) values ('פריטים שצולמו במחסן ולא זוהו: לזהות במסך הפריטים', now(), 'צילום מחסן', now()) returning id into v_task;
  end if;
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.crm_snap_unknown_sys(bigint) from public, anon, authenticated;
grant execute on function public.crm_snap_unknown_sys(bigint) to service_role;
