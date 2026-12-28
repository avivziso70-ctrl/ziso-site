-- crm_pay_ways.sql (22.12.2026)
-- Aviv 22.12.2026: "תן לו את כל האופציות" and "לא רק משה, כל היוזרים": from their own Claude every staff member can charge a
-- card in three ways: the shop terminal, the internet terminal (our payment page), or a link to the customer's WhatsApp.
-- Until now only the terminal knew about its own charges. This file makes the three ways know of each other:
--   crm_pay_gate          asked before a payment request is opened: is the terminal holding this very payment, is there an
--                         open request for it already, was the same sum paid by card in the last day
--   crm_term_closes_link  a charge the terminal approved closes the open request of the same payment, so it cannot be paid too
--   crm_pay_twice_loops   the same customer and sum paid by card twice, once at least through a request: an open item
--                         (pay_twice, ref paytwice:<request>:<till row or request>) until a person closes it or money went back
-- "The same payment" = the same sum, and the same customer or the same order. Two known, different orders are two payments.
-- Needs crm_terminal_unknown.sql and crm_pay_open.sql. No DROP, no DELETE.

create or replace function public.crm_pay_same(p_tail9 text, p_deal bigint, p_amount numeric, q_tail9 text, q_deal bigint, q_amount numeric) returns boolean
language sql immutable as $$
  select p_amount = q_amount and case when p_deal is not null and q_deal is not null then p_deal = q_deal
                                      else coalesce(p_tail9 = q_tail9, false) end
$$;

-- Requests that can still be paid, with the order their till row names. Requests of the online shop are not staff charges.
create or replace function public.crm_pay_requests_open() returns table (id bigint, pr_id text, pr_link text, pay_token text, tail9 text, amount numeric, payments int, created_at timestamptz, deal_id bigint, taking_id bigint)
language sql stable security definer set search_path to 'public' as $$
  select r.id::bigint, r.pr_id::text, r.pr_link::text, r.pay_token::text, r.tail9::text, r.amount::numeric, r.payments::int, r.created_at, t.deal_id, t.id
    from crm_pay_requests r
    left join lateral (select x.id, x.deal_id from crm_takings x where x.pay_pr_id = r.pr_id and x.cancelled_at is null order by x.id desc limit 1) t on true
   where r.status = 'created' and not coalesce(r.test, false) and r.created_at > now() - interval '60 days'
     and coalesce(r.pr_link, '') <> ''
     and not exists (select 1 from shop_orders o where o.pay_request_id = r.id)
$$;
revoke all on function public.crm_pay_requests_open() from public, anon, authenticated;

create or replace function public.crm_pay_gate(p_tail9 text, p_amount numeric, p_deal bigint default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $function$
declare t9 text := nullif(right(regexp_replace(coalesce(p_tail9, ''), '\D', '', 'g'), 9), ''); j public.crm_terminal_jobs; r record; at_ text; res jsonb := '{}'::jsonb;
begin
  if public.crm_me() is null and coalesce(auth.role(), '') <> 'service_role' then raise exception 'not allowed' using errcode = '42501'; end if;
  -- 1. the terminal has this payment now, or took it (or may have) and nobody wrote or checked it. A charge with no
  -- customer and no order is compared by the sum alone: it may be this one.
  select * into j from (
    select x.* from public.crm_terminal_jobs x where x.status in ('queued', 'running') and x.created_at > now() - interval '15 minutes'
    union all select y.* from public.crm_terminal_open() y) z
   where public.crm_pay_same(t9, p_deal, p_amount, z.tail9, z.deal_id, z.amount) or (z.amount = p_amount and z.tail9 is null and z.deal_id is null)
   order by z.id desc limit 1;
  if j.id is not null then
    at_ := to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem',
                   case when (j.created_at at time zone 'Asia/Jerusalem')::date = (now() at time zone 'Asia/Jerusalem')::date then 'HH24:MI' else 'DD.MM HH24:MI' end);
    return jsonb_build_object('refused', 'חיוב של ₪' || trim(to_char(j.amount, 'FM999G999G990D00')) || coalesce(' של ' || j.payer_name, '') || ' מ-' || at_ || case
      when j.status in ('queued', 'running') then ' מחכה עכשיו לכרטיס במסוף בעסק. לא נפתחה בקשת תשלום. קודם מסיימים או מבטלים אותו במסוף'
      when j.unknown and j.checked_at is null then ' לא קיבל תשובה ברורה מהמסוף, ולא ידוע אם עבר. לא נפתחה בקשת תשלום, כדי שהלקוח לא ישלם פעמיים. קודם סוגרים אותו בקופה, בתיבה שבראש המסך'
      else ' כבר עבר במסוף ועוד לא נרשם בקופה. לא נפתחה בקשת תשלום. קודם רושמים אותו בקופה' end);
  end if;
  -- 2. an open request of this very payment: it is used again, a second one is not opened
  select o.* into r from public.crm_pay_requests_open() o where public.crm_pay_same(t9, p_deal, p_amount, o.tail9, o.deal_id, o.amount) order by o.id desc limit 1;
  if found then
    res := res || jsonb_build_object('open', jsonb_build_object('id', r.id, 'pr_id', r.pr_id, 'pr_link', r.pr_link, 'pay_token', r.pay_token, 'payments', r.payments, 'taking_id', r.taking_id, 'deal_id', r.deal_id));
  end if;
  -- 3. the same sum was paid by card in the last day: a person says if this is one more payment
  select x.paid, x.how into r from (
    select coalesce(q.paid_at, q.created_at) paid, 'בקישור או בדף התשלום'::text how from crm_pay_requests q
      left join lateral (select k.deal_id from crm_takings k where k.pay_pr_id = q.pr_id and k.cancelled_at is null order by k.id desc limit 1) kt on true
     where q.status = 'paid' and not coalesce(q.test, false) and public.crm_pay_same(t9, p_deal, p_amount, q.tail9::text, kt.deal_id, q.amount)
    union all
    select k.at, 'במסוף בעסק' from crm_takings k where k.method = 'card_terminal' and k.cancelled_at is null and public.crm_pay_same(t9, p_deal, p_amount, k.tail9, k.deal_id, k.amount)) x
   where x.paid > now() - interval '24 hours' order by x.paid desc limit 1;
  if found then
    res := res || jsonb_build_object('paid', 'הלקוח כבר שילם ₪' || trim(to_char(p_amount, 'FM999G999G990D00')) || ' ' || r.how || ' ב-' || to_char(r.paid at time zone 'Asia/Jerusalem', 'HH24:MI'));
  end if;
  return res;
end $function$;
revoke all on function public.crm_pay_gate(text, numeric, bigint) from public, anon;
grant execute on function public.crm_pay_gate(text, numeric, bigint) to authenticated, service_role;

-- The terminal approved: the open request of the same payment is closed, with its till row. If the customer pays it in that
-- very minute all the same, crm_pay_paid brings the row back and pay_twice below says so. Never blocks the approval.
create or replace function public.crm_term_closes_link() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
declare r record;
begin
  begin
    for r in select o.* from public.crm_pay_requests_open() o where public.crm_pay_same(new.tail9, new.deal_id, new.amount, o.tail9, o.deal_id, o.amount) loop
      update crm_takings set cancelled_at = now(), cancelled_by = 'auto: terminal', cancel_note = 'נסגר לבד: אותו סכום חויב במסוף בעסק'
       where id = r.taking_id and method = 'card_link' and paid_at is null and cancelled_at is null;
      update crm_pay_requests set status = 'cancelled' where id = r.id and status = 'created';
      insert into crm_audit (who, action, tail9, detail) values (new."by", 'pay_link_superseded', r.tail9, jsonb_build_object('id', r.id, 'taking_id', r.taking_id, 'job', new.id, 'amount', new.amount));
    end loop;
  exception when others then raise warning 'crm_term_closes_link: %', sqlerrm;
  end;
  return null;
end $function$;
revoke all on function public.crm_term_closes_link() from public, anon, authenticated;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_term_closes_link' and tgrelid = 'public.crm_terminal_jobs'::regclass) then
    create trigger crm_term_closes_link after update of status on public.crm_terminal_jobs
      for each row when (new.status = 'approved' and old.status is distinct from 'approved') execute function public.crm_term_closes_link();
  end if;
end $$;

create or replace function public.crm_pay_twice_loops() returns table (kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  with req as (
    select q.id::bigint id, q.tail9::text tail9, q.amount::numeric amount, q.created_at, coalesce(q.paid_at, q.created_at) paid_at, t.deal_id, t.payer_name, t.by
      from crm_pay_requests q
      left join lateral (select k.deal_id, k.payer_name, k."by" as by from crm_takings k where k.pay_pr_id = q.pr_id and k.cancelled_at is null order by k.id desc limit 1) t on true
     where q.status = 'paid' and not coalesce(q.test, false) and q.paid_at >= timestamptz '2026-12-22 18:00+02'
  ), pairs as (
    select a.*, 't' || k.id as other, 'במסוף בעסק'::text how, k.at as other_at, k.tz_index, k.tz_day from req a
      join crm_takings k on k.method = 'card_terminal' and k.cancelled_at is null and public.crm_pay_same(a.tail9, a.deal_id, a.amount, k.tail9, k.deal_id, k.amount)
       and k.at between a.created_at - interval '1 day' and a.paid_at + interval '1 day'
    union all
    select a.*, 'r' || b.id, 'בבקשת תשלום נוספת', b.paid_at, null, null from req a
      join req b on b.id < a.id and public.crm_pay_same(a.tail9, a.deal_id, a.amount, b.tail9, b.deal_id, b.amount) and a.paid_at - b.paid_at < interval '1 day' and b.paid_at - a.paid_at < interval '1 day'
  )
  select 'pay_twice'::text, 'ייתכן חיוב כפול ← בדיקה', 'paytwice:' || p.id || ':' || p.other,
         coalesce(p.payer_name || ' · ', '') || '₪' || trim(to_char(p.amount, 'FM999G999G990D00')) || ' שולם פעמיים באשראי: בקישור או בדף התשלום ב-' || to_char(p.paid_at at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') ||
           ', וגם ' || p.how || ' ב-' || to_char(p.other_at at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || '. אם הלקוח חויב פעמיים על אותו דבר, להחזיר לו אחד מהם. אם אלה שני תשלומים שונים, לסמן "בוצע" במשימה שנפתחת על זה',
         p.amount, coalesce(s.name, 'משרד'), greatest(p.paid_at, p.other_at), greatest(p.paid_at, p.other_at), true, p.tail9, 'kupa'::text
    from pairs p left join crm_staff s on lower(s.email) = lower(p.by) and s.active
   where not exists (select 1 from crm_refunds f where f.status = 'done' and f.amount >= p.amount and f.at >= least(p.paid_at, p.other_at)
                       and ((p.tz_index is not null and f.tz_index = p.tz_index and f.tz_day = p.tz_day) or (f.tail9 is not null and f.tail9 = p.tail9)))
     and not public.crm_loop_closed_by_person('pay_twice', 'paytwice:' || p.id || ':' || p.other)
$$;
revoke all on function public.crm_pay_twice_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select po.* from public.crm_pay_open_loops() po';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_pay_twice_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops: apply crm_pay_open.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select pt.* from public.crm_pay_twice_loops() pt');
  end if;
  def := pg_get_functiondef('public.crm_status_group(text)'::regprocedure);
  if position('pay_twice' in def) = 0 then
    if position('''paid_said_no_till'')' in def) = 0 then raise exception 'crm_status_group: paid_said_no_till not found'; end if;
    execute replace(def, '''paid_said_no_till'')', '''paid_said_no_till'', ''pay_twice'')');
  end if;
end $do$;
