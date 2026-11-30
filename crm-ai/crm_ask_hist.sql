-- One chat conversation per staff member (Aviv 30.11.2026: "every user has history and memory"). Migration crm_ask_hist.
-- The conversation follows the person between screens and devices: the chat page saves it after every answer or press, and
-- loads it when it opens. Each person reads and writes only their own row (by the signed-in email, crm_me()); nobody
-- else's conversation is reachable from the page. "שיחה חדשה" empties it. Work only: what the staff typed to the chat and
-- what it answered. Kept until replaced; the row holds at most the last 60 messages.

create table if not exists public.crm_ask_hist (
  email text primary key,
  hist jsonb not null default '[]'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.crm_ask_hist enable row level security;
revoke all on public.crm_ask_hist from anon, authenticated;

create or replace function public.crm_ask_hist_get() returns jsonb
language plpgsql stable security definer set search_path to 'public' as $$
declare me text := public.crm_me(); h jsonb;
begin
  if me is null then return null; end if;
  select jsonb_build_object('hist', hist, 'at', updated_at) into h from crm_ask_hist where email = lower(me);
  return coalesce(h, jsonb_build_object('hist', '[]'::jsonb, 'at', null));
end $$;

create or replace function public.crm_ask_hist_put(p jsonb) returns boolean
language plpgsql security definer set search_path to 'public' as $$
declare me text := public.crm_me(); h jsonb := coalesce(p, '[]'::jsonb);
begin
  if me is null then raise exception 'ASK: הכניסה פגה'; end if;
  if jsonb_typeof(h) <> 'array' then raise exception 'ASK: bad'; end if;
  if pg_column_size(h) > 400000 then raise exception 'ASK: too big'; end if;
  if jsonb_array_length(h) > 60 then
    h := (select coalesce(jsonb_agg(x order by i), '[]'::jsonb) from jsonb_array_elements(h) with ordinality e(x, i) where i > jsonb_array_length(h) - 60);
  end if;
  insert into crm_ask_hist (email, hist, updated_at) values (lower(me), h, now())
    on conflict (email) do update set hist = excluded.hist, updated_at = now();
  return true;
end $$;

revoke all on function public.crm_ask_hist_get() from public, anon;
revoke all on function public.crm_ask_hist_put(jsonb) from public, anon;
grant execute on function public.crm_ask_hist_get() to authenticated;
grant execute on function public.crm_ask_hist_put(jsonb) to authenticated;
