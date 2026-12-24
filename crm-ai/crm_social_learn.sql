-- Two things Aviv asked for on 21.12.2026.
--
-- 1. "שיר אחראית על הקידום ברשתות. שהדואט שלה יקפיד להציק לה בנושא". Content for the social networks becomes an open item
--    of the person who owns it (crm_chase_kind 'social'), whenever no new picture or video reached the content library
--    (marketing_media) for crm_chase_conf.social_days days (0 = off). It closes by itself when something new arrives. It
--    rides on the same reminders as every other item: one card a day in working hours, and the follow-up line of the
--    person's own Claude. crm_chase_conf.social_ask holds what marketing needs most right now, in one sentence.
--    No scoring and no comparing of people: it only says how long the library has been waiting.
-- 2. "המידע שנצבר משיחות הוואטסאפ השוטפות של העסק גם רלוונטי למאגר הזיכרון": crm-learn reads the day's WhatsApp once a
--    day and saves business facts into the shared memory (crm-ai/learn/index.ts). crm_ai_settings.learn_on is its switch.
-- No DROP.
alter table public.crm_ai_settings add column if not exists learn_on boolean not null default true;
alter table public.crm_chase_conf add column if not exists social_days int not null default 2;
alter table public.crm_chase_conf add column if not exists social_ask text;

insert into public.crm_chase_kind (kind, email)
select 'social', lower(s.email) from public.crm_staff s where s.active and s.name = 'שיר'
on conflict (kind) do nothing;

create or replace function public.crm_chase_items()
 returns table(item text, kind text, label text, title text, opened_at timestamp with time zone, link text, email text)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  with staff as (select lower(email) email, name, role from crm_staff where active),
  loops as (
    select 'loop:' || l.kind || ':' || l.ref item, l.kind, l.label, l.title, l.opened_at, l.link, l.owner
    from crm_open_loops() l
    where l.stuck and l.kind not in ('po_ack', 'po_cancel')
      and not exists (select 1 from crm_loop_alerts a join crm_tasks t on t.id = a.task_id where a.kind = l.kind and a.ref = l.ref and t.done_at is not null)
  )
  select l.item, l.kind, l.label, l.title, l.opened_at, l.link,
         coalesce((select s.email from staff s where l.owner = s.name or l.owner ilike s.name || ' %' order by length(s.name) desc limit 1),
                  (select lower(k.email) from crm_chase_kind k where k.kind = l.kind and l.owner <> 'הנהלה'),
                  (select lower(o.email) from crm_chase_owner o where o.owner = l.owner),
                  (select lower(o.email) from crm_chase_owner o where o.owner = '*'))
  from loops l
  union all
  select 'task:' || t.id, 'task', 'משימה', coalesce(nullif(btrim(t.short), ''), left(regexp_replace(t.text, '\s+', ' ', 'g'), 140)), coalesce(t.due, t.at), 'today', lower(t.assigned_to)
  from crm_tasks t
  where t.done_at is null and t.assigned_to like '%@%' and t.due < now() - interval '1 hour' and t.at > now() - interval '30 days'
    and exists (select 1 from staff s where s.email = lower(t.assigned_to))
  union all
  -- content for the social networks: open while the content library got nothing new for social_days days
  select 'social:' || coalesce(to_char(m.last_at at time zone 'Asia/Jerusalem', 'YYYY-MM-DD'), 'start'), 'social', 'קידום ברשתות',
         case when m.last_at is null then 'עוד לא הגיעו תמונות או סרטונים לספריית התוכן'
              when (now() at time zone 'Asia/Jerusalem')::date - (m.last_at at time zone 'Asia/Jerusalem')::date <= 1 then 'מאתמול לא הגיעו תמונות או סרטונים חדשים לספריית התוכן'
              else ((now() at time zone 'Asia/Jerusalem')::date - (m.last_at at time zone 'Asia/Jerusalem')::date) || ' ימים בלי תמונות או סרטונים חדשים בספריית התוכן' end
           || '. ' || coalesce(nullif(btrim(cf.social_ask), ''), 'לשלוח היום 2-3 צילומים: עבודה שהסתיימה, מוצר חדש באולם או טיפ קצר'),
         coalesce(m.last_at, now() - interval '3 days'), 'media.html', lower(k.email)
  from crm_chase_kind k
  join crm_chase_conf cf on cf.id = 1
  cross join lateral (select max(coalesce(mm.ts, mm.created_at)) last_at from marketing_media mm) m
  where k.kind = 'social' and cf.social_days > 0
    and (m.last_at is null or m.last_at < now() - make_interval(days => cf.social_days))
    and exists (select 1 from staff s where s.email = lower(k.email))
$function$;

-- what marketing needs most right now (the marketing thread's sentence of 21.12.2026); kept when one is already set
update public.crm_chase_conf set social_ask = 'לשלוח היום סרטון אנכי קצר (10-15 שניות) או 2-3 תמונות מעבודה שהסתיימה או מהאולם, ואם יש גם תמונת ''לפני'' או הדמיה שהכנת ללקוח, אז גם אותן, בלי פנים של לקוחות ובלי מחירים על המסך' where id = 1 and social_ask is null;

-- once a day, after the working day (19:10 in winter, 20:10 in summer), Sunday to Friday
select cron.schedule($j$crm-learn$j$, $c$10 17 * * 0-5$c$, $q$select net.http_post(url := $u$https://ppnjosyraosrdephsksu.supabase.co/functions/v1/crm-learn$u$, headers := jsonb_build_object($h$content-type$h$, $h$application/json$h$, $h$x-hook-token$h$, (select hook_token from public.crm_push_keys where id = 1)), body := $b${}$b$::jsonb, timeout_milliseconds := 150000)$q$);
