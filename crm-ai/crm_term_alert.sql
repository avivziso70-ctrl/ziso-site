-- One phone alert when it is not known whether a terminal charge went through (or when a charge that was marked "not
-- charged" turns out approved, so the customer may be charged twice). It goes to whoever made the charge
-- (crm_alert_body 'paid'), once per charge, and opens the till, where the charge is checked before anyone charges again.
-- The same charge also shows in the staff's Claude under "urgent now" until somebody checked it.
-- Needs crm_alerts_focus.sql and crm_terminal_unknown.sql. Safe to run again. Nothing here charges, or writes to a customer.

create or replace function public.crm_term_alert() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
declare v_token text; late boolean := new.status = 'approved';
begin
  begin
    select hook_token into v_token from crm_push_keys where id = 1;
    perform net.http_post(
      url := 'https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-push',
      headers := jsonb_build_object('content-type', 'application/json', 'x-hook-token', v_token),
      body := crm_alert_body('paid', new."by") || jsonb_build_object('phone', 'term-' || new.id, 'type', 'pay', 'url', './kupa.html',
        'name', case when late then '⚠️ חיוב אושר באיחור: ₪' else '⚠️ לא ידוע אם החיוב עבר: ₪' end
                || to_char(new.amount, 'FM999G999G990D00') || coalesce(' · ' || nullif(btrim(new.payer_name), ''), ''),
        'text', case when late then 'סומן קודם שלא חויב. לבדוק בקופה שהלקוח לא חויב פעמיים.'
                     else 'לבדוק בקופה לפני שמחייבים שוב.' end));
  exception when others then null; -- an alert problem never blocks the charge's own update
  end;
  return new;
end $function$;
revoke all on function public.crm_term_alert() from public, anon, authenticated;

create or replace trigger crm_term_alert after update on public.crm_terminal_jobs for each row
  when ((new.unknown and not old.unknown)
        or (new.status = 'approved' and old.status = 'failed' and old.checked_result = 'not_charged'))
  execute function public.crm_term_alert();

-- A charge whose computer went silent is closed as "unknown" by the sweep. Until now the sweep ran only while the office
-- computer or an open screen asked, so with both off nobody was told.
do $do$ begin
  if not exists (select 1 from cron.job where jobname = 'crm-term-sweep') then
    perform cron.schedule('crm-term-sweep', '*/2 * * * *',
      $q$select public.crm_terminal_sweep() where exists (select 1 from public.crm_terminal_jobs where status in ('queued', 'running'))$q$);
  end if;
end $do$;

-- The urgent list of one person (as in crm_alerts_focus.sql) with the unclear charges added.
create or replace function public.crm_urgent_for(p_email text)
returns table (label text, title text, opened_at timestamptz)
language sql stable security definer set search_path to 'public' as $function$
  select * from (
    select 'לא ידוע אם חיוב במסוף עבר, לבדוק בקופה לפני שמחייבים שוב'::text,
           '₪' || to_char(j.amount, 'FM999G999G990D00') || coalesce(' · ' || nullif(btrim(j.payer_name), ''), ''), coalesce(j.done_at, j.created_at)
      from crm_terminal_jobs j, crm_alert_who('paid', j."by") w
      where j.unknown and j.checked_at is null and lower(p_email) = w.want
    union all
    select 'פגישה שמחכה לאישור', coalesce(nullif(btrim(t.short), ''), r.name, 'לקוח'), r.asked_at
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
