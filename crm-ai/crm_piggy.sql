-- The money pig fills against the day's receipts target (Aviv 9.12.2026: "אחרי כל תשלום לעסק ... חזיר שאוכל שטרות
-- ... מתמלאת ביחס ליעד המכירות"). crm_piggy() gives every active staff member ONE number: how full the pig is
-- today, in percent. No sum of money leaves the database.
--
-- Target: crm_settings.day_target per working day (15,000 = the floor of the daily receipts goal), half on
-- Friday, none on Saturday (then pct is null and the pig just eats).
-- Money in today = the best we know at this minute:
--   cards   = the larger of (Tranzila's charges of today minus refunds, synced every hour) and
--             (what our own screens already know: payment links paid today + terminal charges recorded in the till)
--   others  = the larger of (cash, cheques and transfers recorded in the till today) and
--             (today's non-card receipts from Priority, which arrive twice a day)
-- "The larger of" and not a sum, because until 1.1.2027 the same money is recorded both in our till and on a
-- Priority receipt. It is a gauge for the team, not bookkeeping.

alter table public.crm_settings add column if not exists day_target numeric not null default 15000;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'crm_settings_day_target_pos') then
    alter table public.crm_settings add constraint crm_settings_day_target_pos check (day_target > 0);
  end if;
end $$;

create or replace function public.crm_piggy()
returns jsonb
language plpgsql
stable security definer
set search_path to 'public'
as $function$
declare
  d date := (now() at time zone 'Asia/Jerusalem')::date;
  dow int := extract(dow from (now() at time zone 'Asia/Jerusalem'))::int;
  tgt numeric; tz numeric; ours numeric; till numeric; prio numeric; got numeric;
begin
  if public.crm_me() is null then raise exception 'not allowed' using errcode = '42501'; end if;

  select day_target into tgt from public.crm_settings order by id limit 1;
  tgt := coalesce(tgt, 15000) * case dow when 5 then 0.5 when 6 then 0 else 1 end;

  select coalesce(sum(case when kind = 'refund' then -amount else amount end), 0) into tz
    from public.fin_card_tx where tx_date = d;

  select coalesce((select sum(coalesce(paid_sum, amount)) from public.crm_pay_requests
                    where status = 'paid' and not coalesce(test, false)
                      and (paid_at at time zone 'Asia/Jerusalem')::date = d), 0)
       + coalesce((select sum(amount) from public.crm_takings
                    where method = 'card_terminal' and cancelled_at is null
                      and (at at time zone 'Asia/Jerusalem')::date = d), 0)
    into ours;

  select coalesce(sum(amount), 0) into till from public.crm_takings
   where method not in ('card_terminal', 'card_link') and cancelled_at is null
     and (at at time zone 'Asia/Jerusalem')::date = d;

  select coalesce(sum(amount), 0) into prio from public.priority_receipts
   where date = d and method in ('מזומן', 'המחאה', 'העברה');

  got := greatest(tz, ours) + greatest(till, prio);

  return jsonb_build_object(
    'day', d,
    'pct', case when tgt > 0 then least(999, greatest(0, round(got * 100 / tgt)))::int end);
end $function$;

revoke all on function public.crm_piggy() from public, anon;
grant execute on function public.crm_piggy() to authenticated, service_role;
