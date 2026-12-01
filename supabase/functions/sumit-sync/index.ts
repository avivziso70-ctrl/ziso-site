// sumit-sync v0 (19.11.2026): READ-ONLY probe of the SUMIT API. Results go to acc_sumit_log (owner-only).
// Write endpoints (documents/create, books/transactions/createbatch, addexpense) are deliberately NOT allowed
// until Eran confirms the structure and Aviv approves the first live send.
import { createClient } from "jsr:@supabase/supabase-js@2";

const BASE = "https://api.sumit.co.il";
const READ_ONLY = new Set([
  "/books/databases/listdatabases/",
  "/books/databases/getdatabase/",
  "/accounting/general/getvatrate/",
  "/accounting/customers/list/",
  "/accounting/documents/list/",
  "/accounting/incomeitems/list/",
]);

async function sumit(path: string, body: Record<string, unknown>) {
  if (!READ_ONLY.has(path)) throw new Error("path not allowed in read-only mode: " + path);
  const r = await fetch(BASE + path, {
    method: "POST",
    headers: { "Content-Type": "application/json", "Content-Language": "he" },
    body: JSON.stringify({
      ...body,
      Credentials: { CompanyID: Number(Deno.env.get("SUMIT_COMPANY_ID")), APIKey: Deno.env.get("SUMIT_API_KEY") },
    }),
  });
  const j = await r.json();
  if (j.Status !== 0) throw new Error(`SUMIT ${path} status ${j.Status}: ${j.UserErrorMessage ?? ""} ${j.TechnicalErrorDetails ?? ""}`);
  return j.Data;
}

// Requires a valid project JWT; results are written to acc_sumit_log (owner-only RLS), never returned.
Deno.serve(async (_req) => {
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  if (!Deno.env.get("SUMIT_API_KEY") || !Deno.env.get("SUMIT_COMPANY_ID")) {
    await sb.from("acc_sumit_log").insert({ action: "probe", ok: false, data: { error: "SUMIT keys not set" } });
    return Response.json({ ok: false, error: "keys not set" });
  }
  const out: Record<string, unknown> = {};
  try { out.databases = await sumit("/books/databases/listdatabases/", { Paging: { StartIndex: 0, PageSize: 100 } }); } catch (e) { out.databases_error = String(e); }
  try { out.vat = await sumit("/accounting/general/getvatrate/", {}); } catch (e) { out.vat_error = String(e); }
  try { const d: any = await sumit("/accounting/documents/list/", { Paging: { StartIndex: 0, PageSize: 10 } }); out.documents_sample = (d?.Documents ?? []).length; out.documents_has_next = d?.HasNextPage; } catch (e) { out.documents_error = String(e); }
  try { const c: any = await sumit("/accounting/customers/list/", { Paging: { StartIndex: 0, PageSize: 10 } }); out.customers_sample = (c?.Customers ?? []).length; } catch (e) { out.customers_error = String(e); }
  const ok = !Object.keys(out).some((k) => k.endsWith("_error"));
  await sb.from("acc_sumit_log").insert({ action: "probe", ok, data: out });
  return Response.json({ ok });
});
