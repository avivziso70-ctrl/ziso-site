-- 30.11.2026 (Aviv): "שהמשתמש יצטרך להקליד כמה שפחות". The till (crm/kupa.html) and the cheque photo page ask "who paid?":
-- instead of typing the name and the phone, the staff member taps one of the customers with an open order (latest first),
-- or types two letters and taps a match. The row carries the order, what is left to pay and what was not delivered yet,
-- so the amount and the goods are a tap too. Read only.
create or replace function public.crm_pay_people(p_q text default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare q text := nullif(btrim(coalesce(p_q, '')), ''); dg text := regexp_replace(coalesce(p_q, ''), '\D', '', 'g'); res jsonb;
begin
  if public.crm_me() is null then raise exception 'staff only'; end if;
  with d as (
    select d.id, d.deal_no, d.customer_name nm, d.customer_tail9 t9, d.total_sell, public.crm_deal_paid(d.id) paid, d.updated_at,
           (select coalesce(jsonb_agg(jsonb_build_object('lid', l.lid, 'd', l.descr, 'q', l.qty)), '[]'::jsonb) from public.crm_deal_left(d.lines) l) left_lines
    from crm_deals d
    where d.cancelled_at is null and nullif(btrim(d.customer_name), '') is not null
      and (q is null or d.customer_name ilike '%' || q || '%' or d.deal_no ilike q || '%' or (length(dg) >= 4 and d.customer_tail9 like '%' || right(dg, 9) || '%'))
    order by d.updated_at desc limit 12
  ), c as (
    select c.name nm, c.tail9 t9, row_number() over (order by c.name) rn from crm_customers c
    where q is not null and length(q) >= 2 and c.deleted_at is null and c.name ilike '%' || q || '%'
      and not exists (select 1 from d where d.t9 = c.tail9)
    limit 8
  )
  select coalesce(jsonb_agg(y.x order by y.ord), '[]'::jsonb) into res from (
    select jsonb_build_object('name', nm, 'tail9', t9, 'deal_id', id, 'deal_no', deal_no, 'total', total_sell, 'paid', paid,
             'due', greatest(coalesce(total_sell, 0) - coalesce(paid, 0), 0), 'left', left_lines) x, row_number() over (order by updated_at desc) ord from d
    union all
    select jsonb_build_object('name', nm, 'tail9', t9), 100 + rn from c) y;
  return res;
end $$;
revoke all on function public.crm_pay_people(text) from public, anon;
grant execute on function public.crm_pay_people(text) to authenticated;
