-- 30.11.2026 (Aviv): "המערכת צריכה להשליט סדר ולסגור כל מעגל". A photographed cheque (crm_cheques.sql) is followed to its end:
--   a customer's cheque: open -> deposited -> cleared, or returned -> settled (the money was collected another way)
--   our cheque to a supplier: open -> cleared (it came down in the bank), or returned / cancelled
-- One tap per step in crm/cheque.html#list. What can close by itself closes by itself from the bank lines (fin_bank_tx):
-- our cheque is found there by its number and amount; a customer's cheque counts as cleared once the bank data covers four
-- days after the deposit and its date with no returned cheque of that amount. Amounts never change after save and nothing
-- is erased (the ledger reads these rows). Additive only, no DROP.
alter table public.crm_cheques add column if not exists settled_at timestamptz;
alter table public.crm_cheques add column if not exists settled_by text;
alter table public.crm_cheques add column if not exists bank_tx_id text;       -- the bank line that closed it
alter table public.crm_cheques add column if not exists auto boolean not null default false;  -- closed by the system, not by a person

create or replace function public.crm_cheque_step(p_id bigint, p_to text, p_note text default null) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare who text := public.crm_me(); c crm_cheques; v_note text := nullif(left(btrim(coalesce(p_note, '')), 300), ''); tid bigint; dno text; f text := 'FM999,999,990.00';
begin
  if who is null then raise exception 'staff only'; end if;
  select * into c from crm_cheques where id = p_id for update;
  if not found then raise exception 'CHQ: הצ׳ק לא נמצא'; end if;
  if p_to = 'deposited' then
    if c.direction <> 'in' or c.status <> 'open' then raise exception 'CHQ: אפשר לסמן הפקדה רק לצ׳ק של לקוח שעוד אצלנו'; end if;
    update crm_cheques set status = 'deposited', deposited_at = now(), status_at = now(), status_by = who, status_note = v_note, updated_at = now() where id = p_id;
  elsif p_to = 'open' then
    if c.status <> 'deposited' then raise exception 'CHQ: אפשר לבטל רק סימון הפקדה'; end if;
    update crm_cheques set status = 'open', deposited_at = null, status_at = now(), status_by = who, status_note = coalesce(v_note, 'סימון ההפקדה בוטל'), updated_at = now() where id = p_id;
  elsif p_to = 'cleared' then
    if c.status not in ('open', 'deposited') then raise exception 'CHQ: הצ׳ק הזה כבר סגור'; end if;
    update crm_cheques set status = 'cleared', cleared_at = now(), status_at = now(), status_by = who, status_note = v_note, updated_at = now() where id = p_id;
  elsif p_to = 'returned' then
    if c.status not in ('open', 'deposited', 'cleared') then raise exception 'CHQ: הצ׳ק הזה כבר סומן'; end if;
    update crm_cheques set status = 'returned', returned_at = now(), status_at = now(), status_by = who, status_note = v_note, updated_at = now() where id = p_id;
    if c.deal_id is not null then select deal_no into dno from crm_deals where id = c.deal_id; end if;
    insert into crm_tasks (tail9, text, due, "by") values (c.tail9,
      case when c.direction = 'in'
        then 'דחוף, צ׳ק חזר: ' || c.party_name || ', ₪' || to_char(c.amount, f) || ', צ׳ק ' || c.cheque_no || ' לפירעון ' || to_char(c.due_date, 'DD/MM') || coalesce(' (הזמנה ' || dno || ')', '') || '. לגבות מחדש מהלקוח ולרשום את התשלום החדש בקופה.'
        else 'דחוף, צ׳ק שלנו חזר: ל' || c.party_name || ', ₪' || to_char(c.amount, f) || ', צ׳ק ' || c.cheque_no || ' לפירעון ' || to_char(c.due_date, 'DD/MM') || '. לבדוק מיד מול הבנק ומול הספק.' end
        || coalesce(' הערה: ' || v_note, ''), now(), who) returning id into tid;
  elsif p_to = 'settled' then
    if c.status <> 'returned' then raise exception 'CHQ: רק צ׳ק שחזר מסמנים כטופל'; end if;
    if v_note is null or length(v_note) < 3 then raise exception 'CHQ_NOTE: איך זה טופל? למשל: שילם במזומן ונרשם בקופה'; end if;
    update crm_cheques set settled_at = now(), settled_by = who, status_note = v_note, updated_at = now() where id = p_id;
  elsif p_to = 'notmine' then
    -- the returned cheque the bank shows is another one: remember the line, so the question is not asked again
    update crm_cheques set bank_tx_id = public.crm_cheque_bank_return(c), status_note = coalesce(v_note, 'השיק החוזר בבנק אינו הצ׳ק הזה'), updated_at = now() where id = p_id;
  elsif p_to = 'cancelled' then
    if c.status <> 'open' then raise exception 'CHQ: אפשר לבטל רק צ׳ק שעוד לא הופקד ולא נפרע'; end if;
    if v_note is null or length(v_note) < 3 then raise exception 'CHQ_NOTE: למה מבטלים? למשל: הוחזר ללקוח, נרשם בטעות'; end if;
    update crm_cheques set status = 'cancelled', cancelled_at = now(), status_at = now(), status_by = who, status_note = v_note, updated_at = now() where id = p_id;
  else
    raise exception 'CHQ: צעד לא מוכר';
  end if;
  insert into crm_audit (who, action, tail9, detail) values (who, 'cheque_' || p_to, c.tail9, jsonb_build_object('id', p_id, 'cheque_no', c.cheque_no, 'amount', c.amount, 'from', c.status, 'task_id', tid));
  return jsonb_build_object('id', p_id, 'to', p_to, 'task_id', tid);
end $$;
revoke all on function public.crm_cheque_step(bigint, text, text) from public, anon;
grant execute on function public.crm_cheque_step(bigint, text, text) to authenticated;

-- a customer's cheque that came back: a debit of the same amount in the bank since the deposit (with the same cheque number when the bank line carries one)
create or replace function public.crm_cheque_bank_return(c public.crm_cheques) returns text
language sql stable security definer set search_path to 'public' as $$
  select b.id from fin_bank_tx b
  where b.account = 'checking' and b.kind = 'returned' and b.amount < 0 and abs(abs(b.amount) - c.amount) < 0.01 and b.tx_date >= coalesce(c.deposited_at, c.at)::date
    and (b.check_no is null or btrim(b.check_no) = '' or ltrim(b.check_no, '0') = ltrim(c.cheque_no, '0'))
    and b.id is distinct from c.bank_tx_id          -- a line a person already looked at and said "not this cheque"
  order by b.tx_date limit 1
$$;
revoke all on function public.crm_cheque_bank_return(public.crm_cheques) from public, anon, authenticated;

-- the same cheque number: equal, or one is the end of the other (the bank's short line says "שיק 832" for cheque 80000832)
create or replace function public.crm_cheque_no_match(a text, b text) returns boolean
language sql immutable as $$
  with n as (select nullif(ltrim(regexp_replace(coalesce(a, ''), '\D', '', 'g'), '0'), '') x, nullif(ltrim(regexp_replace(coalesce(b, ''), '\D', '', 'g'), '0'), '') y)
  select coalesce(x = y or (least(length(x), length(y)) >= 3 and (x like '%' || y or y like '%' || x)), false) from n
$$;

-- the bank lines of one of OUR cheques: debits (it came down) and credits back (it returned), by number and exact amount
create or replace function public.crm_cheque_bank_out(c public.crm_cheques) returns table (id text, tx_date date, description text, back boolean)
language sql stable security definer set search_path to 'public' as $$
  select t.id, t.tx_date, t.description, t.amount > 0
  from fin_bank_tx t
  where t.account = 'checking' and abs(abs(t.amount) - c.amount) < 0.01 and t.tx_date >= c.at::date - 30
    and ((t.amount < 0 and (t.kind = 'supplier_cheque' or t.description ~ '^שיק\s+[0-9]')) or (t.amount > 0 and t.kind = 'returned'))
    and public.crm_cheque_no_match(c.cheque_no, coalesce(nullif(t.check_no, ''), substring(t.description from 'שיק:?\s*0*([0-9]{3,})')))
$$;
revoke all on function public.crm_cheque_bank_out(public.crm_cheques) from public, anon, authenticated;

-- hourly: what the bank already shows is closed without anybody touching it
create or replace function public.crm_cheques_auto() returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare a int := 0; b int := 0; r int := 0; fresh date := (select max(tx_date) from fin_bank_tx where account = 'checking'); c record; q crm_cheques;
begin
  -- our cheques: more debits than returns = it was paid; a return that is not followed by a new debit = it came back
  for q in select * from crm_cheques where direction = 'out' and (status in ('open', 'cleared') or (status = 'returned' and settled_at is null)) loop
    select count(*) filter (where not l.back) d, count(*) filter (where l.back) n,
           (array_agg(l.id order by l.tx_date desc) filter (where not l.back))[1] d_id, max(l.tx_date) filter (where not l.back) d_day,
           (array_agg(l.id order by l.tx_date desc) filter (where l.back))[1] n_id, max(l.tx_date) filter (where l.back) n_day,
           (array_agg(l.description order by l.tx_date desc) filter (where l.back))[1] n_txt
      into c from public.crm_cheque_bank_out(q) l;
    if c.d > c.n and q.status = 'open' then
      update crm_cheques set status = 'cleared', cleared_at = (c.d_day::timestamp at time zone 'Asia/Jerusalem'), status_at = now(), status_by = 'מערכת',
        status_note = 'ירד בבנק ' || to_char(c.d_day, 'DD/MM'), bank_tx_id = c.d_id, auto = true, updated_at = now() where id = q.id;
      a := a + 1;
    elsif c.d > c.n and q.status = 'returned' then
      -- it came back, was presented again and paid: the loop closes by itself
      update crm_cheques set settled_at = now(), settled_by = 'מערכת', status_note = left(coalesce(status_note || '. ', '') || 'הוצג שוב ונפרע בבנק ' || to_char(c.d_day, 'DD/MM'), 300),
        bank_tx_id = c.d_id, updated_at = now() where id = q.id;
      a := a + 1;
    elsif c.n > 0 and c.n >= c.d and q.status in ('open', 'cleared') and q.bank_tx_id is distinct from c.n_id then
      update crm_cheques set status = 'returned', returned_at = (c.n_day::timestamp at time zone 'Asia/Jerusalem'), status_at = now(), status_by = 'מערכת',
        status_note = 'חזר בבנק ' || to_char(c.n_day, 'DD/MM') || ': ' || left(c.n_txt, 80), bank_tx_id = c.n_id, auto = true, updated_at = now() where id = q.id;
      insert into crm_tasks (tail9, text, due, "by") values (null, 'דחוף, צ׳ק שלנו חזר בבנק: ל' || q.party_name || ', ₪' || to_char(q.amount, 'FM999,999,990.00') || ', צ׳ק ' || q.cheque_no
        || ' (' || left(c.n_txt, 80) || '). לבדוק מיד מול הבנק ומול הספק.', now(), 'סגירת מעגלים');
      r := r + 1;
    end if;
  end loop;
  -- a customer's cheque: four days after the deposit and its date are covered by the bank data, and no cheque of that amount came back
  if fresh is not null then
    for c in select x.id, greatest(x.deposited_at::date, x.due_date) + 4 d from crm_cheques x
             where x.direction = 'in' and x.status = 'deposited' and greatest(x.deposited_at::date, x.due_date) + 4 <= fresh
               and public.crm_cheque_bank_return(x) is null loop
      update crm_cheques set status = 'cleared', cleared_at = (c.d::timestamp at time zone 'Asia/Jerusalem'), status_at = now(), status_by = 'מערכת',
        status_note = 'לא חזר בבנק', auto = true, updated_at = now() where id = c.id;
      b := b + 1;
    end loop;
  end if;
  return jsonb_build_object('ours_cleared', a, 'ours_returned', r, 'customers_cleared', b, 'bank_until', fresh);
end $$;
revoke all on function public.crm_cheques_auto() from public, anon, authenticated;

create or replace function public.crm_cheque_loops() returns table (
  kind text, label text, ref text, title text, amount numeric, owner text, opened_at timestamptz, due_at timestamptz, stuck boolean, tail9 text, link text)
language sql stable security definer set search_path to 'public' as $$
  with t as (select (now() at time zone 'Asia/Jerusalem')::date today)
  select * from (
    -- the date on a customer's cheque arrived and it is still in the drawer
    select 'chq_deposit'::text, 'צ׳ק ← הפקדה', 'chqdep:' || c.id, 'צ׳ק של ' || c.party_name || ' לפירעון ' || to_char(c.due_date, 'DD/MM') || ' עוד לא הופקד', c.amount, 'משרד',
           (c.due_date::timestamp at time zone 'Asia/Jerusalem'), (c.due_date::timestamp at time zone 'Asia/Jerusalem') + interval '2 days',
           (c.due_date::timestamp at time zone 'Asia/Jerusalem') + interval '2 days' < now(), c.tail9, 'cheques'
    from crm_cheques c where c.direction = 'in' and c.status = 'open' and c.due_date <= (select today from t)
    union all
    -- the bank shows a returned cheque of this amount since the deposit
    select 'chq_bank', 'צ׳ק ← בנק', 'chqbank:' || c.id, 'בדף הבנק יש שיק חוזר על ₪' || to_char(c.amount, 'FM999,999,990.00') || ': לבדוק אם זה הצ׳ק של ' || c.party_name || ' (' || c.cheque_no || ')', c.amount, 'משרד',
           coalesce(c.deposited_at, c.at), coalesce(c.deposited_at, c.at), true, c.tail9, 'cheques'
    from crm_cheques c where c.direction = 'in' and c.status in ('deposited', 'cleared') and c.deposited_at is not null and public.crm_cheque_bank_return(c) is not null
    union all
    -- a cheque came back and the money was not collected another way yet
    select 'chq_returned', 'צ׳ק חזר ← גבייה', 'chqret:' || c.id, case when c.direction = 'in' then 'צ׳ק של ' || c.party_name || ' חזר: לגבות מחדש' else 'צ׳ק שלנו ל' || c.party_name || ' חזר: לסגור מול הספק' end, c.amount, 'משרד',
           c.returned_at, c.returned_at, true, c.tail9, 'cheques'
    from crm_cheques c where c.status = 'returned' and c.settled_at is null
    union all
    -- our cheque: a week after its date and the bank does not show it
    select 'chq_out', 'צ׳ק שלנו ← בנק', 'chqout:' || c.id, 'צ׳ק שלנו ל' || c.party_name || ' לפירעון ' || to_char(c.due_date, 'DD/MM') || ' עוד לא ירד בבנק', c.amount, 'משרד',
           (c.due_date::timestamp at time zone 'Asia/Jerusalem'), (c.due_date::timestamp at time zone 'Asia/Jerusalem') + interval '7 days',
           (c.due_date::timestamp at time zone 'Asia/Jerusalem') + interval '7 days' < now(), null::text, 'cheques'
    from crm_cheques c where c.direction = 'out' and c.status = 'open' and c.due_date < (select today from t)
  ) x
  where public.crm_me() is not null or session_user = 'postgres' or coalesce(auth.role(), '') = 'service_role'
$$;
revoke all on function public.crm_cheque_loops() from public, anon;
grant execute on function public.crm_cheque_loops() to authenticated;

-- the list behind crm/cheques.html and the chat: everything still open, and what closed in the last 14 days
create or replace function public.crm_cheques_board() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare today date := (now() at time zone 'Asia/Jerusalem')::date;
begin
  if public.crm_me() is null and session_user <> 'postgres' and coalesce(auth.role(), '') <> 'service_role' then raise exception 'staff only'; end if;
  return jsonb_build_object('today', today, 'bank_until', (select max(tx_date) from fin_bank_tx where account = 'checking'),
    'rows', coalesce((select jsonb_agg(to_jsonb(x) order by x.ord, x.due_date, x.id) from (
      select c.id, c.direction, c.party_name, c.amount, c.due_date, c.cheque_no, c.status, c.status_note, c.auto, c.image_path, c.tail9, c.deal_id, d.deal_no,
             c.deposited_at, c.cleared_at, c.returned_at, c.cancelled_at, c.settled_at,
             g.grp, case g.grp when 'returned' then 1 when 'bank' then 2 when 'deposit' then 3 when 'banked' then 4 when 'wait' then 5 when 'ours' then 6 else 9 end ord,
             (c.direction = 'out' and c.status = 'open' and c.due_date + 7 < today) late
      from crm_cheques c left join crm_deals d on d.id = c.deal_id
      cross join lateral (select case
          when c.status = 'returned' and c.settled_at is null then 'returned'
          when c.direction = 'in' and c.status in ('deposited', 'cleared') and c.deposited_at is not null and public.crm_cheque_bank_return(c) is not null then 'bank'
          when c.direction = 'in' and c.status = 'open' and c.due_date <= today then 'deposit'
          when c.direction = 'in' and c.status = 'deposited' then 'banked'
          when c.direction = 'in' and c.status = 'open' then 'wait'
          when c.direction = 'out' and c.status = 'open' then 'ours'
          else 'closed' end grp) g
      where g.grp <> 'closed' or coalesce(c.settled_at, c.cleared_at, c.cancelled_at, c.status_at, c.updated_at) > now() - interval '14 days'
    ) x), '[]'::jsonb));
end $$;
revoke all on function public.crm_cheques_board() from public, anon;
grant execute on function public.crm_cheques_board() to authenticated;

-- join the open loops (crm_loops.sql carries the same line)
do $$
declare src text := pg_get_functiondef('public.crm_open_loops()'::regprocedure);
begin
  if position('crm_cheque_loops' in src) = 0 then
    execute replace(src, 'union all select c.* from public.crm_cross_checks() c',
      'union all select q.* from public.crm_cheque_loops() q' || E'\n    ' || 'union all select c.* from public.crm_cross_checks() c');
  end if;
end $$;

-- every hour at :35, after the loops job
do $$
begin
  if not exists (select 1 from cron.job where jobname = 'crm-cheques-auto') then
    perform cron.schedule('crm-cheques-auto', '35 * * * *', 'select public.crm_cheques_auto()');
  end if;
end $$;
