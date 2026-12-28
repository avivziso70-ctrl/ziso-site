-- The till and the counter terminal (Aviv 9.12.2026: "מסוף קופה מהירה גם במחשב משרד ראשי... מחובר לשם מסוף פיזי של
-- טרנזילה. הייתי רוצה שהוא יתממשק לחלוטין עם המערכות שלנו").
-- A card charge made on the physical terminal is picked in the till from Tranzila's own list of the day (edge function
-- crm-refund, action "list"); the till row then carries the number Tranzila gave that charge. Two things follow:
--   1. the amount in the till is the amount that was really charged (nobody types it a second time);
--   2. one charge can be written down only once, whoever is at the till.
-- A charge that is not in the list can still be written by hand: both columns then stay empty, as before.
alter table public.crm_takings add column if not exists tz_index text;   -- Tranzila's running number of the charge
alter table public.crm_takings add column if not exists tz_day date;     -- the day of the charge (Israel)

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.crm_takings'::regclass and conname = 'crm_takings_tz_shape') then
    alter table public.crm_takings add constraint crm_takings_tz_shape
      check (tz_index is null or (tz_index ~ '^[0-9]{1,12}$' and tz_day is not null and method = 'card_terminal'));
  end if;
end $$;

-- a cancelled row lets go of its charge, so a mistake can be written again
create unique index if not exists crm_takings_tz_once on public.crm_takings (tz_index) where tz_index is not null and cancelled_at is null;

comment on column public.crm_takings.tz_index is 'Tranzila transaction index of the terminal charge this row records (till picks it from the day list); null = typed by hand';
