-- 30.11.2026 (Aviv): "אם אין והוסיפו לך משהו חדש, לברר היטב כמה מחיר עלות, מחיר מכירה. אחוזי רווח. ולזכור להבא את המוצר".
-- A product that is not in any price list, added to an order with its supplier, supplier code and our cost, is kept in
-- sp_prices so the next search finds it (sp_search indexes it through the existing trigger). One upload per supplier holds
-- these rows (source 'staff-learned'). Staff only. Same supplier + same code that is already active = no new row, the
-- existing id comes back. Additive only.
create or replace function public.crm_item_learn(p jsonb)
returns bigint language plpgsql security definer set search_path to 'public' as $$
declare
  who text := public.crm_me();
  sid uuid := nullif(p->>'supplier_id', '')::uuid;
  code text := nullif(btrim(coalesce(p->>'code', '')), '');
  descr text := nullif(btrim(coalesce(p->>'desc', '')), '');
  sz text := nullif(btrim(coalesce(p->>'size', '')), '');
  cost numeric := nullif(p->>'cost', '')::numeric;
  up uuid; rid bigint;
begin
  if who is null then raise exception 'staff only'; end if;
  if sid is null or descr is null or code is null or cost is null or cost <= 0 or cost >= 1000000 then raise exception 'supplier, code, description and cost are required'; end if;
  if not exists (select 1 from sp_suppliers where id = sid) then raise exception 'unknown supplier'; end if;
  select id into rid from sp_prices where supplier_id = sid and status = 'active' and lower(supplier_code) = lower(code) order by created_at desc limit 1;
  if rid is not null then return rid; end if;
  select id into up from sp_uploads where supplier_id = sid and source = 'staff-learned' order by created_at limit 1;
  if up is null then
    insert into sp_uploads (supplier_id, file_name, source, status, uploader_name, decided_by, decided_at, parse_note)
    values (sid, 'מוצרים שנלמדו מהזמנות', 'staff-learned', 'approved', who, who, now(), 'מוצרים שהצוות הוסיף בהזמנה עם עלות מאומתת')
    returning id into up;
  end if;
  insert into sp_prices (upload_id, supplier_id, supplier_code, description, size, price, vat_included, currency, status, page_ref)
  values (up, sid, code, left(descr, 200), left(sz, 60), round(cost, 2), false, 'ILS', 'active', 'נלמד מהזמנה ' || to_char(now() at time zone 'Asia/Jerusalem', 'DD/MM/YY'))
  returning id into rid;
  insert into crm_audit (who, action, detail) values (who, 'item_learn', jsonb_build_object('price_id', rid, 'supplier_id', sid, 'code', code, 'cost', cost));
  return rid;
end $$;
revoke all on function public.crm_item_learn(jsonb) from public, anon;
grant execute on function public.crm_item_learn(jsonb) to authenticated;
