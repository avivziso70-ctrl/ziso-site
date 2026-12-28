-- For the office worker's daily cleanup (Aviv 28.12.2026, card "כן, שניהם"): which free prints are old enough for their PDF
-- copy in Drive to go to the trash. Only job ids, nothing about what was printed. Same key check and grants as priority_claim_job.
create or replace function public.priority_free_print_ids(p_key text, p_older_than_days int default 7) returns setof uuid
language plpgsql stable security definer set search_path to 'public', 'extensions' as $$
begin
  if not public.priority_robot_ok(p_key) then return; end if;
  return query select j.id from public.priority_jobs j
   where j.idempotency_key like 'crm\_print\_free:%' and j.status in ('done', 'failed', 'blocked', 'cancelled')
     and j.created_at < now() - make_interval(days => greatest(coalesce(p_older_than_days, 7), 7));
end $$;
revoke all on function public.priority_free_print_ids(text, int) from public;
grant execute on function public.priority_free_print_ids(text, int) to anon, authenticated, service_role;
