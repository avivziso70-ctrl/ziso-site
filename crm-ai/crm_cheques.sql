-- 30.11.2026 (Aviv): "גם שיקים - כשרושמים צ'קים. ניתן לצלם, ואתה מכניס למערכות.. נתונים קריטים, תעמיד עמוד שצריך לאשר
-- בו ידנית רק שאכן מילאת את השדות נכון". A cheque is photographed in crm/cheque.html, read by the edge function crm-cheque,
-- and a person confirms every field before anything is saved. Customer cheques ('in') are saved together with ONE
-- crm_takings row for their total, so the receipt task and its automatic closing work as for any payment. Cheques we give
-- to suppliers ('out') are kept with their due date for the cash forecast. Additive only.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('cheques', 'cheques', false, 10485760, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;
-- no DROP anywhere in this file: a destructive statement raises a confirmation that never reaches Aviv
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'cheques_ins') then
    create policy cheques_ins on storage.objects for insert with check (bucket_id = 'cheques' and crm_me() is not null);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'cheques_read') then
    create policy cheques_read on storage.objects for select using (bucket_id = 'cheques' and crm_me() is not null);
  end if;
end $pol$;
-- no update / delete policy: a photographed cheque is never changed or erased from the page

create table if not exists public.crm_cheques (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  "by" text not null,
  direction text not null check (direction in ('in', 'out')),            -- in = from a customer, out = ours to a supplier
  party_name text not null check (length(btrim(party_name)) >= 2),
  tail9 text check (tail9 is null or tail9 ~ '^[0-9]{9}$'),
  supplier_id uuid references public.sp_suppliers (id),
  amount numeric not null check (amount > 0 and amount <= 1000000),
  due_date date not null,
  cheque_no text not null check (length(btrim(cheque_no)) >= 3),
  bank text, branch text, account text,
  deal_id bigint references public.crm_deals (id),
  taking_id bigint references public.crm_takings (id),
  note text,
  image_path text not null,
  read jsonb,                    -- what the reader returned, kept beside what the person confirmed
  fixed text[] not null default '{}',   -- the fields the person changed after the read
  status text not null default 'open' check (status in ('open', 'deposited', 'cleared', 'returned', 'cancelled')),
  status_at timestamptz, status_by text, status_note text,
  -- for the books (ledger thread, 30.11.2026): a status change keeps its own date, amounts never change after save
  issue_date date, pays_ref text,
  deposited_at timestamptz, cleared_at timestamptz, returned_at timestamptz, cancelled_at timestamptz,
  updated_at timestamptz not null default now()
);
create unique index if not exists crm_cheques_once on public.crm_cheques (direction, cheque_no, coalesce(bank, ''), coalesce(account, '')) where status <> 'cancelled';
create index if not exists crm_cheques_due on public.crm_cheques (due_date) where status = 'open';
alter table public.crm_cheques enable row level security;
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_cheques' and policyname = 'crm_cheques_read') then
    create policy crm_cheques_read on public.crm_cheques for select to authenticated using (crm_me() is not null);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_cheques' and policyname = 'crm_cheques_upd') then
    create policy crm_cheques_upd on public.crm_cheques for update to authenticated using (crm_me() is not null) with check (crm_me() is not null);
  end if;
end $pol$;
grant select, update on public.crm_cheques to authenticated;
-- rows are added only through crm_cheques_save, so a customer cheque can never exist without its payment row

create or replace function public.crm_cheques_save(p jsonb)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare
  who text := public.crm_me();
  dir text := p->>'direction';
  party text := btrim(coalesce(p->>'party_name', ''));
  t9 text := nullif(p->>'tail9', '');
  sid uuid := nullif(p->>'supplier_id', '')::uuid;
  did bigint := nullif(p->>'deal_id', '')::bigint;
  reason text := btrim(coalesce(p->>'reason', ''));
  c jsonb; tot numeric := 0; n int := 0; tid bigint; dno text;
begin
  if who is null then raise exception 'staff only'; end if;
  if dir not in ('in', 'out') then raise exception 'direction'; end if;
  if length(party) < 2 then raise exception 'חסר שם'; end if;
  if jsonb_typeof(p->'cheques') <> 'array' or jsonb_array_length(p->'cheques') not between 1 and 12 then raise exception 'צריך בין צ׳ק אחד ל-12'; end if;
  for c in select * from jsonb_array_elements(p->'cheques') loop
    tot := tot + (c->>'amount')::numeric; n := n + 1;
    if exists (select 1 from crm_cheques x where x.direction = dir and x.status <> 'cancelled' and x.cheque_no = btrim(c->>'cheque_no')
               and coalesce(x.bank, '') = coalesce(nullif(btrim(c->>'bank'), ''), '') and coalesce(x.account, '') = coalesce(nullif(btrim(c->>'account'), ''), ''))
      then raise exception 'צ׳ק מספר % כבר רשום במערכת', c->>'cheque_no'; end if;
  end loop;
  if dir = 'in' then
    if did is not null then select deal_no into dno from crm_deals where id = did; end if;
    if length(reason) < 3 then reason := case when dno is not null then 'הזמנה ' || dno else 'תשלום בצ׳קים' end; end if;
    insert into crm_takings ("by", deal_id, amount, method, payer_name, tail9, reason, goods_taken, goods, payments)
    values (who, did, tot, 'cheque', party, t9, left(reason || case when n > 1 then ' · ' || n || ' צ׳קים' else '' end, 200),
            coalesce((p->>'goods_taken')::boolean, false), case when coalesce((p->>'goods_taken')::boolean, false) then left(btrim(coalesce(p->>'goods', '')), 900) end, 1)
    returning id into tid;
  end if;
  for c in select * from jsonb_array_elements(p->'cheques') loop
    insert into crm_cheques ("by", direction, party_name, tail9, supplier_id, amount, due_date, cheque_no, bank, branch, account, deal_id, taking_id, note, image_path, read, fixed)
    values (who, dir, party, t9, sid, (c->>'amount')::numeric, (c->>'due_date')::date, btrim(c->>'cheque_no'), nullif(btrim(c->>'bank'), ''), nullif(btrim(c->>'branch'), ''), nullif(btrim(c->>'account'), ''),
            did, tid, nullif(btrim(coalesce(p->>'note', '')), ''), c->>'image_path', c->'read', coalesce((select array_agg(x) from jsonb_array_elements_text(c->'fixed') x), '{}'));
  end loop;
  insert into crm_audit (who, action, tail9, detail) values (who, 'cheques_save', t9, jsonb_build_object('direction', dir, 'count', n, 'total', tot, 'taking_id', tid, 'deal_id', did));
  return jsonb_build_object('ok', true, 'count', n, 'total', tot, 'taking_id', tid);
end $$;
revoke all on function public.crm_cheques_save(jsonb) from public, anon;
grant execute on function public.crm_cheques_save(jsonb) to authenticated;
