-- The business's history: who changed what and when (asked 22.12.2026; Aviv 22.12: on before 1.1.2027, staff told first).
--
-- Today the system keeps the last state of each record and a free-text action log (crm_audit) that most changes never
-- reach: 81 orders were updated in 30 days and 4 log rows name an order. This file is the other way round: the DATABASE
-- writes one journal row for every change of the records that matter, whoever made it and through whichever screen,
-- so nothing depends on a screen remembering to log.
--
--   * crm_journal: append-only. Nobody can change or remove a row (triggers refuse UPDATE, DELETE and TRUNCATE), no
--     role but the database owner can write to it, and it is read only through the two functions at the end.
--   * Each row: server time (at) and the event's own time when it is known and differs (src_at: a late terminal
--     approval, a sync that brings yesterday's document), what changed (before / after, only the changed fields),
--     the order and the order line (lid) it belongs to, who acted and in what capacity, through what, and who
--     approved it when the actor was not a person.
--   * Who acted is taken from the sign-in token, never from what a page sends:
--       staff   a signed-in member of crm_staff; the row keeps the address and the role held at that moment
--       ai      a person's Claude acting with that person's own sign-in (the staff connector says so in a header), or
--               a cloud function that names itself; "approved_by" is the staff member it acted for, and "ref" the
--               action card they pressed (counted only when the card is theirs)
--       sync    a scheduled sync (Priority, Tranzila, the bank)
--       system  anything else: a scheduled job, a migration, a public page
--     A signed-in address that is not in crm_staff is written as "unknown sign-in", never as a person.
--   * Secrets never enter the journal: any field whose name looks like a token, a key or a password is written as
--     "•••" (so the journal says THAT it changed, never to what). crm_secrets and wa_config are not journaled at all.
--   * No history is invented. The journal starts the moment it is installed; a first row marks that moment, and the
--     screens say "no change journal was kept before <date>" for anything older.
--
-- It records what each person did, so the staff are told in writing before it is turned on. It lists changes; nothing
-- here counts or ranks people. No DROP, no DELETE.

create table if not exists public.crm_journal (
  id bigserial primary key,
  at timestamptz not null default clock_timestamp(),
  src_at timestamptz,
  txid bigint not null default txid_current(),
  entity text not null,
  tbl text not null,
  entity_id text not null,
  deal_id bigint,
  lid text,
  op text not null check (op in ('start', 'create', 'edit', 'cancel', 'restore', 'fix', 'link', 'line_add', 'line_remove', 'line_edit', 'delivered', 'role', 'delete')),
  field text,
  before jsonb,
  after jsonb,
  actor text not null,
  actor_kind text not null check (actor_kind in ('staff', 'ai', 'sync', 'system')),
  actor_role text,
  via text,
  approved_by text,
  ref text
);
create index if not exists crm_journal_deal on public.crm_journal (deal_id, id desc) where deal_id is not null;
create index if not exists crm_journal_entity on public.crm_journal (tbl, entity_id, id desc);
alter table public.crm_journal enable row level security;   -- no policies: read through the functions below only
revoke all on public.crm_journal from public, anon, authenticated;
revoke all on sequence public.crm_journal_id_seq from public, anon, authenticated;

create or replace function public.crm_journal_frozen() returns trigger
language plpgsql as $$
begin
  raise exception 'crm_journal is append-only';
end $$;
do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'crm_journal_no_change' and tgrelid = 'public.crm_journal'::regclass) then
    create trigger crm_journal_no_change before update or delete on public.crm_journal for each row execute function public.crm_journal_frozen();
    create trigger crm_journal_no_truncate before truncate on public.crm_journal for each statement execute function public.crm_journal_frozen();
  end if;
end $$;
insert into public.crm_journal (entity, tbl, entity_id, op, actor, actor_kind, after)
select 'journal', 'crm_journal', '0', 'start', 'system', 'system', jsonb_build_object('note', 'the change journal starts here')
where not exists (select 1 from public.crm_journal where op = 'start');

/* ---------- who is acting ---------- */
create or replace function public.crm_journal_who(out actor text, out actor_kind text, out actor_role text, out via text, out approved_by text, out ref text)
language plpgsql stable security definer set search_path to 'public' as $$
declare claims jsonb; hdr jsonb; em text; rl text; a text; k text; card text; cem text; info text; srole text; agent text;
begin
  begin claims := nullif(current_setting('request.jwt.claims', true), '')::jsonb; exception when others then claims := null; end;
  begin hdr := nullif(current_setting('request.headers', true), '')::jsonb; exception when others then hdr := null; end;
  em := lower(nullif(claims ->> 'email', '')); rl := claims ->> 'role';
  -- through what: a hint only (the screens name themselves in the client-info header; a cloud function in a setting)
  info := lower(coalesce(hdr ->> 'x-client-info', ''));
  via := nullif(left(regexp_replace(coalesce(nullif(current_setting('crm.via', true), ''), case when info like 'ziso-crm/%' then substr(info, 10) end, ''), '[^a-z0-9_-]', '', 'g'), 24), '');
  if rl = 'authenticated' and em is not null then
    select s.role into srole from crm_staff s where s.active and lower(s.email) = em;
    if found then
      actor := em; actor_kind := 'staff'; actor_role := srole;
      -- the person's own Claude acting with the person's sign-in (the staff connector says so in a header): written as
      -- AI in that person's name. The header can only add "through Claude" to a real sign-in, never name someone else.
      agent := nullif(left(regexp_replace(lower(coalesce(hdr ->> 'x-crm-agent', '')), '[^a-z0-9-]', '', 'g'), 30), '');
      if agent is not null then actor := agent; actor_kind := 'ai'; actor_role := null; approved_by := em; end if;
    else actor := 'unknown sign-in'; actor_kind := 'system'; end if;
  elsif rl = 'service_role' then
    -- a cloud function: it names itself in the client-info header ('ziso-fn/<name>') or in a setting; the person it
    -- works for in 'x-crm-for' or a setting, counted only when that is an active staff address
    a := coalesce(nullif(current_setting('crm.actor', true), ''), case when info like 'ziso-fn/%' then nullif(regexp_replace(substr(info, 9), '[^a-z0-9_-]', '', 'g'), '') end);
    k := coalesce(nullif(current_setting('crm.actor_kind', true), ''), nullif(lower(hdr ->> 'x-crm-kind'), ''),
                  case when a in ('crm-ask', 'crm-mcp', 'crm-learn', 'crm-po-watch') then 'ai' when a like '%sync%' then 'sync' end);
    actor := coalesce(left(a, 60), 'service'); actor_kind := case when k in ('ai', 'sync') then k else 'system' end;
    select lower(s.email) into approved_by from crm_staff s where s.active and lower(s.email) = lower(coalesce(nullif(current_setting('crm.for', true), ''), nullif(hdr ->> 'x-crm-for', '')));
  elsif rl = 'anon' then
    actor := 'public page'; actor_kind := 'system';
  else
    -- no sign-in at all: a scheduled job or the database itself
    a := nullif(current_setting('crm.actor', true), ''); k := nullif(current_setting('crm.actor_kind', true), '');
    actor := coalesce(left(a, 60), case when coalesce(current_setting('application_name', true), '') ilike 'pg_cron%' then 'scheduled job' else 'system' end);
    actor_kind := case when k in ('ai', 'sync') then k else 'system' end;
  end if;
  -- an action card of a staff Claude: counted only when the card exists, and for a person only when it is their own
  card := nullif(coalesce(hdr ->> 'x-crm-card', nullif(current_setting('crm.card', true), '')), '');
  if card ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    select lower(c.email) into cem from crm_mcp_cards c where c.id = card::uuid;
    if found and (case when actor_kind = 'staff' then cem = actor when approved_by is not null then cem = approved_by else true end) then
      ref := 'card:' || card; approved_by := coalesce(approved_by, cem); via := coalesce(via, 'connector');
    end if;
  end if;
end $$;
revoke all on function public.crm_journal_who() from public, anon, authenticated;

/* ---------- a change the journal could not write ---------- */
create or replace function public.crm_journal_failed(p_tbl text, p_err text) returns void
language plpgsql security definer set search_path to 'public' as $$
declare told boolean;
begin
  select exists (select 1 from crm_audit where action = 'journal_failed' and at > now() - interval '1 hour') into told;
  insert into crm_audit (who, action, detail) values ('system', 'journal_failed', jsonb_build_object('table', left(p_tbl, 60), 'error', left(p_err, 300)));
  if not told and to_regprocedure('public.crm_staff_alert_owner(text,text)') is not null then
    perform public.crm_staff_alert_owner('יומן השינויים', 'שינוי אחד לפחות לא נרשם ביומן השינויים. הפעולה עצמה נשמרה כרגיל. צריך לבדוק את היומן.');
  end if;
end $$;
revoke all on function public.crm_journal_failed(text, text) from public, anon, authenticated;

/* ---------- secrets and long texts ---------- */
create or replace function public.crm_journal_mask(j jsonb) returns jsonb
language sql immutable as $$
  select case when j is null or jsonb_typeof(j) <> 'object' then j else coalesce((
    select jsonb_object_agg(e.key, case
      when e.key ~* '(token|secret|passw|_auth$|^auth$|_key$|p256dh|endpoint|pay_link)' and jsonb_typeof(e.value) <> 'null' then to_jsonb('•••'::text)
      when jsonb_typeof(e.value) = 'string' and length(e.value #>> '{}') > 300 then to_jsonb(left(e.value #>> '{}', 300) || '…')
      else e.value end)
    from jsonb_each(j) e), '{}'::jsonb) end
$$;

/* ---------- the trigger: one row per change, and one per order line that changed ---------- */
create or replace function public.crm_journal_row() returns trigger
language plpgsql security definer set search_path to 'public' as $$
declare w record; ent text := tg_argv[0]; pk text := tg_argv[1]; o jsonb; n jsonb; idv text; deal bigint; src timestamptz;
  ch text[]; b jsonb; a jsonb; opx text; k text; has_lines boolean := tg_table_name in ('crm_deals', 'crm_po');
  ol jsonb; nl jsonb; e jsonb; f jsonb; lb jsonb; la jsonb; lk text; n_nolid int := 0;
  noise constant text[] := array['updated_at', 'seen_at', 'seen_count', 'summary_at', 'notified_at', 'claimed_at', 'nudged_at', 'cancel_nudged_at', 'cancel_claimed_at', 'total_cost', 'total_sell'];
  money constant text[] := array['amount', 'method', 'payer_name', 'tail9', 'payments', 'orig_amount'];
  links constant text[] := array['doc_no', 'goods_doc', 'goods_doc_at', 'goods_doc_by', 'term_job', 'deal_id', 'tz_index', 'tz_day', 'pay_pr_id', 'closed_at', 'closed_by', 'refund_index'];
begin
  select * into w from public.crm_journal_who();
  if tg_op <> 'INSERT' then o := to_jsonb(old); end if;
  if tg_op <> 'DELETE' then n := to_jsonb(new); end if;
  idv := coalesce(n ->> pk, o ->> pk, '?');
  deal := case when tg_table_name = 'crm_deals' then nullif(coalesce(n, o) ->> 'id', '')::bigint else nullif(coalesce(n, o) ->> 'deal_id', '')::bigint end;
  begin src := nullif(current_setting('crm.src_at', true), '')::timestamptz; exception when others then src := null; end;

  if tg_op = 'INSERT' then
    insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, op, after, actor, actor_kind, actor_role, via, approved_by, ref)
    values (src, ent, tg_table_name, idv, deal, 'create', public.crm_journal_mask(jsonb_strip_nulls(n - 'lines')), w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
  elsif tg_op = 'DELETE' then
    insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, op, before, actor, actor_kind, actor_role, via, approved_by, ref)
    values (src, ent, tg_table_name, idv, deal, 'delete', public.crm_journal_mask(jsonb_strip_nulls(o - 'lines')), w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
  else
    select coalesce(array_agg(x.key order by x.key), '{}') into ch from jsonb_each(n) x
    where x.key <> 'lines' and x.key <> all (noise) and x.value is distinct from o -> x.key;
    if array_length(ch, 1) > 0 then
      select jsonb_object_agg(c, o -> c), jsonb_object_agg(c, n -> c) into b, a from unnest(ch) c;
      opx := case
        when 'cancelled_at' = any (ch) and n ->> 'cancelled_at' is not null then 'cancel'
        when 'cancelled_at' = any (ch) then 'restore'
        when 'status' = any (ch) and n ->> 'status' = 'cancelled' and tg_table_name = 'crm_deals' then 'cancel'
        when 'status' = any (ch) and o ->> 'status' = 'cancelled' and tg_table_name = 'crm_deals' then 'restore'
        when tg_table_name = 'crm_staff' then 'role'
        when tg_table_name in ('crm_takings', 'crm_refunds') and ch && money then 'fix'
        when tg_table_name = 'crm_terminal_jobs' and (('checked_result' = any (ch) and o ->> 'checked_result' is not null) or 'back_at' = any (ch)) then 'fix'
        when tg_table_name in ('crm_takings', 'crm_refunds', 'crm_terminal_jobs') and ch <@ links then 'link'
        else 'edit' end;
      insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, op, field, before, after, actor, actor_kind, actor_role, via, approved_by, ref)
      values (src, ent, tg_table_name, idv, deal, opx, array_to_string(ch, ','), public.crm_journal_mask(b), public.crm_journal_mask(a), w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
    end if;
  end if;

  -- order lines, each by its own key (lid): added, removed, changed, handed over
  if has_lines and tg_op <> 'DELETE' then
    ol := case when tg_op = 'UPDATE' and jsonb_typeof(o -> 'lines') = 'array' then o -> 'lines' else '[]'::jsonb end;
    nl := case when jsonb_typeof(n -> 'lines') = 'array' then n -> 'lines' else '[]'::jsonb end;
    if ol is distinct from nl then
      for e in select x from jsonb_array_elements(nl) x loop
        lk := nullif(e ->> 'lid', '');
        if lk is null then n_nolid := n_nolid + 1; continue; end if;
        select x into f from jsonb_array_elements(ol) x where x ->> 'lid' = lk limit 1;
        if f is null then
          insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, lid, op, after, actor, actor_kind, actor_role, via, approved_by, ref)
          values (src, ent || '_line', tg_table_name, idv, deal, lk, 'line_add', public.crm_journal_mask(e), w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
        elsif f is distinct from e then
          select jsonb_object_agg(c.key, f -> c.key), jsonb_object_agg(c.key, e -> c.key), array_agg(c.key order by c.key) into lb, la, ch
          from (select key from jsonb_each(e) union select key from jsonb_each(f)) c where (e -> c.key) is distinct from (f -> c.key);
          insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, lid, op, field, before, after, actor, actor_kind, actor_role, via, approved_by, ref)
          values (src, ent || '_line', tg_table_name, idv, deal, lk, case when ch <@ array['delivered_qty', 'delivered_at', 'delivered_by'] then 'delivered' else 'line_edit' end,
            array_to_string(ch, ','), public.crm_journal_mask(lb) || jsonb_build_object('desc', f -> 'desc'), public.crm_journal_mask(la) || jsonb_build_object('desc', e -> 'desc'),
            w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
        end if;
      end loop;
      for f in select x from jsonb_array_elements(ol) x loop
        lk := nullif(f ->> 'lid', '');
        if lk is null or exists (select 1 from jsonb_array_elements(nl) x where x ->> 'lid' = lk) then continue; end if;
        insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, lid, op, before, actor, actor_kind, actor_role, via, approved_by, ref)
        values (src, ent || '_line', tg_table_name, idv, deal, lk, 'line_remove', public.crm_journal_mask(f), w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
      end loop;
      if n_nolid > 0 then   -- lines with no key cannot be followed one by one: said as it is, nothing guessed
        insert into crm_journal (src_at, entity, tbl, entity_id, deal_id, op, field, after, actor, actor_kind, actor_role, via, approved_by, ref)
        values (src, ent, tg_table_name, idv, deal, 'edit', 'lines', jsonb_build_object('lines_without_key', n_nolid), w.actor, w.actor_kind, w.actor_role, w.via, w.approved_by, w.ref);
      end if;
    end if;
  end if;
  return null;
exception when others then
  -- the journal never blocks the business: the change goes through. The failure is written to the server log and to the
  -- actions log, and the owner is told (once an hour at most), so a journal that stopped writing is never a silent hole.
  raise warning 'crm_journal_row failed on %: %', tg_table_name, sqlerrm;
  begin
    perform public.crm_journal_failed(tg_table_name, sqlerrm);
  exception when others then null; end;
  return null;
end $$;
revoke all on function public.crm_journal_row() from public, anon, authenticated;

do $$
declare t record;
begin
  for t in select * from (values
      ('crm_deals', 'order', 'id'), ('crm_takings', 'payment', 'id'), ('crm_terminal_jobs', 'terminal_charge', 'id'), ('crm_refunds', 'refund', 'id'),
      ('crm_deliveries', 'delivery', 'id'), ('crm_po', 'supplier_order', 'id'), ('crm_staff', 'staff', 'email'), ('crm_settings', 'setting', 'id'), ('acc_settings', 'setting', 'key')
    ) v(tbl, ent, pk) loop
    if to_regclass('public.' || t.tbl) is not null and not exists (select 1 from pg_trigger where tgname = 'crm_journal_trg' and tgrelid = ('public.' || t.tbl)::regclass) then
      execute format('create trigger crm_journal_trg after insert or update or delete on public.%I for each row execute function public.crm_journal_row(%L, %L)', t.tbl, t.ent, t.pk);
    end if;
  end loop;
end $$;

/* ---------- reading ---------- */
-- What a reader sees of a change: the "who" fields inside it (by, cancelled_by, closed_by…) hold sign-in addresses in the
-- records; a reader gets the person's name instead, and an address that is not staff is not shown at all.
create or replace function public.crm_journal_show(j jsonb) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select case when j is null or jsonb_typeof(j) <> 'object' then j else coalesce((
    select jsonb_object_agg(e.key, case
      when (e.key = 'by' or e.key like '%\_by') and jsonb_typeof(e.value) = 'string'
        then to_jsonb(coalesce((select s.name from crm_staff s where lower(s.email) = lower(e.value #>> '{}')), case when (e.value #>> '{}') like '%@%' then 'כתובת לא מוכרת' else e.value #>> '{}' end))
      else e.value end)
    from jsonb_each(j) e), '{}'::jsonb) end
$$;
revoke all on function public.crm_journal_show(jsonb) from public, anon, authenticated;

-- One order's history (and one line's, by its key), newest first. For staff. People are given by name, never by address.
create or replace function public.crm_deal_history(p_deal bigint, p_lid text default null, p_limit int default 200) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare rows jsonb; since timestamptz; made timestamptz;
begin
  if public.crm_me() is null then raise exception 'staff only' using errcode = '42501'; end if;
  select min(j.at) into since from crm_journal j where j.op = 'start';
  select d.created_at into made from crm_deals d where d.id = p_deal;
  select coalesce(jsonb_agg(x.r order by x.id desc), '[]'::jsonb) into rows from (
    select j.id, jsonb_build_object('id', j.id, 'at', j.at, 'src_at', case when j.src_at is not null and abs(extract(epoch from j.at - j.src_at)) > 120 then j.src_at end,
        'entity', j.entity, 'entity_id', case when j.tbl = 'crm_staff' then coalesce((select t.name from crm_staff t where lower(t.email) = lower(j.entity_id)), 'איש צוות') else j.entity_id end, 'lid', j.lid, 'op', j.op, 'field', j.field, 'before', public.crm_journal_show(j.before), 'after', public.crm_journal_show(j.after),
        'kind', j.actor_kind, 'who', case when j.actor_kind = 'staff' then coalesce(s.name, 'איש צוות') else j.actor end, 'role', j.actor_role,
        'via', j.via, 'approved_by', (select a.name from crm_staff a where lower(a.email) = j.approved_by), 'card', j.ref like 'card:%') r
    from crm_journal j left join crm_staff s on lower(s.email) = j.actor and j.actor_kind = 'staff'
    where j.deal_id = p_deal and (p_lid is null or j.lid = p_lid)
    order by j.id desc limit greatest(1, least(coalesce(p_limit, 200), 500))) x;
  return jsonb_build_object('ok', true, 'since', since, 'older', made is not null and since is not null and made < since, 'rows', rows);
end $$;
revoke all on function public.crm_deal_history(bigint, text, int) from public, anon;
grant execute on function public.crm_deal_history(bigint, text, int) to authenticated;

-- The whole business, newest first. The owner only. No counts per person: it is a record of what happened to the
-- business's records, not a measure of anybody's work.
create or replace function public.crm_journal_feed(p_before bigint default null, p_limit int default 60, p_kind text default null, p_entity text default null, p_day date default null) returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare rows jsonb; since timestamptz;
begin
  if not coalesce(public.crm_is_owner(), false) then raise exception 'owner only' using errcode = '42501'; end if;
  select min(j.at) into since from crm_journal j where j.op = 'start';
  select coalesce(jsonb_agg(x.r order by x.id desc), '[]'::jsonb) into rows from (
    select j.id, jsonb_build_object('id', j.id, 'at', j.at, 'src_at', case when j.src_at is not null and abs(extract(epoch from j.at - j.src_at)) > 120 then j.src_at end,
        'entity', j.entity, 'entity_id', case when j.tbl = 'crm_staff' then coalesce((select t.name from crm_staff t where lower(t.email) = lower(j.entity_id)), 'איש צוות') else j.entity_id end, 'deal_id', j.deal_id, 'deal_no', d.deal_no, 'customer', d.customer_name, 'lid', j.lid, 'op', j.op, 'field', j.field,
        'before', public.crm_journal_show(j.before), 'after', public.crm_journal_show(j.after), 'kind', j.actor_kind, 'who', case when j.actor_kind = 'staff' then coalesce(s.name, 'איש צוות') else j.actor end, 'role', j.actor_role,
        'via', j.via, 'approved_by', (select a.name from crm_staff a where lower(a.email) = j.approved_by), 'card', j.ref like 'card:%') r
    from crm_journal j left join crm_staff s on lower(s.email) = j.actor and j.actor_kind = 'staff' left join crm_deals d on d.id = j.deal_id
    where j.op <> 'start' and (p_before is null or j.id < p_before)
      and (p_kind is null or j.actor_kind = p_kind)
      and (p_entity is null or j.entity = p_entity or j.entity = p_entity || '_line')
      and (p_day is null or (j.at at time zone 'Asia/Jerusalem')::date = p_day)
    order by j.id desc limit greatest(1, least(coalesce(p_limit, 60), 200))) x;
  return jsonb_build_object('ok', true, 'since', since, 'rows', rows);
end $$;
revoke all on function public.crm_journal_feed(bigint, int, text, text, date) from public, anon;
grant execute on function public.crm_journal_feed(bigint, int, text, text, date) to authenticated;

-- The screens ask what this database can do (crm_caps, from crm_line_release.sql). The history button on the order page
-- shows only when 'journal' is 1, so the page can be published before or after this file with no harm. The same text is
-- in crm_line_release.sql, so whichever file is applied last gives the same answer.
create or replace function public.crm_caps() returns jsonb
language sql stable set search_path to 'public' as $$
  -- Use catalog lookups that return NULL on a missing object, not casts that raise on an old database.
  with cols as (
    select attrelid, array_agg(attname::text) as names
      from pg_catalog.pg_attribute
     where attrelid in (to_regclass('public.crm_deals'), to_regclass('public.crm_takings'), to_regclass('public.crm_stock_moves'))
       and attnum > 0 and not attisdropped
     group by attrelid
  ), deps as (
    select
      coalesce((select names @> array['id','lines','updated_at'] from cols where attrelid = to_regclass('public.crm_deals')), false)
        and exists (select 1 from pg_catalog.pg_attribute where attrelid = to_regclass('public.crm_deals')
                     and attname = 'updated_at' and attnum > 0 and not attisdropped and attnotnull) as save_ok,
      coalesce((select names @> array['id','deal_id','goods_taken','goods_items','cancelled_at','marked_at']
                  from cols where attrelid = to_regclass('public.crm_takings')), false) as mark_cols,
      coalesce((select names @> array['mark_miss'] from cols where attrelid = to_regclass('public.crm_takings')), false) as miss_col,
      coalesce((select names @> array['mark_miss','mark_miss_done_at','mark_miss_done_by','mark_miss_note']
                  from cols where attrelid = to_regclass('public.crm_takings')), false) as miss_cols,
      to_regprocedure('public.crm_taking_mark_out(bigint,jsonb)') is not null as mark_rpc,
      -- v1 and v2 have the same signature; only v2 writes mark_miss. Do not advertise v1 if that write would fail.
      coalesce((select position('mark_miss' in prosrc) > 0 from pg_catalog.pg_proc
                 where oid = to_regprocedure('public.crm_taking_mark_out(bigint,jsonb)')), false) as mark_v2,
      coalesce((select names @> array['lid'] from cols where attrelid = to_regclass('public.crm_stock_moves')), false)
        and to_regprocedure('public.crm_deal_release(bigint)') is not null
        and to_regprocedure('public.crm_deal_lines_out_sys(bigint)') is not null
        and to_regprocedure('public.crm_sumit_lines_live()') is not null
        and to_regprocedure('public.crm_invoiced_by_line(text)') is not null
        and to_regprocedure('public.crm_line_release_loops()') is not null
        and coalesce((select position('public.crm_line_release_loops()' in prosrc) > 0 from pg_catalog.pg_proc
                       where oid = to_regprocedure('public.crm_open_loops()')), false) as release_ok,
      to_regclass('public.crm_journal') is not null
        and to_regprocedure('public.crm_deal_history(bigint,text,integer)') is not null
        and to_regprocedure('public.crm_journal_feed(bigint,integer,text,text,date)') is not null
        and to_regprocedure('public.crm_journal_show(jsonb)') is not null
        and exists (select 1 from pg_catalog.pg_trigger where tgrelid = to_regclass('public.crm_deals')
                     and tgname = 'crm_journal_trg' and tgfoid = to_regprocedure('public.crm_journal_row()') and tgenabled in ('O','A'))
        and (to_regclass('public.crm_takings') is null
          or exists (select 1 from pg_catalog.pg_trigger where tgrelid = to_regclass('public.crm_takings')
                      and tgname = 'crm_journal_trg' and tgfoid = to_regprocedure('public.crm_journal_row()') and tgenabled in ('O','A'))) as journal_ok
  )
  select jsonb_build_object(
    'mark_out', case when not (save_ok and mark_cols and mark_rpc) or (mark_v2 and not miss_col) then 0
                     when mark_v2 and miss_cols and to_regprocedure('public.crm_taking_miss_close(bigint,text)') is not null then 2
                     else 1 end,
    'line_release', case when release_ok then 2 else 0 end,
    'safe_save', case when save_ok then 1 else 0 end,
    'journal', case when journal_ok then 1 else 0 end)
  from deps
$$;
revoke all on function public.crm_caps() from public, anon;
grant execute on function public.crm_caps() to authenticated, service_role;
