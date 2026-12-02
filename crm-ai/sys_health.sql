-- System health (1.12.2026, Aviv: "כמה שיותר אמינה ואוטומטית"). The system watches itself: every 10 minutes one function
-- checks the scheduled jobs, the calls they make, the data feeds, the books, the queues and the heartbeats of outside jobs
-- (backup, self-test), keeps one row per check in sys_health, and sends ONE push to the owner only, when a check has been
-- red twice in a row. Nothing here changes business data. Owner only. No DROP.
--   sys_beat(key, ok, detail)  : any outside job (backup, robot, self-test) reports "I ran" here; a late beat turns red.
--   sys_health_public()        : {ok, age_min, bad} with no details, for the outside watchdog (GitHub Actions) that
--                                checks that this watcher itself is alive.
--   sys_health_cfg             : dates the checks need (Priority feeds end, WhatsApp token expiry).

create table if not exists public.sys_health (
  key text primary key,
  title text not null,
  ok boolean not null,
  detail text,
  hint text,
  since timestamptz not null default now(),
  bad_runs int not null default 0,
  alerted_at timestamptz,
  checked_at timestamptz not null default now()
);
alter table public.sys_health enable row level security;

create table if not exists public.sys_beats (
  key text primary key,
  title text not null,
  at timestamptz,
  ok boolean,
  detail text,
  max_age interval not null default interval '8 days'
);
alter table public.sys_beats enable row level security;

create table if not exists public.sys_health_cfg (key text primary key, val text not null);
alter table public.sys_health_cfg enable row level security;
insert into public.sys_health_cfg (key, val) values
  ('priority_until', '2027-01-01'),      -- from this day the Priority robot and its feeds are not expected any more
  ('wa_token_expires', '2026-12-27')     -- WhatsApp (Meta) token must be renewed before this day
on conflict (key) do nothing;

do $$ begin
  if not exists (select 1 from pg_policies where tablename = 'sys_health' and policyname = 'sys_health_owner') then
    create policy sys_health_owner on public.sys_health for select using (public.crm_is_owner());
  end if;
  if not exists (select 1 from pg_policies where tablename = 'sys_beats' and policyname = 'sys_beats_owner') then
    create policy sys_beats_owner on public.sys_beats for select using (public.crm_is_owner());
  end if;
end $$;

-- an outside job says "I ran". Unknown keys are refused, so a typo cannot hide a missing beat.
create or replace function public.sys_beat(p_key text, p_ok boolean, p_detail text default null) returns boolean
language plpgsql security definer set search_path to 'public' as $$
begin
  update sys_beats set at = now(), ok = p_ok, detail = left(p_detail, 300) where key = p_key;
  return found;
end $$;
revoke all on function public.sys_beat(text, boolean, text) from public, anon, authenticated;
grant execute on function public.sys_beat(text, boolean, text) to service_role;

create or replace function public.sys_health_set(p_key text, p_title text, p_ok boolean, p_detail text, p_hint text) returns void
language sql security definer set search_path to 'public' as $$
  insert into sys_health as h (key, title, ok, detail, hint, bad_runs)
  values (p_key, p_title, p_ok, left(p_detail, 400), p_hint, case when p_ok then 0 else 1 end)
  on conflict (key) do update set
    title = excluded.title, detail = excluded.detail, hint = excluded.hint, checked_at = now(), ok = excluded.ok,
    since = case when h.ok is distinct from excluded.ok then now() else h.since end,
    bad_runs = case when excluded.ok then 0 else h.bad_runs + 1 end,
    alerted_at = case when excluded.ok then null else h.alerted_at end
$$;
revoke all on function public.sys_health_set(text, text, boolean, text, text) from public, anon, authenticated;

create or replace function public.sys_health_run() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  il timestamp := now() at time zone 'Asia/Jerusalem';
  dow int := extract(dow from il); hr int := extract(hour from il);
  workday boolean := dow between 0 and 4;
  pri_on boolean := current_date < coalesce((select val::date from sys_health_cfg where key = 'priority_until'), date '2027-01-01');
  n int; t text; ts timestamptz; d date; r record; v_token text; bad int; first text; owners text[]; finok boolean; gap numeric;
begin
  -- 1. scheduled jobs that failed in the last hour
  select count(*), string_agg(distinct j.jobname, ', ') into n, t
    from cron.job_run_details x join cron.job j on j.jobid = x.jobid
   where x.start_time > now() - interval '1 hour' and x.status = 'failed';
  perform sys_health_set('cron', 'משימות אוטומטיות', n = 0,
    case when n = 0 then 'כל המשימות המתוזמנות רצו בשעה האחרונה בלי תקלה' else n || ' הרצות נכשלו בשעה האחרונה: ' || t end,
    'לכתוב לקלוד בשרשור המערכות: "משימה מתוזמנת נכשלת"');

  -- 2. calls the jobs make to our own functions: answers that are not OK in the last 30 minutes
  select count(*), string_agg(distinct coalesce(status_code::text, 'אין תשובה') || ' ' || left(coalesce(content, error_msg, ''), 40), ' | ') into n, t
    from net._http_response where created > now() - interval '30 minutes' and status_code >= 400;
  perform sys_health_set('http', 'פונקציות הענן', n < 3,
    case when n = 0 then 'כל הקריאות לפונקציות נענו תקין' when n < 3 then n || ' תשובות שגויות בחצי השעה האחרונה (מתחת לסף)' else n || ' תשובות שגויות בחצי השעה האחרונה: ' || t end,
    'לכתוב לקלוד בשרשור המערכות: "פונקציה מחזירה שגיאה"');

  -- 3. Priority robot and feeds (only until Priority is left)
  if pri_on then
    select last_seen into ts from priority_robot_status order by last_seen desc limit 1;
    perform sys_health_set('robot', 'המחשב במשרד (רובוט)', coalesce(ts > now() - interval '30 minutes', false),
      case when ts is null then 'לא התקבל אות חיים' else 'אות חיים אחרון לפני ' || round(extract(epoch from now() - ts) / 60) || ' דקות' end,
      'לבדוק שהמחשב "משרד 2" דולק ומחובר לאינטרנט');
    select count(*), string_agg(key, ', ') into n, t from priority_sync where synced_at < now() - interval '54 hours';
    perform sys_health_set('priority_feeds', 'נתונים מפריוריטי', n = 0,
      case when n = 0 then 'כל ההזנות התעדכנו ביומיים האחרונים' else n || ' הזנות לא התעדכנו יותר מיומיים: ' || t end,
      'לכתוב "בדוק" בשרשור רובוט פריוריטי');
  else
    update sys_health set ok = true, detail = 'לא בשימוש מאז היציאה מפריוריטי', bad_runs = 0, alerted_at = null, checked_at = now() where key in ('robot', 'priority_feeds');
  end if;

  -- 4. bank and card feed (nightly)
  select max(ran_at), coalesce(bool_and(ok) filter (where ran_at > now() - interval '36 hours'), false) into ts, finok from fin_sync_log;
  perform sys_health_set('fin_feed', 'נתוני בנק ואשראי', coalesce(ts > now() - interval '36 hours', false) and finok,
    case when ts is null then 'אין רישום סנכרון' when ts <= now() - interval '36 hours' then 'סנכרון אחרון לפני ' || round(extract(epoch from now() - ts) / 3600) || ' שעות'
         when not finok then 'הסנכרון האחרון דיווח על תקלה' else 'התעדכן בלילה האחרון' end,
    'לכתוב לקלוד בשרשור התזרים: "נתוני הבנק לא התעדכנו"');

  -- 4b. cash board (2.12.2026 sanity check: the calendar was copied day to day from 19.11, so the board computed from an old
  --     balance and no check noticed). Workdays after 09:00: today's row exists, today's opening = the live balance, and no
  --     day before today is still marked as an estimate.
  if workday and hr >= 9 then
    select count(*) filter (where (x->>'date')::date < c.as_of and exists (select 1 from jsonb_array_elements(x->'items') i where (i->>'est')::boolean)),
           max(abs((x->>'open')::numeric - c.balance)) filter (where (x->>'date')::date = c.as_of), max(c.as_of)
      into n, gap, d
      from (select * from cash_snapshot order by as_of desc limit 1) c, jsonb_array_elements(coalesce(c.calendar, '[]'::jsonb)) x;
    perform sys_health_set('cash_board', 'לוח התזרים', d = current_date and n = 0 and coalesce(gap, 0) < 1,
      case when d is distinct from current_date then 'התזרים לא עודכן היום (אחרון: ' || coalesce(to_char(d, 'DD.MM'), 'אין') || ')'
           when n > 0 then n || ' ימים שעברו עדיין מוצגים כתחזית ולא לפי הבנק'
           when coalesce(gap, 0) >= 1 then 'יתרת הפתיחה של היום בלוח לא שווה ליתרה בבנק'
           else 'עודכן היום מהיתרה החיה' end,
      'לכתוב לקלוד בשרשור התזרים: "לוח התזרים לא תואם לבנק"');
  end if;

  -- 5. WhatsApp: nothing came in for more than a day on a working day, and the token date
  select max(m.ts) into ts from wa_messages m where m.dir = 'in';
  perform sys_health_set('wa_in', 'וואטסאפ נכנס', not (workday and hr >= 12 and ts < now() - interval '26 hours'),
    'הודעה אחרונה מלקוח: ' || to_char(ts at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI'),
    'לבדוק שהחיבור של וואטסאפ העסקי במטא פעיל');
  select val::date into d from sys_health_cfg where key = 'wa_token_expires';
  if d is not null then
    perform sys_health_set('wa_token', 'מפתח וואטסאפ (מטא)', d - current_date > 10,
      case when d < current_date then 'פג ב-' || to_char(d, 'DD.MM') else 'בתוקף עד ' || to_char(d, 'DD.MM.YYYY') || ' (עוד ' || (d - current_date) || ' ימים)' end,
      'צריך לחדש את המפתח במטא לפני התאריך, אחרת הוואטסאפ מפסיק לעבוד');
  end if;

  -- 6. the books: every journal entry must balance; nothing may wait in the SUMIT queue with an error
  select count(*) into n from (select journal_id from acc_journal_lines group by 1 having round(sum(debit) - sum(credit), 2) <> 0) x;
  perform sys_health_set('ledger', 'הנהלת חשבונות: איזון', n = 0,
    case when n = 0 then 'כל הפקודות מאוזנות (חובה = זכות)' else n || ' פקודות יומן לא מאוזנות' end,
    'לכתוב לקלוד בשרשור הנהלת החשבונות: "יש פקודה לא מאוזנת"');
  select count(*) into n from acc_sumit_outbox where sent_at is null and (attempts >= 3 or queued_at < now() - interval '6 hours');
  perform sys_health_set('sumit', 'שליחה לסאמיט', n = 0,
    case when n = 0 then 'אין פקודות תקועות בתור' else n || ' פקודות מחכות לשליחה יותר מדי זמן' end,
    'לכתוב לקלוד בשרשור הנהלת החשבונות: "התור לסאמיט תקוע"');

  -- 7. queues: documents and prints that staff asked for and nobody served (copies prepared in advance for the customer page
  --    wait for the evening run, so they get 36 hours)
  select (select count(*) from crm_doc_requests where status = 'queued' and requested_at > now() - interval '7 days' and requested_at < now() - case when coalesce(note, '') like 'הכנה מראש%' then interval '36 hours' else interval '2 hours' end)
       + (select count(*) from crm_print_requests where status not in ('printed', 'failed', 'cancelled') and requested_at < now() - interval '2 hours' and requested_at > now() - interval '7 days')
       + (select count(*) from sp_uploads where status not in ('approved', 'parsed', 'rejected') and created_at < now() - interval '2 hours' and created_at > now() - interval '7 days') into n;
  perform sys_health_set('queues', 'תורים (מסמכים, הדפסות, מחירונים)', n = 0,
    case when n = 0 then 'אין בקשות שמחכות יותר משעתיים' else n || ' בקשות מחכות יותר משעתיים' end,
    'לבדוק שהמחשב במשרד דולק; אם כן, לכתוב לקלוד בשרשור המערכות');

  -- 8. the owner must have a device that receives alerts, or all of this shouts into the air
  select array_agg(lower(email)) into owners from crm_staff where active and role = 'owner';
  select count(*) into n from crm_push_subs s where lower(s.staff_email) = any (owners) and s.last_ok_at > now() - interval '4 days';
  perform sys_health_set('push', 'התראות למכשיר של הבעלים', n > 0,
    case when n > 0 then n || ' מכשירים מקבלים התראות' else 'אין מכשיר פעיל שמקבל התראות' end,
    'לפתוח את המערכת בטלפון ולאשר התראות');

  -- 9. database size (Pro plan: 8GB included)
  n := pg_database_size(current_database()) / 1048576;
  perform sys_health_set('db_size', 'נפח בסיס הנתונים', n < 6000, n || 'MB מתוך 8,000', 'לכתוב לקלוד בשרשור המערכות: "בסיס הנתונים מתמלא"');

  -- 10. heartbeats of outside jobs (backup, restore drill, self-test)
  for r in select * from sys_beats loop
    perform sys_health_set('beat:' || r.key, r.title, r.at is not null and r.at > now() - r.max_age and coalesce(r.ok, false),
      case when r.at is null then 'עוד לא רץ אף פעם'
           when r.at <= now() - r.max_age then 'ריצה אחרונה ' || to_char(r.at at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || ', מאוחר מהצפוי'
           when not coalesce(r.ok, false) then 'הריצה האחרונה נכשלה: ' || coalesce(r.detail, '')
           else 'רץ ב-' || to_char(r.at at time zone 'Asia/Jerusalem', 'DD.MM HH24:MI') || coalesce(' · ' || r.detail, '') end,
      'לכתוב לקלוד בשרשור המערכות את שם הבדיקה');
  end loop;

  -- one push, owner only, daytime only (07:00-21:00, not on Saturday before the evening), once per incident
  select count(*), (array_agg(title order by since))[1] into bad, first from sys_health where not ok and bad_runs >= 2 and alerted_at is null;
  if bad > 0 and hr between 7 and 20 and not (dow = 6 and hr < 19) and owners is not null then
    begin
      select hook_token into v_token from crm_push_keys where id = 1;
      foreach t in array owners loop
        perform net.http_post(
          url := 'https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-push',
          headers := jsonb_build_object('content-type', 'application/json', 'x-hook-token', v_token),
          body := jsonb_build_object('action', 'notify', 'to', t, 'url', './health.html', 'phone', 'system', 'type', 'text', 'name', 'בדיקת מערכת',
            'text', first || case when bad > 1 then ' ועוד ' || (bad - 1) else '' end || ': צריך תשומת לב'));
      end loop;
      update sys_health set alerted_at = now() where not ok and bad_runs >= 2 and alerted_at is null;
    exception when others then null;
    end;
  end if;
  return jsonb_build_object('bad', (select count(*) from sys_health where not ok), 'checked', (select count(*) from sys_health));
end $$;
revoke all on function public.sys_health_run() from public, anon, authenticated;

-- the page (owner only)
create or replace function public.sys_health_view() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
begin
  if not public.crm_is_owner() then raise exception 'owner only'; end if;
  return jsonb_build_object(
    'checked_at', (select max(checked_at) from sys_health),
    'bad', (select count(*) from sys_health where not ok),
    'rows', coalesce((select jsonb_agg(jsonb_build_object('key', key, 'title', title, 'ok', ok, 'detail', detail, 'hint', hint, 'since', since) order by ok, title) from sys_health), '[]'::jsonb));
end $$;
revoke all on function public.sys_health_view() from public, anon;
grant execute on function public.sys_health_view() to authenticated;

-- for the outside watchdog: is the watcher alive, and how many checks are red. No details.
create or replace function public.sys_health_public() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'ok', coalesce(max(checked_at) > now() - interval '45 minutes', false),
    'age_min', round(extract(epoch from now() - max(checked_at)) / 60),
    'bad', count(*) filter (where not ok)) from sys_health
$$;
revoke all on function public.sys_health_public() from public;
grant execute on function public.sys_health_public() to anon, authenticated;

-- the job log of pg_cron is never cleaned by itself (135MB of a 242MB database on 1.12.2026): keep 3 days
create or replace function public.sys_cron_log_trim() returns int
language plpgsql security definer set search_path to 'public' as $$
declare n int;
begin
  delete from cron.job_run_details where end_time < now() - interval '3 days';
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.sys_cron_log_trim() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from cron.job where jobname = 'sys-health') then
    perform cron.schedule('sys-health', '*/10 * * * *', 'select public.sys_health_run()');
  end if;
  if not exists (select 1 from cron.job where jobname = 'sys-cron-log-trim') then
    perform cron.schedule('sys-cron-log-trim', '40 1 * * *', 'select public.sys_cron_log_trim()');
  end if;
end $$;

-- heartbeats of the weekly Drive backup and its restore drill (the office-PC worker reports them with sys_beat).
-- Registered with "now" so they stay quiet for the first 8 days, until the first real report arrives.
insert into public.sys_beats (key, title, max_age, at, ok, detail) values
  ('backup', 'גיבוי שבועי לדרייב', interval '8 days', now(), true, 'נרשם; מחכה לדיווח הראשון של הגיבוי'),
  ('restore_drill', 'בדיקת שחזור מהגיבוי', interval '8 days', now(), true, 'נרשם; מחכה לדיווח הראשון של בדיקת השחזור')
on conflict (key) do nothing;
