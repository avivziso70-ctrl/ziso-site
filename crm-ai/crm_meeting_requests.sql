-- Meeting requests that wait for the team's answer (2.12.2026).
--
-- What happened: a customer asked the WhatsApp bot for a showroom meeting, the bot answered "the team will confirm here",
-- nothing structured was written anywhere and nobody confirmed. The customer waited and the meeting was lost.
--
-- What this file does, in SQL only (no bot deploy, no page change):
--   1. Every meeting request (the bot's "recorded, the team will confirm" answer, or the site booking page's WhatsApp text)
--      becomes one row in crm_meeting_requests and one row at the top of the morning list on the "today" screen
--      (crm_tasks, group "פגישות שמחכות לאישור", with the paper line in short and a ready WhatsApp confirmation in draft).
--   2. Ticking the row closes the request and, when the time is known and still ahead, writes the meeting to crm_visits,
--      so the existing "in an hour" reminder works. A staff WhatsApp answer with a confirming word does the same.
--   3. Every 10 minutes in opening hours: an alert when a request has waited two working hours without a human answer,
--      an alert when the meeting is less than two hours away and still not closed, and when the time passed the row
--      changes to "call and set a new time".
--
-- Limits: the request is recognised from the bot's wording (past tense "רשמתי / שמרתי / נשמרה" + meeting words), which is
-- a heuristic. The durable fix is a "meeting request" tool inside the bot (needs a bot deploy, the owner's decision).
-- Nothing here sends anything to a customer. All functions are internal (no grant to anon / authenticated).

create table if not exists public.crm_meeting_requests (
  id bigint generated always as identity primary key,
  tail9 text not null,
  phone text,
  name text,
  source text not null check (source in ('bot', 'page')),
  msg_id text,
  asked_at timestamptz not null default now(),
  at timestamptz,                 -- the time the customer asked for; null = not understood, it is in the chat
  seen_ts timestamptz not null default now(),  -- customer messages up to here were already read for the time
  task_id bigint,
  visit_id bigint,
  replied_at timestamptz,         -- first human answer after the request (stops the two-hour alert)
  alerted_at timestamptz,         -- "two working hours without an answer"
  alerted_before_at timestamptz,  -- "less than two hours to the meeting"
  missed_at timestamptz,          -- the time passed and the request was still open
  closed_at timestamptz,
  closed_how text,                -- ticked | confirmed | visit
  closed_by text
);
comment on table public.crm_meeting_requests is 'Showroom meeting requests recorded by the WhatsApp bot or the site booking page, until a person confirms them.';
create unique index if not exists crm_meeting_requests_open on public.crm_meeting_requests (tail9) where closed_at is null;
alter table public.crm_meeting_requests enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_meeting_requests' and policyname = 'staff read') then
    create policy "staff read" on public.crm_meeting_requests for select to authenticated using (crm_me() is not null);
  end if;
end $$;
revoke all on public.crm_meeting_requests from anon;
revoke insert, update, delete, truncate on public.crm_meeting_requests from authenticated;

-- "ביום שני 30.11 בשעה 10:00" (short: "יום שני 30.11 10:00"), showroom time.
create or replace function public.crm_meeting_fmt(p_at timestamptz, p_short boolean default false)
returns text language sql stable set search_path to 'public' as $$
  select case when p_at is null then null else
    (case when p_short then '' else 'ב' end) || 'יום ' || (array['ראשון','שני','שלישי','רביעי','חמישי','שישי','שבת'])[extract(dow from l)::int + 1]
    || ' ' || to_char(l, 'FMDD.FMMM') || (case when p_short then ' ' else ' בשעה ' end) || to_char(l, 'HH24:MI') end
  from (select p_at at time zone 'Asia/Jerusalem' as l) x
$$;

-- Reads a day and an hour out of one message ("מחר בשעה 14:30", "ביום שני 30.11 בשעה 10:00"), relative to when it was written.
-- Returns null when there is no clear day + hour, or the hour is outside 08:00-19:00. Hours 1-7 are read as afternoon.
create or replace function public.crm_meeting_when(p_text text, p_ref timestamptz)
returns timestamptz language plpgsql stable set search_path to 'public' as $$
declare
  t text := coalesce(p_text, '');
  d0 date := (p_ref at time zone 'Asia/Jerusalem')::date;
  days text[] := array['ראשון','שני','שלישי','רביעי','חמישי','שישי'];
  m text[]; d date; tok text; rest text; h int; mi int; k int; wd int;
begin
  for k in 1..5 loop
    d := null; tok := null;
    if k = 1 then
      m := regexp_match(t, '(?:^|[^\d.:/])((\d{1,2})[./](\d{1,2}))(?![\d:])');
      if m is not null then
        begin
          d := make_date(extract(year from d0)::int, m[3]::int, m[2]::int);
          if d < d0 - 7 then d := make_date(extract(year from d0)::int + 1, m[3]::int, m[2]::int); end if;
          tok := m[1];
        exception when others then d := null; end;
      end if;
    elsif k = 2 and t ~ 'מחרתיים' then d := d0 + 2; tok := 'מחרתיים';
    elsif k = 3 and t ~ 'מחר' and t !~ 'מחרתיים' then d := d0 + 1; tok := 'מחר';
    elsif k = 4 and t ~ 'היום' then d := d0; tok := 'היום';
    elsif k = 5 then
      m := regexp_match(t, '((?:יום\s+|ב)(ראשון|שני|שלישי|רביעי|חמישי|שישי))');
      if m is not null then
        wd := array_position(days, m[2]) - 1;
        d := d0 + (case when (wd - extract(dow from d0)::int + 7) % 7 = 0 then 7 else (wd - extract(dow from d0)::int + 7) % 7 end);
        tok := m[1];
      end if;
    end if;
    continue when d is null;
    rest := split_part(regexp_replace(substr(t, strpos(t, tok) + length(tok), 70), '[?!\n]', E'\x01', 'g'), E'\x01', 1);
    m := regexp_match(rest, '(?:בשעה|לשעה|ב-|ב־|ב)\s*(\d{1,2})(?::(\d{2})|(?![\d:/]|\.\d))');
    if m is null then m := regexp_match(rest, '(?<!עד\s)(?<![\d–-])(\d{1,2}):(\d{2})(?!\s*[–-]\s*\d)'); end if;
    continue when m is null;
    h := m[1]::int; mi := coalesce(m[2], '0')::int;
    if h between 1 and 7 then h := h + 12; end if;
    continue when mi > 59 or h * 60 + mi < 8 * 60 or h * 60 + mi > 19 * 60;
    return (d + make_time(h, mi, 0)) at time zone 'Asia/Jerusalem';
  end loop;
  return null;
end $$;

-- Opening hours: Sunday-Thursday 08:00-18:00, Friday 08:00-13:30. Working minutes between two moments come from
-- crm_biz_minutes, which is already in the database and uses the same hours.
create or replace function public.crm_biz_open(p_ts timestamptz)
returns boolean language sql stable set search_path to 'public' as $$
  select case when extract(dow from l) between 0 and 4 then l::time >= '08:00' and l::time < '18:00'
              when extract(dow from l) = 5 then l::time >= '08:00' and l::time < '13:30' else false end
  from (select p_ts at time zone 'Asia/Jerusalem' as l) x
$$;

-- One alert to the team's devices; a tap opens the customer's chat.
create or replace function public.crm_meeting_push(p_phone text, p_title text, p_body text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_token text;
begin
  select hook_token into v_token from crm_push_keys where id = 1;
  perform net.http_post(
    url := 'https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-push',
    headers := jsonb_build_object('content-type', 'application/json', 'x-hook-token', v_token),
    body := jsonb_build_object('action', 'notify', 'phone', coalesce(p_phone, ''), 'type', 'pay', 'name', p_title, 'text', p_body));
exception when others then null;
end $$;

-- Writes the row on the "today" screen for one request (creates it once, then keeps the wording in step with the state).
create or replace function public.crm_meeting_task_sync(p_id bigint)
returns void language plpgsql security definer set search_path to 'public' as $$
declare r crm_meeting_requests; n text; v_text text; v_short text; v_draft text; v_task bigint;
begin
  select * into r from crm_meeting_requests where id = p_id;
  if not found then return; end if;
  n := coalesce(nullif(btrim(r.name), ''), r.phone, r.tail9);
  if r.at is null then
    v_text := 'בקשה לפגישה באולם: ' || n || '. המועד שביקשו מופיע בשיחה. מתאמים שעה בוואטסאפ או בטלפון, ומסמנים כאן.';
    v_short := n || ': לתאם ולאשר פגישה';
  elsif r.missed_at is not null and r.replied_at is null then
    v_text := 'פגישה שלא אושרה והמועד עבר: ' || n || ', ' || crm_meeting_fmt(r.at) || '. מתקשרים, מתנצלים וקובעים מועד חדש. אחר כך מסמנים כאן.';
    v_short := n || ': להתקשר, להתנצל ולקבוע מועד חדש לפגישה';
  elsif r.missed_at is not null then
    v_text := 'המועד שביקשו לפגישה עבר: ' || n || ', ' || crm_meeting_fmt(r.at) || '. אם כבר סגרתם איתם, מסמנים כאן. אם לא, מתקשרים וקובעים מועד חדש.';
    v_short := n || ': לוודא שהפגישה נסגרה או לקבוע מועד חדש';
  else
    v_text := 'בקשה לפגישה באולם: ' || n || ', ' || crm_meeting_fmt(r.at) || '. הלקוח מחכה לאישור שלנו. בודקים שהשעה פנויה, מאשרים בוואטסאפ ומסמנים כאן. אחרי הסימון הפגישה נכנסת לפגישות באולם.';
    v_short := n || ': לאשר פגישה ' || crm_meeting_fmt(r.at, true);
    v_draft := 'שלום, כאן זיסו קרמיקה. מאשרים את הפגישה באולם ' || crm_meeting_fmt(r.at) || '. נתראה!';
  end if;
  if r.task_id is null then
    insert into crm_tasks (tail9, text, due, by, notified_at, grp, ord, draft, short)
    values (r.tail9, v_text, now(), 'בקשת פגישה', now(), 'פגישות שמחכות לאישור', 0, v_draft, v_short) returning id into v_task;
    update crm_meeting_requests set task_id = v_task where id = r.id;
  else
    update crm_tasks set text = v_text, draft = v_draft, short = v_short where id = r.task_id and done_at is null;
  end if;
end $$;

-- Closes a request. With p_visit_src ('manual' = a person ticked, 'auto' = confirmed in WhatsApp) the meeting is written to
-- crm_visits when its time is known and still ahead and the customer has no upcoming visit already.
create or replace function public.crm_meeting_close(p_id bigint, p_how text, p_by text, p_visit_src text default null)
returns void language plpgsql security definer set search_path to 'public' as $$
declare r crm_meeting_requests; v bigint;
begin
  update crm_meeting_requests set closed_at = now(), closed_how = p_how, closed_by = p_by where id = p_id and closed_at is null returning * into r;
  if not found then return; end if;
  if p_visit_src is not null and r.at is not null and r.at > now()
     and not exists (select 1 from crm_visits where tail9 = r.tail9 and cancelled_at is null and at > now() - interval '1 hour') then
    insert into crm_visits (tail9, phone, name, at, note, source, by)
    values (r.tail9, r.phone, r.name, r.at, 'אושר מבקשת פגישה', p_visit_src, case when p_visit_src = 'manual' then p_by end) returning id into v;
    update crm_meeting_requests set visit_id = v where id = r.id;
  end if;
  update crm_tasks set done_at = now(), done_by = coalesce(p_by, 'מערכת') where id = r.task_id and done_at is null;
end $$;

-- Opens a request for a customer, or updates the open one (one open request per customer).
create or replace function public.crm_meeting_put(p_tail9 text, p_phone text, p_name text, p_source text, p_msg_id text, p_at timestamptz, p_ts timestamptz)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare r crm_meeting_requests; v_at timestamptz := case when p_at > p_ts then p_at end; v_name text; v_id bigint; l timestamp;
begin
  select * into r from crm_meeting_requests where tail9 = p_tail9 and closed_at is null for update;
  if found then
    if v_at is not null and v_at is distinct from r.at then
      update crm_meeting_requests set at = v_at, seen_ts = greatest(seen_ts, p_ts), alerted_before_at = null, missed_at = null where id = r.id;
      perform crm_meeting_task_sync(r.id);
    else
      update crm_meeting_requests set seen_ts = greatest(seen_ts, p_ts) where id = r.id;
    end if;
    return r.id;
  end if;
  -- the meeting is already in the visits list: nothing waits for an answer (unless a different time is asked for now)
  if exists (select 1 from crm_visits where tail9 = p_tail9 and cancelled_at is null and at > p_ts - interval '1 hour' and (v_at is null or at = v_at)) then return null; end if;
  v_name := coalesce(
    (select nullif(btrim(name), '') from crm_customers where tail9 = p_tail9 and deleted_at is null limit 1),
    (select nullif(btrim(name), '') from leads where phone_tail9 = p_tail9 order by created_at desc limit 1),
    nullif(btrim(p_name), ''),
    (select nullif(btrim(name), '') from wa_messages where right(phone, 9) = p_tail9 and dir = 'in' and name is not null and ts > p_ts - interval '30 days' order by ts desc limit 1));
  insert into crm_meeting_requests (tail9, phone, name, source, msg_id, asked_at, at, seen_ts)
  values (p_tail9, p_phone, v_name, p_source, p_msg_id, p_ts, v_at, p_ts) returning id into v_id;
  perform crm_meeting_task_sync(v_id);
  l := now() at time zone 'Asia/Jerusalem';
  if p_ts > now() - interval '10 minutes' and extract(dow from l) <> 6 and l::time between '07:30' and '20:00' then
    perform crm_meeting_push(p_phone, '📅 בקשה לפגישה באולם', coalesce(v_name, p_phone) || coalesce(', ' || crm_meeting_fmt(v_at, true), '') || '. מחכה לאישור שלכם.');
  end if;
  return v_id;
end $$;

-- Reads one WhatsApp message and decides what it means for meeting requests.
create or replace function public.crm_meeting_ingest(p_id text, p_ts timestamptz, p_phone text, p_dir text, p_type text, p_text text, p_name text, p_source text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare t9 text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 9); r crm_meeting_requests; w timestamptz; x record;
begin
  if coalesce(p_type, '') <> 'text' or coalesce(p_text, '') = '' or length(t9) < 9 then return; end if;

  if p_dir = 'in' then
    -- the site booking page opens WhatsApp with this sentence and the chosen day and hour
    -- (the same sentence without a time is only an opening line from an ad: the bot then asks for a time)
    if p_text ~ 'אשמח לקבוע פגיש' and coalesce(p_source, 'live') = 'live' then
      w := crm_meeting_when(p_text, p_ts);
      if w is not null then perform crm_meeting_put(t9, p_phone, p_name, 'page', p_id, w, p_ts); end if;
    end if;
    return;
  end if;
  if p_dir <> 'out' then return; end if;

  if p_source = 'bot' then
    -- the bot says it recorded a request (past tense), not the general invitation with the booking link
    if p_text !~ 'pegisha\.html' and p_text ~ '(רשמתי|שמרתי|נשמרה|נרשמה|תיקנתי|הצוות ראה)'
       and (p_text ~ '(פגיש|לקבוע מועד)'
            or (p_text ~ '(יאשר|לאשר)' and p_text ~ '\d{1,2}:\d{2}' and p_text ~ '(היום|מחר|ראשון|שני|שלישי|רביעי|חמישי|שישי)')) then
      select * into r from crm_meeting_requests where tail9 = t9 and closed_at is null;
      -- the time comes from what the customer wrote since we last looked, newest first (the bot's own wording is only a fallback)
      for x in select m.text, m.ts from wa_messages m
                where right(m.phone, 9) = t9 and m.dir = 'in' and m.type = 'text' and m.ts <= p_ts
                  and m.ts > coalesce(r.seen_ts, p_ts - interval '48 hours')
                order by m.ts desc limit 12 loop
        w := crm_meeting_when(x.text, x.ts);
        exit when w is not null;
      end loop;
      if w is null and r.id is null then w := crm_meeting_when(p_text, p_ts); end if;
      perform crm_meeting_put(t9, p_phone, null, 'bot', p_id, w, p_ts);
    end if;

  elsif p_source in ('phone-app', 'crm') then
    -- a person answered the customer
    select * into r from crm_meeting_requests where tail9 = t9 and closed_at is null;
    if r.id is null or p_ts < r.asked_at then return; end if;
    if p_text ~ '(קבענו|נקבע|מאשר|אישרנו|נתראה|מחכים לך|מחכות לך)' then
      perform crm_meeting_close(r.id, 'confirmed', 'וואטסאפ', 'auto');
    elsif r.replied_at is null then
      update crm_meeting_requests set replied_at = p_ts where id = r.id;
    end if;
  end if;
end $$;

-- A new WhatsApp message (never blocks the message itself; old history that is loaded later is ignored).
create or replace function public.crm_meeting_wa_trg()
returns trigger language plpgsql security definer set search_path to 'public' as $$
begin
  if new.ts > now() - interval '2 days' then
    perform crm_meeting_ingest(new.id, new.ts, new.phone, new.dir, new.type, new.text, new.name, new.source);
  end if;
  return new;
exception when others then return new;
end $$;
create or replace trigger crm_meeting_wa_trg after insert on public.wa_messages
  for each row when (new.type = 'text') execute function public.crm_meeting_wa_trg();

-- Ticking the row on the "today" screen closes the request and writes the meeting.
create or replace function public.crm_meeting_task_trg()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare v bigint;
begin
  select id into v from crm_meeting_requests where task_id = new.id and closed_at is null;
  if found then perform crm_meeting_close(v, 'ticked', new.done_by, 'manual'); end if;
  return new;
exception when others then return new;
end $$;
create or replace trigger crm_meeting_task_trg after update of done_at on public.crm_tasks
  for each row when (new.done_at is not null and old.done_at is null and new.grp = 'פגישות שמחכות לאישור') execute function public.crm_meeting_task_trg();

-- A meeting set anywhere else (customer card, automatic detection) also closes the customer's open request.
create or replace function public.crm_meeting_visit_trg()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare v bigint;
begin
  select id into v from crm_meeting_requests where tail9 = new.tail9 and closed_at is null;
  if found then
    update crm_meeting_requests set visit_id = new.id where id = v;
    perform crm_meeting_close(v, 'visit', coalesce(new."by", 'מערכת'), null);  -- "by" is a word of its own in PL/pgSQL, so it is quoted
  end if;
  return new;
exception when others then return new;
end $$;
create or replace trigger crm_meeting_visit_trg after insert on public.crm_visits
  for each row execute function public.crm_meeting_visit_trg();

-- Every 10 minutes. Alerts go out only in opening hours.
create or replace function public.crm_meeting_alerts_run(p_now timestamptz default now())
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare r crm_meeting_requests; n text; n_wait int := 0; n_soon int := 0; n_missed int := 0;
begin
  begin perform sys_beat('meeting_alerts', true, null); exception when others then null; end;
  if not crm_biz_open(p_now) then return jsonb_build_object('open', false); end if;
  for r in select * from crm_meeting_requests where closed_at is null order by id loop
    n := coalesce(nullif(btrim(r.name), ''), r.phone, r.tail9);
    if r.at is not null and r.at <= p_now then
      if r.missed_at is null then
        update crm_meeting_requests set missed_at = p_now where id = r.id;
        perform crm_meeting_task_sync(r.id);
        if r.replied_at is null then
          perform crm_meeting_push(r.phone, 'פגישה שלא אושרה: המועד עבר', n || '. להתקשר, להתנצל ולקבוע מועד חדש.');
        end if;
        n_missed := n_missed + 1;
      end if;
    elsif r.at is not null and r.at - p_now <= interval '2 hours' and r.alerted_before_at is null then
      update crm_meeting_requests set alerted_before_at = p_now where id = r.id;
      perform crm_meeting_push(r.phone, '⏰ פגישה בעוד פחות משעתיים, עדיין לא אושרה', n || ', ' || to_char(r.at at time zone 'Asia/Jerusalem', 'HH24:MI') || '. לאשר ללקוח עכשיו.');
      n_soon := n_soon + 1;
    elsif r.replied_at is null and r.alerted_at is null and crm_biz_minutes(r.asked_at, p_now) >= 120 then
      update crm_meeting_requests set alerted_at = p_now where id = r.id;
      perform crm_meeting_push(r.phone, '📅 בקשת פגישה מחכה לאישור כבר שעתיים', n || coalesce(', ' || crm_meeting_fmt(r.at, true), '') || '.');
      n_wait := n_wait + 1;
    end if;
  end loop;
  return jsonb_build_object('open', true, 'waiting_2h', n_wait, 'soon', n_soon, 'missed', n_missed);
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'crm_meeting_fmt(timestamptz, boolean)', 'crm_meeting_when(text, timestamptz)', 'crm_biz_open(timestamptz)',
    'crm_meeting_push(text, text, text)', 'crm_meeting_task_sync(bigint)', 'crm_meeting_close(bigint, text, text, text)',
    'crm_meeting_put(text, text, text, text, text, timestamptz, timestamptz)', 'crm_meeting_ingest(text, timestamptz, text, text, text, text, text, text)',
    'crm_meeting_wa_trg()', 'crm_meeting_task_trg()', 'crm_meeting_visit_trg()', 'crm_meeting_alerts_run(timestamptz)'] loop
    execute 'revoke all on function public.' || f || ' from public, anon, authenticated';
  end loop;
end $$;

-- Heartbeat for the system health screen, and the schedule.
do $$ begin
  if to_regclass('public.sys_beats') is not null then
    insert into sys_beats (key, title, at, ok, detail, max_age)
    values ('meeting_alerts', 'בקשות פגישה: בדיקה שכל בקשה אושרה', now(), true, 'נרשם 2.12', interval '2 hours')
    on conflict (key) do nothing;
  end if;
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('crm-meeting-alerts', '*/10 * * * *', 'select public.crm_meeting_alerts_run()');
  end if;
end $$;
