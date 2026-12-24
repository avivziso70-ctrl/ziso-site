-- Two screens on the same order, and a late card approval (24.12.2026, found by a code review; no real case is known).
-- 1. A page's save of the whole order may not drop a line that was already delivered to the customer. The order page asks the
--    person and merges by itself; this is for a tab that was open since before that change. Functions of the database and the
--    staff's Claude have their own checks and are not touched.
-- 2. The two database functions that read an order's lines and write them back now lock the order first.
-- 3. A terminal charge that needs a person (result unknown, approved late, approved and not written in the till) is in
--    "urgent now" of whoever handles it until it is closed. Before, only an unknown one was there.
-- 4. A late approval is its own open item: a task somebody closed while the result was still unknown no longer hides it.
-- Needs crm_term_alert.sql and crm_terminal_unknown.sql. Safe to run again. No DROP, no DELETE.

create or replace function public.crm_deals_keep_delivered() returns trigger
language plpgsql set search_path to 'public' as $function$
declare v text;
begin
  select left(coalesce(o ->> 'desc', 'שורה'), 50) into v
    from jsonb_array_elements(case when jsonb_typeof(old.lines) = 'array' then old.lines else '[]'::jsonb end) o
   where coalesce(o ->> 'lid', '') <> ''
     and (o ->> 'delivered_at' is not null or coalesce(o ->> 'delivered_qty', '') !~ '^0*(\.0*)?$')
     and not exists (select 1 from jsonb_array_elements(case when jsonb_typeof(new.lines) = 'array' then new.lines else '[]'::jsonb end) n
                      where n ->> 'lid' = o ->> 'lid')
   limit 1;
  if v is not null then
    raise exception 'DO: "%" כבר נמסר ללקוח, ולכן השורה לא הוסרה. סחורה שחוזרת רושמים כהחזרה', v using errcode = 'P0409';
  end if;
  return new;
end $function$;
create or replace trigger crm_deals_keep_delivered before update of lines on public.crm_deals for each row
  when (old.lines is distinct from new.lines and current_user = 'authenticated')
  execute function public.crm_deals_keep_delivered();

do $patch$
declare d text; n text; x record;
begin
  for x in select * from (values
    ('crm_deal_pull_priority(bigint)', 'select * into d from crm_deals where id = p_deal;'),
    ('crm_delivery_step(bigint,text,text,boolean)', 'select * into d from crm_deals where id = r.deal_id;')) v(fn, line)
  loop
    select pg_get_functiondef(('public.' || x.fn)::regprocedure) into d;
    n := replace(x.line, ';', ' for update;');
    if position(n in d) > 0 then continue; end if;
    if position(x.line in d) = 0 then raise exception 'unexpected text in %', x.fn; end if;
    execute replace(d, x.line, n);
  end loop;

  select pg_get_functiondef('public.crm_term_check_loops()'::regprocedure) into d;
  if position(''':late''' in d) = 0 then
    n := replace(d, '''termcheck:'' || j.id,', '''termcheck:'' || j.id || case when j.message like ''אושר במסוף באיחור%'' then '':late'' else '''' end,');
    if n = d then raise exception 'unexpected text in crm_term_check_loops'; end if;
    execute n;
  end if;
end $patch$;

create or replace function public.crm_urgent_for(p_email text)
returns table (label text, title text, opened_at timestamptz)
language sql stable security definer set search_path to 'public' as $function$
  select u.label, u.title, u.opened_at from (
    -- the lock on the terminal is crm_terminal_charge_do; this is only the list
    select 0 o, 'חיוב במסוף'::text label,
           '₪' || to_char(j.amount, 'FM999G999G990D00') || coalesce(' · ' || nullif(btrim(j.payer_name), ''), '') || ': ' ||
             case when public.crm_terminal_dropped(j.id) then 'החיוב עבר, והרישום בקופה בוטל. לרשום מחדש, או לסמן שהכסף הוחזר'
                  when j.message like 'אושר במסוף באיחור%' then 'אושר באיחור, אחרי שסומן שלא חויב. לבדוק שהלקוח לא חויב פעמיים, ולרשום בקופה'
                  when j.status = 'approved' or j.checked_result = 'charged' then 'החיוב עבר ועוד לא נרשם בקופה'
                  else 'לא ידוע אם עבר. לבדוק בקופה לפני שמחייבים שוב' end title,
           coalesce(j.done_at, j.created_at) opened_at
      from public.crm_terminal_open() j, crm_alert_who('paid', j."by") w
      where lower(p_email) = w.want
        -- a charge that is being written in the till right now is not news; a late approval is
        and not (j.status = 'approved' and j.done_at > now() - interval '2 minutes' and coalesce(j.message, '') not like 'אושר במסוף באיחור%')
    union all
    select 1, 'פגישה שמחכה לאישור', coalesce(nullif(btrim(t.short), ''), r.name, 'לקוח'), r.asked_at
      from crm_meeting_requests r left join crm_tasks t on t.id = r.task_id, crm_alert_who('meeting') w
      where r.closed_at is null and lower(p_email) = w.want
    union all
    select 1, case when c.first_time then 'פנייה ראשונה שמחכה לתשובה' when c.flag then 'תלונה או ביטול שמחכים לתשובה' else 'לקוח מחכה לתשובה' end, c.name, c.since
      from crm_waiting() c, crm_alert_who('waiting') w
      where c.biz_min >= 30 and lower(p_email) = w.want
    union all
    select 1, l.label, l.title, l.opened_at
      from crm_open_loops() l, crm_staff s
      where l.kind in ('po_ack', 'po_cancel') and l.stuck and s.active and lower(s.email) = lower(p_email) and l.owner = s.name
  ) u order by u.o, u.opened_at
$function$;
revoke all on function public.crm_urgent_for(text), public.crm_deals_keep_delivered() from public, anon, authenticated;
grant execute on function public.crm_urgent_for(text) to service_role;
