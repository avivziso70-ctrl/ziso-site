-- A card charge on the terminal is never repeated blind (Aviv 22.12.2026, after an outside review: "אם יש לו טיפ טוב. תתקן").
-- The hole: the terminal approves, the answer is lost (network, a closed page, the agent), and someone presses again, from
-- the till, the CRM chat or a staff Claude. Until now the words said "check before charging again" and nothing stopped it.
--
-- One queue already serves the three screens (crm_terminal_jobs), so the lock sits here, in crm_terminal_charge:
--   * unknown: the terminal gave no clear answer (no answer, an answer that does not fit, the agent went silent). It is
--     NOT "nothing was charged". The same amount is refused until a staff member looked at the day's list of charges and
--     marked the job: charged / not charged (crm_terminal_check).
--   * approved and not written in the till: the same amount is refused until the payment is written (crm_takings.term_job,
--     or a card-terminal row of that amount picked from the day's list), so a charge that passed is recorded, not repeated.
--   * a late answer from the agent still lands on a job the sweep had given up on.
-- Two real charges of the same amount stay possible: the first is written within seconds, and then nothing is refused.
-- An open job is also an open loop (term_check), so it is chased until closed. The lock looks 24 hours back.
-- No DROP, no DELETE.

alter table public.crm_terminal_jobs add column if not exists unknown boolean not null default false;
alter table public.crm_terminal_jobs add column if not exists checked_at timestamptz;
alter table public.crm_terminal_jobs add column if not exists checked_by text;
alter table public.crm_terminal_jobs add column if not exists checked_result text;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'crm_terminal_jobs_checked_result_check') then
    alter table public.crm_terminal_jobs add constraint crm_terminal_jobs_checked_result_check
      check (checked_result is null or checked_result in ('charged', 'not_charged', 'recorded'));
  end if;
end $$;
alter table public.crm_takings add column if not exists term_job bigint;   -- the terminal job this payment came from
create index if not exists crm_takings_term_job on public.crm_takings (term_job) where term_job is not null;

-- A payment row may name only a job of its own amount that no other live row names: a wrong number is dropped, never a
-- reason to lose the row (the money was taken; the row must be saved).
create or replace function public.crm_takings_term_job_fix() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
begin
  if new.term_job is not null and (
       not exists (select 1 from public.crm_terminal_jobs j where j.id = new.term_job and j.amount = new.amount)
       or exists (select 1 from public.crm_takings t where t.term_job = new.term_job and t.cancelled_at is null)) then
    new.term_job := null;
  end if;
  return new;
end $function$;
do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_takings_term_job_fix' and tgrelid = 'public.crm_takings'::regclass) then
    create trigger crm_takings_term_job_fix before insert on public.crm_takings
      for each row when (new.term_job is not null) execute function public.crm_takings_term_job_fix();
  end if;
end $$;

-- Is this job's money written in the till? By its own number, or (a page from before this change, or a charge picked by
-- hand from the day's list) by a card-terminal row of the same amount written after the job started.
create or replace function public.crm_terminal_recorded(p_id bigint) returns boolean
language sql stable security definer set search_path to 'public' as $$
  select exists (
    select 1 from public.crm_terminal_jobs j join public.crm_takings t
      on t.term_job = j.id
      or (t.term_job is null and t.cancelled_at is null and t.method = 'card_terminal' and t.amount = j.amount
          and t.at >= coalesce(j.claimed_at, j.created_at) - interval '1 minute'
          and t.at < coalesce(j.done_at, j.created_at) + interval '24 hours')
    where j.id = p_id)
$$;
revoke all on function public.crm_terminal_recorded(bigint) from public, anon, authenticated;

-- The jobs that still need a person: outcome unknown and nobody checked, or charged and not written in the till.
create or replace function public.crm_terminal_open(p_amount numeric default null, p_back interval default interval '24 hours')
returns setof public.crm_terminal_jobs
language sql stable security definer set search_path to 'public' as $$
  select j.* from public.crm_terminal_jobs j
   where j.created_at > now() - p_back and (p_amount is null or j.amount = p_amount)
     and coalesce(j.checked_result, '') not in ('not_charged', 'recorded')
     and ((j.unknown and j.checked_at is null)
          or ((j.status = 'approved' or j.checked_result = 'charged') and not public.crm_terminal_recorded(j.id)))
   order by j.id desc
$$;
revoke all on function public.crm_terminal_open(numeric, interval) from public, anon, authenticated;

create or replace function public.crm_terminal_open_json(j public.crm_terminal_jobs) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'id', j.id, 'amount', j.amount,
    'time', to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'HH24:MI'),
    'day', to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'YYYY-MM-DD'),
    'why', case when j.status = 'approved' or j.checked_result = 'charged' then 'unrecorded' else 'unknown' end,
    'by', coalesce((select s.name from public.crm_staff s where lower(s.email) = lower(j.by) limit 1), ''))
$$;
revoke all on function public.crm_terminal_open_json(public.crm_terminal_jobs) from public, anon, authenticated;

create or replace function public.crm_terminal_sweep() returns void
language sql security definer set search_path to 'public' as $$
  update public.crm_terminal_jobs set status = 'expired', done_at = now(), message = 'המחשב הראשי לא לקח את הבקשה'
   where status = 'queued' and created_at < now() - interval '25 seconds';
  update public.crm_terminal_jobs set status = 'failed', done_at = now(), unknown = true,
         message = 'לא התקבלה תשובה מהמסוף, ולא ידוע אם החיוב עבר. לבדוק ברשימת החיובים של היום בקופה לפני שמחייבים שוב'
   where status = 'running' and claimed_at < now() - interval '4 minutes';
$$;
revoke all on function public.crm_terminal_sweep() from public, anon, authenticated;

create or replace function public.crm_terminal_state() returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare a public.crm_terminal_agent; on_ boolean; o public.crm_terminal_jobs;
begin
  if public.crm_me() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform public.crm_terminal_sweep();
  select * into a from public.crm_terminal_agent where id = 1;
  select terminal_on into on_ from public.crm_settings order by id limit 1;
  select * into o from public.crm_terminal_open() x
   where not (x.status = 'approved' and x.done_at > now() - interval '60 seconds') limit 1;   -- a charge being written right now is not news
  return jsonb_build_object(
    'on', coalesce(on_, false),
    'alive', a.seen_at is not null and a.seen_at > now() - interval '12 seconds',
    'busy', coalesce(a.busy, false) or exists (select 1 from public.crm_terminal_jobs where status in ('queued', 'running')),
    'check', case when o.id is not null then public.crm_terminal_open_json(o) end);
end $function$;

create or replace function public.crm_terminal_charge(p_amount numeric, p_payments int default 1) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); s jsonb; new_id bigint; o public.crm_terminal_jobs; sum_ text; at_ text;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 50000 or round(p_amount, 2) <> p_amount then raise exception 'bad amount'; end if;
  if coalesce(p_payments, 1) not between 1 and 12 then raise exception 'bad payments'; end if;
  s := public.crm_terminal_state();
  if not (s ->> 'on')::boolean then return jsonb_build_object('refused', 'החיוב במסוף מהקופה עוד לא הופעל'); end if;
  if not (s ->> 'alive')::boolean then return jsonb_build_object('refused', 'המחשב הראשי לא מחובר כרגע. אפשר לשלוח לינק לתשלום'); end if;
  if (s ->> 'busy')::boolean then return jsonb_build_object('refused', 'המסוף תפוס בחיוב אחר. לנסות שוב בעוד רגע'); end if;
  -- the same amount is never sent again while an earlier charge of it is still open
  select * into o from public.crm_terminal_open(p_amount) limit 1;
  if found then
    sum_ := '₪' || trim(to_char(o.amount, 'FM999G999G990D00'));
    at_ := to_char(coalesce(o.claimed_at, o.created_at) at time zone 'Asia/Jerusalem', 'HH24:MI');
    return jsonb_build_object('blocked', true, 'check', public.crm_terminal_open_json(o), 'refused', case
      when o.status = 'approved' and o.done_at > now() - interval '60 seconds'
        then 'חיוב של ' || sum_ || ' אושר במסוף לפני רגע ונרשם עכשיו. לא נשלח חיוב נוסף. אם זה לקוח אחר באותו סכום, לנסות שוב בעוד דקה'
      when o.status = 'approved' or o.checked_result = 'charged'
        then 'חיוב של ' || sum_ || ' מ-' || at_ || ' עבר במסוף ועוד לא נרשם בקופה. לא נשלח חיוב נוסף. לרשום אותו בקופה מרשימת החיובים של היום'
      else 'חיוב של ' || sum_ || ' מ-' || at_ || ' לא קיבל תשובה ברורה מהמסוף, ולא ידוע אם עבר. לא נשלח חיוב נוסף. לבדוק ברשימת החיובים של היום בקופה ולסמן שם אם חויב או לא' end);
  end if;
  begin
    insert into public.crm_terminal_jobs (by, amount, payments) values (me, p_amount, coalesce(p_payments, 1)) returning id into new_id;
  exception when unique_violation then
    return jsonb_build_object('refused', 'המסוף תפוס בחיוב אחר. לנסות שוב בעוד רגע');
  end;
  return jsonb_build_object('id', new_id);
end $function$;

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

-- Staff: "I looked at the day's list of charges". Any signed-in staff member, for any job (the person at the till is not
-- always the one who sent the charge). charged = it is in the list (the lock stays until the payment is written);
-- not_charged = it is not there, the amount is free again; recorded = it is already written in the till in another way.
create or replace function public.crm_terminal_check(p_id bigint, p_result text) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); j public.crm_terminal_jobs;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_result not in ('charged', 'not_charged', 'recorded') then raise exception 'bad result'; end if;
  select * into j from public.crm_terminal_jobs where id = p_id for update;
  if not found then return jsonb_build_object('refused', 'החיוב לא נמצא'); end if;
  if j.status in ('queued', 'running') then return jsonb_build_object('refused', 'החיוב עוד רץ במסוף'); end if;
  if p_result = 'not_charged' and (j.status = 'approved' or not j.unknown) then
    return jsonb_build_object('refused', case when j.status = 'approved' then 'המסוף אישר את החיוב הזה, אז אי אפשר לסמן שלא חויב. לרשום אותו בקופה' else 'אין מה לסמן בחיוב הזה' end);
  end if;
  if p_result = 'charged' and not j.unknown then return jsonb_build_object('refused', 'אין מה לסמן בחיוב הזה'); end if;
  if p_result = 'recorded' and not (j.status = 'approved' or j.unknown) then return jsonb_build_object('refused', 'אין מה לסמן בחיוב הזה'); end if;
  update public.crm_terminal_jobs set checked_at = now(), checked_by = me, checked_result = p_result where id = p_id;
  insert into public.crm_audit (who, action, detail)
  values (me, 'term_check', jsonb_build_object('job', j.id, 'amount', j.amount, 'result', p_result, 'status', j.status, 'sent_by', j."by"));
  return jsonb_build_object('ok', true, 'recorded', public.crm_terminal_recorded(p_id));
end $function$;

-- The agent's answer. A late answer still lands on a job the sweep gave up on (nobody checked it yet): an approval is
-- never lost, and a clear "no" frees the amount by itself.
create or replace function public.crm_terminal_done(p_token text, p_id bigint, p_status text, p_response text default null, p_last4 text default null, p_message text default null) returns boolean
language plpgsql security definer set search_path to 'public' as $function$
declare n int; code text := case when p_response ~ '^[0-9]{3}$' then p_response end; words text;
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
    when p_message = 'amount_mismatch' then 'המסוף אישר, אבל הסכום בתשובה לא תואם. לבדוק ברשימת החיובים של היום בקופה לפני שמחייבים שוב'
    when p_message = 'no_answer' then 'לא התקבלה תשובה מהמסוף, ולא ידוע אם החיוב עבר. לבדוק ברשימת החיובים של היום בקופה לפני שמחייבים שוב'
    else 'התקבלה תשובה לא ברורה מהמסוף, ולא ידוע אם החיוב עבר. לבדוק ברשימת החיובים של היום בקופה לפני שמחייבים שוב' end;
  update public.crm_terminal_jobs set status = p_status, done_at = now(), response = code, unknown = unk,
         last4 = case when p_status = 'approved' and p_last4 ~ '^[0-9]{4}$' then p_last4 end,
         message = words
   where id = p_id and (status = 'running' or (status = 'failed' and unknown and checked_at is null and not unk));
  get diagnostics n = row_count;
  return n > 0;
end $function$;

revoke all on function public.crm_terminal_check(bigint, text) from public, anon;
grant execute on function public.crm_terminal_check(bigint, text) to authenticated;

-- An open job is an open loop too, for the person who sent it: money that passed with no record is never left in the air.
create or replace function public.crm_term_check_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  select 'term_check'::text, 'חיוב במסוף ← רישום בקופה', 'termcheck:' || j.id,
         coalesce(s.name || ' · ', '') || '₪' || trim(to_char(j.amount, 'FM999G999G990D00')) || ' במסוף, ' ||
           to_char(coalesce(j.claimed_at, j.created_at) at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || ': ' ||
           case when j.status = 'approved' or j.checked_result = 'charged' then 'החיוב עבר ועוד לא נרשם בקופה. לרשום אותו מרשימת החיובים'
                else 'לא ידוע אם החיוב עבר. לבדוק ברשימת החיובים בקופה ולסמן שם' end,
         j.amount, coalesce(s.name, 'משרד'), coalesce(j.done_at, j.created_at), coalesce(j.done_at, j.created_at) + interval '30 minutes',
         coalesce(j.done_at, j.created_at) < now() - interval '30 minutes', null::text, 'kupa'::text
  from public.crm_terminal_open(null, interval '7 days') j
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
