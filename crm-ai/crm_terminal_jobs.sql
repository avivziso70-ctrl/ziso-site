-- Charge on the counter terminal from our till, on any device (Aviv 9.12.2026: the PAX at the main office PC,
-- also from the phone or the iPad, and never in the way of charging from Priority).
--
-- How it works: the till asks for a charge (crm_terminal_charge) -> a row waits here -> a small agent on the main
-- office PC asks every second or two (crm_terminal_poll), runs Tranzila's own program for the terminal exactly as
-- Priority does, and writes the answer back (crm_terminal_done) -> the till shows it (crm_terminal_job).
-- No port is opened on the PC and nobody reaches the PC from outside: the PC only asks.
--
-- Safety:
--   * OFF by default: crm_settings.terminal_on. While off, or while the agent is silent, the till offers nothing.
--   * one charge at a time; a request nobody picked up within 25 s expires and can never run late;
--   * the agent reports when Priority is using the terminal; then we answer "busy" and never queue behind it;
--   * only a charge: no refund, no credit deal (no known format for them);
--   * the agent proves itself with a token whose hash is in ingest_tokens (name 'terminal-agent'); no card data
--     ever comes here: only the answer code and the last four digits.

alter table public.crm_settings add column if not exists terminal_on boolean not null default false;

create table if not exists public.crm_terminal_jobs (
  id bigint generated always as identity primary key,
  created_at timestamptz not null default now(),
  by text not null,
  amount numeric(10,2) not null check (amount > 0 and amount <= 50000),
  payments int not null default 1 check (payments between 1 and 12),
  status text not null default 'queued'
    check (status in ('queued', 'running', 'approved', 'declined', 'cancelled', 'busy', 'failed', 'expired')),
  claimed_at timestamptz,
  done_at timestamptz,
  response text check (response is null or response ~ '^[0-9]{3}$'),
  last4 text check (last4 is null or last4 ~ '^[0-9]{4}$'),
  message text
);
alter table public.crm_terminal_jobs enable row level security;   -- no policies: only the functions below
create unique index if not exists crm_terminal_jobs_one_open on public.crm_terminal_jobs ((1)) where status in ('queued', 'running');

create table if not exists public.crm_terminal_agent (
  id int primary key check (id = 1),
  seen_at timestamptz,
  busy boolean not null default false,      -- Tranzila's program is running right now (a charge from Priority, or ours)
  version text
);
insert into public.crm_terminal_agent (id) values (1) on conflict (id) do nothing;
alter table public.crm_terminal_agent enable row level security;

-- Stale rows first: a request nobody took, and a charge with no answer for far longer than any customer takes.
create or replace function public.crm_terminal_sweep() returns void
language sql security definer set search_path to 'public' as $$
  update public.crm_terminal_jobs set status = 'expired', done_at = now(), message = 'המחשב הראשי לא לקח את הבקשה'
   where status = 'queued' and created_at < now() - interval '25 seconds';
  update public.crm_terminal_jobs set status = 'failed', done_at = now(), message = 'לא התקבלה תשובה מהמסוף. לבדוק ברשימת החיובים לפני שמחייבים שוב'
   where status = 'running' and claimed_at < now() - interval '4 minutes';
$$;
revoke all on function public.crm_terminal_sweep() from public, anon, authenticated;

create or replace function public.crm_terminal_agent_ok(p_token text) returns boolean
language sql stable security definer set search_path to 'public', 'extensions' as $$
  select exists (select 1 from public.ingest_tokens t
                  where t.name = 'terminal-agent' and t.active
                    and t.token_sha256 = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex'));
$$;
revoke all on function public.crm_terminal_agent_ok(text) from public, anon, authenticated;

-- Staff: can the till offer a charge on the terminal right now?
create or replace function public.crm_terminal_state() returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare a public.crm_terminal_agent; on_ boolean;
begin
  if public.crm_me() is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform public.crm_terminal_sweep();
  select * into a from public.crm_terminal_agent where id = 1;
  select terminal_on into on_ from public.crm_settings order by id limit 1;
  return jsonb_build_object(
    'on', coalesce(on_, false),
    'alive', a.seen_at is not null and a.seen_at > now() - interval '12 seconds',
    'busy', coalesce(a.busy, false) or exists (select 1 from public.crm_terminal_jobs where status in ('queued', 'running')));
end $function$;

-- Staff: ask for a charge. Returns {id} or {refused: reason in plain words}.
create or replace function public.crm_terminal_charge(p_amount numeric, p_payments int default 1) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); s jsonb; new_id bigint;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if p_amount is null or p_amount <= 0 or p_amount > 50000 or round(p_amount, 2) <> p_amount then raise exception 'bad amount'; end if;
  if coalesce(p_payments, 1) not between 1 and 12 then raise exception 'bad payments'; end if;
  s := public.crm_terminal_state();
  if not (s ->> 'on')::boolean then return jsonb_build_object('refused', 'החיוב במסוף מהקופה עוד לא הופעל'); end if;
  if not (s ->> 'alive')::boolean then return jsonb_build_object('refused', 'המחשב הראשי לא מחובר כרגע. אפשר לשלוח לינק לתשלום'); end if;
  if (s ->> 'busy')::boolean then return jsonb_build_object('refused', 'המסוף תפוס בחיוב אחר. לנסות שוב בעוד רגע'); end if;
  begin
    insert into public.crm_terminal_jobs (by, amount, payments) values (me, p_amount, coalesce(p_payments, 1)) returning id into new_id;
  exception when unique_violation then
    return jsonb_build_object('refused', 'המסוף תפוס בחיוב אחר. לנסות שוב בעוד רגע');
  end;
  return jsonb_build_object('id', new_id);
end $function$;

-- Staff: how is my request doing?
create or replace function public.crm_terminal_job(p_id bigint) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); j public.crm_terminal_jobs;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  perform public.crm_terminal_sweep();
  select * into j from public.crm_terminal_jobs where id = p_id and by = me;
  if not found then return null; end if;
  return jsonb_build_object('id', j.id, 'status', j.status, 'amount', j.amount, 'payments', j.payments,
                            'response', j.response, 'last4', j.last4, 'message', j.message, 'done_at', j.done_at);
end $function$;

-- Staff: take the request back, only while the PC has not started it.
create or replace function public.crm_terminal_cancel(p_id bigint) returns boolean
language plpgsql security definer set search_path to 'public' as $function$
declare me text := public.crm_me(); n int;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.crm_terminal_jobs set status = 'cancelled', done_at = now(), message = 'בוטל לפני שהגיע למסוף'
   where id = p_id and by = me and status = 'queued';
  get diagnostics n = row_count;
  return n > 0;
end $function$;

-- The agent on the main office PC: "I am here; is there a charge to run?" Amount comes in agorot, ready for the file.
create or replace function public.crm_terminal_poll(p_token text, p_busy boolean default false, p_version text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare j public.crm_terminal_jobs; on_ boolean; total int; each_ int;
begin
  if not public.crm_terminal_agent_ok(p_token) then raise exception 'not allowed' using errcode = '42501'; end if;
  update public.crm_terminal_agent set seen_at = now(), busy = coalesce(p_busy, false), version = left(p_version, 20) where id = 1;
  perform public.crm_terminal_sweep();
  select terminal_on into on_ from public.crm_settings order by id limit 1;
  if not coalesce(on_, false) then return null; end if;
  if coalesce(p_busy, false) then                              -- Priority is charging: our request does not wait behind it
    update public.crm_terminal_jobs set status = 'busy', done_at = now(), message = 'המסוף תפוס בחיוב מפריוריטי. לנסות שוב בעוד רגע'
     where status = 'queued';
    return null;
  end if;
  update public.crm_terminal_jobs set status = 'running', claimed_at = now()
   where id = (select id from public.crm_terminal_jobs where status = 'queued' order by id limit 1 for update skip locked)
   returning * into j;
  if not found then return null; end if;
  total := round(j.amount * 100)::int;
  each_ := ceil(total::numeric / j.payments)::int;             -- as Priority splits: the first payment takes the remainder
  return jsonb_build_object('id', j.id, 'agorot', total, 'payments', j.payments,
                            'first', total - each_ * (j.payments - 1), 'each', each_, 'more', j.payments - 1,
                            'remark', 9000 + (j.id % 1000));
end $function$;

-- The agent: the answer of the terminal. p_message is a short code (the agent's script is plain ASCII); the words the
-- staff read are chosen here.
create or replace function public.crm_terminal_done(p_token text, p_id bigint, p_status text, p_response text default null, p_last4 text default null, p_message text default null) returns boolean
language plpgsql security definer set search_path to 'public' as $function$
declare n int; code text := case when p_response ~ '^[0-9]{3}$' then p_response end; words text;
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
    when p_message = 'amount_mismatch' then 'המסוף אישר, אבל הסכום בתשובה לא תואם. לבדוק ברשימת החיובים לפני שמחייבים שוב'
    when p_message = 'no_answer' then 'לא התקבלה תשובה מהמסוף. לבדוק ברשימת החיובים לפני שמחייבים שוב'
    else 'התקבלה תשובה לא ברורה מהמסוף. לבדוק ברשימת החיובים לפני שמחייבים שוב' end;
  update public.crm_terminal_jobs set status = p_status, done_at = now(), response = code,
         last4 = case when p_status = 'approved' and p_last4 ~ '^[0-9]{4}$' then p_last4 end,
         message = words
   where id = p_id and status = 'running';
  get diagnostics n = row_count;
  return n > 0;
end $function$;

revoke all on function public.crm_terminal_state(), public.crm_terminal_charge(numeric, int), public.crm_terminal_job(bigint), public.crm_terminal_cancel(bigint) from public, anon;
grant execute on function public.crm_terminal_state(), public.crm_terminal_charge(numeric, int), public.crm_terminal_job(bigint), public.crm_terminal_cancel(bigint) to authenticated;
revoke all on function public.crm_terminal_poll(text, boolean, text), public.crm_terminal_done(text, bigint, text, text, text, text) from public;
grant execute on function public.crm_terminal_poll(text, boolean, text), public.crm_terminal_done(text, bigint, text, text, text, text) to anon, authenticated;
