-- Printing anything on the office Canon from a staff Claude (Aviv 28.12.2026: "אני רוצה שמשה יוכל להדפיס. מה שהוא רוצה
-- מהמדפסת בעסק", "דרך הקלוד שלו"). Two roads, the same for all four staff users, and only when the person asks (21.12.2026):
--   text  - what Claude wrote (list, letter, table, sign): the connector tool print_page builds the page and queues it;
--   file  - a PDF or pictures of the person's own: crm/print.html, opened from the link print_page gives, queues it here.
-- Both become the two print tasks the office worker already runs (print_html, print_file). Nothing goes to Priority.
-- What was printed is not kept: crm_print_sweep() empties old print jobs and names the old files for the connector to remove.
-- No DROP, no DELETE.
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('print-files', 'print-files', false, 10485760, array['application/pdf']) on conflict (id) do nothing;

do $pol$ begin
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'print_files_ins') then
    create policy print_files_ins on storage.objects for insert to authenticated
      with check (bucket_id = 'print-files' and (storage.foldername(name))[1] = auth.uid()::text and public.crm_me() is not null);
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname = 'print_files_read') then
    create policy print_files_read on storage.objects for select to authenticated
      using (bucket_id = 'print-files' and (storage.foldername(name))[1] = auth.uid()::text and public.crm_me() is not null);
  end if;
end $pol$;

-- what the connector already knows (title, copies) for the page; only the card's own person, for a day
create or replace function public.crm_print_slot(p_id uuid) returns jsonb
language sql stable security definer set search_path to 'public' as $$
  select c.act -> 'do' from crm_mcp_cards c
  where c.id = p_id and c.kind = 'print' and c.state = 'new' and c.email = lower(crm_me()) and c.created_at > now() - interval '24 hours'
$$;
revoke all on function public.crm_print_slot(uuid) from public, anon;
grant execute on function public.crm_print_slot(uuid) to authenticated;

-- how many free prints this person sent today (Israel day), from both roads
create or replace function public.crm_print_free_today(p_email text) returns integer
language sql stable security definer set search_path to 'public' as $$
  select count(*)::int from priority_jobs
  where idempotency_key like 'crm\_print\_free:%' and requested_by = 'crm-print:' || lower(p_email)
    and created_at >= date_trunc('day', now() at time zone 'Asia/Jerusalem') at time zone 'Asia/Jerusalem'
$$;
revoke all on function public.crm_print_free_today(text) from public, anon, authenticated;
grant execute on function public.crm_print_free_today(text) to service_role;

-- the person's own file to the printer. p: {key, title, copies, card?, path + url (one PDF) | images: [data:image/jpeg;base64,...]}
create or replace function public.crm_print_file_add(p jsonb) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare
  me text := lower(crm_me()); st record; v_title text; v_copies int; v_key text := p ->> 'key'; v_path text := p ->> 'path'; v_url text := p ->> 'url';
  prm jsonb; jid uuid; v_html text := ''; x text; n int := 0; v_idem text; took uuid;
begin
  if me is null then raise exception 'not allowed' using errcode = '42501'; end if;
  if v_key is null or v_key !~ '^[0-9a-fA-F-]{36}$' then return jsonb_build_object('refused', 'משהו השתבש. לרענן את הדף ולנסות שוב.'); end if;
  v_idem := 'crm_print_free:' || me || ':file:' || lower(v_key);
  perform pg_advisory_xact_lock(hashtext('crm_print_free:' || me));
  -- the same press again (a lost answer): the same job, nothing prints twice
  select id into jid from priority_jobs where idempotency_key = v_idem;
  if found then return jsonb_build_object('ok', true, 'job', jid); end if;
  select print_on, print_file_on into st from crm_settings limit 1;
  if not coalesce(st.print_on, false) or not coalesce(st.print_file_on, false) then return jsonb_build_object('refused', 'ההדפסה מהמערכת כבויה כרגע.'); end if;
  if crm_print_free_today(me) >= 60 then return jsonb_build_object('refused', 'הגעת ל-60 הדפסות היום. מחר ממשיכים.'); end if;
  v_title := coalesce(nullif(btrim(left(regexp_replace(coalesce(p ->> 'title', ''), '[[:cntrl:]]', ' ', 'g'), 80)), ''), 'קובץ');
  v_copies := least(greatest(case when p ->> 'copies' ~ '^[0-9]{1,2}$' then (p ->> 'copies')::int else 1 end, 1), 3);   -- the office worker's limit
  if v_path is not null then
    if v_path !~ ('^' || auth.uid()::text || '/[0-9a-f-]{36}\.pdf$')
       or v_url is null or position('https://ppnjosyraosrdephsksu.supabase.co/storage/v1/object/sign/print-files/' || v_path || '?token=' in v_url) <> 1
       or length(v_url) > 2000
       or not exists (select 1 from storage.objects where bucket_id = 'print-files' and name = v_path and created_at > now() - interval '15 minutes') then
      return jsonb_build_object('refused', 'הקובץ לא נשמר. לנסות שוב.');
    end if;
    prm := jsonb_build_object('task', 'print_file', 'url', v_url, 'file', v_path);
  else
    if jsonb_typeof(p -> 'images') is distinct from 'array' or jsonb_array_length(p -> 'images') not between 1 and 10 then return jsonb_build_object('refused', 'לא נבחר קובץ.'); end if;
    if octet_length(p::text) > 9000000 then return jsonb_build_object('refused', 'התמונות גדולות מדי. לשלוח פחות תמונות בכל פעם.'); end if;
    for x in select jsonb_array_elements_text(p -> 'images') loop
      if x !~ '^data:image/jpeg;base64,[A-Za-z0-9+/]+={0,2}$' then return jsonb_build_object('refused', 'התמונה לא נקראה. לנסות תמונה אחרת.'); end if;
      n := n + 1;
      v_html := v_html || '<div class="p"><img alt="" src="' || x || '"></div>';
    end loop;
    prm := jsonb_build_object('task', 'print_html', 'html', '<!doctype html><html lang="he" dir="rtl"><head><meta charset="utf-8"><title>print</title><style>@page{size:A4;margin:10mm}html,body{margin:0}.p{height:276mm;display:flex;align-items:center;justify-content:center;overflow:hidden}.p+.p{break-before:page}img{display:block;max-width:190mm;max-height:276mm}</style></head><body>' || v_html || '</body></html>');
  end if;
  if p ->> 'card' ~ '^[0-9a-fA-F-]{36}$' then   -- a link prints once
    update crm_mcp_cards set state = 'done', done_at = now(), result = 'print' where id = (p ->> 'card')::uuid and email = me and kind = 'print' and state = 'new' returning id into took;
    if took is null then return jsonb_build_object('refused', 'הקישור הזה כבר שימש להדפסה. לבקש מקלוד קישור חדש.'); end if;
  end if;
  insert into priority_jobs (type, params, requested_by, priority, idempotency_key, max_attempts)
    values ('custom', prm || jsonb_build_object('title', v_title, 'copies', v_copies, 'print_to', 'canon'), 'crm-print:' || me, 2, v_idem, 2) returning id into jid;
  insert into crm_audit (who, action, detail) values (me, 'print_request', jsonb_build_object('job', jid, 'title', v_title, 'copies', v_copies, 'kind', case when v_path is null then 'images' else 'pdf' end, 'pages', nullif(n, 0), 'via', case when p ? 'card' then 'mcp' else 'crm' end));
  return jsonb_build_object('ok', true, 'job', jid);
end $$;
revoke all on function public.crm_print_file_add(jsonb) from public, anon;
grant execute on function public.crm_print_file_add(jsonb) to authenticated;

-- where the print stands, for the page: only the person's own job
-- (28.12.2026: first released as crm_print_job(uuid). The office print already has crm_print_job(p_id bigint), and the API cannot
-- choose between two functions with the same name and argument, so the page got no answer. The name is now its own.)
do $ren$ begin
  if to_regprocedure('public.crm_print_job(uuid)') is not null and to_regprocedure('public.crm_print_state(uuid)') is null then
    alter function public.crm_print_job(uuid) rename to crm_print_state;
  end if;
end $ren$;
create or replace function public.crm_print_state(p_id uuid) returns text
language sql stable security definer set search_path to 'public' as $$
  select status from priority_jobs where id = p_id and requested_by = 'crm-print:' || lower(crm_me()) and idempotency_key like 'crm\_print\_free:%'
$$;
revoke all on function public.crm_print_state(uuid) from public, anon;
grant execute on function public.crm_print_state(uuid) to authenticated;

-- two days after the print its content is emptied (title, time and result stay); returns the old files still in the bucket
create or replace function public.crm_print_sweep() returns text[]
language plpgsql security definer set search_path to 'public' as $$
declare v text[];
begin
  update priority_jobs set params = params - 'html' - 'url' - 'file'
   where idempotency_key like 'crm\_print\_free:%' and status in ('done', 'failed', 'cancelled', 'blocked')
     and created_at < now() - interval '2 days' and (params ? 'html' or params ? 'url');
  select array_agg(name) into v from (select name from storage.objects where bucket_id = 'print-files' and created_at < now() - interval '2 days' order by created_at limit 50) o;
  return coalesce(v, '{}');
end $$;
revoke all on function public.crm_print_sweep() from public, anon, authenticated;
grant execute on function public.crm_print_sweep() to service_role;
