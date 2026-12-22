-- A card charge on the terminal is never repeated blind (Aviv 22.12.2026, after an outside review: "אם יש לו טיפ טוב. תתקן").
-- The hole: the terminal approves, the answer is lost (network, a closed page, the agent), and someone presses again, from
-- the till, the CRM chat or a staff Claude. Until now the words said "check before charging again" and nothing stopped it.
--
-- One queue already serves the three screens (crm_terminal_jobs), so the lock sits here, where a charge is sent:
--   * A job knows what it was for: the payer, the customer and the order (crm_terminal_charge_for). An old page that still
--     calls crm_terminal_charge sends a job with no context; the lock by amount still holds for it.
--   * unknown: the terminal gave no clear answer (no answer, an answer that does not fit, the agent went silent). It is
--     NOT "nothing was charged", and time passing does not make it so. While such a job is open NO new charge is sent to
--     the terminal, in any amount (a second try split into two sums is a second try), until a staff member looked at the
--     list of charges and marked the job: charged / not charged (crm_terminal_check).
--   * approved and not written in the till: refused are the same amount, the same order and the same customer, until the
--     payment is written. Written = a till row that names this job (crm_takings.term_job). A row of another order or
--     another customer never closes it, whatever its amount.
--   * a late answer from the agent still lands on a job the sweep had given up on. A late approval lands even after a
--     person marked "not charged": the job opens again as charged and not written, and says so.
-- Two real charges of the same amount stay possible: the first is written within seconds, and then nothing is refused.
-- An open job is also an open loop (term_check), so it is chased until closed. Nothing here expires by itself.
-- No DROP, no DELETE.

-- Jobs from before this change were written in the till without the job's number. On the first run only, an approved job
-- that has a card-terminal row of its amount from its own time is closed as recorded; later runs touch nothing.
do $$
declare first_run boolean := not exists (select 1 from information_schema.columns
                                          where table_schema = 'public' and table_name = 'crm_terminal_jobs' and column_name = 'unknown');
begin
  alter table public.crm_terminal_jobs add column if not exists unknown boolean not null default false;
  alter table public.crm_terminal_jobs add column if not exists checked_at timestamptz;
  alter table public.crm_terminal_jobs add column if not exists checked_by text;
  alter table public.crm_terminal_jobs add column if not exists checked_result text;
  alter table public.crm_terminal_jobs add column if not exists payer_name text;   -- what the charge was for, as the sender said it
  alter table public.crm_terminal_jobs add column if not exists tail9 text;
  alter table public.crm_terminal_jobs add column if not exists deal_id bigint;
  if not exists (select 1 from pg_constraint where conname = 'crm_terminal_jobs_checked_result_check') then
    alter table public.crm_terminal_jobs add constraint crm_terminal_jobs_checked_result_check
      check (checked_result is null or checked_result in ('charged', 'not_charged', 'recorded'));
  end if;
  if first_run then
    update public.crm_terminal_jobs j set checked_at = now(), checked_by = 'system: before the lock', checked_result = 'recorded'
     where j.status = 'approved' and j.checked_at is null and exists (
       select 1 from public.crm_takings t where t.cancelled_at is null and t.method = 'card_terminal' and t.amount = j.amount
          and t.at >= coalesce(j.claimed_at, j.created_at) - interval '1 minute' and t.at < coalesce(j.done_at, j.created_at) + interval '24 hours');
  end if;
end $$;
alter table public.crm_takings add column if not exists term_job bigint;   -- the terminal job this payment came from
-- a charge whose till row was cancelled: who said the money went back to the customer, and when
alter table public.crm_terminal_jobs add column if not exists back_at timestamptz;
alter table public.crm_terminal_jobs add column if not exists back_by text;
create index if not exists crm_takings_term_job on public.crm_takings (term_job) where term_job is not null;

-- Does a till row fit a job? The same amount, and never another order or another customer than the job was sent for.
create or replace function public.crm_terminal_fits(j public.crm_terminal_jobs, p_amount numeric, p_deal bigint, p_tail9 text) returns boolean
language sql immutable as $$
  select j.amount = p_amount and (j.deal_id is null or p_deal is null or j.deal_id = p_deal)
     and (j.tail9 is null or p_tail9 is null or j.tail9 = p_tail9)
$$;

-- A payment row may name only a job it fits and that no other live row names: a wrong number is dropped, never a reason to
-- lose the row (the money was taken; the row must be saved). The job then stays open and is closed by a person.
-- Only a card row of the terminal is the record of a terminal charge (a cash row is other money), and only of a charge
-- that passed or may have passed (never of one the terminal refused). A row that names the charge and leaves the order or
-- the customer empty gets them from the charge: it was sent for that order, so that is where its money belongs.
create or replace function public.crm_takings_term_job_fix() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
declare j public.crm_terminal_jobs;
begin
  if new.term_job is null then return new; end if;
  select * into j from public.crm_terminal_jobs where id = new.term_job;
  if j.id is null or new.method is distinct from 'card_terminal' or not (j.status = 'approved' or j.unknown)
     or not public.crm_terminal_fits(j, new.amount, new.deal_id, new.tail9)
     or exists (select 1 from public.crm_takings t where t.term_job = new.term_job and t.cancelled_at is null) then
    new.term_job := null; return new;
  end if;
  if new.deal_id is null and j.deal_id is not null then new.deal_id := j.deal_id; end if;
  if new.tail9 is null and j.tail9 is not null then new.tail9 := j.tail9; end if;
  return new;
end $function$;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_takings_term_job_fix' and tgrelid = 'public.crm_takings'::regclass) then
    create trigger crm_takings_term_job_fix before insert on public.crm_takings
      for each row when (new.term_job is not null) execute function public.crm_takings_term_job_fix();
  end if;
end $$;

-- The days of the change-over: a page from before this change (a till tab left open, the connector until it is redeployed)
-- sends a charge with no context and writes its row without the job's number. Such a row is tied here to that sender's
-- own approved job of the same amount from the last three minutes, and only to a job that carries no context at all.
-- Today's pages always say who pays, so their jobs are never closed this way.
create or replace function public.crm_takings_term_job_old() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
begin
  new.term_job := (
    select j.id from public.crm_terminal_jobs j
     where j.status = 'approved' and lower(j."by") = lower(new."by") and j.amount = new.amount
       and j.payer_name is null and j.tail9 is null and j.deal_id is null
       and j.done_at > now() - interval '3 minutes'
       and not exists (select 1 from public.crm_takings t where t.term_job = j.id)
     order by j.id desc limit 1);
  return new;
end $function$;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_takings_term_job_old' and tgrelid = 'public.crm_takings'::regclass) then
    create trigger crm_takings_term_job_old before insert on public.crm_takings
      for each row when (new.term_job is null and new.method = 'card_terminal') execute function public.crm_takings_term_job_old();
  end if;
end $$;

-- Is this job's money written in the till? Only by a live row that names it. A row of the same amount that does not name
-- it proves nothing: it may be another order's payment. A cancelled row is no record: the terminal took the money, so the
-- job is open again until it is written anew or the money is known to have gone back.
create or replace function public.crm_terminal_recorded(p_id bigint) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.crm_takings t where t.term_job = p_id and t.cancelled_at is null)
$$;
revoke all on function public.crm_terminal_recorded(bigint) from public, anon, authenticated;

-- The money of this job went back to the customer: a person said so on the job, or its row was cancelled as "the money was
-- returned" (crm_taking_cancel), or a card refund of that very transaction is done.
create or replace function public.crm_terminal_back(p_id bigint) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.crm_terminal_jobs j where j.id = p_id and j.back_at is not null)
      or exists (select 1 from public.crm_takings t where t.term_job = p_id and t.cancelled_at is not null
                  and (t.cancel_note like 'הכסף הוחזר ללקוח%'
                       or (t.tz_index is not null and exists (select 1 from public.crm_refunds f
                             where f.tz_index = t.tz_index and f.tz_day = t.tz_day and f.status = 'done'))))
$$;
revoke all on function public.crm_terminal_back(bigint) from public, anon, authenticated;

-- Its till row was cancelled and nothing took its place: the charge passed and has no record now.
create or replace function public.crm_terminal_dropped(p_id bigint) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (select 1 from public.crm_takings t where t.term_job = p_id and t.cancelled_at is not null)
     and not public.crm_terminal_recorded(p_id) and not public.crm_terminal_back(p_id)
$$;
revoke all on function public.crm_terminal_dropped(bigint) from public, anon, authenticated;

-- The jobs that still need a person: outcome unknown and nobody checked, or charged and not written in the till. No time
-- limit. Unknown ones first: they hold the whole terminal.
create or replace function public.crm_terminal_open() returns setof public.crm_terminal_jobs
language sql stable security definer set search_path to 'public' as $$
  select j.* from public.crm_terminal_jobs j
   where coalesce(j.checked_result, '') <> 'not_charged'
     and ((j.unknown and j.checked_at is null)
          or ((j.status = 'approved' or j.checked_result = 'charged') and coalesce(j.checked_result, '') <> 'recorded'
              and not public.crm_terminal_recorded(j.id) and not public.crm_terminal_back(j.id))
          or (j.checked_result = 'recorded' and public.crm_terminal_dropped(j.id)))   -- was written, and the row was cancelled since
   order by (j.unknown and j.checked_at is null) desc, j.id desc
$$;
revoke all on function public.crm_terminal_open() from public, anon, authenticated;

revoke all on function public.crm_terminal_fits(public.crm_terminal_jobs, numeric, bigint, text) from public, anon, authenticated;

create or replace function public.crm_terminal_open_json(j public.crm_terminal_jobs) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'id', j.id, 'amount', j.amount,
    'time', to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'HH24:MI'),
    'day', to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'YYYY-MM-DD'),
    'why', case when j.status = 'approved' or j.checked_result = 'charged' then 'unrecorded' else 'unknown' end,
    'by', coalesce((select s.name from public.crm_staff s where lower(s.email) = lower(j.by) limit 1), ''),
    'payer', j.payer_name, 'tail9', j.tail9, 'deal_id', j.deal_id,
    'deal_no', (select d.deal_no from public.crm_deals d where d.id = j.deal_id),
    'late', coalesce(j.message like 'אושר במסוף באיחור%', false),
    'cancelled', public.crm_terminal_dropped(j.id),
    'said', j.status <> 'approved' and j.checked_result = 'charged')   -- "charged" is a person's word here, not the terminal's
$$;
revoke all on function public.crm_terminal_open_json(public.crm_terminal_jobs) from public, anon, authenticated;

create or replace function public.crm_terminal_sweep() returns void
language sql security definer set search_path to 'public' as $$
  update public.crm_terminal_jobs set status = 'expired', done_at = now(), message = 'המחשב הראשי לא לקח את הבקשה'
   where status = 'queued' and created_at < now() - interval '25 seconds';
  update public.crm_terminal_jobs set status = 'failed', done_at = now(), unknown = true,
         message = 'לא התקבלה תשובה מהמסוף, ולא ידוע אם החיוב עבר. לבדוק ברשימת החיובים בקופה לפני שמחייבים שוב'
   where status = 'running' and claimed_at < now() - interval '4 minutes';
$$;
revoke all on function public.crm_terminal_sweep() from public, anon, authenticated;

-- 'lock' tells a page that this database has the lock (its version). A page that does not see it stays on the old path.
create or replace function public.crm_terminal_state() returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare a public.crm_terminal_agent; on_ boolean; o public.crm_terminal_jobs;
begin
  if public.crm_me() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform public.crm_terminal_sweep();
  select * into a from public.crm_terminal_agent where id = 1;
  select terminal_on into on_ from public.crm_settings order by id limit 1;
  select * into o from public.crm_terminal_open() x
   where not (x.status = 'approved' and x.done_at > now() - interval '60 seconds'
              and coalesce(x.message, '') not like 'אושר במסוף באיחור%') limit 1;   -- a charge being written right now is not news; a late approval is
  return jsonb_build_object(
    'on', coalesce(on_, false),
    'alive', a.seen_at is not null and a.seen_at > now() - interval '12 seconds',
    'busy', coalesce(a.busy, false) or exists (select 1 from public.crm_terminal_jobs where status in ('queued', 'running')),
    'lock', 2,
    'check', case when o.id is not null then public.crm_terminal_open_json(o) end);
end $function$;

-- Sending a charge. Called only through the two functions below.
create or replace function public.crm_terminal_charge_do(p_amount numeric, p_payments int, p_payer text, p_tail9 text, p_deal bigint) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); s jsonb; new_id bigint; o public.crm_terminal_jobs; sum_ text; at_ text; who_ text;
  t9 text := nullif(right(regexp_replace(coalesce(p_tail9, ''), '\D', '', 'g'), 9), '');
  payer text := nullif(left(btrim(coalesce(p_payer, '')), 80), '');
  deal bigint := (select d.id from public.crm_deals d where d.id = p_deal);
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 50000 or round(p_amount, 2) <> p_amount then raise exception 'bad amount'; end if;
  if coalesce(p_payments, 1) not between 1 and 12 then raise exception 'bad payments'; end if;
  if t9 is not null and length(t9) <> 9 then t9 := null; end if;
  s := public.crm_terminal_state();
  if not (s ->> 'on')::boolean then return jsonb_build_object('refused', 'החיוב במסוף מהקופה עוד לא הופעל'); end if;
  if not (s ->> 'alive')::boolean then return jsonb_build_object('refused', 'המחשב הראשי לא מחובר כרגע. אפשר לשלוח לינק לתשלום'); end if;
  if (s ->> 'busy')::boolean then return jsonb_build_object('refused', 'המסוף תפוס בחיוב אחר. לנסות שוב בעוד רגע'); end if;
  -- 1. a charge whose outcome nobody knows holds the terminal: no new charge in any amount until a person closes it
  select * into o from public.crm_terminal_open() x where x.unknown and x.checked_at is null limit 1;
  if not found then
    -- 2. a charge that passed and is not written yet: the same amount, the same order, the same customer
    select * into o from public.crm_terminal_open() x
     where x.amount = p_amount or (deal is not null and x.deal_id = deal) or (t9 is not null and x.tail9 = t9) limit 1;
  end if;
  if found then
    sum_ := '₪' || trim(to_char(o.amount, 'FM999G999G990D00'));
    at_ := to_char(coalesce(o.claimed_at, o.created_at) at time zone 'Asia/Jerusalem',
                   case when (coalesce(o.claimed_at, o.created_at) at time zone 'Asia/Jerusalem')::date = (now() at time zone 'Asia/Jerusalem')::date then 'HH24:MI' else 'DD.MM HH24:MI' end);
    who_ := coalesce(' של ' || o.payer_name, '');
    return jsonb_build_object('blocked', true, 'check', public.crm_terminal_open_json(o), 'refused', case
      when o.unknown and o.checked_at is null
        then 'חיוב של ' || sum_ || who_ || ' מ-' || at_ || ' לא קיבל תשובה ברורה מהמסוף, ולא ידוע אם עבר. עד שסוגרים אותו לא נשלח שום חיוב חדש במסוף, בשום סכום. לבדוק ברשימת החיובים בקופה ולסמן שם אם חויב או לא'
      when coalesce(o.message, '') like 'אושר במסוף באיחור%'
        then 'חיוב של ' || sum_ || who_ || ' מ-' || at_ || ' אושר במסוף באיחור, אחרי שסומן שלא חויב, ועוד לא נרשם בקופה. לא נשלח חיוב נוסף. קודם רושמים אותו בקופה ובודקים שהלקוח לא חויב פעמיים'
      when public.crm_terminal_dropped(o.id)
        then 'חיוב של ' || sum_ || who_ || ' מ-' || at_ || ' עבר במסוף, והרישום שלו בקופה בוטל. לא נשלח חיוב נוסף. קודם סוגרים אותו בקופה: רושמים אותו מחדש, או מסמנים שהכסף הוחזר ללקוח'
      when o.status = 'approved' and o.done_at > now() - interval '60 seconds'
        then 'חיוב של ' || sum_ || who_ || ' אושר במסוף לפני רגע ונרשם עכשיו. לא נשלח חיוב נוסף. אם זה חיוב אחר, לנסות שוב בעוד דקה'
      else 'חיוב של ' || sum_ || who_ || ' מ-' || at_ || ' עבר במסוף ועוד לא נרשם בקופה. לא נשלח חיוב נוסף. קודם רושמים אותו בקופה מרשימת החיובים' end);
  end if;
  begin
    insert into public.crm_terminal_jobs (by, amount, payments, payer_name, tail9, deal_id)
    values (me, p_amount, coalesce(p_payments, 1), payer, t9, deal) returning id into new_id;
  exception when unique_violation then
    return jsonb_build_object('refused', 'המסוף תפוס בחיוב אחר. לנסות שוב בעוד רגע');
  end;
  return jsonb_build_object('id', new_id);
end $function$;
revoke all on function public.crm_terminal_charge_do(numeric, int, text, text, bigint) from public, anon, authenticated;

-- the old call (a page from before this change): no context
create or replace function public.crm_terminal_charge(p_amount numeric, p_payments int default 1) returns jsonb
language sql security definer set search_path to 'public' as $$
  select public.crm_terminal_charge_do(p_amount, p_payments, null, null, null)
$$;

-- the call of today: the charge says who pays and for which order
create or replace function public.crm_terminal_charge_for(p_amount numeric, p_payments int default 1, p_payer text default null, p_tail9 text default null, p_deal bigint default null) returns jsonb
language sql security definer set search_path to 'public' as $$
  select public.crm_terminal_charge_do(p_amount, p_payments, p_payer, p_tail9, p_deal)
$$;
revoke all on function public.crm_terminal_charge_for(numeric, int, text, text, bigint) from public, anon;
grant execute on function public.crm_terminal_charge_for(numeric, int, text, text, bigint) to authenticated;

create or replace function public.crm_terminal_job(p_id bigint) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); j public.crm_terminal_jobs;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform public.crm_terminal_sweep();
  select * into j from public.crm_terminal_jobs where id = p_id and by = me;
  if not found then return null; end if;
  return jsonb_build_object('id', j.id, 'status', j.status, 'amount', j.amount, 'payments', j.payments,
                            'response', j.response, 'last4', j.last4, 'message', j.message, 'done_at', j.done_at,
                            'unknown', j.unknown and j.checked_at is null);
end $function$;

-- Staff: "I looked at the list of charges". Any signed-in staff member, for any job (the person at the till is not always
-- the one who sent the charge). charged = it is in the list (the job stays open until the payment is written);
-- not_charged = it is not there, the terminal is free again; recorded = it is already written in the till. "Recorded" is
-- not taken on a person's word: a till row of this amount that fits the job (never another order or another customer) and
-- names no job yet must exist, and it is tied to the job here. One row closes one job.
create or replace function public.crm_terminal_check(p_id bigint, p_result text) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); j public.crm_terminal_jobs; row_id bigint;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_result not in ('charged', 'not_charged', 'recorded', 'returned') then raise exception 'bad result'; end if;
  select * into j from public.crm_terminal_jobs where id = p_id for update;
  if not found then return jsonb_build_object('refused', 'החיוב לא נמצא'); end if;
  if j.status in ('queued', 'running') then return jsonb_build_object('refused', 'החיוב עוד רץ במסוף'); end if;
  if p_result = 'not_charged' and (j.status = 'approved' or not j.unknown) then
    return jsonb_build_object('refused', case when j.status = 'approved' then 'המסוף אישר את החיוב הזה, אז אי אפשר לסמן שלא חויב. לרשום אותו בקופה' else 'אין מה לסמן בחיוב הזה' end);
  end if;
  -- "not charged" never closes a charge that has a row in the till, and a person's "it passed" is not taken back by
  -- another press: only the owner changes it (a wrong press is the owner's to undo)
  if p_result = 'not_charged' and public.crm_terminal_recorded(p_id) then
    return jsonb_build_object('refused', 'החיוב הזה רשום בקופה, אז אי אפשר לסמן שלא חויב. אם נרשם בטעות, קודם מבטלים את הרישום');
  end if;
  if p_result = 'not_charged' and j.checked_result in ('charged', 'recorded') and not public.crm_is_owner() then
    return jsonb_build_object('refused', 'כבר סומן שהחיוב הזה עבר. רק אביב יכול לשנות את הסימון ל"לא חויב"');
  end if;
  if p_result = 'charged' and not j.unknown then return jsonb_build_object('refused', 'אין מה לסמן בחיוב הזה'); end if;
  -- the till row of a charge that passed was cancelled, and the money went back to the customer: a person says so here
  if p_result = 'returned' then
    if not public.crm_terminal_dropped(p_id) then return jsonb_build_object('refused', 'אין מה לסמן בחיוב הזה'); end if;
    update public.crm_terminal_jobs set back_at = now(), back_by = me where id = p_id;
    insert into public.crm_audit (who, action, detail)
    values (me, 'term_check', jsonb_build_object('job', j.id, 'amount', j.amount, 'result', 'returned', 'status', j.status, 'sent_by', j."by", 'was', j.checked_result));
    return jsonb_build_object('ok', true, 'recorded', false);
  end if;
  if p_result = 'recorded' then
    if not (j.status = 'approved' or j.unknown) then return jsonb_build_object('refused', 'אין מה לסמן בחיוב הזה'); end if;
    if not public.crm_terminal_recorded(p_id) then
      select t.id into row_id from public.crm_takings t
       where t.term_job is null and t.cancelled_at is null and t.method = 'card_terminal'
         and public.crm_terminal_fits(j, t.amount, t.deal_id, t.tail9)
         and t.at >= coalesce(j.claimed_at, j.created_at) - interval '1 minute'
       order by t.at limit 1 for update;
      if row_id is null then
        return jsonb_build_object('refused', 'לא נמצא בקופה רישום של ₪' || trim(to_char(j.amount, 'FM999G999G990D00')) || ' בכרטיס במסוף'
          || case when j.deal_id is not null or j.tail9 is not null then ' ללקוח ולהזמנה של החיוב הזה. רישום של הזמנה אחרת לא סוגר אותו' else ' שעוד לא שויך לחיוב' end
          || '. קודם רושמים את החיוב בקופה');
      end if;
      update public.crm_takings set term_job = p_id, deal_id = coalesce(deal_id, j.deal_id), tail9 = coalesce(tail9, j.tail9) where id = row_id;
    end if;
  end if;
  update public.crm_terminal_jobs set checked_at = now(), checked_by = me, checked_result = p_result where id = p_id;
  insert into public.crm_audit (who, action, detail)
  values (me, 'term_check', jsonb_build_object('job', j.id, 'amount', j.amount, 'result', p_result, 'status', j.status, 'sent_by', j."by", 'taking', row_id, 'was', j.checked_result));
  return jsonb_build_object('ok', true, 'recorded', public.crm_terminal_recorded(p_id));
end $function$;

-- The agent's answer. A late clear answer still lands on a job the sweep gave up on. An approval is never lost: it lands
-- even after a person marked the job "not charged"; the mark is taken back, the job is open again as charged and not
-- written, and the words say it came late, so two charges of one payment are seen at once.
create or replace function public.crm_terminal_done(p_token text, p_id bigint, p_status text, p_response text default null, p_last4 text default null, p_message text default null) returns boolean
language plpgsql security definer set search_path to 'public' as $function$
declare n int; code text := case when p_response ~ '^[0-9]{3}$' then p_response end; words text; was public.crm_terminal_jobs; flip boolean;
  unk boolean := p_status = 'failed' and coalesce(p_message, '') not in ('not_ready', 'exe_missing', 'start_failed', 'bad_request');
begin
  if not public.crm_terminal_agent_ok(p_token) then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_status not in ('approved', 'declined', 'cancelled', 'busy', 'failed') then raise exception 'bad status'; end if;
  words := case
    when p_status = 'approved' then 'אושר'
    when p_status = 'cancelled' then 'החיוב בוטל במסוף'
    when p_status = 'busy' then 'המסוף תפוס בחיוב מפריוריטי. לנסות שוב בעוד רגע'
    when p_status = 'declined' and code = '004' then 'הכרטיס סורב'
    when p_status = 'declined' and code = '006' then 'תעודת זהות או CVV לא נכונים'
    when p_status = 'declined' then 'העסקה לא אושרה' || coalesce(' (קוד ' || code || ')', '')
    when p_message = 'not_ready' then 'המסוף עוד לא מוכן. לנסות שוב בעוד רגע'
    when p_message = 'exe_missing' then 'תוכנת המסוף לא נמצאה במחשב הראשי'
    when p_message = 'start_failed' then 'תוכנת המסוף לא נפתחה. לנסות שוב'
    when p_message = 'bad_request' then 'הבקשה לא תקינה'
    when p_message = 'amount_mismatch' then 'המסוף אישר, אבל הסכום בתשובה לא תואם. לבדוק ברשימת החיובים בקופה לפני שמחייבים שוב'
    when p_message = 'no_answer' then 'לא התקבלה תשובה מהמסוף, ולא ידוע אם החיוב עבר. לבדוק ברשימת החיובים בקופה לפני שמחייבים שוב'
    else 'התקבלה תשובה לא ברורה מהמסוף, ולא ידוע אם החיוב עבר. לבדוק ברשימת החיובים בקופה לפני שמחייבים שוב' end;
  select * into was from public.crm_terminal_jobs where id = p_id for update;
  if not found then return false; end if;
  flip := was.status = 'failed' and was.unknown and p_status = 'approved' and was.checked_result = 'not_charged';
  update public.crm_terminal_jobs set status = p_status, done_at = now(), response = code, unknown = unk,
         last4 = case when p_status = 'approved' and p_last4 ~ '^[0-9]{4}$' then p_last4 end,
         message = case when flip then 'אושר במסוף באיחור, אחרי שסומן שלא חויב. לבדוק שהלקוח לא חויב פעמיים' else words end,
         checked_at = case when flip then null else checked_at end,
         checked_by = case when flip then null else checked_by end,
         checked_result = case when flip then null else checked_result end
   where id = p_id and (status = 'running'
          or (status = 'failed' and unknown and not unk and (checked_at is null or p_status = 'approved')));
  get diagnostics n = row_count;
  if n > 0 and flip then
    insert into public.crm_audit (who, action, detail)
    values ('terminal-agent', 'term_late_approved', jsonb_build_object('job', p_id, 'amount', was.amount, 'marked_by', was.checked_by, 'marked_at', was.checked_at, 'sent_by', was."by"));
  end if;
  return n > 0;
end $function$;

revoke all on function public.crm_terminal_check(bigint, text) from public, anon;
grant execute on function public.crm_terminal_check(bigint, text) to authenticated;

-- An open job is an open loop too, for the person who sent it: money that passed with no record is never left in the air.
create or replace function public.crm_term_check_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'term_check'::text, 'חיוב במסוף ← רישום בקופה', 'termcheck:' || j.id,
         coalesce(s.name || ' · ', '') || '₪' || trim(to_char(j.amount, 'FM999G999G990D00')) || coalesce(' של ' || j.payer_name, '') || ' במסוף, ' ||
           to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || ': ' ||
           case when public.crm_terminal_dropped(j.id) then 'החיוב עבר, והרישום שלו בקופה בוטל. לרשום אותו מחדש, או לסמן בקופה שהכסף הוחזר ללקוח'
                when j.message like 'אושר במסוף באיחור%' then 'אושר באיחור, אחרי שסומן שלא חויב. לבדוק שהלקוח לא חויב פעמיים, ולרשום בקופה'
                when j.status = 'approved' or j.checked_result = 'charged' then 'החיוב עבר ועוד לא נרשם בקופה. לרשום אותו מרשימת החיובים'
                else 'לא ידוע אם החיוב עבר, והמסוף חסום לחיוב חדש עד שסוגרים. לבדוק ברשימת החיובים בקופה ולסמן שם' end,
         j.amount, coalesce(s.name, 'משרד'), coalesce(j.done_at, j.created_at), coalesce(j.done_at, j.created_at) + interval '30 minutes',
         coalesce(j.done_at, j.created_at) < now() - interval '30 minutes', j.tail9, 'kupa'::text
  from public.crm_terminal_open() j
  left join public.crm_staff s on lower(s.email) = lower(j.by) and s.active
  where not (j.status = 'approved' and j.done_at > now() - interval '2 minutes')
$$;
revoke all on function public.crm_term_check_loops() from public, anon, authenticated;

do $do$
declare def text; anchor text := 'union all select si.* from public.crm_sup_inv_loops() si';
begin
  def := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
  if position('crm_term_check_loops' in def) = 0 then
    if position(anchor in def) = 0 then raise exception 'crm_open_loops has no supplier-invoice loops yet: apply crm_po_watch.sql first'; end if;
    execute replace(def, anchor, anchor || E'\n    union all select tc.* from public.crm_term_check_loops() tc');
  end if;
  def := pg_get_functiondef('public.crm_status_group(text)'::regprocedure);
  if position('term_check' in def) = 0 then
    if position('''ret_credit'')' in def) = 0 then raise exception 'crm_status_group: ret_credit not found'; end if;
    execute replace(def, '''ret_credit'')', '''ret_credit'', ''term_check'')');
  end if;
end $do$;
