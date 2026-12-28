-- crm_pay_papers.sql (22.12.2026)
-- Aviv 22.12.2026: "אם קיבלו צ׳ק. תרדוף אחריהם לצלם את הצ׳ק.. אם זו העברה בנקאית. תבקש אסמכתא, אלא אם ראית את ההעברה בבנק."
-- A cheque that was taken stays open until it is photographed. A bank transfer stays open until it is seen in the bank, until
-- the customer's own screenshot of it is here, or until a person gives a reference (a number or a picture).
-- Covers what is recorded in the CRM (crm_takings) and what is typed straight in Priority (priority_receipts), from 22.12.2026.
-- Also: the number of the Priority document can be given for a payment (crm_taking_doc). The payment closes only when that
-- document really shows up in Priority.
-- Additive: no DROP, no change in saved rows. Safe to run again.

create table if not exists public.crm_pay_papers (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  "by" text not null,
  src text not null check (src ~ '^(taking:\d+|rc:[A-Za-z0-9]+)$'),
  kind text not null check (kind in ('bank', 'proof', 'ref')),
  ref_no text, image_path text, bank_tx_id text, proof_id bigint, note text,
  cancelled_at timestamptz, cancelled_by text,
  check (num_nonnulls(ref_no, image_path, bank_tx_id, proof_id) >= 1)
);
create index if not exists crm_pay_papers_src on public.crm_pay_papers (src) where cancelled_at is null;
-- one bank line and one screenshot prove one payment
create unique index if not exists crm_pay_papers_bank on public.crm_pay_papers (bank_tx_id) where cancelled_at is null and bank_tx_id is not null;
create unique index if not exists crm_pay_papers_proof on public.crm_pay_papers (proof_id) where cancelled_at is null and proof_id is not null;
alter table public.crm_pay_papers enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_pay_papers' and policyname = 'crm_pay_papers_read') then
    create policy crm_pay_papers_read on public.crm_pay_papers for select to authenticated using (public.crm_me() is not null);
  end if;
end $$;
revoke all on public.crm_pay_papers from anon, authenticated;
grant select on public.crm_pay_papers to authenticated;

alter table public.crm_cheques add column if not exists receipt_doc text;

-- the words of a name, for comparing the customer with whoever the bank says sent the money
create or replace function public.crm_name_words(p text) returns text[] language sql immutable set search_path = public as $$
  select coalesce(array_agg(distinct v), '{}') from regexp_split_to_table(lower(coalesce(p, '')), '[^א-תa-z]+') w
  cross join lateral (values (w), (case when w like 'ו%' and length(w) > 3 then substr(w, 2) end)) x(v)
  where length(v) >= 3 and v not in ('בנק', 'בעמ', 'חשבון', 'לקוח', 'מזדמן', 'העברה', 'חברת', 'ושות')
$$;

-- every payment by cheque or transfer that still has no paper
create or replace function public.crm_pay_paper_open()
returns table (src text, paper text, amount numeric, name text, tail9 text, owner text, opened_at timestamptz, mixed boolean)
language sql stable security definer set search_path = public as $$
  with base as (
    select 'taking:' || t.id src, case t.method when 'cheque' then 'cheque' else 'transfer' end paper, t.amount::numeric amount, t.payer_name name, t.tail9,
           coalesce((select s.name from crm_staff s where s.active and s.role <> 'owner' and lower(s.email) = lower(t."by") limit 1), 'משרד') owner, t.at opened_at, false mixed,
           t.id tid, null::text doc
    from crm_takings t
    where t.method in ('cheque', 'transfer') and t.cancelled_at is null and t.at >= timestamptz '2026-12-22 00:00+02'
    union all
    select 'rc:' || r.doc, k.paper, r.amount::numeric, coalesce(r.cust_name, 'לקוח'), c.tail9, 'משרד', (r.date + time '18:00') at time zone 'Asia/Jerusalem', r.method like '%,%', null, r.doc
    from priority_receipts r
    left join priority_customers c on c.cust_no = r.cust_no
    cross join lateral (select 'cheque' paper where r.method ~ 'המחאה|שיק|צ.?ק' union all select 'transfer' where r.method like '%העברה%') k
    where r.date >= date '2026-12-22' and r.amount > 0
      -- a payment the CRM already holds is listed once, by its own row
      and not exists (select 1 from crm_takings t where t.cancelled_at is null and (t.doc_no = r.doc or (t.amount = r.amount and t.method in ('cheque', 'transfer')
                       and (t.at at time zone 'Asia/Jerusalem')::date between r.date - 5 and r.date
                       and ((t.tail9 is not null and t.tail9 = c.tail9) or crm_name_words(t.payer_name) && crm_name_words(r.cust_name)))))
      -- a receipt that was cancelled by its mirror
      and not exists (select 1 from priority_receipts m where m.cust_no is not distinct from r.cust_no and m.amount = -r.amount and m.date >= r.date and m.date <= r.date + 30)
  )
  select b.src, b.paper, b.amount, b.name, b.tail9, b.owner, b.opened_at, b.mixed from base b
  where case b.paper
    when 'cheque' then not exists (select 1 from crm_cheques q where q.direction = 'in' and q.status <> 'cancelled' and (q.taking_id = b.tid or q.receipt_doc = b.doc))
    else not exists (select 1 from crm_pay_papers p where p.src = b.src and p.cancelled_at is null) end
$$;

-- bank lines that could be this transfer: the same sum (up to a shekel, the receipts are sometimes rounded), not used yet.
-- 'owners_in' too: a customer who wrote "הזמנה מזיסו" is filed there by the bank reader. A cheque or cash deposit is no transfer.
-- hit = the sender's name and the customer's name share a word. Only a hit is ever taken without asking a person.
create or replace function public.crm_pay_bank_like(p_amount numeric, p_name text, p_at timestamptz)
returns table (id text, tx_date date, sender text, amount numeric, hit boolean)
language sql stable security definer set search_path = public as $$
  select b.id, b.tx_date, s.sender, b.amount, crm_name_words(s.sender) && crm_name_words(p_name)
  from fin_bank_tx b
  cross join lateral (select btrim(regexp_replace(split_part(regexp_replace(b.description, '^העברה מ', ''), ',', 1), '\s*בנק\s*\d+\s*$', '')) sender) s
  where b.amount > 0 and b.kind in ('receipts', 'owners_in') and b.description !~ '^(הפקדת|קבלת תשלום|זיכוי)' and s.sender !~ '^זיסו' and abs(b.amount - p_amount) <= 1
    and b.tx_date between (p_at at time zone 'Asia/Jerusalem')::date - 14 and (p_at at time zone 'Asia/Jerusalem')::date + 7
    and not exists (select 1 from crm_pay_papers p where p.bank_tx_id = b.id and p.cancelled_at is null)
  order by 5 desc, abs(b.tx_date - (p_at at time zone 'Asia/Jerusalem')::date), b.tx_date, b.id
$$;

-- the task that crm_loops_run opened for a stuck item is marked done once the item itself is closed, so it is not left
-- hanging after the photo, the reference or the receipt arrived
create or replace function public.crm_pay_paper_tasks() returns void
language sql security definer set search_path = public as $$
  update crm_tasks k set done_at = now(), done_by = 'auto: נסגר'
  from crm_loop_alerts a
  where a.task_id = k.id and k.done_at is null and a.at >= timestamptz '2026-12-22 00:00+02'
    and case a.kind when 'chq_photo' then not exists (select 1 from crm_pay_paper_open() o where o.src = a.ref and o.paper = 'cheque')
                    when 'trf_ref' then not exists (select 1 from crm_pay_paper_open() o where o.src = a.ref and o.paper = 'transfer')
                    when 'receipt' then exists (select 1 from crm_takings t where 'taking:' || t.id = a.ref and (t.closed_at is not null or t.cancelled_at is not null))
                    else false end
$$;

-- closes by itself what the bank or the customer's screenshot already shows; p_src = one payment only
create or replace function public.crm_pay_papers_auto(p_src text default null) returns integer
language plpgsql security definer set search_path = public as $$
declare o record; b record; pr bigint; n integer := 0; k integer;
begin
  for o in select * from crm_pay_paper_open() x where x.paper = 'transfer' and not x.mixed and (p_src is null or x.src = p_src) order by x.opened_at loop
    select * into b from crm_pay_bank_like(o.amount, o.name, o.opened_at) c where c.hit limit 1;
    if found then
      insert into crm_pay_papers ("by", src, kind, bank_tx_id, note) values ('auto: bank', o.src, 'bank', b.id, left(b.sender || ' ' || to_char(b.tx_date, 'DD.MM'), 120)) on conflict do nothing;
      get diagnostics k = row_count; n := n + k; if k > 0 then continue; end if;
    end if;
    if o.tail9 is not null then
      select p.id into pr from payment_proofs p
      where p.status = 'extracted' and right(regexp_replace(coalesce(p.phone, ''), '\D', '', 'g'), 9) = o.tail9 and abs(p.amount - o.amount) <= 1
        and p.created_at between o.opened_at - interval '14 days' and o.opened_at + interval '14 days'
        and not exists (select 1 from crm_pay_papers y where y.proof_id = p.id and y.cancelled_at is null)
      order by abs(extract(epoch from p.created_at - o.opened_at)) limit 1;
      if found then
        insert into crm_pay_papers ("by", src, kind, proof_id, note) values ('auto: proof', o.src, 'proof', pr, 'צילום ההעברה שהלקוח שלח בוואטסאפ') on conflict do nothing;
        get diagnostics k = row_count; n := n + k;
      end if;
    end if;
  end loop;
  perform crm_pay_paper_tasks();
  return n;
end $$;

create or replace function public.crm_pay_paper_loops()
returns table (kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path = public as $$
  select case o.paper when 'cheque' then 'chq_photo' else 'trf_ref' end, case o.paper when 'cheque' then 'צ׳ק ← צילום' else 'העברה ← אסמכתא' end, o.src,
         case o.paper when 'cheque' then 'צ׳ק של ' || o.name || ' מ-' || to_char(o.opened_at at time zone 'Asia/Jerusalem', 'DD.MM') || ' עוד לא צולם. לצלם את הצ׳ק'
           else 'העברה של ' || o.name || ' מ-' || to_char(o.opened_at at time zone 'Asia/Jerusalem', 'DD.MM') || ': ' ||
             coalesce('בבנק יש העברה באותו סכום מ' || b.sender || ' (' || to_char(b.tx_date, 'DD.MM') || '). אם זו ההעברה, לאשר. אם לא, לצרף אסמכתא', 'לא נמצאה בבנק. לצרף אסמכתא') end,
         o.amount, o.owner, o.opened_at, d.due, d.due < now(), o.tail9, 'paper'::text
  from crm_pay_paper_open() o
  cross join lateral (select o.opened_at + case o.paper when 'cheque' then interval '2 hours' else interval '24 hours' end due) d
  left join lateral (select * from crm_pay_bank_like(o.amount, o.name, o.opened_at) c where o.paper = 'transfer' and not o.mixed limit 1) b on true
  where not crm_loop_closed_by_person(case o.paper when 'cheque' then 'chq_photo' else 'trf_ref' end, o.src)
$$;

-- what the page and the staff Claude read: the open papers, with the bank lines a person may point at
create or replace function public.crm_pay_paper_list(p_src text default null) returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if crm_me() is null then raise exception 'staff only'; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('src', o.src, 'paper', o.paper, 'amount', o.amount, 'name', o.name, 'at', o.opened_at, 'owner', o.owner, 'mixed', o.mixed,
      'bank', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'day', c.tx_date, 'sender', c.sender, 'amount', c.amount)) from (select * from crm_pay_bank_like(o.amount, o.name, o.opened_at) where o.paper = 'transfer' limit 3) c), '[]'::jsonb)) order by o.opened_at desc)
    from crm_pay_paper_open() o where p_src is null or o.src = p_src), '[]'::jsonb);
end $$;

-- a person gives the reference: a number, a picture, or "this is the line in the bank"
create or replace function public.crm_pay_ref_save(p jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare who text := crm_me(); o record; rn text := nullif(left(btrim(coalesce(p->>'ref_no', '')), 60), ''); img text := nullif(btrim(coalesce(p->>'image_path', '')), ''); tx text := nullif(p->>'bank_tx_id', '');
begin
  if who is null then raise exception 'staff only'; end if;
  perform pg_advisory_xact_lock(hashtext('pay_paper:' || coalesce(p->>'src', '')));
  select * into o from crm_pay_paper_open() x where x.src = p->>'src' and x.paper = 'transfer';
  if not found then raise exception 'ההעברה הזו כבר סגורה, או שלא נמצאה'; end if;
  if rn is null and img is null and tx is null then raise exception 'חסרה אסמכתא: מספר, צילום או השורה בבנק'; end if;
  if rn is not null and length(regexp_replace(rn, '\D', '', 'g')) < 3 then raise exception 'מספר האסמכתא קצר מדי'; end if;
  if img is not null and img !~ '^ref/[0-9]{4}-[0-9]{2}/[A-Za-z0-9-]+\.jpg$' then raise exception 'הצילום לא נשמר'; end if;
  if tx is not null and not exists (select 1 from crm_pay_bank_like(o.amount, o.name, o.opened_at) c where c.id = tx) then raise exception 'השורה הזו בבנק לא מתאימה, או שכבר שויכה לתשלום אחר'; end if;
  if rn is not null and exists (select 1 from crm_pay_papers x where x.cancelled_at is null and x.ref_no = rn and x.src <> o.src) then raise exception 'האסמכתא % כבר רשומה על תשלום אחר', rn; end if;
  insert into crm_pay_papers ("by", src, kind, ref_no, image_path, bank_tx_id) values (who, o.src, case when tx is not null then 'bank' else 'ref' end, rn, img, tx);
  perform crm_pay_paper_tasks();
  insert into crm_audit (who, action, tail9, detail) values (who, 'pay_ref', o.tail9, jsonb_build_object('src', o.src, 'kind', case when tx is not null then 'bank' when img is not null then 'image' else 'number' end));
  return jsonb_build_object('ok', true, 'src', o.src, 'name', o.name, 'amount', o.amount);
end $$;

-- The number of the Priority document, as a person says it. It is kept on the payment; the payment closes only when the
-- document itself is in Priority with the same sum, now or at the next sync (crm_takings_autoclose).
create or replace function public.crm_taking_doc(p_taking bigint, p_doc text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare who text := crm_me(); t crm_takings; d text := upper(regexp_replace(coalesce(p_doc, ''), '\s', '', 'g')); r priority_receipts;
begin
  if who is null then raise exception 'staff only'; end if;
  if d !~ '^[A-Z]{2}[0-9]{6,12}$' then raise exception 'מספר המסמך לא נראה תקין (למשל RC269001075)'; end if;
  select * into t from crm_takings where id = p_taking for update;
  if not found or t.cancelled_at is not null then raise exception 'התשלום לא נמצא או בוטל'; end if;
  if t.closed_at is not null then return jsonb_build_object('ok', true, 'closed', true, 'doc', t.doc_no, 'already', true); end if;
  if t.method = 'card_link' and t.paid_at is null then raise exception 'הקישור לתשלום עוד לא שולם'; end if;
  if exists (select 1 from crm_takings x where x.id <> t.id and x.doc_no = d and x.cancelled_at is null) then raise exception 'המסמך % כבר רשום על תשלום אחר', d; end if;
  select * into r from priority_receipts x where x.doc = d;
  if found and r.amount <> t.amount then raise exception 'המסמך % בפריוריטי הוא על ₪%, והתשלום הוא ₪%. לבדוק את המספר', d, trim(to_char(r.amount, 'FM999G999G990D00')), trim(to_char(t.amount, 'FM999G999G990D00')); end if;
  update crm_takings set doc_no = d, closed_at = case when r.doc is not null then now() end, closed_by = case when r.doc is not null then who end where id = t.id;
  insert into crm_audit (who, action, tail9, detail) values (who, 'taking_doc', t.tail9, jsonb_build_object('taking', t.id, 'doc', d, 'seen', r.doc is not null));
  return jsonb_build_object('ok', true, 'closed', r.doc is not null, 'doc', d, 'cust', r.cust_name);
end $$;

revoke all on function public.crm_name_words(text), public.crm_pay_paper_open(), public.crm_pay_bank_like(numeric, text, timestamptz), public.crm_pay_papers_auto(text), public.crm_pay_paper_tasks(), public.crm_pay_paper_loops(),
  public.crm_pay_paper_list(text), public.crm_pay_ref_save(jsonb), public.crm_taking_doc(bigint, text) from public, anon, authenticated;
grant execute on function public.crm_pay_paper_list(text), public.crm_pay_ref_save(jsonb), public.crm_taking_doc(bigint, text) to authenticated;
grant execute on function public.crm_pay_papers_auto(text) to service_role;

-- patches of functions that are already there, each by its own text; running again changes nothing
do $patch$
declare f text; a text; b text;
begin
  f := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_pay_paper_loops' in f) = 0 then
    a := 'union all select pt.* from public.crm_pay_twice_loops() pt';
    if (length(f) - length(replace(f, a, ''))) <> length(a) then raise exception 'crm_pay_papers: anchor in crm_open_loops'; end if;
    execute replace(f, a, a || E'\n  union all select pp.* from public.crm_pay_paper_loops() pp');
  end if;
  f := pg_get_functiondef('public.crm_status_group(text)'::regprocedure);
  if position('trf_ref' in f) = 0 then
    a := '''pay_twice'')'; if position(a in f) = 0 then raise exception 'crm_pay_papers: anchor in crm_status_group'; end if;
    execute replace(f, a, '''pay_twice'', ''trf_ref'')');
  end if;
  f := pg_get_functiondef('public.crm_loops_run()'::regprocedure);
  if position('crm_pay_papers_auto' in f) = 0 then
    a := 'c := crm_proofs_autoclose();'; if position(a in f) = 0 then raise exception 'crm_pay_papers: anchor in crm_loops_run'; end if;
    execute replace(f, a, a || ' perform crm_pay_papers_auto();');
  end if;
  f := pg_get_functiondef('public.crm_takings_autoclose()'::regprocedure);
  if position('named by a person' in f) = 0 then
    a := E'begin\n  for t in select * from crm_takings'; if position(a in f) = 0 then raise exception 'crm_pay_papers: anchor in crm_takings_autoclose'; end if;
    execute replace(f, a, E'begin\n  -- a document named by a person (crm_taking_doc) closes the payment once it is really in Priority, for the same sum\n  update crm_takings k set closed_at = now(), closed_by = ''auto: priority''\n    from priority_receipts r where r.doc = k.doc_no and r.amount = k.amount and k.closed_at is null and k.cancelled_at is null and (k.method <> ''card_link'' or k.paid_at is not null);\n  get diagnostics n = row_count;\n  for t in select * from crm_takings');
  end if;
  -- photographed cheques join a payment that is already recorded (p.src), instead of writing it a second time
  f := pg_get_functiondef('public.crm_cheques_save(jsonb)'::regprocedure);
  if position('receipt_doc' in f) = 0 then
    a := 'c jsonb; tot numeric := 0; n int := 0; tid bigint; dno text;'; if position(a in f) = 0 then raise exception 'crm_pay_papers: cheques 1'; end if;
    f := replace(f, a, a || E'\n  src text := nullif(p->>''src'', ''''); po record; rdoc text;');
    a := E'  if length(party) < 2 then raise exception ''חסר שם''; end if;'; if position(a in f) = 0 then raise exception 'crm_pay_papers: cheques 2'; end if;
    f := replace(f, a, E'  if src is not null then\n    if dir <> ''in'' then raise exception ''direction''; end if;\n    perform pg_advisory_xact_lock(hashtext(''pay_paper:'' || src));\n    select * into po from crm_pay_paper_open() x where x.src = p->>''src'' and x.paper = ''cheque'';\n    if not found then raise exception ''הצ׳ק של התשלום הזה כבר צולם, או שהתשלום לא נמצא''; end if;\n    party := po.name; t9 := po.tail9;\n    if src like ''taking:%'' then tid := substr(src, 8)::bigint; select t.deal_id into did from crm_takings t where t.id = tid; else rdoc := substr(src, 4); did := null; end if;\n  end if;\n' || a);
    a := E'  if dir = ''in'' then\n    if did is not null'; if position(a in f) = 0 then raise exception 'crm_pay_papers: cheques 3'; end if;
    f := replace(f, a, E'  if src is not null then if tot > po.amount or (tot <> po.amount and not po.mixed) then\n    raise exception ''הצ׳קים שצולמו הם ₪%, והתשלום שנרשם הוא ₪%. לבדוק את הסכומים, או לצלם את הצ׳ק הנוסף'', trim(to_char(tot, ''FM999G999G990D00'')), trim(to_char(po.amount, ''FM999G999G990D00''));\n  end if; end if;\n  if dir = ''in'' and src is null then\n    if did is not null');
    a := 'deal_id, taking_id, note, image_path, read, fixed)'; b := 'did, tid, nullif(btrim(coalesce(p->>''note'', '''')), ''''),';
    if position(a in f) = 0 or position(b in f) = 0 then raise exception 'crm_pay_papers: cheques 4'; end if;
    f := replace(replace(f, a, 'deal_id, taking_id, receipt_doc, note, image_path, read, fixed)'), b, 'did, tid, rdoc, nullif(btrim(coalesce(p->>''note'', '''')), ''''),');
    a := '  insert into crm_audit (who, action, tail9, detail) values (who, ''cheques_save'''; if position(a in f) = 0 then raise exception 'crm_pay_papers: cheques 5'; end if;
    f := replace(f, a, E'  if src is not null then perform crm_pay_paper_tasks(); end if;\n' || a);
    execute f;
  end if;
end $patch$;
