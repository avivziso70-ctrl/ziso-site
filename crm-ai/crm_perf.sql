-- Performance of each staff member, from work outcomes only (Aviv 30.11.2026: "גם הערכות ביצועים. כל יוזר נמדד"). Migration crm_perf.
-- What is counted: tasks closed and how fast, tasks stuck past their date, orders / payments / supplier orders entered,
-- deliveries set and those whose day passed without being done, answers sent to customers from the system and how long
-- after the customer wrote, and the open checks (missing item code, price off the supplier list, margin under the floor)
-- on the person's own orders. Never: chat content, the chat's memory, anything personal, pay.
-- Rules: off until the owner turns it on (crm_settings.perf_on), after the staff notice wording is checked. Each person
-- sees only their own numbers, after acknowledging the notice (crm_staff_notice kind 'performance'). The owner's view
-- lists only people who acknowledged it. Numbers inform a conversation; nothing is decided automatically from them.

alter table public.crm_settings add column if not exists perf_on boolean not null default false;

create or replace function public.crm_perf_one(p_email text, p_days int) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare e text := lower(p_email); since timestamptz := now() - make_interval(days => greatest(1, least(coalesce(p_days, 30), 365))); r jsonb;
begin
  select jsonb_build_object(
    'tasks_done', (select count(*) from crm_tasks where lower(done_by) = e and done_at >= since),
    'tasks_hours', (select round((percentile_cont(0.5) within group (order by extract(epoch from done_at - at) / 3600))::numeric, 1)
                    from crm_tasks where lower(done_by) = e and done_at >= since and at is not null),
    'tasks_stuck', (select count(*) from crm_tasks where lower(assigned_to) = e and done_at is null and due is not null and due < now()),
    'orders', (select count(*) from crm_deals where lower("by") = e and created_at >= since),
    'payments', (select count(*) from crm_takings where lower("by") = e and "at" >= since and cancelled_at is null),
    'supplier_orders', (select count(*) from crm_po where lower("by") = e and created_at >= since and cancelled_at is null),
    'deliveries', (select count(*) from crm_deliveries where lower("by") = e and "at" >= since and cancelled_at is null),
    'deliveries_missed', (select count(*) from crm_deliveries where lower("by") = e and cancelled_at is null and done_at is null and day is not null and day < (now() at time zone 'Asia/Jerusalem')::date),
    'replies', (select count(*) from crm_audit where lower(who) = e and action = 'send' and at >= since),
    'reply_minutes', (select round((percentile_cont(0.5) within group (order by m))::numeric)
                      from (select extract(epoch from a.at - (select max(w.ts) from wa_messages w where w.dir = 'in' and right(regexp_replace(w.phone, '\D', '', 'g'), 9) = a.tail9 and w.ts <= a.at)) / 60 m
                            from crm_audit a where lower(a.who) = e and a.action = 'send' and a.at >= since and a.tail9 is not null) x where m is not null and m < 7 * 24 * 60),
    'checks_open', (select count(*) from crm_cross_checks() c where c.kind in ('deal_check', 'po_check') and (
                      (c.kind = 'deal_check' and exists (select 1 from crm_deals d where 'dealchk:' || d.id = c.ref and lower(d."by") = e)) or
                      (c.kind = 'po_check' and exists (select 1 from crm_po o where 'pochk:' || o.id = c.ref and lower(o."by") = e))))
  ) into r;
  return r;
end $$;
revoke all on function public.crm_perf_one(text, int) from public, anon, authenticated;

create or replace function public.crm_perf(p_days int default 30) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare me text := lower(public.crm_me()); owner boolean; on_ boolean; acked boolean;
begin
  if me is null then return null; end if;
  select coalesce(perf_on, false) into on_ from crm_settings where id = 1;
  select role = 'owner' into owner from crm_staff where lower(email) = me;
  acked := exists (select 1 from crm_staff_notice where email = me and kind = 'performance');
  if not coalesce(on_, false) and not coalesce(owner, false) then return jsonb_build_object('off', true); end if;
  if not acked and not coalesce(owner, false) then return jsonb_build_object('notice', true); end if;
  return jsonb_build_object('on', coalesce(on_, false), 'owner', coalesce(owner, false), 'days', p_days,
    'me', public.crm_perf_one(me, p_days),
    'team', case when coalesce(owner, false) and coalesce(on_, false) then (
      select coalesce(jsonb_agg(jsonb_build_object('name', s.name, 'acked', n.acked_at is not null,
               'n', case when n.acked_at is not null then public.crm_perf_one(s.email, p_days) end) order by s.name), '[]'::jsonb)
      from crm_staff s left join crm_staff_notice n on n.email = lower(s.email) and n.kind = 'performance'
      where s.active and lower(s.email) <> me) end);
end $$;
revoke all on function public.crm_perf(int) from public, anon;
grant execute on function public.crm_perf(int) to authenticated;

-- The owner turns the measuring on (after the notice wording is checked) or off. Logged.
create or replace function public.crm_perf_set(p_on boolean) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare me text := lower(public.crm_me());
begin
  if me is null or not exists (select 1 from crm_staff where lower(email) = me and role = 'owner') then raise exception 'PERF: owner only'; end if;
  update crm_settings set perf_on = coalesce(p_on, false), updated_at = now(), updated_by = me where id = 1;
  insert into crm_audit (at, who, action, detail) values (now(), me, case when p_on then 'perf_on' else 'perf_off' end, null);
  return true;
end $$;
revoke all on function public.crm_perf_set(boolean) from public, anon;
grant execute on function public.crm_perf_set(boolean) to authenticated;
