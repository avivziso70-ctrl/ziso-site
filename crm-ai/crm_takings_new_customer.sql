-- 9.12.2026 (Aviv): "במידה והוקלד לקוח שאינו במערכת - תחייב להכניס מספר טלפון של הלקוח. וכמובן תפתח אותו כלקוח חדש בcrm."
-- The till asks for the phone whenever the payer was typed rather than picked from the list. When a till row is saved with
-- a phone that no customer has yet, the customer is opened here (name + phone only, nothing else is collected).
-- A phone that already belongs to a customer changes nothing on that customer.
create or replace function public.crm_takings_new_customer() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  begin
  if new.tail9 ~ '^\d{9}$' and nullif(btrim(coalesce(new.payer_name, '')), '') is not null then
    insert into crm_customers (tail9, name, source, created_by, updated_by)
    values (new.tail9, btrim(new.payer_name), 'קופה', new."by", new."by")
    on conflict (tail9) do nothing;
  end if;
  exception when others then
    raise warning 'crm_takings_new_customer: %', sqlerrm;  -- never stop a till row because of the customer card
  end;
  return null;
end $$;
revoke all on function public.crm_takings_new_customer() from public, anon, authenticated;
create trigger crm_takings_new_customer after insert on public.crm_takings
  for each row execute function public.crm_takings_new_customer();
