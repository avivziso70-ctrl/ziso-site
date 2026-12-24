-- A meeting request is closed only by a person (23.12.2026).
--
-- What happened: a customer picks a time on the booking page, the request opens on the "today" screen, and a few seconds later
-- crm-push reads the same message and writes the meeting to crm_visits by itself ("by" = 'auto'). The visits trigger treated
-- that as a meeting somebody had set, and closed the request. All four requests so far were closed that way within seconds,
-- so nobody was asked to confirm and the customers got no answer.
--
-- From here on:
--   * a visit that the system understood from the chat never closes a request. The request stays open, and follows the visit's
--     time when the customer changes it.
--   * a request is closed when a person ticks it, confirms in WhatsApp, sets / moves / cancels the visit, or marks who came.
--   * once confirmed, the visit carries the person ("by" is no longer 'auto').
--   * a lead is not moved to "meeting booked" and is not counted as answered while its request is still open.
-- Old requests are left as they are. Nothing here sends anything to a customer.

create or replace function public.crm_meeting_close(p_id bigint, p_how text, p_by text, p_visit_src text default null)
returns void language plpgsql security definer set search_path to 'public' as $$
declare r crm_meeting_requests; v bigint;
begin
  update crm_meeting_requests set closed_at = now(), closed_how = p_how, closed_by = p_by where id = p_id and closed_at is null returning * into r;
  if not found then return; end if;
  if p_visit_src is not null then
    select x.id into v from crm_visits x where x.tail9 = r.tail9 and x.cancelled_at is null and x.at > now() - interval '1 hour' order by x.at limit 1;
    if v is not null then
      -- the system had already written it: now it is confirmed by a person ("at" is named so that the lead's stage follows)
      update crm_visits set "by" = coalesce(p_by, 'צוות'), source = case when p_visit_src = 'manual' then 'manual' else source end, at = at
       where id = v and "by" = 'auto';
    elsif r.at is not null and r.at > now() then
      insert into crm_visits (tail9, phone, name, at, note, source, "by")
      values (r.tail9, r.phone, r.name, r.at, 'אושר מבקשת פגישה', p_visit_src, case when p_visit_src = 'manual' then p_by end) returning id into v;
    end if;
    if v is not null then update crm_meeting_requests set visit_id = v where id = r.id; end if;
  end if;
  update crm_tasks set done_at = now(), done_by = coalesce(p_by, 'מערכת') where id = r.task_id and done_at is null;
end $$;

create or replace function public.crm_meeting_visit_trg()
returns trigger language plpgsql security definer set search_path to 'public' as $$
declare r crm_meeting_requests;
begin
  select * into r from crm_meeting_requests where tail9 = new.tail9 and closed_at is null;
  if not found then return new; end if;
  if new.cancelled_at is not null then
    -- a customer who wrote that they are not coming still gets an answer from a person
    if tg_op = 'UPDATE' and old.cancelled_at is null and coalesce(new.cancelled_by, 'auto') <> 'auto' then
      perform crm_meeting_close(r.id, 'cancelled', new.cancelled_by, null);
    end if;
    return new;
  end if;
  if new."by" = 'auto' and new.attended is null then
    update crm_meeting_requests set visit_id = new.id where id = r.id and visit_id is distinct from new.id;
    if new.at > now() and new.at is distinct from r.at and (r.at is null or tg_op = 'UPDATE') then
      update crm_meeting_requests set at = new.at, alerted_before_at = null, missed_at = null where id = r.id;
      perform crm_meeting_task_sync(r.id);
    end if;
    return new;
  end if;
  update crm_meeting_requests set visit_id = new.id where id = r.id;
  perform crm_meeting_close(r.id, 'visit', coalesce(new.attended_by, new."by", 'מערכת'), null);
  return new;
exception when others then return new;
end $$;
create or replace trigger crm_meeting_visit_trg after insert or update of at, source, "by", cancelled_at, attended on public.crm_visits
  for each row execute function public.crm_meeting_visit_trg();

-- Two functions that already live in the database get one condition each.
do $$
declare f text; a text; b text;
begin
  -- the bot says "recorded, the team will confirm" some seconds after the system wrote the visit: that visit is not an answer
  f := pg_get_functiondef('public.crm_meeting_put(text, text, text, text, text, timestamptz, timestamptz)'::regprocedure);
  a := 'where tail9 = p_tail9 and cancelled_at is null and at > p_ts - interval ''1 hour'' and (v_at is null or at = v_at)';
  b := 'where tail9 = p_tail9 and cancelled_at is null and "by" is distinct from ''auto'' and at > p_ts - interval ''1 hour'' and (v_at is null or at = v_at)';
  if position(b in f) = 0 then
    if position(a in f) = 0 then raise exception 'crm_meeting_put changed: check it before this file'; end if;
    execute replace(f, a, b);
  end if;

  f := pg_get_functiondef('public.crm_visit_lead_stage()'::regprocedure);
  a := 'if v_id is null then return new; end if;';
  b := a || E'\n  if new."by" = ''auto'' and new.attended is null and new.cancelled_at is null\n     and exists (select 1 from crm_meeting_requests q where q.tail9 = new.tail9 and q.closed_at is null) then return new; end if; -- waits for a person';
  if position('waits for a person' in f) = 0 then
    if position(a in f) = 0 then raise exception 'crm_visit_lead_stage changed: check it before this file'; end if;
    execute replace(f, a, b);
  end if;
end $$;

revoke all on function public.crm_meeting_close(bigint, text, text, text), public.crm_meeting_visit_trg() from public, anon, authenticated;
