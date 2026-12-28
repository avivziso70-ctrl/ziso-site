-- A customer the team already spoke with on the phone is not "waiting for an answer".
-- Staff often phone instead of answering in WhatsApp, so the waiting list has to look at the call log too.
--
-- "Spoke" needs proof of a conversation, not just a row in the log:
--   a recording exists (the phone records only connected calls), or
--   the call log says in/out with at least 15 seconds.
-- A missed call, a rejected call or a phone event with no recording is only an attempt and clears nothing.
-- Returns the END of the latest such call for the phone (last 9 digits), or null.
create or replace function public.crm_call_spoke_at(p_tail9 text) returns timestamptz
language sql stable security definer set search_path to 'public' as $$
  select max(c.occurred_at + make_interval(secs => coalesce(c.duration_sec, 0)))
  from public.calls c
  where c.phone_tail9 = p_tail9 and p_tail9 is not null
    and (c.recording_ref is not null or (c.direction in ('in', 'out') and coalesce(c.duration_sec, 0) >= 15));
$$;
revoke all on function public.crm_call_spoke_at(text) from public, anon, authenticated;
grant execute on function public.crm_call_spoke_at(text) to service_role;

-- Inbox ("לקוחות מחכים לתשובה"): a message counts as waiting only when it came after the last human WhatsApp
-- reply, after "סמן כטופל" AND after the last phone conversation.
do $$
declare d text;
  old text := $a$m.ts > greatest(coalesce(a.last_hout, '1970-01-01'), coalesce(hc.handled_at, '1970-01-01'))$a$;
  neu text := $a$m.ts > greatest(coalesce(a.last_hout, '1970-01-01'), coalesce(hc.handled_at, '1970-01-01'), coalesce(public.crm_call_spoke_at(m.t9), '1970-01-01'))$a$;
begin
  select pg_get_functiondef(p.oid) into d from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'public' and p.proname = 'crm_inbox';
  if position(neu in d) > 0 then return; end if;
  if position(old in d) = 0 then raise exception 'crm_inbox: expected filter not found'; end if;
  execute replace(d, old, neu);
end $$;
