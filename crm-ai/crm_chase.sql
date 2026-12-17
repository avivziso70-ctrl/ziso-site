-- Claude chases open work (Aviv 17.12.2026, the staff Claude project: "ודואט יוכל לדבר אליהם ולרדוף אחריהם גם").
-- Source: the open loops the CRM already tracks (crm_open_loops(), crm_loops.sql) that are past due, plus tasks assigned to a
-- person whose time passed. Each item belongs to one staff member (crm_chase_owner, then the staff name, then the office).
-- Once a day, inside working hours only (Sun-Thu 09:00-18:00, Fri 09:00-13:00 Israel; never Saturday), each staff member
-- with something waiting gets ONE card in their own CRM chat ("תשאלו את קלוד") and ONE push to their phone that opens it.
-- An item is mentioned to its owner at most once a day. An item still open two days after its first reminder goes once to the
-- owner (Aviv) in a single daily card, never as a ranking of people. Polite wording, no amounts in the push.
-- Supplier confirmation loops are left out (crm_po_overdue already alerts them). A loop whose task was marked done is left out.
-- Off switch: update crm_chase_conf set on_flag = false. No DROP, no DELETE of data.

create table if not exists public.crm_chase_conf (id int primary key default 1 check (id = 1), on_flag boolean not null default true, updated_at timestamptz not null default now());
insert into public.crm_chase_conf (id) values (1) on conflict do nothing;
alter table public.crm_chase_conf enable row level security;

-- loop owner (as crm_open_loops() writes it) -> staff email. '*' = anything not matched.
create table if not exists public.crm_chase_owner (owner text primary key, email text not null);
alter table public.crm_chase_owner enable row level security;
insert into public.crm_chase_owner (owner, email)
select o, s.email from (values ('משרד', 'אילת'), ('אוטומטי', 'אילת'), ('*', 'אילת'), ('הנהלה', 'אביב')) v(o, n)
join public.crm_staff s on s.name = v.n and s.active
on conflict (owner) do nothing;

-- Who does what (Aviv 17.12.2026: "להעמיס על שיר כמה שיותר את נושא המכירות והלקוחות. שאילת תתפנה לניהול שוטף יותר של צילום
-- המסמכים. ובדיקת עלויות של הספקים"). A loop kind that is about a customer goes to Shir; documents, receipts, cheques and
-- supplier checks stay with the office map above (Eilat). A loop that names a person keeps that person.
create table if not exists public.crm_chase_kind (kind text primary key, email text not null);
alter table public.crm_chase_kind enable row level security;
insert into public.crm_chase_kind (kind, email)
select v.k, s.email from (values ('deal_check', 'שיר'), ('dlv_none', 'שיר'), ('goods_out_doc', 'שיר')) v(k, n)
join public.crm_staff s on s.name = v.n and s.active
on conflict (kind) do nothing;

create table if not exists public.crm_chase_log (
  id bigserial primary key,
  item text not null,
  email text not null,
  day date not null,
  level text not null check (level in ('chase', 'escalate')),
  at timestamptz not null default now(),
  unique (item, email, day, level)
);
alter table public.crm_chase_log enable row level security;
create index if not exists crm_chase_log_item on public.crm_chase_log (item, level, day);

-- Adds messages at the end of one person's CRM chat (crm_ask_hist.sql keeps the last 60). Server side only.
create or replace function public.crm_ask_hist_append(p_email text, p_msgs jsonb) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare h jsonb;
begin
  if coalesce(p_email, '') = '' or jsonb_typeof(p_msgs) <> 'array' or pg_column_size(p_msgs) > 100000 then return false; end if;
  select hist into h from crm_ask_hist where email = lower(p_email) for update;
  h := coalesce(h, '[]'::jsonb) || p_msgs;
  if jsonb_array_length(h) > 60 then
    h := (select coalesce(jsonb_agg(x order by i), '[]'::jsonb) from jsonb_array_elements(h) with ordinality e(x, i) where i > jsonb_array_length(h) - 60);
  end if;
  insert into crm_ask_hist (email, hist, updated_at) values (lower(p_email), h, now())
    on conflict (email) do update set hist = excluded.hist, updated_at = now();
  return true;
end $$;
revoke all on function public.crm_ask_hist_append(text, jsonb) from public, anon, authenticated;
grant execute on function public.crm_ask_hist_append(text, jsonb) to service_role;

-- Everything that is waiting, with its person. No amounts.
create or replace function public.crm_chase_items()
returns table (item text, kind text, label text, title text, opened_at timestamptz, link text, email text)
language sql stable security definer set search_path to 'public' as $$
  with staff as (select lower(email) email, name, role from crm_staff where active),
  loops as (
    select 'loop:' || l.kind || ':' || l.ref item, l.kind, l.label, l.title, l.opened_at, l.link, l.owner
    from crm_open_loops() l
    where l.stuck and l.kind not in ('po_ack', 'po_cancel')
      and not exists (select 1 from crm_loop_alerts a join crm_tasks t on t.id = a.task_id where a.kind = l.kind and a.ref = l.ref and t.done_at is not null)
  )
  select l.item, l.kind, l.label, l.title, l.opened_at, l.link,
         coalesce((select s.email from staff s where l.owner = s.name or l.owner ilike s.name || ' %' order by length(s.name) desc limit 1),
                  (select lower(k.email) from crm_chase_kind k where k.kind = l.kind and l.owner <> 'הנהלה'),
                  (select lower(o.email) from crm_chase_owner o where o.owner = l.owner),
                  (select lower(o.email) from crm_chase_owner o where o.owner = '*'))
  from loops l
  union all
  select 'task:' || t.id, 'task', 'משימה', coalesce(nullif(btrim(t.short), ''), left(regexp_replace(t.text, '\s+', ' ', 'g'), 140)), coalesce(t.due, t.at), 'today', lower(t.assigned_to)
  from crm_tasks t
  where t.done_at is null and t.assigned_to like '%@%' and t.due < now() - interval '1 hour' and t.at > now() - interval '30 days'
    and exists (select 1 from staff s where s.email = lower(t.assigned_to))
$$;
revoke all on function public.crm_chase_items() from public, anon, authenticated;

-- One person's list (the connector's "my_open_items"). Server side only; the caller passes the signed-in email.
create or replace function public.crm_chase_items_for(p_email text)
returns table (item text, kind text, label text, title text, opened_at timestamptz, link text)
language sql stable security definer set search_path to 'public' as $$
  select i.item, i.kind, i.label, i.title, i.opened_at, i.link from crm_chase_items() i where i.email = lower(p_email) order by i.opened_at
$$;
revoke all on function public.crm_chase_items_for(text) from public, anon, authenticated;
grant execute on function public.crm_chase_items_for(text) to service_role;

-- Working hours for reminders (Israel time): Sun-Thu 09:00-18:00, Fri 09:00-13:00. The business opens at 08:00; the first
-- hour is left quiet on purpose.
create or replace function public.crm_chase_in_hours(p_at timestamptz default now()) returns boolean
language sql stable as $$
  select case extract(dow from p_at at time zone 'Asia/Jerusalem')::int
    when 6 then false
    when 5 then (p_at at time zone 'Asia/Jerusalem')::time between time '09:00' and time '13:00'
    else (p_at at time zone 'Asia/Jerusalem')::time between time '09:00' and time '18:00' end
$$;

create or replace function public.crm_chase_push(p_email text, p_title text, p_body text)
returns void language plpgsql security definer set search_path to 'public' as $$
declare v_token text;
begin
  select hook_token into v_token from crm_push_keys where id = 1;
  perform net.http_post(
    url := 'https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-push',
    headers := jsonb_build_object('content-type', 'application/json', 'x-hook-token', v_token),
    body := jsonb_build_object('action', 'notify', 'to', lower(p_email), 'phone', 'chase', 'type', 'text', 'name', p_title, 'text', p_body, 'url', './#ask'));
exception when others then null;
end $$;
revoke all on function public.crm_chase_push(text, text, text) from public, anon, authenticated;

-- The hourly run (cron crm-chase). Sends at most one card per person per day, and one escalation card per day.
create or replace function public.crm_chase_run() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  today date := (now() at time zone 'Asia/Jerusalem')::date;
  p record; lines jsonb; n int; cards int := 0; esc_n int := 0; boss text; boss_name text; first_name text;
  dd text := 'FMDD.FMMM';
begin
  if not coalesce((select on_flag from crm_chase_conf where id = 1), false) or not crm_chase_in_hours() then
    return jsonb_build_object('skipped', true);
  end if;
  select lower(email), name into boss, boss_name from crm_staff where active and role = 'owner' order by created_at limit 1;

  create temp table if not exists _chase (item text, kind text, label text, title text, opened_at timestamptz, link text, email text) on commit drop;
  truncate _chase;
  insert into _chase select * from crm_chase_items();

  -- 1. one card per staff member who has not had one today (the owner's own items are not chased)
  for p in
    select c.email, s.name, count(*) cnt from _chase c join crm_staff s on lower(s.email) = c.email and s.active and s.role <> 'owner'
    where not exists (select 1 from crm_chase_log g where g.email = c.email and g.day = today and g.level = 'chase')
      and not exists (select 1 from crm_chase_log g where g.item = c.item and g.email = c.email and g.day = today)
    group by c.email, s.name
  loop
    select coalesce(jsonb_agg(x.l order by x.o), '[]'::jsonb), count(*) into lines, n from (
      select c.label || ': ' || c.title || ' (מ-' || to_char(c.opened_at at time zone 'Asia/Jerusalem', dd) || ')' l, c.opened_at o
      from _chase c where c.email = p.email order by c.opened_at limit 6) x;
    first_name := coalesce(nullif(split_part(p.name, ' ', 1), ''), '');
    perform crm_ask_hist_append(p.email, jsonb_build_array(jsonb_build_object(
      'role', 'assistant', 'from', 'chase',
      'content', 'בוקר טוב' || coalesce(' ' || nullif(first_name, ''), '') || '. ' ||
        case when p.cnt = 1 then 'יש דבר אחד שמחכה לך' else 'יש ' || p.cnt || ' דברים שמחכים לך' end ||
        '. כשזה נסגר, הוא יורד מהרשימה לבד. אם משהו לא ברור, אפשר לשאול אותי כאן.',
      'actions', jsonb_build_array(jsonb_build_object(
        'id', 'c1', 'kind', 'go', 'title', 'מחכה לך היום',
        'lines', lines || case when p.cnt > 6 then jsonb_build_array('ועוד ' || (p.cnt - 6) || ' במסך "מה פתוח היום"') else '[]'::jsonb end,
        'do', jsonb_build_object('href', 'status.html', 'label', 'לפתוח את "מה פתוח היום"'))))));
    perform crm_chase_push(p.email, 'תזכורת מקלוד', case when p.cnt = 1 then 'דבר אחד מחכה לך היום' else p.cnt || ' דברים מחכים לך היום' end || '. נגיעה פותחת את הצ׳אט.');
    insert into crm_chase_log (item, email, day, level)
    select c.item, c.email, today, 'chase' from _chase c where c.email = p.email
    on conflict do nothing;
    cards := cards + 1;
  end loop;

  -- 2. still open two days after the first reminder: once, to the owner, in one card a day
  if boss is not null and not exists (select 1 from crm_chase_log g where g.email = boss and g.day = today and g.level = 'escalate') then
    select coalesce(jsonb_agg(x.l order by x.o), '[]'::jsonb), count(*) into lines, n from (
      select c.label || ': ' || c.title || ' · אצל ' || coalesce(s.name, '?') || ' (תזכורת ראשונה ' || to_char(f.first_day, dd) || ')' l, f.first_day o
      from _chase c
      join lateral (select min(g.day) first_day from crm_chase_log g where g.item = c.item and g.level = 'chase') f on true
      left join crm_staff s on lower(s.email) = c.email
      where c.email <> boss and f.first_day <= today - 2
        and not exists (select 1 from crm_chase_log g where g.item = c.item and g.level = 'escalate')) x;
    if n > 0 then
      select count(*) into esc_n from _chase c
        join lateral (select min(g.day) first_day from crm_chase_log g where g.item = c.item and g.level = 'chase') f on true
        where c.email <> boss and f.first_day <= today - 2 and not exists (select 1 from crm_chase_log g where g.item = c.item and g.level = 'escalate');
      perform crm_ask_hist_append(boss, jsonb_build_array(jsonb_build_object(
        'role', 'assistant', 'from', 'chase',
        'content', case when esc_n = 1 then 'דבר אחד עדיין פתוח' else esc_n || ' דברים עדיין פתוחים' end || ' יומיים אחרי התזכורת הראשונה. אין צורך לענות לי; זה רק כדי שתדע.',
        'actions', jsonb_build_array(jsonb_build_object(
          'id', 'c1', 'kind', 'go', 'title', 'פתוח יותר מיומיים אחרי תזכורת',
          'lines', (select coalesce(jsonb_agg(v), '[]'::jsonb) from (select v from jsonb_array_elements(lines) v limit 6) z)
                   || case when esc_n > 6 then jsonb_build_array('ועוד ' || (esc_n - 6) || ' במסך "מה פתוח היום"') else '[]'::jsonb end,
          'do', jsonb_build_object('href', 'status.html', 'label', 'לפתוח את "מה פתוח היום"'))))));
      perform crm_chase_push(boss, 'תזכורת מקלוד', case when esc_n = 1 then 'דבר אחד' else esc_n || ' דברים' end || ' פתוחים יומיים אחרי תזכורת. נגיעה פותחת את הצ׳אט.');
      insert into crm_chase_log (item, email, day, level)
      select c.item, boss, today, 'escalate' from _chase c
        join lateral (select min(g.day) first_day from crm_chase_log g where g.item = c.item and g.level = 'chase') f on true
        where c.email <> boss and f.first_day <= today - 2 and not exists (select 1 from crm_chase_log g where g.item = c.item and g.level = 'escalate')
      on conflict do nothing;
    end if;
  end if;

  return jsonb_build_object('cards', cards, 'escalated', esc_n);
end $$;
revoke all on function public.crm_chase_run() from public, anon, authenticated;

-- hourly at :30 on Sun-Fri (UTC hours cover 09:00-18:00 Israel in summer and in winter); the function checks the hours itself
select cron.schedule('crm-chase', '30 5-16 * * 0-5', 'select public.crm_chase_run()');
