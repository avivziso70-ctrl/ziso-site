-- Printing a stored PDF on the office Canon (Aviv 21.12.2026: "כשמשה אומר, תעשה לי קבלה 20 שקל לקוח מסוים, ותדפיס לי אותה,
-- העתק, תדפיס לו העתק... כולל להדפיס במדפסת הפיזית"). The office worker has a second print task, print_file (a signed link to
-- a PDF in our own storage). It is claimed by the same quick queue as print_html, so a copy prints within seconds and never
-- waits behind the daily export. print_file_on stays false until the worker on the office PC runs the version that knows the
-- task; while it is false the connector does not queue such jobs. No DROP.
alter table public.crm_settings add column if not exists print_file_on boolean not null default false;

create or replace function public.priority_claim_print_job(p_key text, p_worker text default 'office-pc'::text)
 returns setof priority_jobs
 language plpgsql
 security definer
 set search_path to 'public', 'extensions'
as $function$
-- 1/12/2026: claims ONLY custom print jobs (no Priority needed), so the worker can print while the daily
-- export holds the Priority lock. Same rules as priority_claim_job otherwise. 21/12/2026: print_file joins print_html.
declare v_id uuid;
begin
  if not public.priority_robot_ok(p_key) then return; end if;
  select j.id into v_id from public.priority_jobs j
   where j.status = 'queued' and j.run_after <= now()
     and j.type = 'custom' and j.params->>'task' in ('print_html', 'print_file')
   order by j.priority, j.created_at
   limit 1 for update skip locked;
  if v_id is null then return; end if;
  return query update public.priority_jobs
     set status = 'running', claimed_at = now(), worker = p_worker, attempts = attempts + 1
   where id = v_id returning *;
end $function$;
