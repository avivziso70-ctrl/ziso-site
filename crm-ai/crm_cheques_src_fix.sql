-- Fix of crm_pay_papers.sql (live 22.12.2026 20:18): photographing a NEW cheque failed with "record po is not assigned yet".
-- plpgsql reads po.amount even when src is null, so the test on the joined payment has to stand inside its own IF.
-- Found by sys_selftest(). Running it again changes nothing.
do $patch$
declare f text := pg_get_functiondef('public.crm_cheques_save(jsonb)'::regprocedure); a text; b text;
begin
  a := 'if src is not null and (tot > po.amount or (tot <> po.amount and not po.mixed)) then';
  if position(a in f) > 0 then
    f := replace(f, a, 'if src is not null then if tot > po.amount or (tot <> po.amount and not po.mixed) then');
    a := E'trim(to_char(po.amount, ''FM999G999G990D00''));\n  end if;'; b := E'trim(to_char(po.amount, ''FM999G999G990D00''));\n  end if; end if;';
    if (length(f) - length(replace(f, a, ''))) <> length(a) then raise exception 'crm_cheques_src_fix: anchor in crm_cheques_save'; end if;
    execute replace(f, a, b);
  elsif position('if src is not null then if tot > po.amount' in f) = 0 then raise exception 'crm_cheques_src_fix: nothing to fix here'; end if;
end $patch$;
