-- Security review 1.12.2026 (applied live the same day). No DROP.
-- Found: sign-up on the login service is open, so anyone can become a "signed-in user". A few functions ran with full
-- rights and never asked "is this one of our staff?", so such a user could have read bank lines and open returns.
-- No outsider account existed when this was fixed.
-- RULE for every new function: either check crm_me() / crm_is_owner() / acc_books_who() inside it, or do not grant it
-- to "authenticated". Functions that only cloud functions call are granted to service_role alone.

-- 1. Bank and card readers used only by the crm-ask cloud function (service role).
revoke all on function public.fin_ask_bank(date, date, text, text, integer) from public, anon, authenticated;
revoke all on function public.fin_ask_card(date, date) from public, anon, authenticated;
revoke all on function public.fin_ask_position() from public, anon, authenticated;
revoke all on function public.fin_ask_summary(date, date) from public, anon, authenticated;
revoke all on function public.board_feeds() from public, anon, authenticated;
grant execute on function public.fin_ask_bank(date, date, text, text, integer), public.fin_ask_card(date, date),
  public.fin_ask_position(), public.fin_ask_summary(date, date), public.board_feeds() to service_role;

-- 2. Site-chat housekeeping, called only by the ziso-bot cloud function and by cron.
revoke all on function public.chat_purge() from public, anon, authenticated;
revoke all on function public.chat_session_touch(uuid, bigint) from public, anon, authenticated;
grant execute on function public.chat_purge(), public.chat_session_touch(uuid, bigint) to service_role;

-- 3. Staff lists run with the caller's own rights, so the table rules (staff only) decide who sees rows.
alter function public.crm_receipt_count_loops() security invoker;
alter function public.crm_return_loops() security invoker;
alter function public.crm_receipt_sheet(bigint) security invoker;
alter function public.crm_receipt_needs_count(bigint) security invoker;
alter function public.crm_is_nc(text) security invoker;
