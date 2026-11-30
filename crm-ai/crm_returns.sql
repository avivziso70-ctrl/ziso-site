-- Returns and credits (Aviv 30.11.2026: the system imposes order and closes every loop). A customer gives goods back, or
-- lines of an order are given up before they were delivered. One record says what comes back, where the goods go, how much
-- money goes back and how; four small steps close it: the goods are back, the money is back, the credit note exists, and (when
-- the goods go on to the supplier) the supplier credited us. Every step that stays open is a loop in crm_open_loops().
--   crm_return_sheet(deal)          what can still be returned on an order, and how much was paid and already given back
--   crm_return_open(p)              opens a return (checks quantities against the order and money against what was paid)
--   crm_return_step(id, step, p)    goods | money | doc | supplier | cancel
--   crm_returns_sync()              a card refund made in the till closes the money step by itself
-- The order itself is never changed and nothing is deleted. The refund to a card is still made in the till screen (crm-refund);
-- the credit note still comes from Priority. Whether a return is accepted and what is kept is a person's decision: the function
-- only refuses what cannot be true (more than was sold, more than was paid). Staff only. No DROP.

create sequence if not exists public.crm_returns_no;

create table if not exists public.crm_returns (
  id bigint generated always as identity primary key,
  ret_no text not null unique,
  at timestamptz not null default now(),
  "by" text not null,
  by_name text,
  deal_id bigint references public.crm_deals(id),
  deal_no text,
  customer_name text not null check (length(btrim(customer_name)) >= 2),
  tail9 text check (tail9 is null or tail9 ~ '^[0-9]{9}$'),
  lines jsonb not null default '[]'::jsonb,          -- [{lid, sku, desc, size, unit, qty, sell, total}] copied from the order
  goods_text text,                                   -- what comes back, in words, when the sale is not an order in the CRM
  goods_total numeric not null default 0 check (goods_total >= 0),
  reason text not null check (length(btrim(reason)) >= 2),
  note text,
  condition text not null default 'ok' check (condition in ('ok', 'damaged')),
  goods_to text not null default 'stock' check (goods_to in ('stock', 'supplier', 'scrap', 'none')),   -- none = never left us
  money_how text not null check (money_how in ('card', 'cash', 'transfer', 'cheque', 'credit', 'none')),
  amount numeric not null default 0 check (amount >= 0 and amount <= 200000),
  goods_at timestamptz, goods_by text,
  money_at timestamptz, money_by text, money_ref text, refund_id bigint,
  doc_no text, doc_at timestamptz, doc_by text,
  sup_at timestamptz, sup_by text, sup_ref text,
  task_id bigint,
  cancelled_at timestamptz, cancelled_by text, cancel_note text,
  constraint crm_returns_what check (jsonb_array_length(lines) > 0 or length(btrim(coalesce(goods_text, ''))) >= 3),
  constraint crm_returns_cancel_note check (cancelled_at is null or length(btrim(coalesce(cancel_note, ''))) >= 3)
);
create index if not exists crm_returns_deal on public.crm_returns (deal_id) where cancelled_at is null;
create index if not exists crm_returns_open on public.crm_returns (at desc) where cancelled_at is null;
alter table public.crm_returns enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'crm_returns' and policyname = 'crm_returns_staff') then
    create policy crm_returns_staff on public.crm_returns for select using (public.crm_me() is not null);
  end if;
end $$;

-- what was really paid on an order (a card link counts only once Tranzila confirmed it)
create or replace function public.crm_deal_paid(p_deal bigint) returns numeric
language sql stable security definer set search_path to 'public' as $$
  select coalesce(sum(t.amount), 0)::numeric from crm_takings t
  where t.deal_id = p_deal and t.cancelled_at is null and (t.method <> 'card_link' or t.paid_at is not null)
$$;
revoke all on function public.crm_deal_paid(bigint) from public, anon, authenticated;

create or replace function public.crm_return_sheet(p_deal bigint) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare d crm_deals;
begin
  if public.crm_me() is null then raise exception 'RET: הכניסה פגה. לרענן את הדף ולהיכנס שוב'; end if;
  select * into d from crm_deals where id = p_deal;
  if d.id is null then raise exception 'RET: ההזמנה לא נמצאה'; end if;
  return jsonb_build_object('deal_id', d.id, 'deal_no', d.deal_no, 'customer', d.customer_name, 'tail9', d.customer_tail9, 'status', d.status, 'total', d.total_sell,
    'paid', public.crm_deal_paid(d.id),
    'back', (select coalesce(sum(r.amount), 0) from crm_returns r where r.deal_id = d.id and r.cancelled_at is null),
    'lines', coalesce((select jsonb_agg(jsonb_build_object('lid', l ->> 'lid', 'sku', nullif(l ->> 'sku', ''), 'desc', l ->> 'desc', 'size', nullif(l ->> 'size', ''), 'unit', nullif(l ->> 'unit', ''),
        'qty', x.qty, 'sell', x.sell, 'delivered', x.dlv, 'returned', x.ret, 'left', greatest(x.qty - x.ret, 0)) order by ord)
      from jsonb_array_elements(coalesce(d.lines, '[]'::jsonb)) with ordinality e(l, ord)
      cross join lateral (select coalesce(nullif(l ->> 'qty', '')::numeric, 0) qty, coalesce(nullif(l ->> 'sell', '')::numeric, 0) sell,
        case when (l ->> 'delivered_qty') ~ '^[0-9.]+$' then (l ->> 'delivered_qty')::numeric else 0 end dlv,
        (select coalesce(sum((rl ->> 'qty')::numeric), 0) from crm_returns r cross join lateral jsonb_array_elements(r.lines) rl
          where r.deal_id = d.id and r.cancelled_at is null and rl ->> 'lid' = l ->> 'lid') ret) x
      where coalesce(l ->> 'lid', '') <> ''), '[]'::jsonb));
end $$;
revoke all on function public.crm_return_sheet(bigint) from public, anon;
grant execute on function public.crm_return_sheet(bigint) to authenticated, service_role;

create or replace function public.crm_return_open(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  me text := public.crm_me(); nm text; d crm_deals; sh jsonb; e jsonb; sl jsonb;
  ls jsonb := '[]'::jsonb; tot numeric := 0; q numeric; amt numeric; paid numeric; back numeric;
  how text := coalesce(p ->> 'money_how', ''); gto text := coalesce(nullif(p ->> 'goods_to', ''), 'stock'); cond text := coalesce(nullif(p ->> 'condition', ''), 'ok');
  why text := btrim(coalesce(p ->> 'reason', '')); gtext text := nullif(btrim(coalesce(p ->> 'goods_text', '')), '');
  cname text; t9 text; v_id bigint; v_no text; v_task bigint; said text; HOW_HE jsonb := '{"card":"לכרטיס האשראי","cash":"במזומן","transfer":"בהעברה בנקאית","cheque":"בצ׳ק","credit":"נשאר כזכות ללקוח","none":"בלי כסף"}';
begin
  if me is null then raise exception 'RET: הכניסה פגה. לרענן את הדף ולהיכנס שוב'; end if;
  select name into nm from crm_staff where lower(email) = lower(me) limit 1;
  if length(why) < 2 then raise exception 'RET: חסרה סיבת ההחזרה'; end if;
  if how not in ('card', 'cash', 'transfer', 'cheque', 'credit', 'none') then raise exception 'RET: לבחור איך הכסף חוזר ללקוח'; end if;
  if gto not in ('stock', 'supplier', 'scrap', 'none') then raise exception 'RET: לבחור לאן הסחורה הולכת'; end if;
  if cond not in ('ok', 'damaged') then raise exception 'RET: מצב הסחורה לא ברור'; end if;

  if nullif(p ->> 'deal_id', '') is not null then
    select * into d from crm_deals where id = (p ->> 'deal_id')::bigint for update;
    if d.id is null then raise exception 'RET: ההזמנה לא נמצאה'; end if;
    if d.status = 'cancelled' then raise exception 'RET: ההזמנה % בוטלה. החזרה רושמים רק על הזמנה פעילה', d.deal_no; end if;
    sh := public.crm_return_sheet(d.id); cname := d.customer_name; t9 := d.customer_tail9;
    for e in select * from jsonb_array_elements(coalesce(p -> 'lines', '[]'::jsonb)) loop
      q := nullif(e ->> 'qty', '')::numeric; if q is null or q <= 0 then continue; end if;
      select x into sl from jsonb_array_elements(sh -> 'lines') x where x ->> 'lid' = e ->> 'lid' limit 1;
      if sl is null then raise exception 'RET: שורה שלא קיימת בהזמנה %', d.deal_no; end if;
      if q > (sl ->> 'left')::numeric + 0.001 then
        raise exception 'RET: "%": נמכרו % וכבר חזרו %. אי אפשר להחזיר %', left(sl ->> 'desc', 50), sl ->> 'qty', sl ->> 'returned', trim(to_char(q, 'FM999990.##'), '.');
      end if;
      ls := ls || jsonb_build_object('lid', sl ->> 'lid', 'sku', sl ->> 'sku', 'desc', sl ->> 'desc', 'size', sl ->> 'size', 'unit', sl ->> 'unit', 'qty', q,
        'sell', (sl ->> 'sell')::numeric, 'total', round(q * (sl ->> 'sell')::numeric, 2));
      tot := tot + round(q * (sl ->> 'sell')::numeric, 2);
    end loop;
    if jsonb_array_length(ls) = 0 then raise exception 'RET: לבחור מה חוזר: איזה פריט וכמה'; end if;
  else
    cname := btrim(coalesce(p ->> 'customer_name', '')); t9 := nullif(right(regexp_replace(coalesce(p ->> 'tail9', ''), '\D', '', 'g'), 9), '');
    if length(cname) < 2 then raise exception 'RET: חסר שם הלקוח'; end if;
    if t9 is not null and t9 !~ '^[0-9]{9}$' then t9 := null; end if;
    if gtext is null or length(gtext) < 3 then raise exception 'RET: לכתוב מה חוזר'; end if;
    tot := coalesce(nullif(p ->> 'goods_total', '')::numeric, 0);
    if tot < 0 or tot > 200000 then raise exception 'RET: שווי הסחורה לא תקין'; end if;
  end if;

  amt := case when how = 'none' then 0 else round(coalesce(nullif(p ->> 'amount', '')::numeric, tot), 2) end;
  if amt < 0 or amt > 200000 then raise exception 'RET: סכום לא תקין'; end if;
  if tot > 0 and amt > tot + 0.01 then raise exception 'RET: הסכום (₪%) גבוה משווי הסחורה שחוזרת (₪%)', trim(to_char(amt, 'FM999G999G990D00')), trim(to_char(tot, 'FM999G999G990D00')); end if;
  if how = 'card' and t9 is null and amt > 0 then raise exception 'RET: להחזר לכרטיס צריך את הטלפון של הלקוח'; end if;
  -- money that goes back must have come in; a credit left on the customer's account only lowers what they owe
  if d.id is not null and amt > 0 and how <> 'credit' then
    paid := (sh ->> 'paid')::numeric; back := (sh ->> 'back')::numeric;
    if amt > paid - back + 0.01 then
      raise exception 'RET: %', 'על הזמנה ' || d.deal_no || ' שולמו ₪' || trim(to_char(paid, 'FM999G999G990D00'))
        || case when back > 0 then ' וכבר הוחזרו ₪' || trim(to_char(back, 'FM999G999G990D00')) else '' end || '. אי אפשר להחזיר ₪' || trim(to_char(amt, 'FM999G999G990D00'));
    end if;
  end if;

  v_no := 'R' || lpad(nextval('crm_returns_no')::text, 4, '0');
  insert into crm_returns (ret_no, "by", by_name, deal_id, deal_no, customer_name, tail9, lines, goods_text, goods_total, reason, note, condition, goods_to, money_how, amount,
      goods_at, goods_by, money_at, money_by, money_ref)
    values (v_no, me, nm, d.id, d.deal_no, cname, t9, ls, gtext, tot, why, nullif(btrim(coalesce(p ->> 'note', '')), ''), cond, gto, how, amt,
      case when gto = 'none' then now() end, case when gto = 'none' then 'לא יצאה מאיתנו' end,
      case when how in ('none', 'credit') or amt = 0 then now() end, case when how in ('none', 'credit') or amt = 0 then coalesce(nm, me) end,
      case when how = 'credit' then 'נשאר כזכות ללקוח' when how = 'none' or amt = 0 then 'בלי כסף' end)
    returning id into v_id;

  said := 'החזרה ' || v_no || ' · ' || cname || case when d.id is not null then ' · הזמנה ' || d.deal_no else '' end || ': '
    || case when jsonb_array_length(ls) > 0 then (select string_agg(trim(to_char((x ->> 'qty')::numeric, 'FM999990.##'), '.') || ' × ' || left(x ->> 'desc', 40), ', ') from jsonb_array_elements(ls) x) else left(gtext, 120) end
    || ' (' || why || '). להוציא חשבונית זיכוי בפריוריטי'
    || case when tot > 0 then ' על ₪' || trim(to_char(tot, 'FM999G999G990D00')) else '' end
    || case when amt > 0 and how <> 'credit' then '. להחזיר ללקוח ₪' || trim(to_char(amt, 'FM999G999G990D00')) || ' ' || (HOW_HE ->> how) || case when how = 'card' then ' (במסך הקופה)' else '' end
            when how = 'credit' then '. ₪' || trim(to_char(amt, 'FM999G999G990D00')) || ' נשארים כזכות ללקוח'
            else '' end
    || case when tot > amt + 0.01 and how <> 'none' then '. ₪' || trim(to_char(tot - amt, 'FM999G999G990D00')) || ' לא מוחזרים: לתעד למה' else '' end
    || '. לסמן כל צעד ב-CRM > החזרות.';
  insert into crm_tasks (tail9, text, due, "by") values (t9, said, now(), 'החזרות') returning id into v_task;
  update crm_returns set task_id = v_task where id = v_id;
  insert into crm_audit (who, action, detail) values (me, 'return_open', jsonb_build_object('id', v_id, 'ret_no', v_no, 'deal_no', d.deal_no, 'goods_total', tot, 'amount', amt, 'how', how));
  return (select to_jsonb(r) from crm_returns r where r.id = v_id);
end $$;
revoke all on function public.crm_return_open(jsonb) from public, anon;
grant execute on function public.crm_return_open(jsonb) to authenticated;

-- closes the office task once nothing is left to do on a return
create or replace function public.crm_return_settle(p_id bigint) returns void
language plpgsql security definer set search_path to 'public' as $$
declare r crm_returns;
begin
  select * into r from crm_returns where id = p_id;
  if r.task_id is null then return; end if;
  if r.cancelled_at is not null or (r.goods_at is not null and r.money_at is not null and r.doc_at is not null and (r.goods_to <> 'supplier' or r.sup_at is not null)) then
    update crm_tasks set done_at = now(), done_by = case when r.cancelled_at is not null then 'ההחזרה בוטלה' else 'ההחזרה נסגרה' end where id = r.task_id and done_at is null;
  end if;
end $$;
revoke all on function public.crm_return_settle(bigint) from public, anon, authenticated;

create or replace function public.crm_return_step(p_id bigint, p_step text, p jsonb default '{}'::jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare me text := public.crm_me(); nm text; r crm_returns; ref text := nullif(btrim(coalesce(p ->> 'ref', '')), ''); moved int := 0;
begin
  if me is null then raise exception 'RET: הכניסה פגה. לרענן את הדף ולהיכנס שוב'; end if;
  select coalesce(name, me) into nm from crm_staff where lower(email) = lower(me) limit 1; nm := coalesce(nm, me);
  select * into r from crm_returns where id = p_id for update;
  if r.id is null then raise exception 'RET: ההחזרה לא נמצאה'; end if;
  if r.cancelled_at is not null then raise exception 'RET: ההחזרה הזאת בוטלה'; end if;

  if p_step = 'goods' then
    if r.goods_at is not null then raise exception 'RET: כבר סומן שהסחורה חזרה'; end if;
    update crm_returns set goods_at = now(), goods_by = nm where id = p_id;
    -- sellable goods that came back are stock again; damaged goods and goods on their way to the supplier are not
    if r.goods_to = 'stock' and r.condition = 'ok' then
      insert into crm_stock_moves ("by", by_name, kind, deal_id, sku, descr, qty, unit, dest, customer_name, note)
      select me, nm, 'in', r.deal_id, x ->> 'sku', x ->> 'desc', (x ->> 'qty')::numeric, x ->> 'unit', 'stock', r.customer_name, 'החזרה ' || r.ret_no
      from jsonb_array_elements(r.lines) x where (x ->> 'qty')::numeric > 0;
      get diagnostics moved = row_count;
    end if;
  elsif p_step = 'money' then
    if r.money_at is not null then raise exception 'RET: כבר סומן שהכסף הוחזר'; end if;
    update crm_returns set money_at = now(), money_by = nm, money_ref = ref where id = p_id;
  elsif p_step = 'doc' then
    if r.doc_at is not null then raise exception 'RET: כבר נרשמה חשבונית זיכוי %', r.doc_no; end if;
    if ref is null or length(ref) < 2 then raise exception 'RET: להקליד את מספר חשבונית הזיכוי'; end if;
    update crm_returns set doc_no = left(ref, 40), doc_at = now(), doc_by = nm where id = p_id;
  elsif p_step = 'supplier' then
    if r.goods_to <> 'supplier' then raise exception 'RET: הסחורה הזאת לא חוזרת לספק'; end if;
    if r.sup_at is not null then raise exception 'RET: כבר סומן שהספק זיכה'; end if;
    update crm_returns set sup_at = now(), sup_by = nm, sup_ref = ref where id = p_id;
  elsif p_step = 'cancel' then
    if r.money_at is not null and r.amount > 0 and r.money_how not in ('none', 'credit') then raise exception 'RET: הכסף כבר הוחזר ללקוח, אי אפשר לבטל את ההחזרה'; end if;
    if ref is null or length(ref) < 3 then raise exception 'RET: לכתוב למה מבטלים'; end if;
    update crm_returns set cancelled_at = now(), cancelled_by = nm, cancel_note = ref where id = p_id;
    update crm_stock_moves set void_at = now(), void_by = me where note = 'החזרה ' || r.ret_no and receipt_id is null and void_at is null;
  else
    raise exception 'RET: צעד לא מוכר';
  end if;
  perform public.crm_return_settle(p_id);
  insert into crm_audit (who, action, detail) values (me, 'return_' || p_step, jsonb_build_object('id', p_id, 'ret_no', r.ret_no, 'ref', ref));
  return (select to_jsonb(x) || jsonb_build_object('moved', moved) from crm_returns x where x.id = p_id);
end $$;
revoke all on function public.crm_return_step(bigint, text, jsonb) from public, anon;
grant execute on function public.crm_return_step(bigint, text, jsonb) to authenticated;

-- a card refund made in the till (crm_refunds, written only by crm-refund) closes the money step of the matching return,
-- and when the office closed that refund with its credit note, the return's document step closes with it
create or replace function public.crm_returns_sync() returns int
language plpgsql security definer set search_path to 'public' as $$
declare r record; f record; n int := 0;
begin
  if public.crm_me() is null and session_user <> 'postgres' and coalesce(auth.role(), '') <> 'service_role' then raise exception 'staff only'; end if;
  for r in select * from crm_returns where cancelled_at is null and money_how = 'card' and money_at is null and tail9 is not null and amount > 0 loop
    select x.* into f from crm_refunds x where x.status = 'done' and x.tail9 = r.tail9 and x.at >= r.at - interval '1 hour' and abs(x.amount - r.amount) < 0.01
      and not exists (select 1 from crm_returns y where y.refund_id = x.id) order by x.at limit 1;
    if f.id is not null then
      update crm_returns set money_at = f.at, money_by = f."by", refund_id = f.id, money_ref = 'החזר לכרטיס' || coalesce(' ' || f.refund_index, '') where id = r.id;
      perform public.crm_return_settle(r.id); n := n + 1;
    end if;
  end loop;
  for r in select t.id, x.resolved_at, x.resolved_by, x.id as fid from crm_returns t join crm_refunds x on x.id = t.refund_id where t.cancelled_at is null and t.doc_at is null and x.resolved_at is not null loop
    update crm_returns set doc_at = r.resolved_at, doc_by = r.resolved_by, doc_no = 'נסגר בקופה, החזר ' || r.fid where id = r.id;
    perform public.crm_return_settle(r.id); n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.crm_returns_sync() from public, anon;
grant execute on function public.crm_returns_sync() to authenticated, service_role;

create or replace function public.crm_return_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'ret_goods'::text, 'החזרה ← הסחורה חזרה', 'retgoods:' || r.id, r.ret_no || ' · ' || r.customer_name || ': הסחורה עוד לא חזרה אלינו',
         r.goods_total, coalesce(r.by_name, 'משרד'), r.at, r.at + interval '7 days', r.at + interval '7 days' < now(), r.tail9, 'returns'
  from crm_returns r where r.cancelled_at is null and r.goods_at is null
  union all
  select 'ret_money', 'החזרה ← הכסף ללקוח', 'retmoney:' || r.id,
         r.ret_no || ' · ' || r.customer_name || ': להחזיר ' || case r.money_how when 'card' then 'לכרטיס האשראי' when 'cash' then 'במזומן' when 'transfer' then 'בהעברה' else 'בצ׳ק' end,
         r.amount, 'משרד', coalesce(r.goods_at, r.at), coalesce(r.goods_at, r.at) + interval '3 days', r.goods_at is not null and r.goods_at + interval '3 days' < now(), r.tail9, 'returns'
  from crm_returns r where r.cancelled_at is null and r.money_at is null and r.amount > 0
  union all
  -- a return whose money went back to a card is asked for its credit note by the refund's own loop, not twice
  select 'ret_credit', 'החזרה ← חשבונית זיכוי', 'retdoc:' || r.id, r.ret_no || ' · ' || r.customer_name || ': חשבונית זיכוי בפריוריטי',
         greatest(r.goods_total, r.amount), 'משרד', r.at, r.at + interval '3 days', r.at + interval '3 days' < now(), r.tail9, 'returns'
  from crm_returns r where r.cancelled_at is null and r.doc_at is null and r.refund_id is null and greatest(r.goods_total, r.amount) > 0
  union all
  select 'ret_supplier', 'החזרה ← זיכוי מהספק', 'retsup:' || r.id, r.ret_no || ' · ' || r.customer_name || ': הסחורה חוזרת לספק, לקבל ממנו זיכוי',
         null::numeric, 'משרד', r.goods_at, r.goods_at + interval '14 days', r.goods_at + interval '14 days' < now(), r.tail9, 'returns'
  from crm_returns r where r.cancelled_at is null and r.goods_to = 'supplier' and r.goods_at is not null and r.sup_at is null
$$;
revoke all on function public.crm_return_loops() from public, anon;
grant execute on function public.crm_return_loops() to authenticated, service_role;

-- join the open loops
do $$
declare src text := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
begin
  if position('crm_return_loops' in src) = 0 then
    execute replace(src, 'union all select c.* from public.crm_cross_checks() c',
      'union all select q.* from public.crm_return_loops() q' || E'\n    ' || 'union all select c.* from public.crm_cross_checks() c');
  end if;
end $$;

-- the daily picture: money and document of a return sit with money, the goods and the supplier's credit with suppliers and goods
create or replace function public.crm_status_group(k text) returns text language sql immutable as $$
  select case
    when k in ('receipt', 'credit', 'proof', 'deal_invoice', 'doc_send', 'ret_money', 'ret_credit') or k like 'chq%' then 'money'
    when k in ('po_ack', 'po_cancel', 'po_goods', 'po_invoice', 'supinv', 'rc_count', 'ret_goods', 'ret_supplier') then 'buy'
    when k like 'dlv%' then 'dlv'
    else 'check' end
$$;

-- every quarter of an hour: card refunds made in the till close their returns
do $$ begin
  if not exists (select 1 from cron.job where jobname = 'crm-returns-sync') then
    perform cron.schedule('crm-returns-sync', '*/15 * * * *', 'select public.crm_returns_sync()');
  end if;
end $$;
