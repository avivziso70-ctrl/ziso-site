// crm-pay: Tranzila payment-request links for zisoceramics.com/crm.
// POST with the signed-in staff user's Supabase JWT:
//   { action: "status" }                     -> { configured, auth }
//   { action: "check" }   (Aviv only)        -> read-only auth test on /v1/transactions, remembers scheme A/B
//   { action: "create", tail9, amount, description?, payments?, test? } -> { pr_link, pr_id, payments, id, pay_token, page_link? }
//   { action: "send_link", id, phone }       -> { ok, how: "text" | "template" } or { ok: false, code, error, link, text }
//     Aviv 22.12.2026 ("פשוט תזין לו את מספר הוואטסאפ וישלח לינק"): sends the link of an open request from the business
//     WhatsApp to the number the staff member gave. Within 24 hours of the customer's last message it goes as a regular
//     message (through wa-send, with its own rules); otherwise only as the template Meta approved (ziso_pay_link). While that
//     template is not approved the answer is code "no_window" with the text ready, and the staff member sends it themselves.
// Before a request is opened crm_pay_gate is asked (crm_pay_ways.sql): a payment the terminal holds now, or took and nobody
// wrote or checked yet, gets no second way to be paid.
// Keys come only from TRANZILA_APP_KEY / TRANZILA_SECRET (edge secrets). Nothing customer-related is logged.
// A payment request only creates a link; nobody is charged until the customer pays. Tranzila's copy email goes to
// our own mailbox; the link comes back to the CRM and staff send it on WhatsApp. test=true: ₪5 (issuers decline ₪1) to Aviv's own email, Aviv only.
// payments (1-12, default 1): instalments on the link. If Tranzila refuses the instalment request the link is
// created for a single payment and the answer says so (payments: 1, payments_asked: n), so the page can warn.
// Payment inside our own pages (Aviv 18.11.2026: "תשתול את המסוף בתוך האתר שלנו... תחיל את זה על כל מערכות העסק. גם בקופה").
// Every request has a pay_token. Whoever holds it (the customer's page, the WhatsApp link, the till, the store) may ask,
// with no sign-in:
//   { action: "pay_info", t }  -> { ok, status, amount, description, frame_url }   frame_url only while it waits for payment
//   { action: "pay_state", t } -> { ok, status }                                    polled by /pay/pay.js every few seconds
// frame_url is Tranzila's own iframe page for our terminal: the card fields live only there, nothing of the card reaches
// our pages or functions. It carries zpay (the request id) and zk (the token), which Tranzila echoes to crm-pay-notify;
// "paid" is decided only there, after the charge is found in Tranzila's own list. "create" also returns id and pay_token.
import { createClient } from "npm:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const admin = createClient(url, service, { auth: { autoRefreshToken: false, persistSession: false } });
const TERMINAL = "avivziso", OWNER = "avivziso70@gmail.com", BIZ_EMAIL = "info@zisoceramics.com";
// The owner signs in with the work address; the old private one is accepted until the move is complete.
const OWNERS = [OWNER, "avivziso@zisoceramics.com"];
const isOwner = (e: unknown) => OWNERS.includes(String(e || "").trim().toLowerCase());
const ORIGINS = ["https://www.zisoceramics.com", "https://zisoceramics.com", "http://localhost:8000"];
function cors(req: Request) {
  const o = req.headers.get("origin") || "";
  return { "access-control-allow-origin": ORIGINS.includes(o) ? o : ORIGINS[0], "access-control-allow-headers": "authorization, content-type, apikey, x-client-info", "access-control-allow-methods": "POST, OPTIONS", vary: "origin", "content-type": "application/json" };
}
const json = (req: Request, body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: cors(req) });

const hex = (b: ArrayBuffer | Uint8Array) => Array.from(new Uint8Array(b as ArrayBuffer)).map((x) => x.toString(16).padStart(2, "0")).join("");
async function hmac(key: string, msg: string) {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return hex(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(msg)));
}
// Tranzila docs disagree on the signature; A = authentication pages, B = quickstart.
async function headers(scheme: "A" | "B") {
  const app = Deno.env.get("TRANZILA_APP_KEY")!, secret = Deno.env.get("TRANZILA_SECRET")!;
  const time = String(scheme === "A" ? Math.floor(Date.now() / 1000) : Date.now());
  const nonce = hex(crypto.getRandomValues(new Uint8Array(scheme === "A" ? 40 : 20)));
  const token = scheme === "A" ? await hmac(secret + time + nonce, app) : await hmac(secret, app + time + nonce);
  return { "X-tranzila-api-app-key": app, "X-tranzila-api-request-time": time, "X-tranzila-api-nonce": nonce, "X-tranzila-api-access-token": token, "content-type": "application/json" };
}
async function call(path: string, body: unknown, scheme: "A" | "B") {
  const r = await fetch("https://api.tranzila.com" + path, { method: "POST", headers: await headers(scheme), body: JSON.stringify(body) });
  const j = await r.json().catch(() => ({}));
  return { http: r.status, j: j as Record<string, any> };
}
const authFailed = (x: { http: number; j: Record<string, any> }) => x.http === 401 || x.http === 403 || Number(x.j.error_code) === 20002;
async function getScheme(): Promise<"A" | "B" | null> {
  const { data } = await admin.from("crm_settings").select("tranzila_auth").eq("id", 1).maybeSingle();
  return (data?.tranzila_auth as "A" | "B") || null;
}
const ilDate = () => new Date().toLocaleDateString("en-CA", { timeZone: "Asia/Jerusalem" });

const SITE = "https://www.zisoceramics.com";
// Tranzila's iframe page, in our colours. cred_type 1 = regular charge; 8 + maxpay = the customer may choose instalments.
export function frameUrl(row: { id: number; pay_token: string; amount: number | string; description?: string | null; payments?: number | null }) {
  const n = Math.min(12, Math.max(1, Math.round(Number(row.payments) || 1)));
  const q = new URLSearchParams({ sum: Number(row.amount).toFixed(2), currency: "1", cred_type: n > 1 ? "8" : "1", ...(n > 1 ? { maxpay: String(n) } : {}), lang: "il", nologo: "1",
    trBgColor: "ffffff", trTextColor: "1e1b17", trButtonColor: "8a6a35", pdesc: String(row.description || "תשלום לזיסו קרמיקה").slice(0, 80),
    zpay: String(row.id), zk: row.pay_token, success_url_address: SITE + "/pay/done.html", fail_url_address: SITE + "/pay/done.html?fail=1" });
  return `https://direct.tranzila.com/${TERMINAL}/iframenew.php?` + q.toString();
}
// The words that go with a link: the same as payText in the CRM chat (src/crm/index.html).
const money = (n: unknown) => "₪" + Number(n).toLocaleString("en-US", { maximumFractionDigits: 2 });
export const payText = (amount: unknown, link: string) => "סכום לתשלום: " + money(amount) + "\nלתשלום מאובטח בכרטיס אשראי, דרך טרנזילה:\n" + link +
  "\nאחרי התשלום תקבלו מאיתנו אישור. לשאלות: 050-4770040\nנהניתם מהשירות? נשמח לדירוג קצר: " + SITE + "/rate/";
const GRAPH = "https://graph.facebook.com/v23.0", PAY_TPL = "ziso_pay_link";
async function sendLink(req: Request, body: Record<string, unknown>, jwt: string, email: string, staffName: string) {
  const { data: row } = await admin.from("crm_pay_requests").select("id, tail9, amount, description, status, payments, pay_token, pr_link").eq("id", Number(body.id) || 0).maybeSingle();
  if (!row || !row.pr_link) return json(req, { ok: false, code: "not_found", error: "בקשת התשלום לא נמצאה" }, 404);
  if (row.status !== "created") return json(req, { ok: false, code: row.status, error: row.status === "paid" ? "הבקשה הזו כבר שולמה" : "הבקשה הזו כבר סגורה" }, 409);
  let d = String(body.phone || "").replace(/\D/g, ""); if (d.startsWith("972")) d = "0" + d.slice(3);
  if (!/^05\d{8}$/.test(d)) return json(req, { ok: false, code: "bad_phone", error: "זה לא מספר נייד ישראלי תקין" }, 400);
  const t9 = d.slice(1), to = "972" + t9;
  const { data: set } = await admin.from("crm_settings").select("pay_frame_on, send_enabled").eq("id", 1).maybeSingle();
  const link = set?.pay_frame_on && Number(row.payments) === 1 ? SITE + "/pay/?t=" + row.pay_token : String(row.pr_link), text = payText(row.amount, link);
  const log = (how: string, detail: Record<string, unknown> = {}) => admin.from("crm_audit").insert({ who: email, action: "pay_link_send", tail9: t9, detail: { id: row.id, how, ...detail } }).then(() => {}, () => {});
  const w = await fetch(url + "/functions/v1/wa-send", { method: "POST", headers: { authorization: "Bearer " + jwt, "content-type": "application/json" }, body: JSON.stringify({ phone: d, text }), signal: AbortSignal.timeout(20000) }).catch(() => null);
  const j: any = w ? await w.json().catch(() => null) : null;
  if (j?.ok) { await log("text"); return json(req, { ok: true, how: "text", link }); }
  // no answer at all: it may have gone out, so nothing is sent a second time from here
  if (!j) { await log("unknown"); return json(req, { ok: false, code: "unknown", error: "לא ידוע אם ההודעה יצאה. לבדוק בשיחה עם הלקוח ב-CRM לפני ששולחים שוב", link, text }, 502); }
  const outside = j.window === "closed" || String(j.error || "").startsWith("שולחים רק ללקוחות");
  if (!outside || !set?.send_enabled) { await log("refused", { error: String(j.error || "").slice(0, 160) }); return json(req, { ok: false, code: "wa", error: String(j.error || "ההודעה לא נשלחה"), link, text }, 502); }
  const { data: cfg } = await admin.from("wa_config").select("token, waba_id, phone_number_id").eq("id", 1).maybeSingle();
  const h = { authorization: `Bearer ${cfg?.token}` };
  const tp = cfg?.token ? await (await fetch(`${GRAPH}/${cfg.waba_id}/message_templates?name=${PAY_TPL}&fields=name,status`, { headers: h })).json().catch(() => ({})) : {};
  if ((tp?.data || []).find((x: any) => x.name === PAY_TPL)?.status !== "APPROVED") {
    await log("no_window");
    return json(req, { ok: false, code: "no_window", error: "הלקוח לא כתב לנו בוואטסאפ ב-24 השעות האחרונות, ואז מותר לשלוח רק נוסח שמטא אישרה מראש", link, text }, 409);
  }
  const { data: cu } = await admin.from("crm_customers").select("name").eq("tail9", row.tail9).is("deleted_at", null).maybeSingle();
  const one = (s: unknown, n: number) => String(s || "").replace(/\s+/g, " ").trim().slice(0, n);
  const params = [one(cu?.name, 40) || "לקוח יקר", Number(row.amount).toLocaleString("en-US", { maximumFractionDigits: 2 }), one(row.description, 60) || "הזמנה", link];
  const sr = await fetch(`${GRAPH}/${cfg!.phone_number_id}/messages`, { method: "POST", headers: { ...h, "content-type": "application/json" },
    body: JSON.stringify({ messaging_product: "whatsapp", to, type: "template", template: { name: PAY_TPL, language: { code: "he" }, components: [{ type: "body", parameters: params.map((t) => ({ type: "text", text: t })) }] } }) }).catch(() => null);
  const sj: any = sr ? await sr.json().catch(() => ({})) : null, wamid = sj?.messages?.[0]?.id;
  if (!sr) { await log("unknown"); return json(req, { ok: false, code: "unknown", error: "לא ידוע אם ההודעה יצאה. לבדוק בשיחה עם הלקוח ב-CRM לפני ששולחים שוב", link, text }, 502); }
  if (!sr.ok || !wamid) { await log("failed", { error: String(sj?.error?.message || sr.status).slice(0, 160) }); return json(req, { ok: false, code: "wa", error: "וואטסאפ לא קיבל את ההודעה", link, text }, 502); }
  await admin.from("wa_messages").upsert({ id: wamid, ts: new Date().toISOString(), phone: d, dir: "out", type: "template", text: `שלום ${params[0]}, כאן זיסו קרמיקה. קישור לתשלום ${params[1]} ₪ עבור ${params[2]}: ${link}`,
    name: staffName || null, source: "crm", biz_phone: "972504770040", raw: { template: PAY_TPL, crm: { by: email, pay_request: row.id } } }, { onConflict: "id", ignoreDuplicates: true });
  await log("template");
  return json(req, { ok: true, how: "template", link });
}
async function publicAction(req: Request, body: Record<string, unknown>) {
  const t = String(body.t || "").toLowerCase();
  if (!/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(t)) return json(req, { ok: false, error: "קישור התשלום לא תקין" }, 400);
  const { data: row } = await admin.from("crm_pay_requests").select("id, pay_token, amount, description, status, payments, pr_link, paid_code, paid_sum, paid_at").eq("pay_token", t).maybeSingle();
  if (!row) return json(req, { ok: false, error: "בקשת התשלום לא נמצאה" }, 404);
  // code = the approval number the card company gave; it is what the payer sees on our confirmation screen
  const paid = row.status === "paid" ? { code: row.paid_code || null, paid_at: row.paid_at } : {};
  if (body.action === "pay_state") return json(req, { ok: true, status: row.status, ...paid });
  return json(req, { ok: true, status: row.status, amount: Number(row.status === "paid" && row.paid_sum ? row.paid_sum : row.amount), description: row.description, ...paid,
    ...(row.status === "created" ? { frame_url: frameUrl(row), link: row.pr_link || null } : {}) });
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors(req) });
  if (req.method !== "POST") return json(req, { ok: false, error: "POST only" }, 405);
  const body = await req.json().catch(() => ({}));
  if (body?.action === "pay_info" || body?.action === "pay_state") return await publicAction(req, body);
  const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  const email = u?.user?.email?.toLowerCase();
  if (!email) return json(req, { ok: false, error: "לא מחובר" }, 401);
  const { data: staff } = await admin.from("crm_staff").select("email, name").eq("active", true).ilike("email", email).maybeSingle();
  if (!staff) return json(req, { ok: false, error: "לא מורשה" }, 403);
  const configured = !!(Deno.env.get("TRANZILA_APP_KEY") && Deno.env.get("TRANZILA_SECRET"));
  const action = String(body.action || "");

  if (action === "status") return json(req, { ok: true, configured, auth: await getScheme() });
  if (action === "send_link") return await sendLink(req, body, jwt, email, String(staff.name || ""));
  if (!configured) return json(req, { ok: false, error: "מפתחות טרנזילה עוד לא הוגדרו" }, 503);

  if (action === "check") {
    if (!isOwner(email)) return json(req, { ok: false, error: "רק אביב" }, 403);
    const d = ilDate(), q = { terminal_name: TERMINAL, transaction_start_date: d, transaction_end_date: d, page: 1 };
    const out: Record<string, unknown> = {};
    for (const s of ["A", "B"] as const) {
      const x = await call("/v1/transactions", q, s);
      out[s] = { http: x.http, error_code: x.j.error_code ?? null, message: x.j.message ?? null };
      if (!authFailed(x) && x.http < 300) {
        await admin.from("crm_settings").update({ tranzila_auth: s, updated_by: email, updated_at: new Date().toISOString() }).eq("id", 1);
        return json(req, { ok: true, scheme: s, results: out });
      }
    }
    return json(req, { ok: false, error: "האימות מול טרנזילה נכשל", results: out }, 502);
  }

  if (action === "create") {
    const tail9 = String(body.tail9 || "").replace(/\D/g, "");
    if (tail9.length !== 9) return json(req, { ok: false, error: "tail9 חסר" }, 400);
    const test = body.test === true;
    if (test && !isOwner(email)) return json(req, { ok: false, error: "בדיקה רק לאביב" }, 403);
    const amount = test ? 5 : Math.round(Number(body.amount) * 100) / 100;
    if (!(amount >= 1 && amount <= 200000)) return json(req, { ok: false, error: "סכום לא תקין" }, 400);
    if (!test) {
      // no answer from the gate never stops a payment: it is then opened as it always was
      const { data: gate } = await admin.rpc("crm_pay_gate", { p_tail9: tail9, p_amount: amount, p_deal: Number(body.deal_id) || null });
      if (gate?.refused) return json(req, { ok: false, code: "terminal", error: String(gate.refused) }, 409);
    }
    const asked = test ? 1 : Math.min(12, Math.max(1, Math.round(Number(body.payments) || 1)));
    const desc = String(body.description || "תשלום לזיסו קרמיקה").slice(0, 80);
    const [c1, c2] = await Promise.all([
      admin.from("crm_customers").select("name").eq("tail9", tail9).is("deleted_at", null).maybeSingle(),
      admin.from("priority_customers").select("name").eq("tail9", tail9).limit(1).maybeSingle(),
    ]);
    const name = test ? "בדיקה - אביב" : String(c1.data?.name || c2.data?.name || "לקוח זיסו").slice(0, 60);
    const pr = {
      terminal_name: TERMINAL, created_by_user: email.split("@")[0].slice(0, 30), created_by_system: "ziso-crm", created_via: "TRAPI",
      request_date: ilDate(), request_language: "hebrew", response_language: "hebrew", action_type: 1,
      // payment_plans: 1 = regular, 8 = instalments; payments_number = the most payments the customer may choose
      request_currency: "ILS", request_vat: 18, payments_number: asked, payment_plans: asked > 1 ? [1, 8] : [1], payment_methods: [1, 15], // card + Apple Pay; falls back to card only if Apple Pay isn't enabled (20403)
      // Tranzila requires a send channel (error 20404 without one). The email goes to our own mailbox (or Aviv's
      // on a test), never to the customer: staff send the link on WhatsApp.
      client: { name, contact_person: name, email: test ? OWNER : BIZ_EMAIL },
      send_email: { sender_name: "זיסו קרמיקה", sender_email: BIZ_EMAIL },
      items: [{ name: desc, unit_price: amount, units_number: 1, type: "I", price_type: "G", currency_code: "ILS" }],
    };
    const { data: row } = await admin.from("crm_pay_requests").insert({ tail9, amount, description: desc, test, created_by: email, payments: asked }).select("id, pay_token").single();
    let scheme = await getScheme(), x = await call("/v1/pr/create", pr, scheme || "A");
    if (!scheme && authFailed(x)) { scheme = "B"; x = await call("/v1/pr/create", pr, "B"); } else if (!scheme) scheme = "A";
    if (Number(x.j.error_code) === 20403) { pr.payment_methods = [1]; x = await call("/v1/pr/create", pr, scheme!); }
    const failed = () => Number(x.j.error_code) !== 0 || !x.j.pr_link;
    const errText = () => `http ${x.http} code ${x.j.error_code ?? "?"}: ${String(x.j.message || "").slice(0, 200)}`;
    let payments = asked, instErr: string | null = null;
    if (failed() && asked > 1 && !authFailed(x)) {
      // Tranzila refused the instalment request: keep the reason for the audit row and make a single-payment link instead
      instErr = errText(); payments = 1; pr.payments_number = 1; pr.payment_plans = [1]; pr.payment_methods = [1, 15];
      x = await call("/v1/pr/create", pr, scheme!);
      if (Number(x.j.error_code) === 20403) { pr.payment_methods = [1]; x = await call("/v1/pr/create", pr, scheme!); }
    }
    if (failed()) {
      const err = errText();
      await admin.from("crm_pay_requests").update({ status: "failed", error: err }).eq("id", row!.id);
      return json(req, { ok: false, error: "טרנזילה לא יצרו לינק (" + err + ")" }, 502);
    }
    await admin.from("crm_settings").update({ tranzila_auth: scheme }).eq("id", 1).is("tranzila_auth", null);
    await admin.from("crm_pay_requests").update({ pr_id: String(x.j.pr_id ?? ""), pr_link: String(x.j.pr_link), payments }).eq("id", row!.id);
    await admin.from("crm_audit").insert({ who: email, action: "pay_request", tail9, detail: { id: row!.id, amount, test, methods: pr.payment_methods, payments, payments_asked: asked, instalments_error: instErr } });
    // page_link = the same request on our own payment page (/pay/). Given only once in-page payment is switched on
    // (crm_settings.pay_frame_on); the till and the customer card then use it instead of Tranzila's link.
    // Single payments only for now: the frame was proven with a real charge on 18.11.2026 for one payment; a request
    // with instalments keeps Tranzila's link until the frame's instalment mode (cred_type 8) was seen working.
    const { data: set } = await admin.from("crm_settings").select("pay_frame_on").eq("id", 1).maybeSingle();
    return json(req, { ok: true, pr_link: x.j.pr_link, pr_id: x.j.pr_id, amount, payments, payments_asked: asked, id: row!.id, pay_token: row!.pay_token,
      ...(set?.pay_frame_on && payments === 1 ? { page_link: SITE + "/pay/?t=" + row!.pay_token } : {}) });
  }
  return json(req, { ok: false, error: "action לא מוכר" }, 400);
});
