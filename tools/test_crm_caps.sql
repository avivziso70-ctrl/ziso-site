-- Regression tests for the capability report, with deliberately small fake schemas.
-- This is ONLY for a freshly created disposable database named crm_caps_test.
\set ON_ERROR_STOP on
begin;
do $$
begin
  if current_database() <> 'crm_caps_test' or exists (
    select 1 from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r','p','v','m','f')
  ) then raise exception 'Use a fresh disposable crm_caps_test database only'; end if;
end $$;
create role anon;
create role authenticated;
create role service_role;

\ir ../crm-ai/crm_caps_fix.sql
create function pg_temp.expect_caps(m int, l int, s int, j int) returns void language plpgsql as $$
declare got jsonb := public.crm_caps(); wanted jsonb := jsonb_build_object('mark_out',m,'line_release',l,'safe_save',s,'journal',j);
begin
  if got is distinct from wanted then raise exception 'Expected %, got %', wanted, got; end if;
end $$;
select pg_temp.expect_caps(0,0,0,0);

-- Old database: conditional saves can work; neither new migration is present.
create table public.crm_deals (id bigint, lines jsonb, updated_at timestamptz not null default now());
create table public.crm_takings (id bigint, deal_id bigint, goods_taken boolean, goods_items jsonb, cancelled_at timestamptz);
select pg_temp.expect_caps(0,0,1,0);

-- Journal first, including incomplete journal setup. It must not enable line release or mark_out.
savepoint before_journal;
create table public.crm_journal (id bigint);
select pg_temp.expect_caps(0,0,1,0);
create function public.crm_deal_history(bigint,text,integer) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_journal_feed(bigint,integer,text,text,date) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_journal_show(jsonb) returns jsonb language sql as $$ select $1 $$;
create function public.crm_journal_row() returns trigger language plpgsql as $$ begin return null; end $$;
create trigger crm_journal_trg after insert or update or delete on public.crm_deals for each row execute function public.crm_journal_row();
select pg_temp.expect_caps(0,0,1,0);
create trigger crm_journal_trg after insert or update or delete on public.crm_takings for each row execute function public.crm_journal_row();
select pg_temp.expect_caps(0,0,1,1);
alter table public.crm_deals disable trigger crm_journal_trg;
select pg_temp.expect_caps(0,0,1,0);
rollback to savepoint before_journal;

-- Line release first, without the journal recording. Functions alone do not enable mark_out.
create function public.crm_taking_mark_out(bigint,jsonb) returns jsonb language sql as $$ select '{}'::jsonb $$;
select pg_temp.expect_caps(0,0,1,0);
alter table public.crm_takings add column marked_at timestamptz;
select pg_temp.expect_caps(1,0,1,0);

-- A half-installed v2 has the same RPC signature; never advertise a missing column write.
create or replace function public.crm_taking_mark_out(bigint,jsonb) returns jsonb language plpgsql as $$
begin update public.crm_takings set mark_miss = '[]'::jsonb; return '{}'::jsonb; end $$;
select pg_temp.expect_caps(0,0,1,0);
alter table public.crm_takings add column mark_miss jsonb, add column mark_miss_done_at timestamptz,
  add column mark_miss_done_by text, add column mark_miss_note text;
select pg_temp.expect_caps(1,0,1,0);
create function public.crm_taking_miss_close(bigint,text) returns jsonb language sql as $$ select '{}'::jsonb $$;
select pg_temp.expect_caps(2,0,1,0);

-- Separate release capability: every endpoint and the exception loop must exist.
create table public.crm_stock_moves(lid text);
create function public.crm_deal_release(bigint) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_deal_lines_out_sys(bigint) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_sumit_lines_live() returns boolean language sql as $$ select false $$;
create function public.crm_invoiced_by_line(text) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_line_release_loops() returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_open_loops() returns jsonb language sql as $$ select '{}'::jsonb $$;
select pg_temp.expect_caps(2,0,1,0);
create or replace function public.crm_open_loops() returns jsonb language sql as $$ select public.crm_line_release_loops() $$;
select pg_temp.expect_caps(2,2,1,0);
-- Now install the journal after line release; mark_out and release must stay enabled.
create table public.crm_journal (id bigint);
create function public.crm_deal_history(bigint,text,integer) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_journal_feed(bigint,integer,text,text,date) returns jsonb language sql as $$ select '{}'::jsonb $$;
create function public.crm_journal_show(jsonb) returns jsonb language sql as $$ select $1 $$;
create function public.crm_journal_row() returns trigger language plpgsql as $$ begin return null; end $$;
create trigger crm_journal_trg after insert or update or delete on public.crm_deals for each row execute function public.crm_journal_row();
create trigger crm_journal_trg after insert or update or delete on public.crm_takings for each row execute function public.crm_journal_row();
select pg_temp.expect_caps(2,2,1,1);

-- Reapplying the fix is additive and idempotent. The staff may read it, anonymous visitors may not.
\ir ../crm-ai/crm_caps_fix.sql
select pg_temp.expect_caps(2,2,1,1);
set local role authenticated;
do $$
begin
  if public.crm_caps() <> '{"mark_out":2,"line_release":2,"safe_save":1,"journal":1}'::jsonb then
    raise exception 'Unexpected capabilities under authenticated role';
  end if;
end $$;
reset role;
do $$
begin
  if has_function_privilege('anon', 'public.crm_caps()', 'EXECUTE') then
    raise exception 'Unexpected anon capability access';
  end if;
end $$;
rollback;
