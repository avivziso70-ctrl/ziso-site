-- Fewer, focused phone alerts (Aviv 24.12.2026: "אני מקבל מלא התראות... מיותר. בוא נעבור להתראות ממוקדות").
-- Before: every alert went to every device (176 incoming WhatsApps a week, on 5 devices of the owner), and Eilat and Shir have
-- no registered device at all. Now:
--   * an incoming WhatsApp and the "what is open this morning" line no longer alert anyone;
--   * every other alert goes to the ONE person who handles it (crm_alert_who). No device there: the alert goes to a staff
--     member who has one, else to the owner, and says who it is for. So nothing urgent goes silent;
--   * a customer who waits is told once per wait, all of them in one alert: a first-time customer or a complaint after
--     30 working minutes, anyone else after 2 working hours (crm_wait_alerts_run). It replaces the "crm-ai-alerts" job;
--   * crm_urgent_for gives the staff's Claude the same urgent things (my_open_items), so Duet can read them.
-- Who handles what = crm_chase_kind rows "alert:<kind>" (Aviv's 17.12 guideline: Shir customers, Eilat documents, Moshe suppliers).
-- Safe to run again. Nothing here writes to a customer or a supplier.

insert into public.crm_chase_kind (kind, email)
select v.kind, lower(s.email)
from (values ('alert:meeting', 'info@%'), ('alert:waiting', 'info@%'), ('alert:po', 'moshe@%'),
             ('alert:goods', 'moshe@%'), ('alert:paid', 'eilat@%'), ('alert:refund', 'eilat@%')) v(kind, who)
join public.crm_staff s on s.active and lower(s.email) like v.who
on conflict (kind) do nothing;

-- want = who handles it (the person who started it, else the kind's person); dev = whose device gets it
create or replace function public.crm_alert_who(p_kind text, p_by text default null, out want text, out dev text, out want_name text)
language plpgsql stable security definer set search_path to 'public' as $function$
begin
  select lower(s.email) into want from crm_staff s where s.active and lower(s.email) = lower(p_by);
  if want is null then
    select s.email into want from (
      select lower(k.email) email, 1 o from crm_chase_kind k where k.kind = 'alert:' || p_kind
      union all select lower(c.email), 2 from crm_chase_owner c where c.owner = '*'
      union all select lower(b.email), 3 from crm_staff b where b.active and b.role = 'owner') s
    where exists (select 1 from crm_staff a where a.active and lower(a.email) = s.email) order by s.o limit 1;
  end if;
  select lower(s.email) into dev from crm_staff s
    where s.active and exists (select 1 from crm_push_subs d where lower(d.staff_email) = lower(s.email))
    order by (lower(s.email) = want) desc, (s.role = 'owner'), s.created_at limit 1;
  dev := coalesce(dev, want);
  select split_part(s.name, ' ', 1) into want_name from crm_staff s where lower(s.email) = want;
end $function$;

create or replace function public.crm_alert_body(p_kind text, p_by text default null) returns jsonb
language sql stable security definer set search_path to 'public' as $function$
  select jsonb_strip_nulls(jsonb_build_object('action', 'notify', 'to', w.dev, 'for', case when w.dev is distinct from w.want then w.want_name end))
  from crm_alert_who(p_kind, p_by) w
$function$;

-- The senders stay as they are; only the address is added.
do $patch$
declare x record; d text; n text;
begin
  for x in select * from (values
    ('crm_pay_paid',       $q$crm_alert_body('paid', new.created_by) || jsonb_build_object($q$),
    ('crm_po_notify',      $q$crm_alert_body('po', new."by") || jsonb_build_object($q$),
    ('crm_po_push',        $q$crm_alert_body('po') || jsonb_build_object($q$),
    ('crm_receipt_notify', $q$crm_alert_body('goods', new.po_by) || jsonb_build_object($q$),
    ('crm_refunds_task',   $q$crm_alert_body('refund', new."by") || jsonb_build_object($q$),
    ('crm_meeting_push',   $q$crm_alert_body('meeting') || jsonb_build_object($q$),
    ('crm_push_on_wa',     $q$jsonb_build_object('action', 'notify', 'quiet', true, $q$)) v(fn, put)
  loop
    select pg_get_functiondef(p.oid) into strict d from pg_proc p where p.pronamespace = 'public'::regnamespace and p.proname = x.fn;
    if position('crm_alert_body(' in d) > 0 or position('''quiet''' in d) > 0 then continue; end if;
    if (select count(*) from regexp_matches(d, $r$jsonb_build_object\(\s*'action',\s*'notify',\s*$r$, 'g')) <> 1 then
      raise exception 'unexpected text in %', x.fn; end if;
    n := regexp_replace(d, $r$jsonb_build_object\(\s*'action',\s*'notify',\s*$r$, x.put);
    execute n;
  end loop;

  -- the list of conversations is also read by the database's own jobs and by the staff's Claude connector
  select pg_get_functiondef('public.crm_inbox(text,integer)'::regprocedure) into d;
  if position('session_user' in d) = 0 then
    n := replace(d, 'if public.crm_me() is null then return; end if;',
      'if public.crm_me() is null and coalesce(auth.role(), '''') <> ''service_role'' and not (session_user = ''postgres'' and auth.role() is null) then return; end if;');
    if n = d then raise exception 'unexpected text in crm_inbox'; end if;
    execute n;
  end if;

  -- with few alerts a healthy device can be quiet for more than four days
  select pg_get_functiondef('public.sys_health_run()'::regprocedure) into d;
  if position('last_ok_at > now() - interval ''21 days''' in d) = 0 then
    n := replace(d, 'last_ok_at > now() - interval ''4 days''', 'last_ok_at > now() - interval ''21 days''');
    if n = d then raise exception 'unexpected text in sys_health_run'; end if;
    execute n;
  end if;
end $patch$;

-- The morning snapshot stays (the "what is open" screen uses it); its alert to everybody is gone: each person gets
-- their own reminder from crm_chase_run.
create or replace function public.crm_daily_status_run() returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare
  today date := (now() at time zone 'Asia/Jerusalem')::date;
  n int; s int; a numeric; refs jsonb; ins int;
begin
  select count(*), count(*) filter (where l.stuck), sum(l.amount), coalesce(jsonb_agg(l.ref), '[]'::jsonb)
    into n, s, a, refs from crm_open_loops() l;
  insert into crm_status_days (day, open, stuck, amount, refs) values (today, n, s, a, refs) on conflict (day) do nothing;
  get diagnostics ins = row_count;
  return jsonb_build_object('day', today, 'new', ins > 0, 'stuck', s);
end $function$;

-- Customers who wait for an answer from a person: the same list as the CRM page, without suppliers and carriers.
create or replace function public.crm_waiting()
returns table (tail9 text, phone text, name text, since timestamptz, biz_min numeric, first_time boolean, flag boolean)
language sql stable security definer set search_path to 'public' as $function$
  select i.tail9, i.phone, coalesce(nullif(btrim(i.name), ''), 'לקוח בלי שם'), i.waiting_since, i.wait_biz_min,
         not exists (select 1 from wa_messages w where w.phone = i.phone and w.ts < i.waiting_since), i.flag
  from crm_inbox(null, 400) i
  where i.waiting_since is not null and not i.nc and i.tail9 is not null
    and i.last_ts > now() - interval '2 days'
    and not exists (select 1 from crm_ai a where a.tail9 = i.tail9 and a.temp = 'none')
    and not exists (select 1 from sp_contacts s where tail9(s.phone) = i.tail9)
    and not exists (select 1 from crm_carriers c where c.tail9 = i.tail9)
$function$;

create or replace function public.crm_wait_alerts_run() returns jsonb
language plpgsql security definer set search_path to 'public' as $function$
declare keys jsonb; n int; news int; names text; one text; v_token text;
begin
  if not crm_biz_open(now()) then return jsonb_build_object('open', false); end if;
  with due as (
    select w.*, w.tail9 || ':' || extract(epoch from w.since)::bigint k from crm_waiting() w
    where w.biz_min >= case when w.first_time or w.flag then 30 else 120 end),
  fresh as (
    select d.* from due d where not exists (
      select 1 from crm_audit a where a.action = 'wait_alert' and a.at > now() - interval '8 days' and a.detail->'keys' ? d.k))
  select jsonb_agg(f.k), count(*), count(*) filter (where f.first_time),
         string_agg(f.name || case when f.first_time then ' (פנייה ראשונה)' when f.flag then ' (תלונה או ביטול)' else '' end, ', '
                    order by f.first_time desc, f.flag desc, f.since), min(f.phone)
    into keys, n, news, names, one from fresh f;
  if n = 0 then return jsonb_build_object('open', true, 'waiting', 0); end if;
  insert into crm_audit (who, action, detail) values ('agent:crm-wait-alerts', 'wait_alert', jsonb_build_object('keys', keys, 'n', n, 'first_time', news));
  begin
    select hook_token into v_token from crm_push_keys where id = 1;
    perform net.http_post(
      url := 'https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-push',
      headers := jsonb_build_object('content-type', 'application/json', 'x-hook-token', v_token),
      body := crm_alert_body('waiting') || jsonb_build_object('phone', 'waiting', 'type', 'pay',
        'name', case when n = 1 then 'לקוח מחכה לתשובה' else n || ' לקוחות מחכים לתשובה' end,
        'text', names, 'url', case when n = 1 and one ~ '^[0-9]+$' then './#chat/' || one else './#today' end));
  exception when others then null;
  end;
  return jsonb_build_object('open', true, 'waiting', n);
end $function$;

-- What is urgent for this person right now, for their Claude (only what they handle; standing in is for phone alerts). The other open loops come from crm_chase_items_for.
create or replace function public.crm_urgent_for(p_email text)
returns table (label text, title text, opened_at timestamptz)
language sql stable security definer set search_path to 'public' as $function$
  select * from (
    select 'פגישה שמחכה לאישור'::text, coalesce(nullif(btrim(t.short), ''), r.name, 'לקוח'), r.asked_at
      from crm_meeting_requests r left join crm_tasks t on t.id = r.task_id, crm_alert_who('meeting') w
      where r.closed_at is null and lower(p_email) = w.want
    union all
    select case when c.first_time then 'פנייה ראשונה שמחכה לתשובה' when c.flag then 'תלונה או ביטול שמחכים לתשובה' else 'לקוח מחכה לתשובה' end, c.name, c.since
      from crm_waiting() c, crm_alert_who('waiting') w
      where c.biz_min >= 30 and lower(p_email) = w.want
    union all
    select l.label, l.title, l.opened_at
      from crm_open_loops() l, crm_staff s
      where l.kind in ('po_ack', 'po_cancel') and l.stuck and s.active and lower(s.email) = lower(p_email) and l.owner = s.name
  ) u(label, title, opened_at) order by opened_at
$function$;

revoke all on function public.crm_alert_who(text, text), public.crm_alert_body(text, text), public.crm_waiting(),
  public.crm_wait_alerts_run(), public.crm_urgent_for(text), public.crm_daily_status_run() from public, anon, authenticated;
grant execute on function public.crm_alert_who(text, text), public.crm_alert_body(text, text), public.crm_waiting(),
  public.crm_wait_alerts_run(), public.crm_urgent_for(text), public.crm_daily_status_run() to service_role;

-- every half hour in opening hours, instead of the old job (which sent three alerts at 08:00 and then reached its daily cap)
select cron.schedule('crm-wait-alerts', '5,35 5-16 * * 0-5', 'select public.crm_wait_alerts_run()');
select cron.alter_job(jobid, active := false) from cron.job where jobname = 'crm-ai-alerts';
