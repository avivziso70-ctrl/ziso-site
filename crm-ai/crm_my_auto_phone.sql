-- One order per sale for a new customer (22.12.2026, raised in the review of the new-customer path in order.html).
-- crm_my_auto_open knew an existing order only by its Priority number. An order that staff opened before the customer had
-- a number carries only the phone, so a second, automatic order was opened for the same customer once the number arrived,
-- and pulled the Priority lines of the same sale. Now the phone counts too: no automatic order, and the number is written
-- on the staff order when the name agrees (a phone shared by two people does not link the wrong card).
-- Automatic orders of two Priority cards with one phone stay as they were: each follows its own card.
-- The staff order is not shared with the customer from here; that stays a person's press. No DROP, no rows removed.
create or replace function public.crm_my_auto_open() returns int
language plpgsql security definer set search_path to 'public' as $$
declare c record; v_deal bigint; v_mine bigint; n int := 0;
begin
  for c in
    -- a new card shows up in the half-hourly orders push before the daily customers push, so both count
    select distinct on (x.cust_no) x.cust_no, x.name, x.tail9, x.phone from (
      select pc.cust_no, pc.name, pc.tail9, pc.phone, 1 as pr from priority_customers pc
      union all
      select o.cust_no, o.cust_name, o.tail9, null, 2 from priority_orders o where o.cust_no is not null
    ) x
    where not exists (select 1 from crm_my_seen s where s.cust_no = x.cust_no)
    order by x.cust_no, x.pr limit 50
  loop
    insert into crm_my_seen (cust_no) values (c.cust_no) on conflict do nothing;
    if c.tail9 is null or c.tail9 !~ '^5[0-9]{8}$'
       or coalesce(c.name, '') ~ '(מזדמן|כללי|לקוח קופה|בדיקה)'
       or (select count(*) from priority_customers q where q.tail9 = c.tail9) > 3
       or exists (select 1 from crm_deals d where d.cust_no = c.cust_no) then
      continue;
    end if;
    -- the same phone already has an order that a person opened before the Priority number existed: that is the order
    select max(d.id) into v_mine from crm_deals d
    where d.customer_tail9 = c.tail9 and d.cust_no is null and coalesce(d."by", '') <> 'auto' and coalesce(d.status, '') <> 'cancelled';
    if v_mine is not null then
      update crm_deals d set cust_no = c.cust_no, updated_at = now()
      where d.customer_tail9 = c.tail9 and d.cust_no is null and coalesce(d."by", '') <> 'auto' and coalesce(d.status, '') <> 'cancelled'
        and crm_name_words(d.customer_name) && crm_name_words(c.name);
      update crm_my_seen set deal_id = v_mine where cust_no = c.cust_no;
      continue;
    end if;
    insert into crm_deals (customer_name, customer_tail9, customer_phone, deliver_to, deliver, lines, markup, status, total_sell,
                           "by", by_name, cust_no, priority_sync, share_token, shared_at, shared_by)
    values (c.name, c.tail9, c.phone, 'business', '{}'::jsonb, '[]'::jsonb, 0, 'open', 0,
            'auto', 'אוטומטי', c.cust_no, true, translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/', '-_'), now(), 'auto: new customer')
    returning id into v_deal;
    update crm_my_seen set deal_id = v_deal where cust_no = c.cust_no;
    perform crm_deal_pull_priority(v_deal);
    insert into crm_my_invites (deal_id, tail9) values (v_deal, c.tail9) on conflict do nothing;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke all on function public.crm_my_auto_open() from public, anon, authenticated;
