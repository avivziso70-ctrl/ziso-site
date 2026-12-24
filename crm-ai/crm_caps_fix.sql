-- Apply on databases with an older crm_caps (or before either feature migration).
-- Only replaces the read-only capability report. No data changes or feature activation.
-- The definition is identical in crm_line_release.sql and crm_journal.sql; keep all three in sync.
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
