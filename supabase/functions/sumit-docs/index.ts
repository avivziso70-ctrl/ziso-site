// sumit-docs v5 (24.12.2026): one document per our_ref on every path (atomic claim; a lost SUMIT answer is "unknown" and is looked up by
// ExternalReference, never created again); no final document before 1.2.2027; final needs our_ref, a credit needs its original;
// request._lines keeps line_key + qty; new actions pull (documents issued by hand on the SUMIT site) and resolve (an unknown one, by an approver).
// sumit-docs v4 (21.12.2026): action staff = a document asked for by a staff member's assistant (receipt / invoice_receipt / invoice / quote / proforma). Final when acc_settings.sumit_live_issuing = 'on', otherwise a draft; checks[]; PDF kept as a COPY in the private bucket. Every other action is unchanged.
// sumit-docs v3 (17.12.2026): invoice / invoice_receipt above 5,000 ILS before VAT needs the customer's ID or company number (final = error customer_id_required, draft = warning); CompanyNumber / id_number are stored masked as "***" in acc_sales_docs.request / response.
// sumit-docs v2 (9.12.2026): action auto = one call from the till per paid taking, drafts only until cutover.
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
const creds = () => ({ CompanyID: Number(Deno.env.get("SUMIT_COMPANY_ID")), APIKey: Deno.env.get("SUMIT_API_KEY") });

// Priority is the only legal issuer until 31.1.2027 (Aviv 14.12.2026): a hard floor, on top of the acc_settings flag
const LIVE_FROM = "2027-02-01";
const israelDate = () => new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Jerusalem", year: "numeric", month: "2-digit", day: "2-digit" }).format(new Date());

// "SUMIT ..." = SUMIT itself said no (Status 1), nothing was created and a retry is allowed.
// "unknown: ..." = no clear answer (network, timeout, not JSON, technical error): the document may exist.
async function sumit(path: string, body: Record<string, unknown>) {
  let j: any;
  try {
    const r = await fetch(BASE + path, {
      method: "POST",
      headers: { "Content-Type": "application/json", "Content-Language": "he" },
      body: JSON.stringify({ ...body, Credentials: creds() }),
      signal: AbortSignal.timeout(60000),
    });
    j = await r.json();
  } catch (e) { throw new Error(`unknown: ${path}: ${String(e)}`); }
  const text = `${path}: ${j?.UserErrorMessage ?? ""} ${j?.TechnicalErrorDetails ?? ""}`.trim();
  if (j?.Status === 1) throw new Error("SUMIT " + text);
  if (j?.Status !== 0) throw new Error(`unknown: ${text} (status ${j?.Status})`);
  return j.Data;
}

// every document in a date range, page by page. An incomplete list throws: "not found" must never come from half a list.
async function listDocs(from: string, to: string, drafts: boolean): Promise<any[]> {
  const out: any[] = [];
  for (let page = 0; page < 40; page++) {
    const d: any = await sumit("/accounting/documents/list/", { DateFrom: from, DateTo: to, IncludeDrafts: drafts, Paging: { StartIndex: page * 100, PageSize: 100 } });
    const rows: any[] = d?.Documents ?? [];
    out.push(...rows);
    if (!d?.HasNextPage) return out;
    if (!rows.length) break;
  }
  throw new Error("SUMIT list is incomplete");
}
const docId = (d: any) => Number(d?.DocumentID ?? d?.ID ?? 0) || null;
const docNo = (d: any) => d?.DocumentNumber ?? d?.Number ?? null;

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

const isPdf = (b: Uint8Array) => b.length > 4 && b[0] === 0x25 && b[1] === 0x50 && b[2] === 0x44 && b[3] === 0x46;
const b64ToBytes = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));

// PDF bytes of a document: the API first, the customer download link as a fallback
async function fetchPdf(documentId: number, url: string | null, original = true): Promise<{ bytes?: Uint8Array; error?: string }> {
  const notes: string[] = [];
  try {
    const r = await fetch(BASE + "/accounting/documents/getpdf/", {
      method: "POST", headers: { "Content-Type": "application/json", "Content-Language": "he" },
      body: JSON.stringify({ Credentials: creds(), DocumentID: documentId, Original: original }),
    });
    const buf = new Uint8Array(await r.arrayBuffer());
    if (isPdf(buf)) return { bytes: buf };
    const txt = new TextDecoder().decode(buf.slice(0, 200000));
    try {
      const j = JSON.parse(new TextDecoder().decode(buf));
      const d = j?.Data;
      const cand = typeof d === "string" ? d : (d?.File ?? d?.PDF ?? d?.Content ?? d?.FileContent ?? d?.Base64 ?? null);
      if (typeof cand === "string" && cand.length > 100) { const b = b64ToBytes(cand); if (isPdf(b)) return { bytes: b }; }
      notes.push(`getpdf status ${j?.Status} ${j?.UserErrorMessage ?? ""} ${j?.TechnicalErrorDetails ?? ""} keys:${d && typeof d === "object" ? Object.keys(d).join(",") : typeof d}`);
    } catch (_) { notes.push(`getpdf ${r.status} ${r.headers.get("content-type")} ${txt.slice(0, 120)}`); }
  } catch (e) { notes.push("getpdf " + String(e)); }
  if (url) {
    try {
      const r = await fetch(url);
      const buf = new Uint8Array(await r.arrayBuffer());
      if (r.ok && isPdf(buf)) return { bytes: buf };
      notes.push(`link ${r.status} ${r.headers.get("content-type")}`);
    } catch (e) { notes.push("link " + String(e)); }
  }
  return { error: notes.join(" | ").slice(0, 600) };
}

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type, apikey, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const J = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });
// privacy (17.12.2026): deep copy for storage, a customer's ID / company number is never kept in acc_sales_docs
const mask = (v: any): any => Array.isArray(v) ? v.map(mask) : v && typeof v === "object" ? Object.fromEntries(Object.entries(v).map(([k, x]) => [k, (k === "CompanyNumber" || k === "id_number") && x !== null && x !== undefined && String(x) !== "" ? "***" : mask(x)])) : v;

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
  // staff (21.12.2026): the service role key itself is accepted for action staff only
  const srk = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const svc = !me && !internal && body.action === "staff" && srk !== "" && auth.replace(/^Bearer\s+/i, "") === srk;
  if (!me && !internal && !svc) return J({ ok: false, error: "not staff" }, 403);
  const actor = me ?? (svc ? "system:service" : "system:test");
  // store the PDF in the private bucket so the WhatsApp side can send it by a signed URL
  const storePdf = async (id: number, documentId: number, url: string | null, ref: string, original = true) => {
    const got = await fetchPdf(documentId, url, original);
    if (!got.bytes) return { pdf_path: null, pdf_error: got.error ?? "no pdf" };
    const path = "sumit/" + ref.replace(/[^a-zA-Z0-9_-]/g, "-") + (original ? "" : "-copy") + ".pdf";
    const { error } = await admin.storage.from("priority-docs").upload(path, got.bytes, { contentType: "application/pdf", upsert: true });
    if (error) return { pdf_path: null, pdf_error: error.message };
    await admin.from("acc_sales_docs").update({ pdf_path: path }).eq("id", id);
    return { pdf_path: path, pdf_bucket: "priority-docs", pdf_bytes: got.bytes.length };
  };
  // hand the stored PDF to the CRM WhatsApp path (crm_auto_doc_send owns the send and its own phone guard)
  const handToWhatsApp = async (auto: any, id: number, kind: string, isDraft: boolean, pdf: any) => {
    if (!auto?.real || !pdf?.pdf_path) return {};
    const label = (isDraft ? "טיוטה-" : "") + id;
    const { data, error } = await admin.rpc("crm_auto_doc_send", { p_taking_id: auto.taking_id, p_doc: label, p_kind: kind === "receipt" ? "receipt" : "invoice", p_path: pdf.pdf_path });
    return { whatsapp: error ? { ok: false, reason: error.message } : data };
  };
  // staff: the PDF is a COPY (Original: false), API only (the customer link is never used for a copy); never throws
  const staffPdf = async (id: number, documentId: number, ref: string) => {
    try {
      if (!documentId) return { pdf_path: null, pdf_reason: "no_document_id" };
      const r: any = await storePdf(id, documentId, null, ref, false);
      return r.pdf_path ? { pdf_path: r.pdf_path, pdf_bucket: r.pdf_bucket } : { pdf_path: null, pdf_reason: "pdf_failed", pdf_error: r.pdf_error ?? null };
    } catch (e) { return { pdf_path: null, pdf_reason: "pdf_failed", pdf_error: String(e).slice(0, 300) }; }
  };
  const DOC_COLS = "id,our_ref,kind,status,is_draft,sumit_document_id,sumit_document_number,sumit_customer_id,download_url,pdf_path,error,request,created_at,updated_at";
  const now = () => new Date().toISOString();
  const findRef = async (ref: string) => {
    const { data, error } = await admin.from("acc_sales_docs").select(DOC_COLS).eq("our_ref", ref).maybeSingle();
    if (error) throw new Error(error.message);
    return data as any;
  };
  // link a row to the document SUMIT already has. Guarded: only a row that is not finished yet.
  const adopt = async (row: any, d: any) => {
    const { data, error } = await admin.from("acc_sales_docs").update({
      status: "created", error: null, sumit_document_id: docId(d), sumit_document_number: docNo(d), sumit_customer_id: d?.CustomerID ?? null,
      ...(typeof d?.IsDraft === "boolean" ? { is_draft: d.IsDraft } : {}), download_url: d?.DocumentDownloadURL ?? null, updated_at: now(),
    }).eq("id", row.id).in("status", ["pending", "error"]).select(DOC_COLS);
    if (error) throw new Error(error.message);
    return (data?.[0] ?? null) as any;
  };
  // what an earlier call with this our_ref left behind:
  // created = answer with it, busy = running now, unknown = may exist in SUMIT, free = SUMIT refused it or was never called
  const stateOf = async (ex: any): Promise<{ state: "none" | "created" | "busy" | "unknown" | "free"; row: any }> => {
    if (!ex) return { state: "none", row: null };
    if (ex.status === "created") return { state: "created", row: ex };
    if (ex.status === "error" && /^(Error: SUMIT |pre-call: )/.test(String(ex.error ?? ""))) return { state: "free", row: ex };
    const touched = Date.parse(ex.updated_at ?? ex.created_at);
    if (ex.status === "pending" && Date.now() - touched < 5 * 60000) return { state: "busy", row: ex };
    // lost answer: ask SUMIT by our reference. Not finding it does NOT free the row, a person decides (action resolve).
    try {
      const day = (ms: number) => new Date(ms).toISOString().slice(0, 10);
      const docDate = Date.parse(ex.request?.Details?.Date ?? "") || touched;
      const hit = (await listDocs(day(Math.min(touched, docDate) - 2 * 86400000), day(Math.max(touched, docDate) + 2 * 86400000), true)).find((d) => d?.ExternalReference === ex.our_ref && docId(d));
      if (hit) { const row = await adopt(ex, hit); if (row) return { state: "created", row }; }
    } catch (e) { console.error("lookup " + ex.id + ": " + String(e).slice(0, 300)); }
    return { state: "unknown", row: ex };
  };
  // one winner per our_ref: insert a new row, or take over a row that is free. false = another call holds it.
  const claim = async (free: any, ref: string, fields: Record<string, unknown>): Promise<number | null> => {
    if (free) {
      const { data, error } = await admin.from("acc_sales_docs").update({ ...fields, status: "pending", error: null, updated_at: now() }).eq("id", free.id).eq("status", "error").eq("updated_at", free.updated_at).select("id");
      if (error) throw new Error(error.message);
      return data?.[0]?.id ?? null;
    }
    const { data, error } = await admin.from("acc_sales_docs").insert({ our_ref: ref, ...fields, status: "pending", updated_at: now() }).select("id").single();
    if (error) { if ((error as any).code === "23505") return null; throw new Error(error.message); }
    return data.id;
  };
  const BUSY = { ok: false, error: "בקשה עם אותה אסמכתא כבר בטיפול", code: "in_progress" };
  const UNKNOWN = { ok: false, error: "לא ידוע אם המסמך נוצר בסאמיט, צריך לבדוק ידנית לפי האסמכתא", code: "unknown_state" };
  let staff: any = null;
  try {
    // resolve (24.12.2026): an approver settles a document whose answer was lost, after looking at SUMIT.
    // decision 'adopt' + sumit_document_id = it exists; 'release' = it does not exist, the same our_ref may be sent again.
    if (body.action === "resolve") {
      const { data: can } = me ? await user.rpc("acc_can_approve") : { data: false };
      if (can !== true) return J({ ok: false, error: "approver only", code: "not_approver" }, 403);
      const { data: row } = await admin.from("acc_sales_docs").select(DOC_COLS).eq("id", body.id).maybeSingle();
      if (!row) return J({ ok: false, error: "not found", code: "not_found" }, 404);
      const st = await stateOf(row);
      if (st.state !== "unknown") return J({ ok: st.state === "created", state: st.state, id: row.id, sumit_document_id: st.row?.sumit_document_id ?? null });
      if (body.decision === "adopt" && Number(body.sumit_document_id) > 0) {
        const d: any = await sumit("/accounting/documents/getdetails/", { DocumentID: Number(body.sumit_document_id) });
        const done = await adopt(row, { ...(d?.Document ?? {}), DocumentID: Number(body.sumit_document_id), DocumentNumber: d?.DocumentNumber ?? docNo(d?.Document), DocumentDownloadURL: d?.DocumentDownloadURL ?? null });
        return J({ ok: !!done, state: done ? "created" : "unknown", id: row.id });
      }
      if (body.decision === "release") {
        const { data: rel } = await admin.from("acc_sales_docs").update({ status: "error", error: "pre-call: released by " + actor, updated_at: now() }).eq("id", row.id).eq("status", row.status).eq("updated_at", row.updated_at).select("id");
        return J({ ok: !!rel?.length, state: rel?.length ? "free" : "unknown", id: row.id });
      }
      return J({ ok: false, error: "decision must be adopt (with sumit_document_id) | release", code: "bad_decision" }, 400);
    }
    // pull (24.12.2026): read in final documents issued by hand on the SUMIT site. Reads SUMIT only, each document is kept once.
    if (body.action === "pull") {
      const { data: can } = me ? await user.rpc("acc_can_approve") : { data: false };
      if (can !== true && !internal) return J({ ok: false, error: "approver only", code: "not_approver" }, 403);
      const to = /^\d{4}-\d{2}-\d{2}$/.test(body.to ?? "") ? body.to : israelDate();
      const from = /^\d{4}-\d{2}-\d{2}$/.test(body.from ?? "") ? body.from : new Date(Date.parse(to) - 7 * 86400000).toISOString().slice(0, 10);
      // check: writes nothing, says which fields SUMIT really returns in its list (drafts included)
      if (body.check === true) {
        const rows = await listDocs(from, to, true);
        return J({ ok: true, from, to, read: rows.length, fields: [...new Set(rows.flatMap((d) => Object.keys(d ?? {})))], with_reference: rows.filter((d) => d?.ExternalReference).length });
      }
      const KINDS = Object.fromEntries(Object.entries(TYPES).map(([k, v]) => [v, k]));
      const out = { read: 0, added: 0, known: 0, adopted: 0, credits_linked: 0, waiting_original: 0, skipped: [] as unknown[] };
      for (const d of await listDocs(from, to, false)) {
        out.read++;
        const id = docId(d);
        const kind = KINDS[Number(d?.Type)];
        if (!id || !kind || d?.IsDraft === true) { out.skipped.push({ id, type: d?.Type ?? null }); continue; }
        // one of ours whose answer was lost: finish that row, never add a second one
        const ours = d.ExternalReference ? await findRef(String(d.ExternalReference)) : null;
        if (ours && ours.status !== "created") { if (await adopt(ours, d)) { out.adopted++; continue; } }
        let orig = d.OriginalDocumentID ?? null;
        if (kind.startsWith("credit_") && !orig) {
          const x: any = await sumit("/accounting/documents/getdetails/", { DocumentID: id });
          orig = x?.Document?.OriginalDocumentID ?? x?.OriginalDocumentID ?? null;
        }
        const { data: r, error } = await admin.rpc("acc_sales_doc_ingest", { p: {
          sumit_document_id: id, kind, is_draft: false, sumit_document_number: docNo(d), sumit_customer_id: d.CustomerID ?? null, customer_name: d.CustomerName ?? null,
          total: d.DocumentValue ?? null, doc_date: d.Date ? String(d.Date).slice(0, 10) : null, original_sumit_document_id: orig,
        } });
        if (error) { out.skipped.push({ id, error: error.message }); continue; }
        if (r.new) out.added++; else out.known++;
        out.credits_linked += r.credits_linked ?? 0;
        if (r.link_state === "waiting_original") out.waiting_original++;
      }
      return J({ ok: out.skipped.length === 0, from, to, ...out });
    }
    if (body.action === "details") {
      const { data: row } = await admin.from("acc_sales_docs").select("*").eq("id", body.id).single();
      const d: any = await sumit("/accounting/documents/getdetails/", { DocumentID: row.sumit_document_id });
      const upd = { assignment_number: d?.Document?.AssignmentNumber ?? null, is_draft: !!d?.Document?.IsDraft, download_url: d?.DocumentDownloadURL ?? row.download_url, updated_at: new Date().toISOString() };
      await admin.from("acc_sales_docs").update(upd).eq("id", row.id);
      return J({ ok: true, ...upd, document_number: d?.DocumentNumber ?? null });
    }
    if (body.action === "pdf") {
      const { data: row } = await admin.from("acc_sales_docs").select("id,our_ref,sumit_document_id,download_url").eq("id", body.id).single();
      return J({ ok: true, id: row.id, ...(await storePdf(row.id, row.sumit_document_id, row.download_url, row.our_ref ?? "doc-" + row.id)) });
    }
    if (body.action === "send") {
      const { data: row } = await admin.from("acc_sales_docs").select("*").eq("id", body.id).single();
      if (row.is_draft) throw new Error("drafts are not sent to customers");
      await sumit("/accounting/documents/send/", { DocumentID: row.sumit_document_id, EmailAddress: body.email, Original: true });
      return J({ ok: true });
    }
    // auto (9.12.2026): one call from the till per paid taking. Chooses the document kind, ALWAYS a draft until cutover.
    let auto: any = null;
    if (body.action === "auto") {
      const { data: st } = await admin.from("acc_settings").select("value").eq("key", "auto_docs_trial").maybeSingle();
      if (st?.value !== "on") return J({ ok: false, skipped: true, error: "auto documents are off" });
      let t: any = null;
      let real = false;
      if (internal && body.test_taking) t = body.test_taking;
      else {
        const { data: row } = await admin.from("crm_takings").select("*").eq("id", body.taking_id).maybeSingle();
        t = row; real = true;
        if (!t) throw new Error("taking not found");
        // trial: only phones on the CRM test list get a document at all
        const { data: cs } = await admin.from("crm_settings").select("auto_docs_tail9").limit(1).maybeSingle();
        const phones = ((cs?.auto_docs_tail9 ?? []) as unknown[]).map(String);
        if (!t.tail9 || !phones.includes(String(t.tail9))) return J({ ok: false, skipped: true, error: "trial: phone is not on the test list" });
      }
      if (t.cancelled_at) throw new Error("taking is cancelled");
      if (!(Number(t.amount) > 0)) throw new Error("taking has no amount");
      // only a payment link waits for the money (paid_at set by the Tranzila notify); every other row is written after the money is in
      if (t.method === "card_link" && !t.paid_at) throw new Error("payment link is not paid yet");
      const lines = Array.isArray(body.lines) ? body.lines : (Array.isArray(t.lines) ? t.lines : null);
      let kind = "receipt";
      if (t.goods_taken) {
        if (!lines?.length) return J({ ok: false, needs_lines: true, error: "goods taken: item lines are required for a tax invoice-receipt" });
        const sum = lines.reduce((s: number, l: any) => s + Number(l.qty ?? 1) * Number(l.unit_price), 0);
        if (Math.abs(sum - Number(t.amount)) > 0.01) return J({ ok: false, needs_lines: true, error: `lines sum ${sum} differs from the amount ${t.amount}` });
        kind = "invoice_receipt";
      }
      let hasCust = false;
      if (t.tail9) { const { data: c } = await admin.from("crm_customers").select("tail9").eq("tail9", t.tail9).is("deleted_at", null).maybeSingle(); hasCust = !!c; }
      // goods taken from an order line carry its key (deal_no:lid), so the invoice counts for that line
      let dealNo: string | null = null;
      if (kind === "invoice_receipt" && t.deal_id) { const { data: dl } = await admin.from("crm_deals").select("deal_no").eq("id", t.deal_id).maybeSingle(); dealNo = dl?.deal_no ?? null; }
      const fromOrder = (Array.isArray(t.goods_items) ? t.goods_items : []).filter((g: any) => g?.lid);
      const keyOf = (l: any) => {
        if (l.line_key) return l.line_key;
        // by name only when exactly one order line has it: a wrong key would release the wrong goods
        const same = fromOrder.filter((g: any) => String(g.name ?? "").trim() === String(l.description ?? "").trim());
        const lid = l.lid ?? (same.length === 1 ? same[0].lid : null);
        return dealNo && lid ? `${dealNo}:${lid}` : null;
      };
      auto = { taking_id: t.id, real };
      const method = ["cash", "cheque", "transfer"].includes(t.method) ? t.method : "card";
      Object.assign(body, {
        action: "create", kind, draft: true, confirm: null, our_ref: "taking:" + t.id,
        customer_tail9: hasCust ? t.tail9 : null,
        customer: hasCust ? null : { name: t.payer_name || "לקוח", phone: t.tail9 ? "0" + t.tail9 : null },
        description: kind === "receipt" ? (t.reason || "מקדמה") : null,
        // no SKU on customer documents (Aviv 9.12.2026)
        items: kind === "invoice_receipt" ? lines.map((l: any) => ({ name: l.description, qty: l.qty ?? 1, unit_price: l.unit_price, line_key: keyOf(l) })) : undefined,
        payments: [{ amount: Number(t.amount), method, installments: t.payments ?? 1 }],
      });
    }
    // staff (21.12.2026): a customer document asked for by a staff member's assistant. Does not use the trial phone list.
    if (body.action === "staff") {
      const bad = (code: string, error: string, status = 400) => J({ ok: false, error, code }, status);
      const kind = String(body.kind ?? "");
      if (!["receipt", "invoice_receipt", "invoice", "quote", "proforma"].includes(kind)) return bad("bad_kind", "kind must be receipt | invoice_receipt | invoice | quote | proforma");
      const ref = typeof body.our_ref === "string" ? body.our_ref.trim() : "";
      if (!/^staff:.{1,100}$/.test(ref)) return bad("bad_our_ref", "our_ref is required and must start with 'staff:'");
      // idempotency, stricter than create: one our_ref = one document, also when two calls race or a call died half way
      const { state, row: ex } = await stateOf(await findRef(ref));
      if (state === "created") {
        const sp: any = ex.pdf_path ? { pdf_path: ex.pdf_path } : await staffPdf(ex.id, ex.sumit_document_id, ref);
        const { error: _er, request: rq, created_at: _ca, updated_at: _ua, our_ref: _or, ...doc } = ex;
        return J({ ok: true, existing: true, mode: ex.is_draft ? "draft" : "final", doc: { ...doc, draft: ex.is_draft, pdf_path: sp.pdf_path }, checks: rq?._staff?.checks ?? [], ...sp });
      }
      if (state === "busy") return J(BUSY, 409);
      if (state === "unknown") return J(UNKNOWN, 409);

      const sItems = (Array.isArray(body.items) ? body.items : []).map((i: any) => ({ name: String(i?.name ?? "").trim(), qty: Number(i?.qty ?? 1), unit_price: Number(i?.unit_price), item_id: i?.item_id ?? null, line_key: i?.line_key ?? null }));
      if (sItems.some((i: any) => !i.name || !Number.isFinite(i.qty) || i.qty <= 0 || !Number.isFinite(i.unit_price) || i.unit_price < 0)) return bad("bad_items", "each item needs name, qty above 0 and unit_price");
      const sPays: any[] = Array.isArray(body.payments) ? body.payments : [];
      if (sPays.some((p: any) => !Number.isFinite(Number(p?.amount)) || Number(p.amount) <= 0)) return bad("bad_payments", "each payment needs an amount above 0");
      // mode: the cutover flag alone decides. The internal test key stays drafts only.
      const { data: live } = await admin.from("acc_settings").select("value").eq("key", "sumit_live_issuing").maybeSingle();
      const sFinal = live?.value === "on" && !internal && israelDate() >= LIVE_FROM;
      // customer: customer_id is the CRM card key (crm_customers.tail9), otherwise ad-hoc by name
      const sc: any = body.customer && typeof body.customer === "object" ? body.customer : {};
      const tail = (v: unknown) => String(v ?? "").replace(/[^0-9]/g, "").slice(-9);
      const idNo = String(sc.id_number ?? "").replace(/[^0-9]/g, "");
      let crmTail: string | null = null;
      let adhocTail: string | null = null;
      let cardName = "";
      let isBusiness: boolean | null = null;
      let hasId = idNo !== "";
      if (sc.customer_id !== undefined && sc.customer_id !== null && String(sc.customer_id).trim() !== "") {
        const key = tail(sc.customer_id);
        const { data: c } = key.length === 9 ? await admin.from("crm_customers").select("tail9,name,vat_id,is_business").eq("tail9", key).is("deleted_at", null).maybeSingle() : { data: null };
        if (!c) return bad("customer_not_found", "לא נמצא כרטיס לקוח כזה ב-CRM");
        crmTail = c.tail9; cardName = String(c.name ?? "").trim(); isBusiness = c.is_business ?? null;
        if (String(c.vat_id ?? "").trim() !== "") hasId = true;
      } else if (sc.tail9 !== undefined && sc.tail9 !== null && String(sc.tail9).trim() !== "") {
        adhocTail = tail(sc.tail9);
        if (adhocTail.length !== 9) return bad("bad_tail9", "tail9 must be the last 9 digits of the phone");
      }
      const name = cardName || String(sc.name ?? "").trim();
      const desc = String(body.description ?? "").trim();
      // checks
      const r2 = (n: number) => Math.round(n * 100) / 100;
      const itemsSum = sItems.reduce((s: number, i: any) => s + i.qty * i.unit_price, 0);
      const paySum = sPays.reduce((s: number, p: any) => s + Number(p.amount), 0);
      const takesMoney = kind === "receipt" || kind === "invoice_receipt";
      const isInv = kind === "invoice" || kind === "invoice_receipt";
      const noPay = takesMoney && sPays.length === 0;
      const checks: { code: string; text: string }[] = [];
      if (!name) checks.push({ code: "no_customer_name", text: "חסר שם לקוח" });
      if (isInv && sItems.length === 0) checks.push({ code: "invoice_without_items", text: "חשבונית בלי שורות פריטים" });
      if (noPay) checks.push({ code: "payments_mismatch", text: "אין תשלום במסמך שמקבל כסף" });
      else if (takesMoney && sItems.length > 0 && Math.abs(paySum - itemsSum) > 0.01) checks.push({ code: "payments_mismatch", text: `סך התשלומים ${r2(paySum)} שונה מסך הפריטים ${r2(itemsSum)}` });
      if (kind === "receipt" && sItems.some((i: any) => i.item_id !== null && i.item_id !== undefined && String(i.item_id) !== "")) checks.push({ code: "receipt_with_goods", text: "קבלה עם פריטי מלאי: אם יצאה סחורה צריך חשבונית מס קבלה" });
      if (isInv && Math.round(((itemsSum || paySum) / 1.18) * 100) / 100 > 5000 && !hasId) checks.push({ code: "customer_id_required", text: 'חשבונית מעל 5,000 ₪ לפני מע"מ דורשת ת.ז. או ח.פ. של הלקוח' });
      if (kind === "receipt" && !desc && sItems.length === 0) checks.push({ code: "no_description", text: "קבלה בלי פירוט על מה התשלום" });
      if (!takesMoney && sPays.length > 0) checks.push({ code: "payments_ignored", text: "תשלומים לא נרשמים במסמך מסוג זה" });
      if (sFinal) {
        const stop = checks.find((c) => c.code === "customer_id_required" || c.code === "no_customer_name" || c.code === "invoice_without_items" || (c.code === "payments_mismatch" && (kind === "invoice_receipt" || noPay)));
        if (stop) return J({ ok: false, mode: "final", error: stop.text, code: stop.code, checks }, 400);
      }
      const sName = name || "לקוח";
      // claim the our_ref before SUMIT is called: a second call with the same our_ref stops here
      const rowId = await claim(ex, ref, { kind, is_draft: !sFinal, customer_name: sName, created_by: actor });
      if (!rowId) return J(BUSY, 409);
      staff = {
        ref, rowId, final: sFinal, name: sName, idNo, checks, sent: false,
        // kept on our side only (acc_sales_docs.request._staff): item_id per line, who asked. Never an ID number.
        meta: { requested_by: body.requested_by !== undefined && body.requested_by !== null ? String(body.requested_by).slice(0, 200) : null, mode: sFinal ? "final" : "draft", customer_id: crmTail, is_business: isBusiness, items: sItems, checks },
      };
      Object.assign(body, {
        action: "create", kind, draft: !sFinal, confirm: sFinal ? "ISSUE" : null, our_ref: ref,
        customer_tail9: crmTail,
        customer: crmTail ? null : { name: sName, phone: adhocTail ? "0" + adhocTail : null, id_number: idNo || null },
        description: desc || (kind === "receipt" && sItems.length ? sItems.map((i: any) => i.name).join(", ").slice(0, 250) : null),
        // no SKU on customer documents: only name, qty and price go out; a receipt carries no item lines (same as auto)
        items: kind === "receipt" ? undefined : sItems.map((i: any) => ({ name: i.name, qty: i.qty, unit_price: i.unit_price, line_key: i.line_key })),
        payments: takesMoney ? sPays : [],
        vat_included: true, original_id: null, email_to: null, date: null,
      });
    }
    if (body.action !== "create") return J({ ok: false, error: "action must be create | auto | staff | pdf | details | send | pull | resolve" }, 400);

    const type = TYPES[body.kind];
    if (type === undefined) throw new Error("unknown kind");
    if (!Array.isArray(body.items) && ![2, 7].includes(type)) throw new Error("items required");
    // live gate
    const { data: setting } = await admin.from("acc_settings").select("value").eq("key", "sumit_live_issuing").maybeSingle();
    const { data: canApprove } = me ? await user.rpc("acc_can_approve") : { data: false };
    const final = staff ? staff.final === true : !auto && setting?.value === "on" && canApprove === true && body.confirm === "ISSUE" && body.draft === false && israelDate() >= LIVE_FROM;
    if (final && body.date && String(body.date).slice(0, 10) < LIVE_FROM) return J({ ok: false, error: "אין להפיק בסאמיט מסמך סופי בתאריך שלפני 1.2.2027", code: "date_before_start" }, 400);
    if (final && !body.our_ref) return J({ ok: false, error: "our_ref is required for a final document", code: "our_ref_required" }, 400);
    // idempotency: one our_ref = one document, also when two calls race or an answer was lost (staff was checked and claimed above)
    let free: any = null;
    if (body.our_ref && !staff) {
      const { state, row: ex } = await stateOf(await findRef(body.our_ref));
      if (state === "created") {
        // a repeat call never sends twice: WhatsApp only when the PDF is stored for the first time
        const pdf: any = auto && !ex.pdf_path ? await storePdf(ex.id, ex.sumit_document_id, ex.download_url, body.our_ref) : {};
        const wa = await handToWhatsApp(auto, ex.id, ex.kind, ex.is_draft, pdf);
        const { error: _er, request: _rq, created_at: _ca, updated_at: _ua, our_ref: _or, sumit_customer_id: _sc, ...doc } = ex;
        return J({ ok: true, existing: true, ...doc, draft: ex.is_draft, ...pdf, ...wa });
      }
      if (state === "busy") return J(BUSY, 409);
      if (state === "unknown") return J(UNKNOWN, 409);
      free = ex;
    }
    // customer from CRM (source of truth)
    let customer: Record<string, unknown>;
    let custName = "";
    let hasIdNo = false;
    if (body.customer_tail9) {
      const { data: c } = await admin.from("crm_customers").select("tail9,name,email,address,city,vat_id").eq("tail9", body.customer_tail9).is("deleted_at", null).maybeSingle();
      if (!c) throw new Error("CRM customer not found: " + body.customer_tail9);
      custName = c.name;
      hasIdNo = String(c.vat_id ?? "").trim() !== "";
      customer = { Name: c.name, Phone: "0" + c.tail9, EmailAddress: c.email ?? null, City: c.city ?? null, Address: c.address ?? null, CompanyNumber: c.vat_id ?? null, ExternalIdentifier: "crm:" + c.tail9, SearchMode: 2 };
    } else if (body.customer?.name) {
      custName = body.customer.name;
      customer = { Name: body.customer.name, EmailAddress: body.customer.email ?? null, Phone: body.customer.phone ?? null, SearchMode: 0 };
      const idNo = String(body.customer.id_number ?? "").trim().replace(/[^0-9]/g, "");
      if (idNo) { customer.CompanyNumber = idNo; hasIdNo = true; }
    } else throw new Error("customer_tail9 or customer.name required");
    // staff: a CRM card with no name / no ID takes them from the request
    if (staff) {
      if (!custName) { custName = staff.name; customer.Name = staff.name; }
      if (!hasIdNo && staff.idNo) { customer.CompanyNumber = staff.idNo; hasIdNo = true; }
    }

    let original: any = null;
    if (body.original_id) {
      const { data: o } = await admin.from("acc_sales_docs").select("id,sumit_document_id").eq("id", body.original_id).single();
      original = o;
      if (!original?.sumit_document_id) return J({ ok: false, error: "למסמך המקורי אין עדיין מספר בסאמיט, אי אפשר להפיק לו זיכוי", code: "original_not_ready" }, 409);
    }
    // a final credit names what it credits: our own document, or original_text for an invoice issued in Priority
    const origText = String(body.original_text ?? "").trim();
    if (final && body.kind.startsWith("credit_") && !original && !origText) return J({ ok: false, error: "זיכוי חייב מסמך מקור", code: "original_required" }, 400);
    const description = [body.description, !original && origText ? "זיכוי עבור " + origText : null].filter(Boolean).join(" · ") || null;
    const items = (body.items ?? []).map((i: any) => ({ Quantity: Number(i.qty ?? 1), UnitPrice: Number(i.unit_price), Description: i.description ?? null, Item: { Name: i.name, SKU: i.sku ?? null, SearchMode: i.sku ? 4 : 3 } }));
    const total = (body.items ?? []).reduce((s: number, i: any) => s + Number(i.qty ?? 1) * Number(i.unit_price), 0) || (body.payments ?? []).reduce((s: number, p: any) => s + Number(p.amount), 0);
    // ID check (17.12.2026): tax invoice / invoice-receipt above 5,000 ILS before VAT needs the customer's ID or company number
    let idWarning = false;
    const beforeVat = Math.round((body.vat_included === false ? total : total / 1.18) * 100) / 100;
    if ([0, 1].includes(type) && beforeVat > 5000 && !hasIdNo) {
      if (!auto && body.confirm === "ISSUE" && body.draft === false) return J({ ok: false, error: 'חשבונית מעל 5,000 ₪ לפני מע"מ דורשת ת.ז. או ח.פ. של הלקוח', code: "customer_id_required" }, 400);
      idWarning = true;
    }
    const reqBody: Record<string, unknown> = {
      Details: {
        Type: type, IsDraft: !final, Date: body.date ?? null, Customer: customer,
        Description: description, ExternalReference: body.our_ref ?? null,
        SendByEmail: final && body.email_to ? { EmailAddress: body.email_to, Original: true, SendAsPaymentRequest: false } : null,
      },
      Items: items,
      Payments: (body.payments ?? []).map(payment),
      VATIncluded: body.vat_included !== false,
      OriginalDocumentID: original?.sumit_document_id ?? null,
    };
    // our side only, never sent: which order line each invoice line belongs to (read by acc_invoiced_by_line)
    const _lines = (body.items ?? []).filter((i: any) => /^[^:]+:[^:]+$/.test(String(i.line_key ?? ""))).map((i: any) => ({ line_key: String(i.line_key), qty: Number(i.qty ?? 1) }));
    const fields = {
      kind: body.kind, is_draft: !final, customer_ext_id: body.customer_tail9 ? "crm:" + body.customer_tail9 : null, customer_name: custName, total,
      original_doc_id: original?.id ?? null, request: mask({ ...reqBody, _lines, ...(staff ? { _staff: staff.meta } : {}) }), created_by: actor,
    };
    let rowId: number | null = staff?.rowId ?? null;
    if (staff) {
      const { error } = await admin.from("acc_sales_docs").update({ ...fields, updated_at: now() }).eq("id", rowId);
      if (error) throw new Error(error.message);
    } else {
      rowId = await claim(free, body.our_ref ?? null, fields);
      if (!rowId) return J(BUSY, 409);
    }
    let d: any;
    try {
      if (staff) staff.sent = true;
      d = await sumit("/accounting/documents/create/", reqBody);
      if (!d?.DocumentID) throw new Error("unknown: SUMIT answered without a document id");
    } catch (e) {
      await admin.from("acc_sales_docs").update({ status: "error", error: String(e), updated_at: now() }).eq("id", rowId);
      if (!/^Error: SUMIT /.test(String(e))) return J({ ...UNKNOWN, id: rowId, ...(staff ? { mode: final ? "final" : "draft", checks: staff.checks } : {}) }, 409);
      throw e;
    }
    // the document exists from here on: nothing below may mark the row as failed
    const upd = { status: "created", sumit_document_id: d.DocumentID, sumit_document_number: d.DocumentNumber ?? null, sumit_customer_id: d.CustomerID ?? null, download_url: d.DocumentDownloadURL ?? null, response: mask(d), updated_at: now() };
    const { error: updErr } = await admin.from("acc_sales_docs").update(upd).eq("id", rowId);
    // not saved: the row stays pending, and the next call with this our_ref looks the document up instead of creating it
    if (updErr) console.error(`row ${rowId} not saved, document ${d.DocumentID}: ${updErr.message}`);
    const extra = { ...(updErr ? { row_not_saved: true } : {}), ...(idWarning ? { warning: "customer_id_required" } : {}) };
    if (staff) {
      const sp: any = await staffPdf(rowId!, d.DocumentID, staff.ref);
      return J({ ok: true, mode: final ? "final" : "draft", doc: { id: rowId, kind: body.kind, draft: !final, ...upd, response: undefined, pdf_path: sp.pdf_path }, checks: staff.checks, ...extra, ...sp });
    }
    let pdf: any = {};
    let wa: any = {};
    try {
      if (auto) pdf = await storePdf(rowId!, d.DocumentID, upd.download_url, body.our_ref);
      wa = await handToWhatsApp(auto, rowId!, body.kind, !final, pdf);
    } catch (e) { pdf = { ...pdf, pdf_error: String(e).slice(0, 300) }; }
    return J({ ok: true, id: rowId, kind: body.kind, draft: !final, ...upd, response: undefined, ...pdf, ...wa, ...extra });
  } catch (e) {
    if (staff) {
      // a claimed our_ref that never reached SUMIT is released for a retry
      if (!staff.sent) { try { await admin.from("acc_sales_docs").update({ status: "error", error: "pre-call: " + String(e), updated_at: new Date().toISOString() }).eq("id", staff.rowId).eq("status", "pending"); } catch (_) { /* keep the answer */ } }
      return J({ ok: false, mode: staff.final ? "final" : "draft", error: String(e), code: staff.sent ? "sumit_error" : "not_created", checks: staff.checks }, 400);
    }
    return J({ ok: false, error: String(e) }, 400);
  }
});
