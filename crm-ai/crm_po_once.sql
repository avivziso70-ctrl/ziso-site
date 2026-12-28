-- One order to a supplier goes out once (24.12.2026, found by a code review; no real case is known).
-- Before: when the answer to "send" was lost, the chat card said "not sent" and offered to try again, and the second press
-- opened and sent a second order. Now the database refuses the second one, whoever asks and from whichever screen:
--   * send_key: the sender's own mark for one press (a card in the chat, the staff's Claude, the supplier cart). The same mark
--     is one order for ever; crm-po answers a repeat with the order that already exists.
--   * deal_lines: the lines of the customer's order this supplier order is for ([{lid, qty}]). In the same transaction as the
--     new order, with the customer's order locked: every line must still be there with the same quantity and not already
--     ordered, and the order number is written on it. So an order never exists without its number on the customer's order.
-- A refusal is a P0409 error with a code crm-po turns into words. Rows without deal_lines (old pages, orders recorded as told,
-- the online store) behave as before. Safe to run again. Nothing here sends anything.

alter table public.crm_po add column if not exists send_key text;
alter table public.crm_po add column if not exists deal_lines jsonb;
create unique index if not exists crm_po_send_key_uq on public.crm_po (send_key) where send_key is not null;
create index if not exists crm_po_deal_idx on public.crm_po (deal_id) where deal_id is not null;

create or replace function public.crm_po_deal_link() returns trigger
language plpgsql security definer set search_path to 'public' as $function$
declare d crm_deals; v_lines jsonb; w jsonb; i int; k int; v_other bigint;
begin
  select * into d from crm_deals where id = new.deal_id for update;
  if d.id is null then raise exception 'PO_NODEAL' using errcode = 'P0409'; end if;
  v_lines := case when jsonb_typeof(d.lines) = 'array' then d.lines else '[]'::jsonb end;
  -- already ordered comes first: a repeat of a send that went through must find its order, whatever changed since
  select p.id into v_other from crm_po p
   where p.id <> new.id and p.status <> 'cancelled'
     and (exists (select 1 from jsonb_array_elements(new.deal_lines) x, jsonb_array_elements(p.deal_lines) y
                   where p.deal_id = new.deal_id and x ->> 'lid' = y ->> 'lid')
          or exists (select 1 from jsonb_array_elements(new.deal_lines) x, jsonb_array_elements(v_lines) l
                      where x ->> 'lid' = l ->> 'lid' and (l ->> 'po_id' = p.id::text or l ->> 'po_no' = p.po_no)))
   order by p.id desc limit 1;
  if v_other is not null then raise exception 'PO_DUP:%', v_other using errcode = 'P0409'; end if;
  if d.status = 'cancelled' then raise exception 'PO_DEAL_CANCELLED' using errcode = 'P0409'; end if;
  for w in select x from jsonb_array_elements(new.deal_lines) x loop
    k := null;
    for i in 0 .. jsonb_array_length(v_lines) - 1 loop if v_lines -> i ->> 'lid' = w ->> 'lid' then k := i; exit; end if; end loop;
    if k is null then raise exception 'PO_GONE' using errcode = 'P0409'; end if;
    if (v_lines -> k ->> 'qty')::numeric is distinct from (w ->> 'qty')::numeric then
      raise exception 'PO_QTY:%', left(coalesce(v_lines -> k ->> 'desc', 'שורה'), 50) using errcode = 'P0409'; end if;
    v_lines := jsonb_set(v_lines, array[k::text], (v_lines -> k) || jsonb_build_object('po_id', new.id, 'po_no', new.po_no));
  end loop;
  update crm_deals set lines = v_lines, status = case when status in ('closed', 'cancelled') then status else 'ordered' end, updated_at = clock_timestamp() where id = d.id;
  return null;
end $function$;
revoke all on function public.crm_po_deal_link() from public, anon, authenticated;

create or replace trigger crm_po_deal_link after insert on public.crm_po for each row
  when (new.deal_id is not null and jsonb_typeof(new.deal_lines) = 'array' and new.status <> 'cancelled')
  execute function public.crm_po_deal_link();

-- An order nobody knows whether it reached the supplier is said in those words, not as "check the supplier's answer".
do $patch$
declare d text; n text;
begin
  select pg_get_functiondef('public.crm_po_notify()'::regprocedure) into d;
  if position('לבדוק מול ' in d) > 0 then return; end if;
  n := replace(d, 'txt := ''לבדוק תשובה של '' ||', 'txt := case when new.summary is null and new.error is not null then ''לבדוק מול '' else ''לבדוק תשובה של '' end ||');
  n := replace(n, '''text'', coalesce(new.summary, case when', '''text'', coalesce(new.summary, case when new.status = ''attention'' then new.error end, case when');
  if n = d or position('then new.error end' in n) = 0 or position('לבדוק מול ' in n) = 0 then raise exception 'unexpected text in crm_po_notify'; end if;
  execute n;
end $patch$;
