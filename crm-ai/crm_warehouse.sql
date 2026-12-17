-- The warehouse phone, one screen (Aviv 17.12.2026 about Albert: "תכין לו משהו פשוט לתפעול", "צריך לחשוב איך לנצל אותו
-- בצורה טובה יותר לעסק"). On top of the warehouse photos (crm_snaps.sql, apply that first) the same page (crm/snap.html)
-- and the same function (crm-snap) get four more one-tap jobs:
--   * "להכין להיום": today's and tomorrow's deliveries and pickups, each with its items and one "מוכן" tap;
--   * "ספירה": ten items a day picked by the system from the stock list. The count is blind (the screen never shows the
--     quantity on the books). When the ten are done, differences go to the office as ONE task. Nothing is corrected by
--     itself and nothing is written off: a difference is only a question for a person. No scoring of people.
--   * "פגום או חסר": a photo that becomes a task for the office (the claim to the supplier is the office's press, not his);
--   * "צילום לשיווק": a photo of goods that joins the marketing media line (marketing_media, crm_staff_mcp.sql).
-- The warehouse phone has no user and no password: it holds a link with a token (ingest_tokens, name 'snap-…'). Only the
-- owner can make that link (crm_wh_link_new), and a new link cancels the old one. No DROP, no DELETE of data.

alter table public.crm_deliveries add column if not exists ready_at timestamptz;   -- the goods are picked and waiting
alter table public.crm_deliveries add column if not exists ready_by text;

create or replace function public.crm_wh_today_sys() returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(q.j order by q.ready, q.day, q.win nulls last, q.id), '[]'::jsonb) from (
    select r.id, r.day, r.win, r.ready_at is not null ready, jsonb_build_object(
      'id', r.id, 'deal_no', d.deal_no, 'name', left(coalesce(d.customer_name, ''), 40), 'how', r.how, 'kind', r.kind, 'win', r.win,
      'tomorrow', r.day > (now() at time zone 'Asia/Jerusalem')::date, 'ready', r.ready_at is not null,
      'items', (select coalesce(jsonb_agg(jsonb_build_object('d', left(coalesce(l ->> 'desc', l ->> 'item', ''), 70), 'q', l ->> 'qty', 's', nullif(l ->> 'size', ''))), '[]'::jsonb)
                from jsonb_array_elements(case when jsonb_typeof(d.lines) = 'array' then d.lines else '[]'::jsonb end) l)) j
    from crm_deliveries r join crm_deals d on d.id = r.deal_id
    where r.status in ('todo', 'agreed') and d.status <> 'cancelled' and coalesce(r.how, 'carrier') <> 'supplier'
      and r.day between (now() at time zone 'Asia/Jerusalem')::date and (now() at time zone 'Asia/Jerusalem')::date + 1) q
$$;
revoke all on function public.crm_wh_today_sys() from public, anon, authenticated;
grant execute on function public.crm_wh_today_sys() to service_role;

create or replace function public.crm_wh_ready_sys(p_id bigint, p_who text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  update crm_deliveries set ready_at = now(), ready_by = left(p_who, 80) where id = p_id and ready_at is null and status in ('todo', 'agreed');
  if not found then return jsonb_build_object('ok', true, 'already', true); end if;
  insert into crm_audit (who, action, detail) values (left(p_who, 80), 'wh_ready', jsonb_build_object('delivery', p_id));
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.crm_wh_ready_sys(bigint, text) from public, anon, authenticated;
grant execute on function public.crm_wh_ready_sys(bigint, text) to service_role;

/* ---------- the daily count ---------- */
create table if not exists public.crm_wh_counts (
  id bigserial primary key,
  day date not null,
  part_no text not null,
  part_desc text,
  unit text,
  sys_qty numeric,          -- what the books said when the list was made; never shown on the warehouse phone
  counted numeric,
  counted_by text,
  counted_at timestamptz,
  task_id bigint,
  unique (day, part_no)
);
alter table public.crm_wh_counts enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_wh_counts' and policyname = 'crm_wh_counts_staff') then
    create policy crm_wh_counts_staff on public.crm_wh_counts for select to authenticated using (public.crm_me() is not null);
  end if;
end $$;

-- today's ten: items with stock that were not counted in the last 90 days, a different mix every day
create or replace function public.crm_wh_count_list_sys() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare today date := (now() at time zone 'Asia/Jerusalem')::date;
begin
  if not exists (select 1 from crm_wh_counts where day = today) then
    insert into crm_wh_counts (day, part_no, part_desc, unit, sys_qty)
    select today, s.part_no, max(s.part_desc), max(s.unit), sum(s.qty)
    from priority_stock s
    where s.qty > 0 and coalesce(btrim(s.part_desc), '') <> ''
      and not exists (select 1 from crm_wh_counts c where c.part_no = s.part_no and c.day > today - 90)
    group by s.part_no
    order by md5(s.part_no || today::text) limit 10
    on conflict do nothing;
  end if;
  return (select coalesce(jsonb_agg(jsonb_build_object('id', c.id, 'code', c.part_no, 'name', c.part_desc, 'unit', c.unit, 'done', c.counted is not null) order by c.counted is not null, c.id), '[]'::jsonb)
          from crm_wh_counts c where c.day = today);
end $$;
revoke all on function public.crm_wh_count_list_sys() from public, anon, authenticated;
grant execute on function public.crm_wh_count_list_sys() to service_role;

create or replace function public.crm_wh_count_save_sys(p_id bigint, p_qty numeric, p_who text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare today date := (now() at time zone 'Asia/Jerusalem')::date; left_n int; diff_n int; txt text; v_task bigint;
begin
  if p_qty is null or p_qty < 0 or p_qty > 100000 then return jsonb_build_object('ok', false, 'error', 'כמות לא תקינה'); end if;
  update crm_wh_counts set counted = p_qty, counted_by = left(p_who, 80), counted_at = now() where id = p_id and day = today;
  if not found then return jsonb_build_object('ok', false, 'error', 'הרשימה התחלפה. לפתוח שוב'); end if;
  select count(*) filter (where counted is null), count(*) filter (where counted is not null and counted <> coalesce(sys_qty, 0)) into left_n, diff_n from crm_wh_counts where day = today;
  if left_n = 0 and diff_n > 0 and not exists (select 1 from crm_wh_counts where day = today and task_id is not null) then
    select string_agg(part_desc || ' (' || part_no || '): ברשימה ' || trim(to_char(coalesce(sys_qty, 0), 'FM999990.##'), '.') || ', נספרו ' || trim(to_char(counted, 'FM999990.##'), '.'), E'\n' order by id)
      into txt from crm_wh_counts where day = today and counted <> coalesce(sys_qty, 0);
    insert into crm_tasks (text, due, "by", at)
    values ('ספירת מחסן ' || to_char(today, 'FMDD.FMMM') || ': ' || diff_n || ' מתוך 10 לא תואמים לרשימת המלאי. לבדוק (ספירה חוזרת, תעודה שלא נקלטה, מכירה שלא ירדה) לפני כל תיקון:' || E'\n' || txt,
            now(), 'ספירת מחסן', now())
    returning id into v_task;
    update crm_wh_counts set task_id = v_task where day = today;
  end if;
  return jsonb_build_object('ok', true, 'left', left_n);
end $$;
revoke all on function public.crm_wh_count_save_sys(bigint, numeric, text) from public, anon, authenticated;
grant execute on function public.crm_wh_count_save_sys(bigint, numeric, text) to service_role;

/* ---------- damaged / missing: a photo that becomes a task for the office ---------- */
create table if not exists public.crm_wh_reports (
  id bigserial primary key,
  kind text not null check (kind in ('defect', 'short')),
  path text not null,              -- bucket goods-receipts, snap/report/YYYY-MM/<uuid>.jpg
  "by" text,
  by_name text,
  created_at timestamptz not null default now(),
  task_id bigint
);
alter table public.crm_wh_reports enable row level security;
do $$ begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_wh_reports' and policyname = 'crm_wh_reports_staff') then
    create policy crm_wh_reports_staff on public.crm_wh_reports for select to authenticated using (public.crm_me() is not null);
  end if;
end $$;

create or replace function public.crm_wh_report_sys(p_kind text, p_path text, p_who text, p_who_name text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_id bigint; v_task bigint;
begin
  if p_kind not in ('defect', 'short') or p_path !~ '^snap/report/[0-9]{4}-[0-9]{2}/[0-9a-f-]{36}\.jpg$' then return jsonb_build_object('ok', false, 'error', 'לא נשמר. לנסות שוב'); end if;
  if (select count(*) from crm_wh_reports where created_at > now() - interval '1 day') >= 40 then return jsonb_build_object('ok', false, 'error', 'יותר מדי צילומים היום. לדבר עם המשרד'); end if;
  insert into crm_wh_reports (kind, path, "by", by_name) values (p_kind, p_path, left(p_who, 80), left(p_who_name, 40)) returning id into v_id;
  insert into crm_tasks (text, due, "by", at)
  values ('צילום מהמחסן: ' || case p_kind when 'defect' then 'סחורה פגומה' else 'סחורה חסרה במשלוח' end
            || '. לבדוק מול תעודת המשלוח ולבקש זיכוי מהספק. התמונה: https://www.zisoceramics.com/crm/snap.html#r=' || v_id,
          now(), 'צילום מחסן', now())
  returning id into v_task;
  update crm_wh_reports set task_id = v_task where id = v_id;
  return jsonb_build_object('ok', true, 'id', v_id);
end $$;
revoke all on function public.crm_wh_report_sys(text, text, text, text) from public, anon, authenticated;
grant execute on function public.crm_wh_report_sys(text, text, text, text) to service_role;

/* ---------- the link for the warehouse phone: the owner only, one live link at a time ---------- */
create or replace function public.crm_wh_link_new() returns text
language plpgsql security definer set search_path to 'public' as $$
declare me text := lower(crm_me()); tok text;
begin
  if me is null or not exists (select 1 from crm_staff where active and lower(email) = me and role = 'owner') then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  tok := replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', '');
  update ingest_tokens set active = false where name like 'snap-%' and active;
  insert into ingest_tokens (name, token_sha256, active) values ('snap-' || to_char(clock_timestamp() at time zone 'Asia/Jerusalem', 'YYYYMMDD-HH24MISS') || '-' || substr(gen_random_uuid()::text, 1, 6), encode(sha256(convert_to(tok, 'UTF8')), 'hex'), true);
  insert into crm_audit (who, action, detail) values (me, 'wh_link_new', '{}'::jsonb);
  return tok;
end $$;
revoke all on function public.crm_wh_link_new() from public, anon;
grant execute on function public.crm_wh_link_new() to authenticated;
