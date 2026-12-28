-- One place that performs what the staff approved in a chat: the CRM chat (src/crm/index.html askDo) and the staff's own
-- Claude (crm-ai/mcp). Aviv 22.12.2026: "אני רוצה לנהל את כל העסק מהקלוד של העובדים. שהם יוכלו לעשות הזמנות שלמות, הצעות
-- מחיר. הכל הכל משם". Runs as the signed-in person (security invoker): the same row rules as the screens, nothing more.
-- Nothing here sends anything, cancels anything or touches a setting.
--   edit   change an existing order: add, change or remove lines, notes. A line that the caller saw differently is refused.
--   link   the customer's personal page of an order, or its quote page, with the message that carries it
--   ordered  the supplier orders that just went out, written on the order's lines
--   visit  a showroom visit: new, or another time for the one that is already set
--   cust   details on the customer's card
--   mark   the customer was answered (done / undone), or the stage of the lead
create or replace function public.crm_staff_do(p_kind text, p jsonb) returns jsonb
language plpgsql set search_path to 'public' as $function$
declare
  v_me text := public.crm_me(); d public.crm_deals; v_lines jsonb; o jsonb; l jsonb; i int; k int; n int := 0;
  v_qty numeric; v_sell numeric; v_t9 text := nullif(p ->> 'tail9', ''); v_tok text; v_quote boolean; v_first text; v_at timestamptz; v_id bigint; v_old numeric; v_name text; s jsonb;
begin
  if v_me is null then raise exception 'not staff'; end if;
  if v_t9 is not null and v_t9 !~ '^[0-9]{9}$' then raise exception 'DO: מספר הטלפון לא תקין'; end if;

  if p_kind in ('edit', 'link', 'ordered') then
    select * into d from public.crm_deals where id = (p ->> 'deal_id')::bigint for update;
    if d.id is null then raise exception 'DO: ההזמנה לא נמצאה'; end if;
    if d.status = 'cancelled' then raise exception 'DO: הזמנה % בוטלה', d.deal_no; end if;
    v_lines := coalesce(d.lines, '[]'::jsonb);
  end if;

  if p_kind = 'edit' then
    if d.status = 'closed' then raise exception 'DO: הזמנה % כבר סגורה', d.deal_no; end if;
    v_old := coalesce(d.total_sell, 0);
    for o in select x from jsonb_array_elements(coalesce(p -> 'ops', '[]'::jsonb)) x loop
      if o ->> 'op' = 'add' then
        l := (o -> 'line') - 'learn';
        if not (coalesce((l ->> 'qty')::numeric, 0) > 0) or coalesce((l ->> 'sell')::numeric, -1) < 0 or coalesce(l ->> 'lid', '') = '' then raise exception 'DO: שורה חדשה לא שלמה'; end if;
        -- the same card twice, or a line that is already there: added once
        if exists (select 1 from jsonb_array_elements(v_lines) e where e ->> 'lid' = l ->> 'lid') then continue; end if;
        v_lines := v_lines || jsonb_build_array(l); n := n + 1;
        continue;
      end if;
      k := null;
      for i in 0 .. jsonb_array_length(v_lines) - 1 loop if v_lines -> i ->> 'lid' = o ->> 'lid' then k := i; exit; end if; end loop;
      if k is null then raise exception 'DO: אחת השורות כבר לא בהזמנה. לבקש שוב'; end if;
      l := v_lines -> k; v_name := left(coalesce(l ->> 'desc', 'השורה'), 50);
      if o ? 'was' and ((l ->> 'qty')::numeric is distinct from (o -> 'was' ->> 'qty')::numeric or (l ->> 'sell')::numeric is distinct from (o -> 'was' ->> 'sell')::numeric) then
        raise exception 'DO: "%" השתנה בינתיים במסך אחר. לבקש שוב', v_name; end if;
      if l ? 'so' and (o ->> 'op' = 'remove' or o ? 'qty' or o ? 'sell') then raise exception 'DO: "%" מגיע מהזמנה % בפריוריטי, ושם משנים אותו', v_name, l ->> 'so'; end if;
      if o ->> 'op' = 'remove' then
        if coalesce(l ->> 'po_no', '') <> '' then raise exception 'DO: "%" כבר הוזמן מהספק (%). קודם מבטלים את ההזמנה לספק', v_name, l ->> 'po_no'; end if;
        if l ->> 'delivered_at' is not null or coalesce(nullif(l ->> 'delivered_qty', '')::numeric, 0) > 0 then raise exception 'DO: "%" כבר נמסר ללקוח. סחורה שחוזרת רושמים כהחזרה', v_name; end if;
        v_lines := v_lines - k; n := n + 1;
      elsif o ->> 'op' = 'set' then
        if o ? 'qty' then
          v_qty := (o ->> 'qty')::numeric;
          if not (v_qty > 0 and v_qty <= 10000) then raise exception 'DO: כמות לא תקינה'; end if;
          if coalesce(l ->> 'po_no', '') <> '' then raise exception 'DO: "%" כבר הוזמן מהספק (%), אז הכמות לא משתנה כאן', v_name, l ->> 'po_no'; end if;
          if l ->> 'delivered_at' is not null or v_qty < coalesce(nullif(l ->> 'delivered_qty', '')::numeric, 0) then raise exception 'DO: מ"%" כבר נמסר ללקוח יותר מזה', v_name; end if;
          l := jsonb_set(l, '{qty}', to_jsonb(v_qty));
        end if;
        if o ? 'sell' then
          v_sell := (o ->> 'sell')::numeric;
          if not (v_sell >= 0 and v_sell < 1000000) then raise exception 'DO: מחיר לא תקין'; end if;
          l := jsonb_set(l, '{sell}', to_jsonb(v_sell));
        end if;
        if o ? 'stock' then
          if coalesce(l ->> 'po_no', '') <> '' then raise exception 'DO: "%" כבר הוזמן מהספק (%)', v_name, l ->> 'po_no'; end if;
          l := jsonb_set(l, '{stock}', to_jsonb((o ->> 'stock')::boolean));
        end if;
        if o ? 'note' then l := jsonb_set(l, '{note}', to_jsonb(left(o ->> 'note', 300))); end if;
        if o ? 'eta' then l := jsonb_set(l, '{eta}', to_jsonb((o ->> 'eta')::date::text)); end if;
        v_lines := jsonb_set(v_lines, array[k::text], l); n := n + 1;
      else raise exception 'DO: שינוי לא מוכר';
      end if;
    end loop;
    if n = 0 and not (p ? 'public_note') and not (p ? 'internal_add') then raise exception 'DO: אין מה לשנות'; end if;
    update public.crm_deals set lines = v_lines,
        total_cost = (select round(coalesce(sum(coalesce((e ->> 'cost')::numeric, 0) * coalesce((e ->> 'qty')::numeric, 0)), 0), 2) from jsonb_array_elements(v_lines) e),
        total_sell = (select round(coalesce(sum(coalesce((e ->> 'sell')::numeric, 0) * coalesce((e ->> 'qty')::numeric, 0)), 0), 2) from jsonb_array_elements(v_lines) e),
        public_note = case when p ? 'public_note' then nullif(btrim(left(p ->> 'public_note', 1000)), '') else public_note end,
        internal_note = case when p ? 'internal_add' then left(concat_ws(E'\n', nullif(internal_note, ''), nullif(btrim(p ->> 'internal_add'), '')), 4000) else internal_note end,
        updated_at = clock_timestamp()
      where id = d.id returning * into d;
    perform public.crm_log('bot_order_edit', d.customer_tail9, jsonb_build_object('deal_no', d.deal_no, 'changes', n, 'was', v_old, 'total', d.total_sell));
    return jsonb_build_object('ok', true, 'deal_id', d.id, 'deal_no', d.deal_no, 'total', d.total_sell, 'was', v_old, 'shared', d.share_token is not null);

  elsif p_kind = 'link' then
    v_quote := coalesce(p ->> 'what', '') = 'quote';
    if d.customer_tail9 is null then raise exception 'DO: בהזמנה % אין לקוח עם טלפון', d.deal_no; end if;
    if v_t9 is distinct from d.customer_tail9 then raise exception 'DO: הלקוח בהזמנה השתנה. לבקש שוב'; end if;
    if v_quote and jsonb_array_length(v_lines) = 0 then raise exception 'DO: אין מוצרים בהצעה'; end if;
    v_tok := coalesce(d.share_token, translate(encode(extensions.gen_random_bytes(18), 'base64'), '+/', '-_'));
    update public.crm_deals set share_token = v_tok, shared_at = case when share_token is null then now() else shared_at end, shared_by = case when share_token is null then v_me else shared_by end,
        quote_at = case when v_quote then now() else quote_at end, quote_by = case when v_quote then v_me else quote_by end
      where id = d.id;
    if v_quote then perform public.crm_mark(d.customer_tail9, 'quote'); end if;
    v_first := split_part(btrim(coalesce(d.customer_name, '')), ' ', 1);
    perform public.crm_log(case when v_quote then 'bot_quote_link' else 'bot_share_order' end, d.customer_tail9, jsonb_build_object('deal_no', d.deal_no));
    v_name := 'https://www.zisoceramics.com/my/' || case when v_quote then 'quote.html' else '' end || '#' || v_tok;
    return jsonb_build_object('ok', true, 'deal_no', d.deal_no, 'tail9', d.customer_tail9, 'url', v_name, 'text',
      'שלום' || case when v_first <> '' then ' ' || v_first else '' end || ', כאן זיסו קרמיקה. ' ||
      case when v_quote then 'הצעת המחיר שלך מוכנה, עם הדמיה של החדר: ' || v_name || E'\nבכניסה מקלידים את 4 הספרות האחרונות של הטלפון.'
           else 'זה הדף האישי של ההזמנה שלך: מצב כל מוצר, מועדים, תשלומים ומסמכים, מתעדכן חי. בכניסה מקלידים את 4 הספרות האחרונות של הטלפון.' || E'\n' || v_name end);

  elsif p_kind = 'ordered' then
    for o in select x from jsonb_array_elements(coalesce(p -> 'marks', '[]'::jsonb)) x loop
      for i in 0 .. jsonb_array_length(v_lines) - 1 loop
        if v_lines -> i ->> 'lid' = o ->> 'lid' and coalesce(v_lines -> i ->> 'po_no', '') = '' then
          v_lines := jsonb_set(v_lines, array[i::text], (v_lines -> i) || jsonb_build_object('po_id', (o ->> 'po_id')::bigint, 'po_no', o ->> 'po_no')); n := n + 1;
        end if;
      end loop;
    end loop;
    if n > 0 then update public.crm_deals set lines = v_lines, status = 'ordered', updated_at = clock_timestamp() where id = d.id; end if;
    return jsonb_build_object('ok', true, 'n', n, 'deal_no', d.deal_no);

  elsif p_kind = 'visit' then
    v_at := (p ->> 'at')::timestamptz;
    if v_t9 is null then raise exception 'DO: חסר טלפון של הלקוח'; end if;
    if v_at is null or v_at < now() or v_at > now() + interval '1 year' then raise exception 'DO: המועד לא תקין או כבר עבר'; end if;
    -- one open visit per customer, as on the card: a new time moves the one that is set
    select id into v_id from public.crm_visits where tail9 = v_t9 and cancelled_at is null and at > now() - interval '2 hours' order by at limit 1;
    if v_id is null then
      insert into public.crm_visits (tail9, phone, name, at, note, source, by) values (v_t9, '0' || v_t9, nullif(p ->> 'name', ''), v_at, nullif(left(p ->> 'note', 300), ''), 'manual', v_me) returning id into v_id;
    else
      update public.crm_visits set at = v_at, reminded_at = null, source = 'manual', by = v_me, note = coalesce(nullif(left(p ->> 'note', 300), ''), note) where id = v_id;
      n := 1;
    end if;
    perform public.crm_log('bot_visit', v_t9, jsonb_build_object('id', v_id, 'moved', n = 1));
    return jsonb_build_object('ok', true, 'id', v_id, 'moved', n = 1);

  elsif p_kind = 'cust' then
    if v_t9 is null then raise exception 'DO: חסר טלפון של הלקוח'; end if;
    s := coalesce(p -> 'set', '{}'::jsonb);
    insert into public.crm_customers (tail9, name, priority_cust_no, created_by, updated_by) values (v_t9, nullif(p ->> 'name', ''), nullif(p ->> 'cust_no', ''), v_me, v_me) on conflict (tail9) do nothing;
    update public.crm_customers set
        name = case when s ? 'name' then nullif(left(s ->> 'name', 80), '') else name end,
        city = case when s ? 'city' then nullif(left(s ->> 'city', 60), '') else city end,
        address = case when s ? 'address' then nullif(left(s ->> 'address', 200), '') else address end,
        email = case when s ? 'email' then nullif(left(s ->> 'email', 120), '') else email end,
        contact_name = case when s ? 'contact_name' then nullif(left(s ->> 'contact_name', 80), '') else contact_name end,
        source = case when s ? 'source' then nullif(left(s ->> 'source', 60), '') else source end,
        updated_by = v_me, updated_at = now()
      where tail9 = v_t9 and deleted_at is null;
    if not found then raise exception 'DO: כרטיס הלקוח לא זמין לעדכון'; end if;
    if s ? 'kind' then perform public.crm_mark(v_t9, 'kind', s ->> 'kind'); end if;
    perform public.crm_log('bot_cust_edit', v_t9, jsonb_build_object('fields', (select jsonb_agg(x) from jsonb_object_keys(s) x)));
    return jsonb_build_object('ok', true);

  elsif p_kind = 'mark' then
    if v_t9 is null then raise exception 'DO: חסר טלפון של הלקוח'; end if;
    if p ->> 'what' in ('done', 'undone') then perform public.crm_mark(v_t9, p ->> 'what');
    -- a won lead comes from the order itself, so it is not said by hand here
    elsif p ->> 'what' = 'stage' and p ->> 'value' in ('answered', 'meeting_booked', 'meeting_held', 'visited', 'quoted', 'lost') then
      perform public.crm_mark(v_t9, 'stage', p ->> 'value', case when p ->> 'value' = 'lost' then jsonb_build_object('reason', left(coalesce(p ->> 'reason', ''), 200)) else '{}'::jsonb end);
    else raise exception 'DO: סימון לא מוכר';
    end if;
    return jsonb_build_object('ok', true);
  end if;
  raise exception 'DO: פעולה לא מוכרת';
end $function$;
revoke all on function public.crm_staff_do(text, jsonb) from public, anon;
grant execute on function public.crm_staff_do(text, jsonb) to authenticated;

-- A quote is not a sale yet. Quotes will now be made from every staff member's Claude, so two places that treated them as
-- orders are told the difference: the team notice says "הצעת מחיר", and nobody is chased about a delivery for a quote that
-- has no payment and nothing ordered. The two functions are changed in place, each at exactly one known spot.
do $patch$
declare f text; g text;
begin
  select pg_get_functiondef('public.crm_staff_deal_notice()'::regprocedure) into f;
  if position('new.quote_at' in f) = 0 then
    g := replace(f, $a$l := 'הזמנה ' || coalesce(new.deal_no, '')$a$, $b$l := case when new.quote_at is not null then 'הצעת מחיר ' else 'הזמנה ' end || coalesce(new.deal_no, '')$b$);
    if g = f then raise exception 'crm_staff_deal_notice: the expected text was not found'; end if;
    execute g;
  end if;
  select pg_get_functiondef('public.crm_delivery_loops()'::regprocedure) into f;
  if position('d.quote_at' in f) = 0 then
    g := replace(f, $a$where d.status not in ('closed', 'cancelled') and d.created_at >= timestamptz '2026-11-29 22:00:00+00'$a$,
      $b$where d.status not in ('closed', 'cancelled') and d.created_at >= timestamptz '2026-11-29 22:00:00+00'
      and not (d.quote_at is not null and d.status = 'open' and not exists (select 1 from public.crm_takings q where q.deal_id = d.id and q.cancelled_at is null and (q.method <> 'card_link' or q.paid_at is not null)))$b$);
    if g = f then raise exception 'crm_delivery_loops: the expected text was not found'; end if;
    execute g;
  end if;
end $patch$;
