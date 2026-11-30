-- Cancel from the chat (Aviv 30.11.2026: "שיהיה אפשר גם לבטל"). Migration crm_chat_cancel.
-- A card request nobody paid stops being payable in our own card form the moment its payment row is cancelled, from any
-- screen (chat, till, order page, a whole order cancelled). If the customer pays through Tranzila anyway, crm_pay_paid still
-- marks it paid and brings the row back to life, so money is never lost; only the form inside the CRM closes.
-- Card refunds stay in crm-refund (action refund_taking for one payment row); nothing here touches crm_refunds or acc_*.

create or replace function public.crm_takings_stop_link() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  if new.method = 'card_link' and new.paid_at is null and new.pay_pr_id is not null then
    update crm_pay_requests set status = 'cancelled' where pr_id = new.pay_pr_id and status = 'created';
  end if;
  return new;
end $$;
revoke all on function public.crm_takings_stop_link() from public, anon, authenticated;

do $$ begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_takings_stop_link' and tgrelid = 'public.crm_takings'::regclass) then
    create trigger crm_takings_stop_link after update of cancelled_at on public.crm_takings
      for each row when (new.cancelled_at is not null and old.cancelled_at is null)
      execute function public.crm_takings_stop_link();
  end if;
end $$;
