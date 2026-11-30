-- 30.11.2026 (Aviv): "ללמוד על המובילים שלנו, והתקנות... להשליט סדר בנושא. איך אף הובלה לא מתפספסת, איך התיאום מתבצע
-- בצורה מושלמת עם הלקוח". His answers the same night: at the end of every order ask the employee who delivers, and ask
-- for the phone of a carrier we do not know; the delivery money goes sometimes straight to the carrier and sometimes
-- through us; who coordinates is not fixed; straight from the supplier changes per order; the business has no vehicle;
-- the system may write to carriers and installers on WhatsApp after a staff press.
--
--   crm_carriers     the carriers, supplier drivers and installers we work with (seeded once from the business phone book)
--   crm_deliveries   one row per delivery or installation of a customer order (crm_deals): how it reaches the customer,
--                    who carries, the day, who coordinates, who gets the delivery money, and where it stands
--   crm_delivery_save / crm_delivery_step   the only way rows are written (page crm/delivery.html and the chat)
--   crm_delivery_board()   what the page shows: orders with nothing decided, what is planned, what was done this week
--   crm_delivery_text()    the WhatsApp wording for the carrier / installer and for the customer (no item codes, no prices)
--   crm_delivery_loops()   joins crm_open_loops(): nothing decided, goods ready and no day, carrier not told, day passed
-- Additive only. No DROP anywhere: a destructive statement raises a confirmation that never reaches Aviv.

create table if not exists public.crm_carriers (
  id bigint generated always as identity primary key,
  name text not null check (length(btrim(name)) >= 2),
  tail9 text check (tail9 is null or tail9 ~ '^[0-9]{9}$'),
  kind text not null default 'carrier' check (kind in ('carrier', 'driver', 'installer')),  -- driver = a supplier's driver
  note text,
  active boolean not null default true,
  source text not null default 'staff',          -- phonebook | staff
  "by" text, at timestamptz not null default now(), last_used timestamptz
);
create unique index if not exists crm_carriers_phone on public.crm_carriers (tail9) where tail9 is not null;
alter table public.crm_carriers enable row level security;
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_carriers' and policyname = 'crm_carriers_read') then
    create policy crm_carriers_read on public.crm_carriers for select to authenticated using (crm_me() is not null);
  end if;
end $pol$;
grant select on public.crm_carriers to authenticated;

-- once: the people already saved in the business phone book as carriers, drivers and installers
insert into public.crm_carriers (name, tail9, kind, source)
select btrim(c.name), right(regexp_replace(c.phone, '\D', '', 'g'), 9),
       case when c.name ~ 'מתקין|התקנ' then 'installer' when c.name ~ 'נהג' then 'driver' else 'carrier' end, 'phonebook'
from wa_contacts c
where c.name ~ 'מוביל|הובל|מתקין|התקנ|נהג|מנוף' and c.name !~ 'לקוח|בקשר'
  and right(regexp_replace(c.phone, '\D', '', 'g'), 9) ~ '^5[0-9]{8}$'
  and not exists (select 1 from public.crm_carriers)
on conflict do nothing;

create table if not exists public.crm_deliveries (
  id bigint generated always as identity primary key,
  deal_id bigint not null references public.crm_deals (id),
  kind text not null default 'delivery' check (kind in ('delivery', 'install')),
  how text check (how in ('pickup', 'carrier', 'supplier')),       -- the customer collects / our carrier / straight from the supplier
  carrier_id bigint references public.crm_carriers (id),
  day date, win text,
  address text, note text,
  pay text not null default 'direct' check (pay in ('direct', 'us', 'none')),   -- the delivery money: straight to the carrier / through us
  fee numeric check (fee is null or (fee >= 0 and fee <= 100000)),
  coord text, coord_name text,                                       -- who coordinates with the customer
  status text not null default 'todo' check (status in ('todo', 'agreed', 'done', 'cancelled')),
  sent_at timestamptz, sent_by text,                                 -- details went to the carrier / installer
  told_at timestamptz, told_by text,                                 -- the customer was told the day
  done_at timestamptz, done_by text, done_note text,
  cancelled_at timestamptz, cancelled_by text,
  "by" text not null, at timestamptz not null default now(), updated_at timestamptz not null default now(),
  check ((kind = 'install') = (how is null))
);
create index if not exists crm_deliveries_deal on public.crm_deliveries (deal_id);
create index if not exists crm_deliveries_open on public.crm_deliveries (day) where status in ('todo', 'agreed');
alter table public.crm_deliveries enable row level security;
do $pol$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'crm_deliveries' and policyname = 'crm_deliveries_read') then
    create policy crm_deliveries_read on public.crm_deliveries for select to authenticated using (crm_me() is not null);
  end if;
end $pol$;
grant select on public.crm_deliveries to authenticated;

-- what is still to be delivered on an order, and whether the goods are here
create or replace function public.crm_deal_left(p_lines jsonb) returns table (lid text, descr text, qty numeric, po_id bigint, stock boolean)
language sql immutable as $$
  select l ->> 'lid', btrim(coalesce(l ->> 'desc', '') || ' ' || coalesce(l ->> 'size', '')),
         coalesce(nullif(l ->> 'qty', '')::numeric, 0) - coalesce(nullif(l ->> 'delivered_qty', '')::numeric, 0),
         nullif(l ->> 'po_id', '')::bigint, coalesce((l ->> 'stock')::boolean, false)
  from jsonb_array_elements(coalesce(p_lines, '[]'::jsonb)) l
  where l ->> 'delivered_at' is null and l ->> 'cancelled_at' is null
    and coalesce(nullif(l ->> 'qty', '')::numeric, 0) - coalesce(nullif(l ->> 'delivered_qty', '')::numeric, 0) > 0
$$;

create or replace function public.crm_deal_paid(p_deal bigint) returns numeric
language sql stable security definer set search_path to 'public' as $$
  select coalesce(sum(t.amount), 0) from crm_takings t
  where t.deal_id = p_deal and t.cancelled_at is null and not (t.method = 'card_link' and t.paid_at is null)
$$;
revoke all on function public.crm_deal_paid(bigint) from public, anon;
grant execute on function public.crm_deal_paid(bigint) to authenticated;

create or replace function public.crm_il_day(d date) returns text language sql immutable as $$
  select 'יום ' || (array['ראשון', 'שני', 'שלישי', 'רביעי', 'חמישי', 'שישי', 'שבת'])[extract(dow from d)::int + 1] || ' ' || to_char(d, 'DD/MM')
$$;

-- create or change one delivery / installation. A key that is not sent keeps what is saved.
create or replace function public.crm_delivery_save(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  who text := public.crm_me();
  v_id bigint := nullif(p ->> 'id', '')::bigint;
  r crm_deliveries; d crm_deals; c crm_carriers;
  v_kind text; v_how text; v_day date; v_win text; v_addr text; v_note text; v_pay text; v_fee numeric; v_coord text; v_cname text;
  v_cn text := nullif(btrim(coalesce(p ->> 'carrier_name', '')), '');
  v_ph text := regexp_replace(coalesce(p ->> 'carrier_phone', ''), '\D', '', 'g');
  n int; warn text[] := '{}'; today date := (now() at time zone 'Asia/Jerusalem')::date;
begin
  if who is null then raise exception 'staff only'; end if;
  if v_id is not null then
    select * into r from crm_deliveries where id = v_id for update;
    if not found then raise exception 'DLV: ההובלה לא נמצאה'; end if;
    if r.status in ('done', 'cancelled') then raise exception 'DLV: ההובלה הזאת כבר נסגרה. פותחים חדשה'; end if;
  else
    r.deal_id := nullif(p ->> 'deal_id', '')::bigint; r.pay := 'direct'; r.status := 'todo';
    r.kind := coalesce(nullif(p ->> 'kind', ''), 'delivery');
  end if;
  select * into d from crm_deals where id = r.deal_id;
  if not found then raise exception 'DLV: ההזמנה לא נמצאה'; end if;
  if d.status = 'cancelled' then raise exception 'DLV: ההזמנה % בוטלה', d.deal_no; end if;

  v_kind := r.kind;
  if v_kind not in ('delivery', 'install') then raise exception 'DLV: סוג לא מוכר'; end if;
  v_how := case when v_kind = 'install' then null when p ? 'how' then nullif(p ->> 'how', '') else r.how end;
  if v_kind = 'delivery' and (v_how is null or v_how not in ('pickup', 'carrier', 'supplier')) then
    raise exception 'DLV_HOW: צריך לדעת איך הסחורה מגיעה ללקוח: הלקוח אוסף, מוביל, או ישר מהספק';
  end if;
  v_day := case when p ? 'day' then nullif(p ->> 'day', '')::date else r.day end;
  v_win := case when p ? 'win' then nullif(left(btrim(coalesce(p ->> 'win', '')), 60), '') else r.win end;
  v_addr := case when p ? 'address' then nullif(left(btrim(coalesce(p ->> 'address', '')), 200), '') else r.address end;
  v_note := case when p ? 'note' then nullif(left(btrim(coalesce(p ->> 'note', '')), 300), '') else r.note end;
  v_pay := case when p ? 'pay' then coalesce(nullif(p ->> 'pay', ''), 'direct') else r.pay end;
  v_fee := case when p ? 'fee' then nullif(p ->> 'fee', '')::numeric else r.fee end;
  v_coord := lower(case when p ? 'coord' then nullif(btrim(coalesce(p ->> 'coord', '')), '') else r.coord end);
  if v_day is not null and v_day < today and (v_id is null or v_day is distinct from r.day) then raise exception 'DLV: התאריך כבר עבר'; end if;
  if v_day is not null and v_day > today + 365 then raise exception 'DLV: התאריך רחוק מדי'; end if;

  -- who carries: an id from the list, or a name (and for someone new, a mobile number that is then kept in the list)
  if (p ? 'carrier_id' or v_cn is not null) and v_how is distinct from 'pickup' then
    if nullif(p ->> 'carrier_id', '') is not null then
      select * into c from crm_carriers where id = (p ->> 'carrier_id')::bigint and active;
      if not found then raise exception 'DLV: המוביל לא נמצא ברשימה'; end if;
    elsif v_cn is not null then
      if v_ph <> '' then
        if right(v_ph, 9) !~ '^5[0-9]{8}$' then raise exception 'DLV_PHONE: מספר הטלפון של % לא נראה כמו נייד. לבדוק ולהקליד שוב', v_cn; end if;
        select * into c from crm_carriers where tail9 = right(v_ph, 9);
        if not found then
          insert into crm_carriers (name, tail9, kind, source, "by")
          values (left(v_cn, 60), right(v_ph, 9), case when v_kind = 'install' then 'installer' else 'carrier' end, 'staff', who) returning * into c;
          insert into crm_audit (who, action, detail) values (who, 'carrier_new', jsonb_build_object('id', c.id, 'name', c.name, 'kind', c.kind));
        end if;
      else
        select count(*) into n from crm_carriers x where x.active and x.name ilike '%' || replace(replace(v_cn, '%', ''), '_', '') || '%';
        if n = 0 then raise exception 'DLV_PHONE: % עוד לא ברשימת המובילים והמתקינים. צריך את מספר הנייד שלו, והוא יישמר לפעם הבאה', v_cn; end if;
        if n > 1 then raise exception 'DLV_WHICH: יש כמה שמתאימים ל"%": %. איזה מהם?', v_cn,
          (select string_agg(x.name, ', ' order by x.name) from crm_carriers x where x.active and x.name ilike '%' || replace(replace(v_cn, '%', ''), '_', '') || '%'); end if;
        select * into c from crm_carriers x where x.active and x.name ilike '%' || replace(replace(v_cn, '%', ''), '_', '') || '%';
      end if;
    end if;
    r.carrier_id := c.id;
  end if;
  if v_how = 'pickup' then r.carrier_id := null; v_pay := 'none'; v_fee := null; end if;
  if (v_how = 'carrier' or v_kind = 'install') and r.carrier_id is null then
    raise exception 'DLV_WHO: %', case when v_kind = 'install' then 'מי מתקין? צריך שם, ואם הוא חדש אצלנו גם מספר נייד' else 'מי מוביל? צריך שם, ואם הוא חדש אצלנו גם מספר נייד' end;
  end if;

  -- the address: what was typed, else what the order or the customer card already has
  if v_addr is null and (v_how in ('carrier', 'supplier') or v_kind = 'install') then
    v_addr := coalesce(nullif(btrim(d.deliver ->> 'address'), ''),
      (select nullif(btrim(concat_ws(', ', nullif(btrim(x.address), ''), nullif(btrim(x.city), ''))), '') from crm_customers x where x.tail9 = d.customer_tail9 and x.deleted_at is null limit 1),
      (select nullif(btrim(concat_ws(', ', nullif(btrim(x.address), ''), nullif(btrim(x.city), ''))), '') from priority_customers x where x.tail9 = d.customer_tail9 limit 1),
      (select nullif(btrim(x.address), '') from crm_deliveries x where x.deal_id = d.id and x.address is not null order by x.id desc limit 1));
    if v_addr is null then raise exception 'DLV_ADDR: לאן? חסרה כתובת של הלקוח (רחוב, מספר, עיר)'; end if;
  end if;
  if v_pay not in ('direct', 'us', 'none') then raise exception 'DLV: תשלום לא מוכר'; end if;
  if v_fee is not null and (v_fee < 0 or v_fee > 100000) then raise exception 'DLV: סכום לא תקין'; end if;
  if v_pay = 'us' and coalesce(v_fee, 0) <= 0 then raise exception 'DLV_FEE: כשהכסף על ההובלה או ההתקנה עובר דרכנו צריך סכום, כדי שייצא עליו מסמך'; end if;
  if v_coord is null then v_coord := lower(coalesce((select s.email from crm_staff s where s.active and lower(s.email) = lower(d."by")), who)); end if;
  if not exists (select 1 from crm_staff s where s.active and lower(s.email) = v_coord) then raise exception 'DLV: מי שמתאם צריך להיות מהצוות'; end if;

  -- a new day after the carrier or the customer were told: they have to be told again
  if v_id is not null and v_day is distinct from r.day then r.sent_at := null; r.sent_by := null; r.told_at := null; r.told_by := null; end if;
  if v_id is not null and r.carrier_id is distinct from (select x.carrier_id from crm_deliveries x where x.id = v_id) then r.sent_at := null; r.sent_by := null; end if;
  r.how := v_how; r.day := v_day; r.win := v_win; r.address := v_addr; r.note := v_note; r.pay := v_pay; r.fee := v_fee;
  r.coord := v_coord; r.coord_name := (select s.name from crm_staff s where lower(s.email) = v_coord limit 1);
  r.status := case when v_day is null then 'todo' else 'agreed' end;

  if v_id is null then
    insert into crm_deliveries (deal_id, kind, how, carrier_id, day, win, address, note, pay, fee, coord, coord_name, status, "by")
    values (r.deal_id, v_kind, r.how, r.carrier_id, r.day, r.win, r.address, r.note, r.pay, r.fee, r.coord, r.coord_name, r.status, who)
    returning * into r;
  else
    update crm_deliveries set how = r.how, carrier_id = r.carrier_id, day = r.day, win = r.win, address = r.address, note = r.note, pay = r.pay, fee = r.fee,
      coord = r.coord, coord_name = r.coord_name, status = r.status, sent_at = r.sent_at, sent_by = r.sent_by, told_at = r.told_at, told_by = r.told_by, updated_at = now()
    where id = v_id returning * into r;
  end if;
  if r.carrier_id is not null then update crm_carriers set last_used = now() where id = r.carrier_id; end if;

  -- the order itself keeps saying where the supplier should bring the goods (crm-po reads it)
  if v_kind = 'delivery' then
    update crm_deals set deliver_to = case when r.how = 'supplier' then 'customer' else 'business' end,
      deliver = case when r.how = 'supplier' then coalesce(deliver, '{}'::jsonb) || jsonb_build_object('address', r.address,
        'name', coalesce(nullif(deliver ->> 'name', ''), customer_name), 'phone', coalesce(nullif(deliver ->> 'phone', ''), customer_phone, '0' || customer_tail9)) else deliver end
    where id = d.id and (deliver_to is distinct from case when r.how = 'supplier' then 'customer' else 'business' end or (r.how = 'supplier' and deliver ->> 'address' is distinct from r.address));
    if r.how = 'supplier' and exists (select 1 from crm_po o where o.deal_id = d.id and o.cancelled_at is null and o.received_at is null and coalesce(o.deliver_to, 'business') <> 'customer') then
      warn := warn || 'ההזמנה לספק כבר יצאה עם אספקה לבית העסק. לעדכן את הספק שהסחורה הולכת ישר ללקוח'::text;
    end if;
  end if;
  if d.customer_tail9 is null then warn := warn || 'בהזמנה אין לקוח עם טלפון, אז אי אפשר יהיה להודיע לו בוואטסאפ'::text; end if;
  if v_kind = 'delivery' and coalesce(d.total_sell, 0) - public.crm_deal_paid(d.id) > 1 then
    warn := warn || ('על ההזמנה נשארה יתרה של ₪' || to_char(coalesce(d.total_sell, 0) - public.crm_deal_paid(d.id), 'FM999,999,990') || '. לגבות לפני שהסחורה יוצאת');
  end if;
  insert into crm_audit (who, action, tail9, detail) values (who, case when v_id is null then 'delivery_new' else 'delivery_edit' end, d.customer_tail9,
    jsonb_build_object('id', r.id, 'deal_no', d.deal_no, 'kind', r.kind, 'how', r.how, 'day', r.day, 'carrier_id', r.carrier_id, 'pay', r.pay, 'fee', r.fee));
  return jsonb_build_object('id', r.id, 'deal_id', d.id, 'deal_no', d.deal_no, 'status', r.status, 'day', r.day, 'carrier', (select x.name from crm_carriers x where x.id = r.carrier_id), 'warn', to_jsonb(warn));
end $$;
revoke all on function public.crm_delivery_save(jsonb) from public, anon;
grant execute on function public.crm_delivery_save(jsonb) to authenticated;

-- one step forward: 'sent' (details went to the carrier), 'told' (the customer knows the day), 'done', 'cancelled'
create or replace function public.crm_delivery_step(p_id bigint, p_to text, p_note text default null, p_all boolean default true) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare who text := public.crm_me(); r crm_deliveries; d crm_deals; nm text; due numeric; n int := 0; t text; tid bigint; cn text; ls jsonb;
begin
  if who is null then raise exception 'staff only'; end if;
  select * into r from crm_deliveries where id = p_id for update;
  if not found then raise exception 'DLV: ההובלה לא נמצאה'; end if;
  if r.status in ('done', 'cancelled') then raise exception 'DLV: ההובלה הזאת כבר נסגרה'; end if;
  select * into d from crm_deals where id = r.deal_id;
  nm := coalesce((select s.name from crm_staff s where lower(s.email) = lower(who) limit 1), who);
  cn := (select x.name from crm_carriers x where x.id = r.carrier_id);
  if p_to = 'sent' then
    update crm_deliveries set sent_at = now(), sent_by = who, updated_at = now() where id = p_id;
  elsif p_to = 'told' then
    update crm_deliveries set told_at = now(), told_by = who, updated_at = now() where id = p_id;
  elsif p_to = 'cancelled' then
    update crm_deliveries set status = 'cancelled', cancelled_at = now(), cancelled_by = who, done_note = nullif(left(btrim(coalesce(p_note, '')), 300), ''), updated_at = now() where id = p_id;
  elsif p_to = 'done' then
    update crm_deliveries set status = 'done', done_at = now(), done_by = who, done_note = nullif(left(btrim(coalesce(p_note, '')), 300), ''), updated_at = now() where id = p_id;
    if r.kind = 'delivery' then
      -- everything that was still waiting on the order is now with the customer, unless another delivery of this order is still open
      if p_all and not exists (select 1 from crm_deliveries x where x.deal_id = d.id and x.kind = 'delivery' and x.id <> p_id and x.status in ('todo', 'agreed')) then
        select jsonb_agg(case when l ->> 'delivered_at' is null and l ->> 'cancelled_at' is null
                 then l || jsonb_build_object('delivered_qty', coalesce(nullif(l ->> 'qty', '')::numeric, 0), 'delivered_at', to_char(now() at time zone 'utc', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'))
                 else l end order by o), count(*) filter (where l ->> 'delivered_at' is null and l ->> 'cancelled_at' is null)
        into ls, n from jsonb_array_elements(coalesce(d.lines, '[]'::jsonb)) with ordinality x(l, o);
        if n > 0 then update crm_deals set lines = ls, updated_at = now() where id = d.id; end if;
      end if;
      -- straight from the supplier: the goods never pass our warehouse, so this is the moment they count as arrived
      -- (the supplier's invoice is then expected within a week and is checked against the order as any other)
      if r.how = 'supplier' then
        update crm_po set received_at = now(), receive_state = 'full', updated_at = now(),
          receive_summary = 'נמסר ישר ללקוח ' || to_char(now() at time zone 'Asia/Jerusalem', 'DD/MM') || ', אישר ' || nm || '. לא נכנס למלאי'
        where deal_id = d.id and cancelled_at is null and received_at is null and coalesce(deliver_to, 'business') = 'customer';
      end if;
    end if;
    due := coalesce(d.total_sell, 0) - public.crm_deal_paid(d.id);
    t := case when r.kind = 'install' then 'ההתקנה אצל ' || coalesce(d.customer_name, 'לקוח') || ' בוצעה (הזמנה ' || d.deal_no || coalesce(', ' || cn, '') || ').'
         else 'הסחורה של ' || coalesce(d.customer_name, 'לקוח') || ' נמסרה (הזמנה ' || d.deal_no || ', '
           || case r.how when 'pickup' then 'הלקוח אסף' when 'supplier' then 'ישר מהספק' else 'מוביל ' || coalesce(cn, '') end || ').'
           || case when p_all then ' להוציא חשבונית מס על מה שנמסר.' else ' נמסר חלק: לסמן בהזמנה מה נמסר, ולהוציא חשבונית מס על זה.' end end
      || case when r.pay = 'us' and coalesce(r.fee, 0) > 0 then ' ' || case when r.kind = 'install' then 'דמי ההתקנה' else 'דמי ההובלה' end || ' ₪' || to_char(r.fee, 'FM999,999,990.##') || ' נגבים דרכנו: להוסיף למסמך.' else '' end
      || case when due > 1 then ' נשארה יתרה לגבייה: ₪' || to_char(due, 'FM999,999,990') || '.' else '' end
      || coalesce(' הערה: ' || nullif(left(btrim(coalesce(p_note, '')), 300), ''), '');
    if r.kind = 'delivery' or (r.pay = 'us' and coalesce(r.fee, 0) > 0) then
      insert into crm_tasks (tail9, text, due, "by") values (d.customer_tail9, t, now(), who) returning id into tid;
    end if;
  else
    raise exception 'DLV: צעד לא מוכר';
  end if;
  insert into crm_audit (who, action, tail9, detail) values (who, 'delivery_' || p_to, d.customer_tail9, jsonb_build_object('id', p_id, 'deal_no', d.deal_no, 'lines_marked', n, 'task_id', tid));
  return jsonb_build_object('id', p_id, 'to', p_to, 'deal_no', d.deal_no, 'lines_marked', n, 'task_id', tid, 'due', greatest(coalesce(due, 0), 0));
end $$;
revoke all on function public.crm_delivery_step(bigint, text, text, boolean) from public, anon;
grant execute on function public.crm_delivery_step(bigint, text, text, boolean) to authenticated;

-- the WhatsApp wording. No item codes and no prices of goods: names and quantities only.
create or replace function public.crm_delivery_text(p_id bigint, p_for text) returns text
language plpgsql stable security definer set search_path to 'public' as $$
declare r crm_deliveries; d crm_deals; c crm_carriers; items text; first text; ph text; t text;
begin
  if public.crm_me() is null and session_user <> 'postgres' and coalesce(auth.role(), '') <> 'service_role' then raise exception 'staff only'; end if;
  select * into r from crm_deliveries where id = p_id; if not found then return null; end if;
  select * into d from crm_deals where id = r.deal_id;
  select * into c from crm_carriers where id = r.carrier_id;
  select string_agg('- ' || trim(to_char(x.qty, 'FM999,990.##'), '.') || ' × ' || left(x.descr, 70), E'\n') into items from public.crm_deal_left(d.lines) x;
  ph := coalesce(nullif(btrim(d.customer_phone), ''), '0' || d.customer_tail9);
  if p_for = 'carrier' then
    if c.id is null then return null; end if;
    first := split_part(regexp_replace(c.name, '^(הובלות|מוביל|נהג|מנוף|מתקין|התקנות)\s+', ''), ' ', 1);
    t := 'שלום ' || first || ', כאן זיסו קרמיקה.' || E'\n'
      || case when r.kind = 'install' then 'התקנה' when r.how = 'supplier' then 'אספקה ישר ללקוח' else 'הובלה' end
      || case when r.day is not null then ' ל' || public.crm_il_day(r.day) || coalesce(', ' || r.win, '') else ', מועד עוד לא נקבע' end || E'\n'
      || case when r.kind = 'delivery' and r.how = 'carrier' then 'איסוף: זיסו קרמיקה, טירת כרמל' || E'\n' else '' end
      || 'לקוח: ' || coalesce(d.customer_name, '') || coalesce(', ' || ph, '') || E'\n'
      || 'כתובת: ' || coalesce(r.address, '') || E'\n'
      || case when items is not null then case when r.kind = 'install' then 'מה מתקינים:' else 'מה מובילים:' end || E'\n' || items || E'\n' else '' end
      || coalesce('הערה: ' || r.note || E'\n', '')
      || case r.pay when 'direct' then 'התשלום ' || case when r.kind = 'install' then 'על ההתקנה' else 'על ההובלה' end || coalesce(' (₪' || to_char(nullif(r.fee, 0), 'FM999,999,990.##') || ')', '') || ': ישירות מהלקוח.'
                    when 'us' then 'התשלום ' || case when r.kind = 'install' then 'על ההתקנה' else 'על ההובלה' end || ' (₪' || to_char(r.fee, 'FM999,999,990.##') || '): דרכנו, לא לגבות מהלקוח.' else '' end
      || E'\n' || 'אפשר לאשר כאן שקיבלת?';
    return t;
  end if;
  first := split_part(btrim(coalesce(d.customer_name, '')), ' ', 1);
  t := 'שלום' || case when first <> '' then ' ' || first else '' end || ', כאן זיסו קרמיקה.' || E'\n';
  if r.kind = 'install' then
    t := t || 'ההתקנה נקבעה ל' || coalesce(public.crm_il_day(r.day), 'מועד שנתאם איתך') || coalesce(', ' || r.win, '') || '.' || E'\n'
      || coalesce('המתקין: ' || c.name || '.' || E'\n', '');
  elsif r.how = 'pickup' then
    t := t || case when r.day is not null then 'ההזמנה שלך תחכה לאיסוף ב' || public.crm_il_day(r.day) || coalesce(', ' || r.win, '') || '.' else 'ההזמנה שלך מוכנה לאיסוף.' end || E'\n'
      || 'אוספים מאולם התצוגה בטירת כרמל. ימים א׳ עד ה׳ 08:00 עד 18:00, יום ו׳ 08:00 עד 13:30.' || E'\n';
  else
    t := t || 'ההובלה של ההזמנה שלך נקבעה ל' || coalesce(public.crm_il_day(r.day), 'מועד שנתאם איתך') || coalesce(', ' || r.win, '') || '.' || E'\n'
      || 'כתובת: ' || coalesce(r.address, '') || E'\n'
      || case when r.how = 'carrier' and c.id is not null then 'המוביל: ' || c.name || '.' || E'\n' else '' end;
  end if;
  t := t || case when r.pay = 'direct' and coalesce(r.fee, 0) > 0 then 'התשלום ' || case when r.kind = 'install' then 'על ההתקנה' else 'על ההובלה' end || ', ₪' || to_char(r.fee, 'FM999,999,990.##') || ', ישירות ' || case when r.kind = 'install' then 'למתקין' else 'למוביל' end || '.' || E'\n' else '' end
    || case when r.how = 'pickup' and r.day is null then 'לפני שמגיעים אפשר לכתוב לנו כאן.' else 'אם המועד לא מתאים, אפשר לענות כאן ונתאם מחדש.' end;
  return t;
end $$;
revoke all on function public.crm_delivery_text(bigint, text) from public, anon;
grant execute on function public.crm_delivery_text(bigint, text) to authenticated;

-- everything the page needs in one call
create or replace function public.crm_delivery_board(p_deal bigint default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare today date := (now() at time zone 'Asia/Jerusalem')::date; res jsonb;
begin
  if public.crm_me() is null and session_user <> 'postgres' and coalesce(auth.role(), '') <> 'service_role' then raise exception 'staff only'; end if;
  select jsonb_build_object(
    'today', today,
    'rows', coalesce((select jsonb_agg(to_jsonb(q) order by (q.status = 'done'), q.day nulls last, q.id) from (
      select r.id, r.kind, r.how, r.status, r.day, r.win, r.address, r.note, r.pay, r.fee, r.coord, r.coord_name, r.sent_at, r.told_at, r.done_at, r.carrier_id,
             c.name carrier, c.tail9 carrier_tail9, d.id deal_id, d.deal_no, d.customer_name, d.customer_tail9, d.total_sell total,
             greatest(coalesce(d.total_sell, 0) - public.crm_deal_paid(d.id), 0) due,
             (r.status = 'agreed' and r.day < today) late,
             (select coalesce(jsonb_agg(jsonb_build_object('d', left(x.descr, 70), 'q', x.qty)), '[]'::jsonb) from public.crm_deal_left(d.lines) x) items,
             not exists (select 1 from public.crm_deal_left(d.lines) x left join crm_po o on o.id = x.po_id
                         where not x.stock and (x.po_id is null or o.received_at is null or coalesce(o.receive_state, '') <> 'full')) ready
      from crm_deliveries r join crm_deals d on d.id = r.deal_id left join crm_carriers c on c.id = r.carrier_id
      where (p_deal is null or r.deal_id = p_deal) and (r.status in ('todo', 'agreed') or (r.status = 'done' and r.done_at > now() - interval '7 days'))) q), '[]'::jsonb),
    -- orders where nobody decided yet how the goods reach the customer
    'missing', coalesce((select jsonb_agg(jsonb_build_object('deal_id', d.id, 'deal_no', d.deal_no, 'customer_name', d.customer_name, 'by_name', d.by_name, 'created_at', d.created_at,
        'items', (select count(*) from public.crm_deal_left(d.lines))) order by d.created_at)
      from crm_deals d
      where (p_deal is null or d.id = p_deal) and d.status not in ('closed', 'cancelled')
        and (p_deal is not null or d.created_at >= timestamptz '2026-11-29 22:00:00+00')
        and exists (select 1 from public.crm_deal_left(d.lines))
        and not exists (select 1 from crm_deliveries r where r.deal_id = d.id and r.kind = 'delivery' and r.status <> 'cancelled')), '[]'::jsonb),
    'carriers', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'name', c.name, 'kind', c.kind) order by c.last_used desc nulls last, c.name) from crm_carriers c where c.active), '[]'::jsonb),
    'staff', coalesce((select jsonb_agg(jsonb_build_object('email', lower(s.email), 'name', s.name) order by s.name) from crm_staff s where s.active), '[]'::jsonb),
    'deal', case when p_deal is null then null else (select jsonb_build_object('id', d.id, 'deal_no', d.deal_no, 'customer_name', d.customer_name, 'status', d.status,
        'address', coalesce(nullif(btrim(d.deliver ->> 'address'), ''),
          (select nullif(btrim(concat_ws(', ', nullif(btrim(x.address), ''), nullif(btrim(x.city), ''))), '') from crm_customers x where x.tail9 = d.customer_tail9 and x.deleted_at is null limit 1),
          (select nullif(btrim(concat_ws(', ', nullif(btrim(x.address), ''), nullif(btrim(x.city), ''))), '') from priority_customers x where x.tail9 = d.customer_tail9 limit 1)))
      from crm_deals d where d.id = p_deal) end) into res;
  return res;
end $$;
revoke all on function public.crm_delivery_board(bigint) from public, anon;
grant execute on function public.crm_delivery_board(bigint) to authenticated;

-- the loops: a delivery is never forgotten, and nobody is alerted while things are on time
create or replace function public.crm_delivery_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  with t as (select (now() at time zone 'Asia/Jerusalem')::date today),
  r as (
    select r.*, d.deal_no, d.customer_name, d.customer_tail9, d.lines, c.name carrier,
           (r.day::timestamp at time zone 'Asia/Jerusalem') day_ts
    from crm_deliveries r join crm_deals d on d.id = r.deal_id left join crm_carriers c on c.id = r.carrier_id
    where r.status in ('todo', 'agreed') and d.status <> 'cancelled')
  select * from (
    -- an order with goods still to deliver and nothing decided
    select 'dlv_none'::text, 'הזמנה ← הובלה', 'dlvnone:' || d.id, d.deal_no || ' · ' || coalesce(d.customer_name, 'לקוח') || ': לא נקבע איך הסחורה מגיעה ללקוח', null::numeric,
           coalesce(d.by_name, 'משרד'), d.created_at, d.created_at + interval '24 hours', d.created_at + interval '24 hours' < now(), d.customer_tail9, 'delivery'
    from crm_deals d
    where d.status not in ('closed', 'cancelled') and d.created_at >= timestamptz '2026-11-29 22:00:00+00'
      and exists (select 1 from public.crm_deal_left(d.lines))
      and not exists (select 1 from crm_deliveries x where x.deal_id = d.id and x.kind = 'delivery' and x.status <> 'cancelled')
    union all
    -- the goods are here and no day was agreed with the customer
    select 'dlv_coord', 'סחורה מוכנה ← תיאום', 'dlvcoord:' || r.id,
           r.deal_no || ' · ' || coalesce(r.customer_name, 'לקוח') || ': הסחורה מוכנה, ' || case when r.kind = 'install' then 'לא נקבע מועד התקנה' when r.how = 'pickup' then 'הלקוח עוד לא יודע לבוא לאסוף' else 'לא תואם מועד הובלה' end,
           null, coalesce(r.coord_name, 'משרד'), g.at, g.at + interval '48 hours', g.at + interval '48 hours' < now(), r.customer_tail9, 'delivery'
    from r cross join lateral (
      select greatest(r.at, coalesce((select max(o.received_at) from public.crm_deal_left(r.lines) x join crm_po o on o.id = x.po_id), r.at)) at) g
    where r.status = 'todo' and r.told_at is null
      and not exists (select 1 from public.crm_deal_left(r.lines) x left join crm_po o on o.id = x.po_id
                      where not x.stock and (x.po_id is null or o.received_at is null or coalesce(o.receive_state, '') <> 'full'))
    union all
    -- a day is agreed and the carrier / installer did not get the details: by noon of the day before
    select 'dlv_send', 'הובלה ← פרטים למוביל', 'dlvsend:' || r.id || ':' || r.day,
           r.deal_no || ' · ' || coalesce(r.customer_name, 'לקוח') || ': ' || coalesce(r.carrier, 'המוביל') || ' עוד לא קיבל את הפרטים ל' || public.crm_il_day(r.day),
           null, coalesce(r.coord_name, 'משרד'), r.updated_at, r.day_ts - interval '12 hours', r.day_ts - interval '12 hours' < now(), r.customer_tail9, 'delivery'
    from r where r.status = 'agreed' and r.carrier_id is not null and r.sent_at is null and r.day >= (select today from t)
    union all
    -- the customer was not told the day: by noon of the day before
    select 'dlv_tell', 'הובלה ← הודעה ללקוח', 'dlvtell:' || r.id || ':' || r.day,
           r.deal_no || ' · ' || coalesce(r.customer_name, 'לקוח') || ': הלקוח עוד לא קיבל הודעה על ' || case when r.kind = 'install' then 'ההתקנה' when r.how = 'pickup' then 'האיסוף' else 'ההובלה' end || ' ב' || public.crm_il_day(r.day),
           null, coalesce(r.coord_name, 'משרד'), r.updated_at, r.day_ts - interval '12 hours', r.day_ts - interval '12 hours' < now(), r.customer_tail9, 'delivery'
    from r where r.status = 'agreed' and r.told_at is null and r.day >= (select today from t)
    union all
    -- the day passed and nobody marked it delivered
    select 'dlv_late', 'הובלה ← נמסר', 'dlvlate:' || r.id || ':' || r.day,
           r.deal_no || ' · ' || coalesce(r.customer_name, 'לקוח') || ': ' || case when r.kind = 'install' then 'ההתקנה' when r.how = 'pickup' then 'האיסוף' else 'ההובלה' end
             || ' נקבעה ל' || public.crm_il_day(r.day) || ' ולא סומנה. נמסר, או נדחה?',
           null, coalesce(r.coord_name, 'משרד'), r.day_ts, r.day_ts + interval '1 day', true, r.customer_tail9, 'delivery'
    from r where r.status = 'agreed' and r.day < (select today from t)
  ) x
  where public.crm_me() is not null or session_user = 'postgres' or coalesce(auth.role(), '') = 'service_role'
$$;
revoke all on function public.crm_delivery_loops() from public, anon;
grant execute on function public.crm_delivery_loops() to authenticated;

-- join the open loops (crm_loops.sql carries the same line)
do $$
declare src text := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
begin
  if position('crm_delivery_loops' in src) = 0 then
    execute replace(src, 'union all select c.* from public.crm_cross_checks() c',
      'union all select v.* from public.crm_delivery_loops() v' || E'\n    ' || 'union all select c.* from public.crm_cross_checks() c');
  end if;
end $$;
