-- Morning list on paper (asked by the CEO thread 1.12.2026: nobody ticks the list on the "היום" screen, so print it every working
-- day at 07:45 on the Canon next to the main PC). One A4 page: a tick box, who, phone and one action per row.
-- Rules: no sums of money and no part numbers on the paper (it lies in a showroom). The paper line comes from crm_tasks.short
-- ("מי: מה לעשות", written by whoever loads the list). A row without short never prints its full text: only the name before the
-- first colon and a pointer to the screen. Any "₪ 1,234" that slips into short is removed.
-- Printing: the office robot (משרד 2, always on, already prints on the Canon) gets a priority_jobs row type 'custom',
-- params.task = 'print_html' with the ready page in params.html. No Priority login is involved, so the 20:00 rule does not apply.
-- Off until Aviv says yes AND the robot knows the task: crm_settings.morning_print_on (default false). No DROP, no DELETE.

alter table public.crm_tasks add column if not exists short text;
comment on column public.crm_tasks.short is 'Paper line for the printed morning list: "who: what to do". No sums, no part numbers.';
alter table public.crm_settings add column if not exists morning_print_on boolean not null default false;

create or replace function public.crm_sheet_esc(t text) returns text language sql immutable as $$
  select replace(replace(replace(replace(coalesce(t, ''), '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;')
$$;

create or replace function public.crm_morning_sheet_html(p_day date default null) returns text
language plpgsql stable security definer set search_path to 'public' as $fn$
declare
  d date := coalesce(p_day, (now() at time zone 'Asia/Jerusalem')::date);
  max_rows constant int := 52;                       -- more than this cannot stay readable on one page
  days constant text[] := array['ראשון', 'שני', 'שלישי', 'רביעי', 'חמישי', 'שישי', 'שבת'];
  money constant text := '(כ-)?₪ ?[0-9][0-9,.]*';
  total int; n int := 0; g int := 0; p int;
  h numeric; fs numeric; box numeric;
  body text := ''; last_grp text; who text; what text; phone text; foot text;
  r record;
begin
  select count(*) into total from crm_tasks t
   where t.grp is not null and t.done_at is null and (t.due at time zone 'Asia/Jerusalem')::date <= d;
  if total = 0 then return null; end if;

  for r in
    select t.grp, t.tail9, t.text, nullif(btrim(t.short), '') as s
      from crm_tasks t
     where t.grp is not null and t.done_at is null and (t.due at time zone 'Asia/Jerusalem')::date <= d
     order by t.ord nulls last, t.id
     limit max_rows
  loop
    if r.s is not null then
      p := position(':' in r.s);
      if p > 1 then who := left(r.s, p - 1); what := substr(r.s, p + 1); else who := ''; what := r.s; end if;
    else
      p := position(':' in r.text);
      who := case when p between 2 and 46 then regexp_replace(left(r.text, p - 1), '\s*\([^)]*\)', '', 'g') else '' end;
      what := 'הפרטים במסך "היום"';
    end if;
    who := btrim(regexp_replace(who, money, '', 'g'));
    what := btrim(regexp_replace(what, money, '', 'g'));
    phone := case
      when r.tail9 is null then ''
      when r.tail9 ~ '^5[0-9]{8}$' then '0' || left(r.tail9, 2) || '-' || substr(r.tail9, 3)
      when r.tail9 like '0%' then r.tail9
      else '0' || r.tail9 end;

    if r.grp is distinct from last_grp then
      body := body || '<tr class="g"><td colspan="4">' || crm_sheet_esc(r.grp) || '</td></tr>';
      last_grp := r.grp; g := g + 1;
    end if;
    body := body || '<tr><td class="cb"><i></i></td><td class="who">' || crm_sheet_esc(who) || '</td><td class="ph">' || phone
                 || '</td><td>' || crm_sheet_esc(what) || '</td></tr>';
    n := n + 1;
  end loop;

  -- one page: the row height shrinks with the number of rows (A4 minus margins, title and footer leaves about 256 mm)
  h := round(least(8.5, 256.0 / (n + g * 1.4)), 2);
  fs := round(least(12.5, h * 1.8), 1);
  box := round(least(4.4, h - 1.5), 2);
  foot := 'לשימוש הצוות בלבד. לא להשאיר על הדלפק.'
       || case when total > n then ' יש עוד ' || (total - n) || ' שורות במסך "היום".' else '' end;

  return '<!doctype html><html lang="he" dir="rtl"><head><meta charset="utf-8"><title>רשימת הבוקר ' || to_char(d, 'FMDD.FMMM.YYYY')
    || '</title><style>'
    || '@page{size:A4;margin:9mm 10mm}*{box-sizing:border-box}'
    || 'body{margin:0;font-family:"Segoe UI",Arial,"Liberation Sans",sans-serif;color:#000;font-size:' || fs || 'pt}'
    || '.top{display:flex;justify-content:space-between;align-items:baseline;border-bottom:.6mm solid #000;padding-bottom:1.2mm}'
    || 'h1{margin:0;font-size:16pt;font-weight:700}.top span{font-size:11pt}'
    || 'table{width:100%;border-collapse:collapse;table-layout:fixed}'
    || 'td{height:' || h || 'mm;padding:0 1.2mm;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;vertical-align:middle;border-bottom:.15mm solid #888}'
    || '.cb{padding:0}.cb i{display:block;width:' || box || 'mm;height:' || box || 'mm;border:.35mm solid #000}'
    || '.who{font-weight:600}.ph{direction:ltr;text-align:right}'
    || '.g td{height:' || round(h * 1.4, 2) || 'mm;vertical-align:bottom;padding:0 0 .7mm;font-weight:700;border-bottom:.35mm solid #000}'
    || '.foot{margin-top:2mm;font-size:8.5pt}'
    || '</style></head><body>'
    || '<div class="top"><h1>רשימת הבוקר</h1><span>יום ' || days[extract(dow from d)::int + 1] || ', ' || to_char(d, 'FMDD.FMMM.YYYY') || '</span></div>'
    || '<table><colgroup><col style="width:7mm"><col style="width:50mm"><col style="width:30mm"><col></colgroup>' || body || '</table>'
    || '<div class="foot">' || crm_sheet_esc(foot) || '</div>'
    || '</body></html>';
end $fn$;
revoke all on function public.crm_morning_sheet_html(date) from public, anon, authenticated;

-- 07:45 in Israel on working days. pg_cron runs in UTC, so the job fires at 04:45 and 05:45 UTC and the function lets through
-- only the one that is 07:45 in Israel (summer and winter time). One sheet per day.
create or replace function public.crm_morning_print_run() returns text
language plpgsql security definer set search_path to 'public' as $fn$
declare
  il timestamp := now() at time zone 'Asia/Jerusalem';
  d date := il::date;
  page text; j uuid;
begin
  if not coalesce((select morning_print_on from crm_settings order by id limit 1), false) then return 'off'; end if;
  if extract(hour from il) <> 7 or extract(dow from d) = 6 then return 'not now'; end if;
  if exists (select 1 from priority_jobs where idempotency_key = 'morning_sheet:' || d) then return 'already'; end if;
  page := crm_morning_sheet_html(d);
  if page is null then return 'empty'; end if;
  insert into priority_jobs (type, params, requested_by, priority, idempotency_key, max_attempts)
  values ('custom', jsonb_build_object('task', 'print_html', 'title', 'רשימת הבוקר ' || to_char(d, 'FMDD.FMMM.YYYY'),
                                       'html', page, 'print_to', 'canon', 'copies', 1),
          'crm:morning-sheet', 2, 'morning_sheet:' || d, 2)
  returning id into j;
  return j::text;
end $fn$;
revoke all on function public.crm_morning_print_run() from public, anon, authenticated;

select cron.schedule('crm-morning-sheet', '45 4,5 * * 0-5', 'select public.crm_morning_print_run()');
