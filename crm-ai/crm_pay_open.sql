-- crm_pay_open.sql (22.12.2026)
-- Aviv 21.12.2026: "כל שקל יש לו כתובת... אין דברים באוויר". 22.12.2026: close follow-up of every movement, so each has its paper.
-- Two open ends around a payment the system heard about and never saw written. Both come from one morning (22.12): a card
-- charge was sent to the shop terminal twice and cancelled there twice, then the staff member said the customer had paid,
-- a record card was prepared for him and was never confirmed. Nothing was open anywhere.
--
--   term_cancel_open   a charge was sent to the terminal for a known customer and did not pass (cancelled, declined, failed,
--                      never taken), there is no later charge of that customer and sum, and no payment of that customer
--                      is written since. The customer may have paid another way.
--   paid_said_no_till  a staff member told their Claude that a customer paid, a record card was prepared and it was not
--                      carried out, and no payment of that customer is written since.
--
-- Both close by themselves once a payment of that customer is written (a till row, or a Priority receipt of the same sum
-- while Priority is the legal system). "The customer did not pay in the end" is a person's word: the task that is opened
-- for a stuck item is marked done by a person, and that closes it with their name and the time. Nothing expires by itself.
-- Read only: nothing here writes, blocks a charge or changes a till row. Needs crm_terminal_unknown.sql (the anchor below).

-- a payment of this customer written since p_from: a live till row of the customer or the order (any sum: the customer may
-- have paid a different amount or part of it; a payment link that was sent counts, it has its own follow-up), a till row
-- of the same payer name and sum when the customer has no card yet, or a Priority receipt of the same sum (0-5 days)
create or replace function public.crm_pay_seen(p_tail9 text, p_deal bigint, p_name text, p_amount numeric, p_from timestamptz) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from crm_takings t
                  where t.cancelled_at is null and t.at >= p_from - interval '1 minute'
                    and ((p_tail9 is not null and t.tail9 = p_tail9) or (p_deal is not null and t.deal_id = p_deal)
                         or (p_tail9 is null and p_deal is null and length(btrim(coalesce(p_name, ''))) >= 2
                             and btrim(t.payer_name) = btrim(p_name) and t.amount = p_amount)))
      or exists (select 1 from priority_receipts r join priority_customers c on c.cust_no = r.cust_no
                  where p_tail9 is not null and c.tail9 = p_tail9 and r.amount = p_amount
                    and r.date between (p_from at time zone 'Asia/Jerusalem')::date and (p_from at time zone 'Asia/Jerusalem')::date + 5)
$$;
revoke all on function public.crm_pay_seen(text, bigint, text, numeric, timestamptz) from public, anon, authenticated;

-- a Priority receipt of the same sum since that day, written under ANOTHER customer (22.12: one sale, the receipt went out
-- under a different name). It never closes the item, the name does not match and only a person knows whether it is the
-- same sale; but the item then asks that, and does not tell anyone to write the payment a second time.
create or replace function public.crm_pay_other_name(p_tail9 text, p_amount numeric, p_from timestamptz) returns text
language sql stable security definer set search_path to 'public' as $$
  select 'בפריוריטי יש מסמך על אותו סכום בשם אחר: ' || string_agg(x.doc || coalesce(' על שם ' || x.cust_name, '') || ' מ-' || to_char(x.date, 'DD.MM'), ', ' order by x.date, x.doc)
  from (select r.doc, r.cust_name, r.date from priority_receipts r left join priority_customers c on c.cust_no = r.cust_no
         where r.amount = p_amount and (p_tail9 is null or c.tail9 is distinct from p_tail9)
           and r.date between (p_from at time zone 'Asia/Jerusalem')::date and (p_from at time zone 'Asia/Jerusalem')::date + 5
           and not exists (select 1 from crm_takings t where t.doc_no = r.doc and t.cancelled_at is null)   -- already the paper of another payment
         order by r.date, r.doc limit 2) x
$$;
revoke all on function public.crm_pay_other_name(text, numeric, timestamptz) from public, anon, authenticated;

-- a person closed the item: the task opened for it (crm_loops_run) was marked done by a person, not by the system
create or replace function public.crm_loop_closed_by_person(p_kind text, p_ref text) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from crm_loop_alerts a join crm_tasks t on t.id = a.task_id
                  where a.kind = p_kind and a.ref = p_ref and t.done_at is not null and coalesce(t.done_by, '') not like 'auto:%')
$$;
revoke all on function public.crm_loop_closed_by_person(text, text) from public, anon, authenticated;

-- record cards that were prepared in a staff member's Claude and not carried out: only the last one of a customer and sum
create or replace function public.crm_pay_said_cards() returns table (
  id uuid, email text, state text, created_at timestamptz, amount numeric, tail9 text, deal_id bigint, payer text, method text)
language sql stable security definer set search_path to 'public' as $$
  with c as (
    select k.id, k.email, k.state, k.created_at,
           case when k.act -> 'do' ->> 'amount' ~ '^[0-9]+(\.[0-9]+)?$' then (k.act -> 'do' ->> 'amount')::numeric end amount,
           nullif(k.act -> 'do' ->> 'tail9', '') tail9,
           case when k.act -> 'do' ->> 'deal_id' ~ '^[0-9]+$' then (k.act -> 'do' ->> 'deal_id')::bigint end deal_id,
           nullif(btrim(coalesce(k.act -> 'do' ->> 'payer_name', k.act -> 'do' ->> 'cust_name', '')), '') payer,
           k.act -> 'do' ->> 'method' method
    from crm_mcp_cards k
    where k.kind = 'taking' and k.created_at >= timestamptz '2026-12-22 00:00+02')
  select c.* from c
   where c.state in ('new', 'busy', 'fail', 'refused') and c.amount > 0
     and c.created_at < now() - interval '10 minutes'
     and not exists (select 1 from c x where x.created_at > c.created_at and x.amount = c.amount
                       and coalesce(x.tail9, x.payer, '') = coalesce(c.tail9, c.payer, ''))
     and not public.crm_pay_seen(c.tail9, c.deal_id, c.payer, c.amount, c.created_at)
     and not public.crm_loop_closed_by_person('paid_said_no_till', 'paysaid:' || c.id)
$$;
revoke all on function public.crm_pay_said_cards() from public, anon, authenticated;

create or replace function public.crm_pay_open_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'paid_said_no_till'::text, 'נאמר ששולם ← רישום בקופה', 'paysaid:' || c.id,
         coalesce(s.name || ' · ', '') || '₪' || trim(to_char(c.amount, 'FM999G999G990D00')) || coalesce(' של ' || c.payer, '') || ', ' ||
           to_char(c.created_at at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || ': נאמר לקלוד שהלקוח שילם, והרישום לא בוצע. לא נמצא תשלום רשום על שם הלקוח. ' ||
           case when o.said is not null then o.said || '. אם זו אותה מכירה, לא לרשום שוב ולא לחייב שוב, ולסמן "בוצע" במשימה שנפתחת על זה. אם זו מכירה אחרת, לרשום בקופה'
                when c.state = 'new' and c.created_at > now() - interval '23 hours' then 'לאשר את הכרטיס אצל קלוד, או לרשום בקופה'
                else 'לבקש מקלוד לרשום שוב, או לרשום בקופה' end ||
           '. אם בסוף לא שולם, לסמן "בוצע" במשימה שנפתחת על זה',
         c.amount, coalesce(s.name, 'משרד'), c.created_at, c.created_at + interval '30 minutes', c.created_at < now() - interval '30 minutes', c.tail9, 'kupa'::text
  from public.crm_pay_said_cards() c
  left join crm_staff s on lower(s.email) = lower(c.email) and s.active
  left join lateral (select public.crm_pay_other_name(c.tail9, c.amount, c.created_at) said) o on true
  union all
  select 'term_cancel_open'::text, 'חיוב שלא עבר ← תשלום', 'termcancel:' || j.id,
         coalesce(s.name || ' · ', '') || '₪' || trim(to_char(j.amount, 'FM999G999G990D00')) || coalesce(' של ' || j.payer_name, '') || ' במסוף, ' ||
           to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || ': ' ||
           case j.status when 'cancelled' then 'החיוב בוטל במסוף' when 'declined' then 'הכרטיס סורב' else 'החיוב לא עבר' end ||
           ', ואין רישום של תשלום מהלקוח. ' || coalesce(o.said || '. אם זו אותה מכירה, לא לחייב שוב ולא לרשום שוב, ולסמן "בוצע" במשימה שנפתחת על זה. ', '') || 'אם שילם בדרך אחרת, לרשום בקופה. אם לא שילם, לסמן "בוצע" במשימה שנפתחת על זה',
         j.amount, coalesce(s.name, 'משרד'), coalesce(j.done_at, j.created_at), coalesce(j.done_at, j.created_at) + interval '30 minutes',
         coalesce(j.done_at, j.created_at) < now() - interval '30 minutes', j.tail9, 'kupa'::text
  from crm_terminal_jobs j
  left join crm_staff s on lower(s.email) = lower(j.by) and s.active
  left join lateral (select public.crm_pay_other_name(j.tail9, j.amount, j.created_at) said) o on true
  where j.created_at >= timestamptz '2026-12-22 00:00+02'
    and j.status in ('cancelled', 'declined', 'failed', 'expired', 'busy')
    and (not j.unknown or j.checked_result = 'not_charged')            -- an unclear charge nobody checked is term_check's
    and (j.tail9 is not null or j.deal_id is not null)                -- a charge with no customer has nobody to ask about
    and coalesce(j.done_at, j.created_at) < now() - interval '10 minutes'
    and not exists (select 1 from crm_terminal_jobs k where k.id > j.id and k.amount = j.amount   -- a later try carries it
                     and ((j.tail9 is not null and k.tail9 = j.tail9) or (j.deal_id is not null and k.deal_id = j.deal_id)))
    and not public.crm_pay_seen(j.tail9, j.deal_id, j.payer_name, j.amount, j.created_at)
    and not exists (select 1 from public.crm_pay_said_cards() c                                    -- one item per event
                     where c.created_at >= j.created_at and ((j.tail9 is not null and c.tail9 = j.tail9) or (j.deal_id is not null and c.deal_id = j.deal_id)))
    and not public.crm_loop_closed_by_person('term_cancel_open', 'termcancel:' || j.id)
$$;
revoke all on function public.crm_pay_open_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select tc.* from public.crm_term_check_loops() tc';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_pay_open_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops has no terminal loops yet: apply crm_terminal_unknown.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select po.* from public.crm_pay_open_loops() po');
  end if;
  def := pg_get_functiondef('public.crm_status_group(text)'::regprocedure);
  if position('paid_said_no_till' in def) = 0 then
    if position('''term_check'')' in def) = 0 then raise exception 'crm_status_group: term_check not found'; end if;
    execute replace(def, '''term_check'')', '''term_check'', ''term_cancel_open'', ''paid_said_no_till'')');
  end if;
end $do$;
