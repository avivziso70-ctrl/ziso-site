-- "מה פתוח היום" (Aviv 30.11.2026: the system imposes order and closes every loop). One daily picture of everything that is
-- still open or does not agree, in four plain groups, built from crm_open_loops() (payments, cheques, supplier orders, deliveries,
-- cross checks). Every morning one snapshot is kept, so the page can say how many closed and how many opened since the morning,
-- and one push goes out only when something is stuck. Read-only over the business tables. Staff only. No DROP.

create or replace function public.crm_status_group(k text) returns text language sql immutable as $$
  select case
    when k in ('receipt', 'credit', 'proof', 'deal_invoice', 'doc_send') or k like 'chq%' then 'money'
    when k in ('po_ack', 'po_cancel', 'po_goods', 'po_invoice', 'supinv') then 'buy'
    when k like 'dlv%' then 'dlv'
    else 'check' end
$$;

create table if not exists public.crm_status_days (
  day date primary key,
  open int not null,
  stuck int not null,
  amount numeric,
  refs jsonb not null default '[]'::jsonb,
  at timestamptz not null default now()
);
alter table public.crm_status_days enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'crm_status_days' and policyname = 'crm_status_days_staff') then
    create policy crm_status_days_staff on public.crm_status_days for select using (public.crm_me() is not null);
  end if;
end $$;

-- what was done on one day. Sums of money only for whoever may see the bank screens.
create or replace function public.crm_day_activity(d date, sums boolean) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'day', d,
    'pay_n', (select count(*) from crm_takings t where t.cancelled_at is null and (t.method <> 'card_link' or t.paid_at is not null)
              and (coalesce(t.paid_at, t.at) at time zone 'Asia/Jerusalem')::date = d),
    'pay_sum', case when sums then (select coalesce(sum(t.amount), 0) from crm_takings t where t.cancelled_at is null and (t.method <> 'card_link' or t.paid_at is not null)
              and (coalesce(t.paid_at, t.at) at time zone 'Asia/Jerusalem')::date = d) end,
    'orders_n', (select count(*) from crm_deals x where x.cancelled_at is null and (x.created_at at time zone 'Asia/Jerusalem')::date = d),
    'po_n', (select count(*) from crm_po o where o.sent_at is not null and (o.sent_at at time zone 'Asia/Jerusalem')::date = d),
    'goods_n', (select count(*) from crm_receipts r where (r.created_at at time zone 'Asia/Jerusalem')::date = d),
    'dlv_n', (select count(*) from crm_deliveries v where v.done_at is not null and (v.done_at at time zone 'Asia/Jerusalem')::date = d),
    'chq_n', (select count(*) from crm_cheques c where c.cancelled_at is null and (c.at at time zone 'Asia/Jerusalem')::date = d))
$$;
revoke all on function public.crm_day_activity(date, boolean) from public, anon, authenticated;

-- the whole picture for the page and for the chat
create or replace function public.crm_daily_status() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare
  today date := (now() at time zone 'Asia/Jerusalem')::date;
  prev date := today - 1;
  sums boolean; snap crm_status_days; res jsonb; cur jsonb;
begin
  if public.crm_me() is null and session_user <> 'postgres' and coalesce(auth.role(), '') <> 'service_role' then raise exception 'staff only'; end if;
  if extract(dow from prev) = 6 then prev := prev - 1; end if; -- Saturday is closed: the day before Sunday is Friday
  sums := public.crm_is_owner() or exists (select 1 from crm_staff s where s.email = public.crm_me() and s.sees_bank);
  select * into snap from crm_status_days where day <= today order by day desc limit 1;
  select coalesce(jsonb_agg(l.ref), '[]'::jsonb) into cur from crm_open_loops() l;
  select jsonb_build_object(
    'today', today,
    'open', (select count(*) from crm_open_loops()),
    'stuck', (select count(*) from crm_open_loops() l where l.stuck),
    'groups', coalesce((select jsonb_agg(g order by (g ->> 'stuck')::int desc, (g ->> 'n')::int desc) from (
      select jsonb_build_object('key', crm_status_group(l.kind), 'n', count(*), 'stuck', count(*) filter (where l.stuck), 'amount', sum(l.amount),
        'items', jsonb_agg(jsonb_build_object('ref', l.ref, 'kind', l.kind, 'title', l.title, 'label', l.label, 'owner', l.owner, 'amount', l.amount, 'stuck', l.stuck,
          'link', l.link, 'tail9', l.tail9, 'due', l.due_at,
          'days', greatest(0, today - (l.opened_at at time zone 'Asia/Jerusalem')::date)) order by l.stuck desc, l.opened_at)) g
      from crm_open_loops() l group by crm_status_group(l.kind)) x), '[]'::jsonb),
    'was', case when snap.day is null then null else jsonb_build_object('day', snap.day, 'open', snap.open, 'stuck', snap.stuck,
      'closed', (select count(*) from jsonb_array_elements_text(snap.refs) r where not cur ? r),
      'fresh', (select count(*) from jsonb_array_elements_text(cur) r where not snap.refs ? r)) end,
    'now', public.crm_day_activity(today, sums),
    'prev', public.crm_day_activity(prev, sums)
  ) into res;
  return res;
end $$;
revoke all on function public.crm_daily_status() from public, anon;
grant execute on function public.crm_daily_status() to authenticated, service_role;

-- every morning: keep the snapshot; one push, only on a working day and only when something is stuck
create or replace function public.crm_daily_status_run() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  today date := (now() at time zone 'Asia/Jerusalem')::date;
  n int; s int; a numeric; refs jsonb; first text; v_token text; ins int; fresh boolean;
begin
  select count(*), count(*) filter (where l.stuck), sum(l.amount), coalesce(jsonb_agg(l.ref), '[]'::jsonb),
         (array_agg(l.title order by l.stuck desc, l.opened_at))[1]
    into n, s, a, refs, first from crm_open_loops() l;
  insert into crm_status_days (day, open, stuck, amount, refs) values (today, n, s, a, refs) on conflict (day) do nothing;
  get diagnostics ins = row_count; fresh := ins > 0;
  if fresh and s > 0 and extract(dow from today) <> 6 then
    begin
      select hook_token into v_token from crm_push_keys where id = 1;
      perform net.http_post(
        url := 'https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-push',
        headers := jsonb_build_object('content-type', 'application/json', 'x-hook-token', v_token),
        body := jsonb_build_object('action', 'notify', 'phone', '0000000000', 'type', 'pay', 'name', 'מה פתוח הבוקר',
          'text', case when s = 1 then 'דבר אחד תקוע ומחכה לסגירה: ' else s || ' דברים תקועים ומחכים לסגירה. הראשון: ' end || coalesce(first, '')));
    exception when others then null; -- a push problem never blocks the snapshot
    end;
  end if;
  return jsonb_build_object('day', today, 'new', fresh, 'stuck', s);
end $$;
revoke all on function public.crm_daily_status_run() from public, anon, authenticated;

-- 05:15 UTC = 07:15 in winter, 08:15 in summer (Israel)
do $$ begin
  if not exists (select 1 from cron.job where jobname = 'crm-daily-status') then
    perform cron.schedule('crm-daily-status', '15 5 * * *', 'select public.crm_daily_status_run()');
  end if;
end $$;
