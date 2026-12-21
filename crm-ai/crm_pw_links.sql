-- A one-time link with which a staff member sets their own CRM password (Aviv 21.12.2026: Moshe did not know his password;
-- nobody may read or type another person's password). Only the owner makes a link (crm/setpw.html, signed in), for a
-- staff member who is not an owner. The link holds a random token; only its SHA-256 is kept here. It works once, for 24
-- hours, and a new link cancels the older ones of that person. The password itself is set by the edge function crm-setpw
-- (service role) and never passes through this table. No DROP.
create table if not exists public.crm_pw_links (
  id bigint generated always as identity primary key,
  token_hash text not null unique,
  email text not null,
  created_by text not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default now() + interval '24 hours',
  used_at timestamptz
);
alter table public.crm_pw_links enable row level security;   -- no policies: only the functions below and the service role

create or replace function public.crm_pw_link_make(p_email text) returns text
language plpgsql security definer set search_path to 'public', 'extensions' as $fn$
declare me text := public.crm_me(); who public.crm_staff; tok text;
begin
  if me is null or not exists (select 1 from crm_staff s where lower(s.email) = lower(me) and s.role = 'owner' and s.active) then
    raise exception 'not allowed' using errcode = '42501';
  end if;
  select * into who from crm_staff s where lower(s.email) = lower(trim(p_email)) and s.active;
  if not found or who.role = 'owner' then raise exception 'not allowed' using errcode = '42501'; end if;
  update crm_pw_links set expires_at = now() where lower(email) = lower(who.email) and used_at is null and expires_at > now();
  tok := encode(gen_random_bytes(24), 'hex');
  insert into crm_pw_links (token_hash, email, created_by) values (encode(digest(tok, 'sha256'), 'hex'), who.email, me);
  insert into crm_audit (who, action, detail) values (me, 'pw_link_make', jsonb_build_object('for', who.email));
  return tok;
end $fn$;
revoke all on function public.crm_pw_link_make(text) from public, anon;
grant execute on function public.crm_pw_link_make(text) to authenticated;

-- the owner's list on crm/setpw.html: who can get a link
create or replace function public.crm_pw_link_staff() returns table (name text, email text)
language sql stable security definer set search_path to 'public' as $fn$
  select s.name, s.email from crm_staff s
   where s.active and s.role <> 'owner'
     and exists (select 1 from crm_staff o where lower(o.email) = lower(public.crm_me()) and o.role = 'owner' and o.active)
   order by s.name;
$fn$;
revoke all on function public.crm_pw_link_staff() from public, anon;
grant execute on function public.crm_pw_link_staff() to authenticated;
