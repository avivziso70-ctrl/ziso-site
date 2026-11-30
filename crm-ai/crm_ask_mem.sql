-- What the chat remembers about each staff member (Aviv 30.11.2026: "every user has history and memory"). Migration crm_ask_mem.
-- Work only. A note is written when the staff member says "תזכור ש..." in the chat (crm-ask, tool remember), and the
-- chat reads that person's notes with every question. Each person sees and deletes only their own notes, from the chat
-- ("מה קלוד זוכר עליי"). A deleted note is gone, it is not kept anywhere. Nobody else's notes are reachable from the page;
-- crm-ask reads only the notes of the signed-in person it answers.
-- crm_staff_notice: the date each person saw the notice about what is kept (once, on first use of the chat).

create table if not exists public.crm_ask_mem (
  id bigint generated always as identity primary key,
  email text not null,
  fact text not null check (length(fact) between 2 and 300),
  created_at timestamptz not null default now()
);
create index if not exists crm_ask_mem_email on public.crm_ask_mem (email, created_at desc);
alter table public.crm_ask_mem enable row level security;
revoke all on public.crm_ask_mem from anon, authenticated;

create table if not exists public.crm_staff_notice (
  email text not null,
  kind text not null,
  version int not null default 1,
  acked_at timestamptz not null default now(),
  primary key (email, kind)
);
alter table public.crm_staff_notice enable row level security;
revoke all on public.crm_staff_notice from anon, authenticated;

create or replace function public.crm_ask_mem_list() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare me text := lower(public.crm_me());
begin
  if me is null then return null; end if;
  return jsonb_build_object(
    'mem', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'fact', fact, 'at', created_at) order by created_at desc) from crm_ask_mem where email = me), '[]'::jsonb),
    'notice', (select jsonb_object_agg(kind, jsonb_build_object('v', version, 'at', acked_at)) from crm_staff_notice where email = me));
end $$;

create or replace function public.crm_ask_mem_forget(p_id bigint) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare me text := lower(public.crm_me()); n int;
begin
  if me is null then raise exception 'ASK: הכניסה פגה'; end if;
  if p_id is null then delete from crm_ask_mem where email = me; else delete from crm_ask_mem where email = me and id = p_id; end if;
  get diagnostics n = row_count; return n > 0;
end $$;

create or replace function public.crm_staff_notice_ack(p_kind text, p_version int) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare me text := lower(public.crm_me());
begin
  if me is null then raise exception 'ASK: הכניסה פגה'; end if;
  if p_kind not in ('chat_memory', 'performance') then raise exception 'ASK: bad'; end if;
  insert into crm_staff_notice (email, kind, version, acked_at) values (me, p_kind, coalesce(p_version, 1), now())
    on conflict (email, kind) do update set version = excluded.version, acked_at = now();
  return true;
end $$;

revoke all on function public.crm_ask_mem_list() from public, anon;
revoke all on function public.crm_ask_mem_forget(bigint) from public, anon;
revoke all on function public.crm_staff_notice_ack(text, int) from public, anon;
grant execute on function public.crm_ask_mem_list() to authenticated;
grant execute on function public.crm_ask_mem_forget(bigint) to authenticated;
grant execute on function public.crm_staff_notice_ack(text, int) to authenticated;
