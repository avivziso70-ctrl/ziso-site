-- 9.12.2026 (Aviv, standing rule): "כל לקוח. צריך תיק לקוח, גם בהנהח וגם בcrm. זה הולך ביחד, כמו בפריוריטי".
-- An order saved with a phone that no customer has yet opens the customer here (name + phone only). The books side then opens
-- the ledger file from crm_customers by its own trigger (acc_party_from_crm_trg). A phone that already belongs to a customer
-- changes nothing on that customer. Never blocks saving the order.
create or replace function public.crm_deals_new_customer() returns trigger
language plpgsql security definer set search_path to 'public' as $$
begin
  begin
    if new.customer_tail9 ~ '^\d{9}$' then
      insert into crm_customers (tail9, name, source, created_by, updated_by)
      values (new.customer_tail9, nullif(btrim(coalesce(new.customer_name, '')), ''), 'הזמנה', new."by", new."by")
      on conflict (tail9) do nothing;
    end if;
  exception when others then
    raise warning 'crm_deals_new_customer: %', sqlerrm;
  end;
  return null;
end $$;
revoke all on function public.crm_deals_new_customer() from public, anon, authenticated;
create trigger crm_deals_new_customer after insert or update of customer_tail9 on public.crm_deals
  for each row execute function public.crm_deals_new_customer();

-- the orders and till rows saved before this, whose phone had no customer: open them now (latest name wins)
insert into crm_customers (tail9, name, source, created_by, updated_by)
select distinct on (t9) t9, nm, src, who, who from (
  select d.customer_tail9 t9, nullif(btrim(d.customer_name), '') nm, 'הזמנה' src, d."by" who, d.updated_at at from crm_deals d
  where d.customer_tail9 ~ '^\d{9}$'
  union all
  select t.tail9, nullif(btrim(t.payer_name), ''), 'קופה', t."by", t.at from crm_takings t where t.tail9 ~ '^\d{9}$'
) x where not exists (select 1 from crm_customers c where c.tail9 = x.t9)
order by t9, (nm is null), at desc
on conflict (tail9) do nothing;
