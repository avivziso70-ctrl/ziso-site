// sumit-docs v1 (19.11.2026): bridge CRM -> SUMIT income documents.
// CRM is the source of truth for customers: crm_customers.tail9 -> SUMIT ExternalIdentifier "crm:<tail9>" (SearchMode 2 = find or create).
// SAFETY: final (legal) documents only when acc_settings.sumit_live_issuing = 'on' AND caller is an approver AND body.confirm === "ISSUE".
// Otherwise the document is created as a DRAFT (no number, no allocation, no legal effect).
import { createClient } from "jsr:@supabase/supabase-js@2";

const BASE = "https://api.sumit.co.il";
const TYPES: Record<string, number> = {
  invoice: 0, invoice_receipt: 1, receipt: 2, proforma: 3, credit_invoice: 5,
  credit_invoice_receipt: 6, credit_receipt: 7, quote: 12,
};

async function sumit(path: string, body: Record<string, unknown>) {
  const r = await fetch(BASE + path, {
    method: "POST",
    headers: { "Content-Type": "application/json", "Content-Language": "he" },
    body: JSON.stringify({ ...body, Credentials: { CompanyID: Number(Deno.env.get("SUMIT_COMPANY_ID")), APIKey: Deno.env.get("SUMIT_API_KEY") } }),
  });
  const j = await r.json();
  if (j.Status !== 0) throw new Error(`SUMIT ${path}: ${j.UserErrorMessage ?? ""} ${j.TechnicalErrorDetails ?? ""}`.trim());
  return j.Data;
}

function payment(p: any) {
  const amount = Number(p.amount);
  switch (p.method) {
    case "cash": return { Amount: amount, Details_Cash: {} };
    case "transfer": return { Amount: amount, Details_BankTransfer: { BankNumber: p.bank ?? null, BranchNumber: p.branch ?? null, AccountNumber: p.account ?? null } };
    case "cheque": return { Amount: amount, Details_Cheque: { BankNumber: p.bank ?? null, BranchNumber: p.branch ?? null, AccountNumber: p.account ?? null, ChequeNumber: p.cheque_no ?? null, DueDate: p.due_date ?? null } };
    case "card": return { Amount: amount, Details_CreditCard: { Last4Digits: p.last4 ?? null, Payments: p.installments ?? 1 } };
    default: return { Amount: amount, Details_Other: { Type: p.method ?? "other", Description: p.note ?? null } };
  }
}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const J = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204, headers: CORS });
  const auth = req.headers.get("Authorization") ?? "";
  const user = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } } });
  const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
  const { data: me } = await user.rpc("crm_me");
  const body = await req.json().catch(() => ({}));
  // internal test path (drafts only, never final): key lives in acc_private (no RLS policy, service role only)
  const hk = req.headers.get("x-internal-key");
  let internal = false;
  if (!me && hk) { const { data: k } = await admin.from("acc_private").select("value").eq("key", "sumit_internal_key").maybeSingle(); internal = !!k?.value && k.value === hk; }
  if (!me && !internal) return J({ ok: false, error: "not staff" }, 403);
  const actor = me ?? "system:test";
  try {
    if (body.action === "details") {
      const { data: row } = await admin.from("acc_sales_docs").select("*").eq("id", body.id).single();
      const d: any = await sumit("/accounting/documents/getdetails/", { DocumentID: row.sumit_document_id });
      const upd = { assignment_number: d?.Document?.AssignmentNumber ?? null, is_draft: !!d?.Document?.IsDraft, download_url: d?.DocumentDownloadURL ?? row.download_url, updated_at: new Date().toISOString() };
      await admin.from("acc_sales_docs").update(upd).eq("id", row.id);
      return J({ ok: true, ...upd, document_number: d?.DocumentNumber ?? null });
    }
    if (body.action === "send") {
      const { data: row } = await admin.from("acc_sales_docs").select("*").eq("id", body.id).single();
      if (row.is_draft) throw new Error("drafts are not sent to customers");
      await sumit("/accounting/documents/send/", { DocumentID: row.sumit_document_id, EmailAddress: body.email, Original: true });
      return J({ ok: true });
    }
    if (body.action !== "create") return J({ ok: false, error: "action must be create | details | send" }, 400);

    const type = TYPES[body.kind];
    if (type === undefined) throw new Error("unknown kind");
    if (!Array.isArray(body.items) && ![2, 7].includes(type)) throw new Error("items required");
    // live gate
    const { data: setting } = await admin.from("acc_settings").select("value").eq("key", "sumit_live_issuing").maybeSingle();
    const { data: canApprove } = me ? await user.rpc("acc_can_approve") : { data: false };
    const final = setting?.value === "on" && canApprove === true && body.confirm === "ISSUE" && body.draft === false;
    // idempotency
    if (body.our_ref) {
      const { data: ex } = await admin.from("acc_sales_docs").select("id,status,is_draft,sumit_document_number").eq("our_ref", body.our_ref).maybeSingle();
      if (ex && ex.status === "created") return J({ ok: true, existing: true, ...ex });
    }
    // customer from CRM (source of truth)
    let customer: Record<string, unknown>;
    let custName = "";
    if (body.customer_tail9) {
      const { data: c } = await admin.from("crm_customers").select("tail9,name,email,address,city,vat_id").eq("tail9", body.customer_tail9).is("deleted_at", null).maybeSingle();
      if (!c) throw new Error("CRM customer not found: " + body.customer_tail9);
      custName = c.name;
      customer = { Name: c.name, Phone: "0" + c.tail9, EmailAddress: c.email ?? null, City: c.city ?? null, Address: c.address ?? null, CompanyNumber: c.vat_id ?? null, ExternalIdentifier: "crm:" + c.tail9, SearchMode: 2 };
    } else if (body.customer?.name) {
      custName = body.customer.name;
      customer = { Name: body.customer.name, EmailAddress: body.customer.email ?? null, Phone: body.customer.phone ?? null, SearchMode: 0 };
    } else throw new Error("customer_tail9 or customer.name required");

    let original: any = null;
    if (body.original_id) {
      const { data: o } = await admin.from("acc_sales_docs").select("id,sumit_document_id").eq("id", body.original_id).single();
      original = o;
    }
    const items = (body.items ?? []).map((i: any) => ({ Quantity: Number(i.qty ?? 1), UnitPrice: Number(i.unit_price), Description: i.description ?? null, Item: { Name: i.name, SKU: i.sku ?? null, SearchMode: i.sku ? 4 : 3 } }));
    const total = (body.items ?? []).reduce((s: number, i: any) => s + Number(i.qty ?? 1) * Number(i.unit_price), 0) || (body.payments ?? []).reduce((s: number, p: any) => s + Number(p.amount), 0);
    const reqBody: Record<string, unknown> = {
      Details: {
        Type: type, IsDraft: !final, Date: body.date ?? null, Customer: customer,
        Description: body.description ?? null, ExternalReference: body.our_ref ?? null,
        SendByEmail: final && body.email_to ? { EmailAddress: body.email_to, Original: true, SendAsPaymentRequest: false } : null,
      },
      Items: items,
      Payments: (body.payments ?? []).map(payment),
      VATIncluded: body.vat_included !== false,
      OriginalDocumentID: original?.sumit_document_id ?? null,
    };
    const { data: ins, error: insErr } = await admin.from("acc_sales_docs").upsert({
      our_ref: body.our_ref ?? null, kind: body.kind, is_draft: !final, customer_ext_id: body.customer_tail9 ? "crm:" + body.customer_tail9 : null,
      customer_name: custName, total, original_doc_id: original?.id ?? null, status: "pending", request: reqBody, created_by: actor,
    }, { onConflict: "our_ref" }).select("id").single();
    if (insErr) throw new Error(insErr.message);
    try {
      const d: any = await sumit("/accounting/documents/create/", reqBody);
      const upd = { status: "created", sumit_document_id: d.DocumentID, sumit_document_number: d.DocumentNumber ?? null, sumit_customer_id: d.CustomerID ?? null, download_url: d.DocumentDownloadURL ?? null, response: d, updated_at: new Date().toISOString() };
      await admin.from("acc_sales_docs").update(upd).eq("id", ins.id);
      return J({ ok: true, id: ins.id, draft: !final, ...upd, response: undefined });
    } catch (e) {
      await admin.from("acc_sales_docs").update({ status: "error", error: String(e), updated_at: new Date().toISOString() }).eq("id", ins.id);
      throw e;
    }
  } catch (e) {
    return J({ ok: false, error: String(e) }, 400);
  }
});
