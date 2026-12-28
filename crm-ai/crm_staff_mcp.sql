-- The staff Claude project, step 2 (Aviv 17.12.2026: "לכל עובד יוזר claude ... עם גישה לכל העסק? זו המטרה המרכזית",
-- "שכולם יקבלו עדכון על כל עסקה שנסגרת, ושהסוכנים שלהם ידברו אחד עם השני", "ששיר תוכל לעשות הזמנה שלמה בקלוד שלה",
-- "שכולם יוכלו לשתף אותך גם בתמונות ובחומר שיווקי", and the guard: "אני לא רוצה שאף אחד יוכל לשנות חוקים או קוד
-- במערכות. זה רק אני ... שלא יתחילו להעיף פה פרומפטים מסוכנים").
--
--   1. crm_mcp_cards        - an action the connector prepared, kept on the server until its own person confirms it once.
--   2. crm_staff_alert_owner - one push + one chat line to the owner when the connector refused someone three times in an hour.
--   3. crm_staff_notices    - "a new deal" to everyone and "a task was handed to you" to its person: one chat card and one
--                             push per person per run, in working hours only (Sun-Thu 08:00-18:00, Fri 08:00-13:30 Israel).
--                             No payment details, no amounts in the push. Off switch: crm_chase_conf.notices_on.
--   4. marketing media from the CRM - a staff member uploads ONE photo or video with a note; it joins the same
--                             marketing_media line that WhatsApp media uses (bucket marketing-media -> Drive). A picture
--                             with people in it and no consent is marked and named so, and must not be published.
-- Nothing here lets anyone change rules, settings, staff or code. No DROP, no DELETE of data.

/* ---------- 1. prepared actions ---------- */
create table if not exists public.crm_mcp_cards (
  id uuid primary key default gen_random_uuid(),
  email text not null,
  kind text not null,
  title text,
  act jsonb not null,
  state text not null default 'new' check (state in ('new', 'busy', 'done', 'fail', 'refused')),
  result text,
  created_at timestamptz not null default now(),
  done_at timestamptz
);
create index if not exists crm_mcp_cards_mine on public.crm_mcp_cards (email, created_at desc);
alter table public.crm_mcp_cards enable row level security;   -- no policies: only the connector (service role) and the functions below

/* ---------- 2. tell the owner about repeated refusals ---------- */
create or replace function public.crm_staff_alert_owner(p_title text, p_body text) returns void
language plpgsql security definer set search_path to 'public' as $$
declare boss text;
begin
  select lower(email) into boss from crm_staff where active and role = 'owner' order by created_at limit 1;
  if boss is null then return; end if;
  perform crm_ask_hist_append(boss, jsonb_build_array(jsonb_build_object(
    'role', 'assistant', 'from', 'guard', 'content', left(coalesce(p_title, ''), 80) || ': ' || left(coalesce(p_body, ''), 400))));
  perform crm_chase_push(boss, left(coalesce(p_title, ''), 60), left(coalesce(p_body, ''), 160));
exception when others then null;
end $$;
revoke all on function public.crm_staff_alert_owner(text, text) from public, anon, authenticated;
grant execute on function public.crm_staff_alert_owner(text, text) to service_role;

/* ---------- 3. a new deal to everyone, a handed task to its person ---------- */
alter table public.crm_chase_conf add column if not exists notices_on boolean not null default true;

create table if not exists public.crm_staff_notices (
  id bigserial primary key,
  email text not null,
  kind text not null check (kind in ('deal', 'task')),
  ref text not null,
  line text not null,
  created_at timestamptz not null default now(),
  sent_at timestamptz,
  unique (email, kind, ref)
);
create index if not exists crm_staff_notices_wait on public.crm_staff_notices (email) where sent_at is null;
alter table public.crm_staff_notices enable row level security;   -- no policies

-- A new order (crm_deals row, from any screen, from a staff Claude, or pulled from Priority). What was sold, who, how much.
create or replace function public.crm_staff_deal_notice() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare n int; item text; who text; l text;
begin
  if new.status is distinct from 'open' or coalesce(new.total_sell, 0) <= 0 or new.created_at < now() - interval '1 day' then return new; end if;
  n := case when jsonb_typeof(new.lines) = 'array' then jsonb_array_length(new.lines) else 0 end;
  item := nullif(btrim(left(coalesce(new.lines -> 0 ->> 'desc', new.lines -> 0 ->> 'item', ''), 60)), '');
  who := nullif(nullif(btrim(coalesce(new.by_name, '')), ''), 'אוטומטי');
  l := 'הזמנה ' || coalesce(new.deal_no, '') || coalesce(' · ' || nullif(btrim(left(new.customer_name, 40)), ''), '')
    || coalesce(' · ' || item, '') || case when n > 1 then ' ועוד ' || (n - 1) || case when n = 2 then ' פריט' else ' פריטים' end else '' end
    || ' · ₪' || to_char(round(new.total_sell), 'FM999,999,990') || coalesce(' · ע״י ' || who, '');
  insert into crm_staff_notices (email, kind, ref, line)
  select lower(s.email), 'deal', new.id::text, l from crm_staff s
  where s.active and lower(s.email) <> lower(coalesce(new."by", ''))
  on conflict do nothing;
  return new;
exception when others then
  return new;   -- an update to the team never blocks an order
end $$;

do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_staff_deal_notice_trg' and tgrelid = 'public.crm_deals'::regclass) then
    create trigger crm_staff_deal_notice_trg after insert on public.crm_deals for each row execute function public.crm_staff_deal_notice();
  end if;
end $$;

-- A task one staff member (or their Claude) gave to another: the receiver hears about it once.
create or replace function public.crm_staff_task_notice() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare from_name text;
begin
  if new.assigned_to is null or new."by" is null or new.done_at is not null or lower(new.assigned_to) = lower(new."by") then return new; end if;
  select name into from_name from crm_staff where active and lower(email) = lower(new."by");
  if from_name is null or not exists (select 1 from crm_staff where active and lower(email) = lower(new.assigned_to)) then return new; end if;
  insert into crm_staff_notices (email, kind, ref, line)
  values (lower(new.assigned_to), 'task', new.id::text,
    'משימה מ' || from_name || ': ' || btrim(left(coalesce(nullif(new.short, ''), new.text, ''), 140))
      || coalesce(' (עד ' || to_char(new.due at time zone 'Asia/Jerusalem', 'FMDD.FMMM') || ')', ''))
  on conflict do nothing;
  return new;
exception when others then
  return new;
end $$;

do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_staff_task_notice_trg' and tgrelid = 'public.crm_tasks'::regclass) then
    create trigger crm_staff_task_notice_trg after insert on public.crm_tasks for each row execute function public.crm_staff_task_notice();
  end if;
end $$;

create or replace function public.crm_staff_in_hours(p_at timestamptz default now()) returns boolean
language sql stable as $$
  select case extract(dow from p_at at time zone 'Asia/Jerusalem')::int
    when 6 then false
    when 5 then (p_at at time zone 'Asia/Jerusalem')::time between time '08:00' and time '13:30'
    else (p_at at time zone 'Asia/Jerusalem')::time between time '08:00' and time '18:00' end
$$;

-- Every ten minutes (cron crm-staff-notify): whoever has something new gets one card in their CRM chat and one push.
create or replace function public.crm_staff_notify_run() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare p record; ids bigint[]; lines jsonb; deals int; tasks int; one_deal text; head text; push text; people int := 0;
begin
  if not coalesce((select notices_on from crm_chase_conf where id = 1), false) or not crm_staff_in_hours() then
    return jsonb_build_object('skipped', true);
  end if;
  -- what waited through a long weekend is no longer news
  update crm_staff_notices set sent_at = now() where sent_at is null and created_at < now() - interval '4 days';
  for p in select n.email from crm_staff_notices n join crm_staff s on lower(s.email) = n.email and s.active where n.sent_at is null group by n.email loop
    select array_agg(id), count(*) filter (where kind = 'deal'), count(*) filter (where kind = 'task'), max(ref) filter (where kind = 'deal')
      into ids, deals, tasks, one_deal from crm_staff_notices where email = p.email and sent_at is null;
    select coalesce(jsonb_agg(x.line order by x.id), '[]'::jsonb) into lines
      from (select id, line from crm_staff_notices where id = any (ids) order by (kind = 'task') desc, id limit 8) x;
    if array_length(ids, 1) > 8 then lines := lines || jsonb_build_array('ועוד ' || (array_length(ids, 1) - 8)); end if;
    head := case when tasks > 0 and deals > 0 then 'יש חדש: ' || case when tasks = 1 then 'משימה אחת בשבילך' else tasks || ' משימות בשבילך' end || ' ו' || case when deals = 1 then 'עסקה חדשה אחת' else '-' || deals || ' עסקאות חדשות' end || '.'
      when tasks > 0 then case when tasks = 1 then 'קיבלת משימה חדשה.' else 'קיבלת ' || tasks || ' משימות חדשות.' end
      else case when deals = 1 then 'נסגרה עסקה חדשה.' else 'נסגרו ' || deals || ' עסקאות חדשות.' end end;
    push := case when tasks > 0 then case when tasks = 1 then 'משימה חדשה מחכה לך' else tasks || ' משימות חדשות מחכות לך' end
      else case when deals = 1 then 'נסגרה עסקה חדשה' else 'נסגרו ' || deals || ' עסקאות חדשות' end end || '. נגיעה פותחת את הצ׳אט.';
    perform crm_ask_hist_append(p.email, jsonb_build_array(jsonb_build_object(
      'role', 'assistant', 'from', 'notice', 'content', head,
      'actions', jsonb_build_array(jsonb_build_object(
        'id', 'n1', 'kind', 'go', 'title', case when tasks > 0 then 'חדש בשבילך' else 'עסקאות חדשות' end, 'lines', lines,
        'do', case when tasks = 0 and deals = 1 then jsonb_build_object('href', 'order.html?d=' || one_deal, 'label', 'לפתוח את ההזמנה')
                   else jsonb_build_object('href', 'status.html', 'label', 'לפתוח את "מה פתוח היום"') end)))));
    perform crm_chase_push(p.email, 'עדכון מקלוד', push);
    update crm_staff_notices set sent_at = now() where id = any (ids);
    people := people + 1;
  end loop;
  return jsonb_build_object('people', people);
end $$;
revoke all on function public.crm_staff_notify_run() from public, anon, authenticated;
revoke all on function public.crm_staff_deal_notice() from public, anon, authenticated;
revoke all on function public.crm_staff_task_notice() from public, anon, authenticated;

select cron.schedule('crm-staff-notify', '*/10 5-16 * * 0-5', 'select public.crm_staff_notify_run()');

/* ---------- 4. marketing photos and videos from the CRM ---------- */
alter table public.marketing_media add column if not exists source text not null default 'wa';   -- 'wa' | 'crm'
alter table public.marketing_media add column if not exists by_email text;
alter table public.marketing_media add column if not exists sku text;
alter table public.marketing_media add column if not exists cust text;
alter table public.marketing_media add column if not exists people boolean;    -- people or customers can be seen in it
alter table public.marketing_media add column if not exists consent boolean;   -- they agreed to publishing (meaningful when people is true)

-- a signed-in staff member may put a file under staff/ in the bucket; nobody reads, changes or erases from the page
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'mm_staff_ins') then
    create policy mm_staff_ins on storage.objects for insert to authenticated
      with check (bucket_id = 'marketing-media' and (storage.foldername(name))[1] = 'staff' and public.crm_me() is not null);
  end if;
end $pol$;

-- what the connector already asked (note, product, people?) for the upload page; only the card's own person, for a day
create or replace function public.crm_media_slot(p_id uuid) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select c.act -> 'do' from crm_mcp_cards c
  where c.id = p_id and c.kind = 'media' and c.state = 'new' and c.email = lower(crm_me()) and c.created_at > now() - interval '24 hours'
$$;
revoke all on function public.crm_media_slot(uuid) from public, anon;
grant execute on function public.crm_media_slot(uuid) to authenticated;

-- the uploaded file becomes one line in marketing_media, ready for Drive
create or replace function public.crm_media_add(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  me text := lower(crm_me()); who text; slug text; path text := p ->> 'path'; o record; v_mime text; ext text;
  ppl boolean; ok boolean; need boolean; v_note text; v_sku text; v_cust text; cap text; mid bigint; today timestamptz;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if path is null or path !~ '^staff/[A-Za-z0-9_.-]{5,120}$' then return jsonb_build_object('refused', 'הקובץ לא נשמר. לנסות שוב.'); end if;
  if p ->> 'people' is null then return jsonb_build_object('refused', 'צריך לסמן אם רואים בתמונה אנשים או לקוחות.'); end if;
  select id, metadata, created_at into o from storage.objects where bucket_id = 'marketing-media' and name = path;
  if not found or o.created_at < now() - interval '15 minutes' or exists (select 1 from marketing_media where storage_path = path) then
    return jsonb_build_object('refused', 'הקובץ לא נשמר. לנסות שוב.');
  end if;
  v_mime := split_part(coalesce(o.metadata ->> 'mimetype', ''), ';', 1);
  if v_mime not like 'image/%' and v_mime not like 'video/%' then return jsonb_build_object('refused', 'אפשר לשתף רק תמונה או סרטון.'); end if;
  today := date_trunc('day', now() at time zone 'Asia/Jerusalem') at time zone 'Asia/Jerusalem';
  if (select count(*) from marketing_media where by_email = me and created_at >= today) >= 30 then
    return jsonb_build_object('refused', 'הגעת ל-30 קבצים היום. מחר ממשיכים.');
  end if;
  select name into who from crm_staff where active and lower(email) = me;
  slug := coalesce(nullif(regexp_replace(split_part(me, '@', 1), '[^a-z]', '', 'g'), ''), 'staff');
  ppl := (p ->> 'people')::boolean; ok := ppl and coalesce((p ->> 'consent')::boolean, false); need := ppl and not ok;
  v_note := nullif(btrim(left(regexp_replace(coalesce(p ->> 'note', ''), '[[:cntrl:]]', ' ', 'g'), 300)), '');
  v_sku := nullif(btrim(left(coalesce(p ->> 'sku', ''), 40)), '');
  v_cust := nullif(btrim(left(coalesce(p ->> 'cust', ''), 60)), '');
  ext := lower(substring(path from '\.([A-Za-z0-9]{2,5})$'));
  cap := '(הועלה מה-CRM ע״י ' || coalesce(who, me) || ')' || coalesce(E'\n' || v_note, '') || coalesce(E'\nמק״ט: ' || v_sku, '') || coalesce(E'\nלקוח: ' || v_cust, '')
    || E'\n' || case when need then 'רואים אנשים ואין עדיין הסכמה: לא לפרסם עד שתירשם הסכמה.' when ppl then 'רואים אנשים, יש הסכמה לפרסום.' else 'בלי אנשים בתמונה.' end;
  insert into marketing_media (wamid, phone, sender, ts, type, media_id, mime, caption, storage_path, size_bytes, status, source, by_email, sku, cust, people, consent)
  values ('crm:' || gen_random_uuid(), '', slug, now(), case when v_mime like 'video/%' then 'video' else 'image' end, '-', v_mime, cap, path,
    nullif(o.metadata ->> 'size', '')::bigint, 'stored', 'crm', me, v_sku, v_cust, ppl, case when ppl then ok end)
  returning id into mid;
  update marketing_media set file_name = to_char(now() at time zone 'Asia/Jerusalem', 'YYYY-MM-DD_HH24MI') || '_' || slug || '_crm' || mid
    || case when need then '_צריך-הסכמה' else '' end || '.' || coalesce(ext, case when v_mime like 'video/%' then 'mp4' else 'jpg' end) where id = mid;
  if p ->> 'card' ~ '^[0-9a-fA-F-]{36}$' then
    update crm_mcp_cards set state = 'done', done_at = now(), result = 'media ' || mid where id = (p ->> 'card')::uuid and email = me and kind = 'media' and state = 'new';
  end if;
  insert into crm_audit (who, action, detail) values (me, 'media_share', jsonb_build_object('id', mid, 'people', ppl, 'consent', ok, 'sku', v_sku, 'via', case when p ? 'card' then 'mcp' else 'crm' end));
  return jsonb_build_object('ok', true, 'need_consent', need);
end $$;
revoke all on function public.crm_media_add(jsonb) from public, anon;
grant execute on function public.crm_media_add(jsonb) to authenticated;
