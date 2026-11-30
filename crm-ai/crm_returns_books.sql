-- Fields the books thread needs to post returns (30.11.2026). Migration crm_returns_books. Additive only.
--   doc_total / doc_net / doc_vat: the credit note's own amounts, typed or confirmed by staff at the doc step (net/vat split
--   at 18% when only the total is given). doc_src: 'priority' (typed number) or 'till' (closed with a card refund in the till).
--   inv_no: the invoice the credit note reverses, when known. fee_kept: a fee kept from the customer, its own amount.
--   Supplier credit: sup_doc_no / sup_doc_at / sup_amount from the supplier's own credit note; sup_id / sup_name from the
--   order's supplier order when there is one. sup_at without sup_doc_no is only an expectation.
-- Rows are never deleted; a cancelled return keeps cancelled_at.
alter table public.crm_returns
  add column if not exists inv_no text,
  add column if not exists doc_total numeric,
  add column if not exists doc_net numeric,
  add column if not exists doc_vat numeric,
  add column if not exists doc_src text,
  add column if not exists fee_kept numeric,
  add column if not exists sup_id uuid,
  add column if not exists sup_name text,
  add column if not exists sup_doc_no text,
  add column if not exists sup_doc_at date,
  add column if not exists sup_amount numeric;

do $mig$
declare src text := pg_get_functiondef('public.crm_return_step(bigint, text, jsonb)'::regprocedure);
  a1 text := $a$    update crm_returns set doc_no = left(ref, 40), doc_at = now(), doc_by = nm where id = p_id;$a$;
  b1 text := $b$    tot := round(coalesce(nullif(p ->> 'total', '')::numeric, greatest(r.goods_total, r.amount)), 2);
    if tot is null or tot < 0 then raise exception 'RET: סכום חשבונית הזיכוי לא תקין'; end if;
    vat := coalesce(nullif(p ->> 'vat', '')::numeric, round(tot - tot / 1.18, 2));
    update crm_returns set doc_no = left(ref, 40), doc_at = now(), doc_by = nm, doc_src = 'priority',
      doc_total = tot, doc_vat = vat, doc_net = tot - vat,
      inv_no = coalesce(left(nullif(btrim(p ->> 'inv_no'), ''), 40), inv_no),
      fee_kept = coalesce(nullif(p ->> 'fee', '')::numeric, fee_kept) where id = p_id;$b$;
  a2 text := $a$    update crm_returns set sup_at = now(), sup_by = nm, sup_ref = ref where id = p_id;$a$;
  b2 text := $b$    select o.supplier_id, o.supplier_name into sid, snm from crm_po o where o.deal_id = r.deal_id and o.cancelled_at is null order by o.created_at desc limit 1;
    update crm_returns set sup_at = now(), sup_by = nm, sup_ref = ref,
      sup_doc_no = left(ref, 40), sup_doc_at = case when ref is not null then coalesce(nullif(p ->> 'doc_at', '')::date, (now() at time zone 'Asia/Jerusalem')::date) end,
      sup_amount = case when ref is not null then nullif(p ->> 'amount', '')::numeric end,
      sup_id = coalesce(sid, sup_id), sup_name = coalesce(snm, sup_name) where id = p_id;$b$;
  a3 text := $a$moved int := 0;$a$;
  b3 text := $b$moved int := 0; tot numeric; vat numeric; sid uuid; snm text;$b$;
begin
  if position(b3 in src) > 0 then return; end if;
  if (length(src) - length(replace(src, a1, ''))) / length(a1) <> 1 or (length(src) - length(replace(src, a2, ''))) / length(a2) <> 1
     or (length(src) - length(replace(src, a3, ''))) / length(a3) <> 1 then raise exception 'crm_return_step changed, migration needs a look'; end if;
  execute replace(replace(replace(src, a1, b1), a2, b2), a3, b3);
end $mig$;

do $mig$
declare src text := pg_get_functiondef('public.crm_returns_sync()'::regprocedure);
  a text := $a$doc_no = 'נסגר בקופה, החזר ' || r.fid where id = r.id;$a$;
  b text := $b$doc_no = 'נסגר בקופה, החזר ' || r.fid, doc_src = 'till', doc_total = r.famt, doc_vat = round(r.famt - r.famt / 1.18, 2), doc_net = r.famt - round(r.famt - r.famt / 1.18, 2) where id = r.id;$b$;
  a2 text := $a$x.resolved_at, x.resolved_by, x.id as fid from$a$;
  b2 text := $b$x.resolved_at, x.resolved_by, x.id as fid, x.amount as famt from$b$;
begin
  if position('doc_src' in src) > 0 then return; end if;
  if position(a in src) = 0 or position(a2 in src) = 0 then raise exception 'crm_returns_sync changed, migration needs a look'; end if;
  execute replace(replace(src, a, b), a2, b2);
end $mig$;
