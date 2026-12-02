// wa-send: staff reply from zisoceramics.com/crm to a customer on WhatsApp (business number 050-4770040).
// POST with the signed-in staff user's Supabase JWT. JSON { phone, text } or multipart { phone, file, caption }.
// Rules (agreed with the WhatsApp thread, 29.10.2026):
//  - only to customers who wrote first; staff numbers (wa_config.no_bot_phones) never;
//  - free text only within 23.5h of the customer's last live inbound message; otherwise status window=closed
//    (approved templates for customers are a separate step);
//  - after a successful send: insert the outbound row into wa_messages (source 'crm', so the bot stays quiet),
//    mark the customer's open 'new' lead as answered, write crm_audit;
//  - the token is read only here, through the service role, and never returned; wa_config is never written;
//  - crm_settings.send_enabled must be true, or the phone tail must be in crm_settings.send_allowed_tails (tests).
import { createClient } from "npm:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const admin = createClient(url, service, { auth: { autoRefreshToken: false, persistSession: false } });
const GRAPH = "https://graph.facebook.com/v21.0";
const ORIGINS = ["https://www.zisoceramics.com", "https://zisoceramics.com", "http://localhost:8000"];
const WINDOW_MS = 23.5 * 3600 * 1000, MAX_FILE = 5 * 1024 * 1024;
const IMAGE_TYPES = ["image/jpeg", "image/png", "image/webp"];
const DOC_TYPES = ["application/pdf", "text/plain", "application/vnd.ms-excel", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", "application/msword", "application/vnd.openxmlformats-officedocument.wordprocessingml.document"];

function cors(req: Request) {
  const o = req.headers.get("origin") || "";
  return { "access-control-allow-origin": ORIGINS.includes(o) ? o : ORIGINS[0], "access-control-allow-headers": "authorization, content-type", "access-control-allow-methods": "POST, OPTIONS", vary: "origin", "content-type": "application/json" };
}
const json = (req: Request, body: unknown, status = 200) => new Response(JSON.stringify(body), { status, headers: cors(req) });
const digits = (s: string) => String(s || "").replace(/\D/g, "");
const tail9 = (s: string) => { const d = digits(s); return d.length >= 9 ? d.slice(-9) : ""; };

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors(req) });
  if (req.method !== "POST") return json(req, { ok: false, error: "POST only" }, 405);
  const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  const email = u?.user?.email?.toLowerCase();
  if (!email) return json(req, { ok: false, error: "לא מחובר" }, 401);
  const { data: staff } = await admin.from("crm_staff").select("email,name").eq("active", true).ilike("email", email).maybeSingle();
  if (!staff) return json(req, { ok: false, error: "לא מורשה" }, 403);

  // input
  let phone = "", text = "", caption = "", file: File | null = null;
  const ct = req.headers.get("content-type") || "";
  if (ct.includes("multipart/form-data")) {
    const fd = await req.formData();
    phone = String(fd.get("phone") || ""); caption = String(fd.get("caption") || "").trim();
    const f = fd.get("file"); if (f instanceof File) file = f;
    if (!file) return json(req, { ok: false, error: "אין קובץ" }, 400);
    if (file.size > MAX_FILE) return json(req, { ok: false, error: "הקובץ גדול מ-5MB" }, 400);
    if (![...IMAGE_TYPES, ...DOC_TYPES].includes(file.type)) return json(req, { ok: false, error: "סוג קובץ לא נתמך (תמונה, PDF, וורד או אקסל)" }, 400);
  } else {
    const b = await req.json().catch(() => ({}));
    phone = String(b.phone || ""); text = String(b.text || "").trim();
    if (!text) return json(req, { ok: false, error: "אין טקסט" }, 400);
    if (text.length > 4000) return json(req, { ok: false, error: "ההודעה ארוכה מדי (עד 4,000 תווים)" }, 400);
  }
  const t9 = tail9(phone);
  if (!t9) return json(req, { ok: false, error: "מספר לא תקין" }, 400);
  let d = digits(phone); if (d.startsWith("0")) d = "972" + d.slice(1);
  const to = d, local = d.startsWith("972") ? "0" + d.slice(3) : d;

  // rules
  const [{ data: cfg }, { data: settings }] = await Promise.all([
    admin.from("wa_config").select("token,phone_number_id,no_bot_phones").eq("id", 1).maybeSingle(),
    admin.from("crm_settings").select("send_enabled,send_allowed_tails").eq("id", 1).maybeSingle(),
  ]);
  if (!cfg?.token || !cfg?.phone_number_id) return json(req, { ok: false, error: "וואטסאפ לא מחובר" }, 503);
  if ((cfg.no_bot_phones || []).some((p: string) => tail9(p) === t9)) return json(req, { ok: false, error: "זה מספר של הצוות, לא לקוח" }, 403);
  if (!settings?.send_enabled && !(settings?.send_allowed_tails || []).includes(t9)) return json(req, { ok: false, error: "השליחה מהדף עדיין לא פתוחה. נפתחת אחרי הבדיקה של אביב; בינתיים עונים מהטלפון." }, 403);
  const { data: lastIn } = await admin.from("wa_messages").select("ts,source").like("phone", "%" + t9).eq("dir", "in").neq("type", "errors").not("source", "in", "(test,bot-dry)").order("ts", { ascending: false }).limit(1).maybeSingle();
  if (!lastIn) return json(req, { ok: false, error: "שולחים רק ללקוחות שכתבו לנו קודם" }, 403);
  const { data: lastLive } = await admin.from("wa_messages").select("ts").like("phone", "%" + t9).eq("dir", "in").eq("source", "live").neq("type", "errors").order("ts", { ascending: false }).limit(1).maybeSingle();
  if (!lastLive || Date.now() - new Date(lastLive.ts).getTime() > WINDOW_MS) {
    return json(req, { ok: false, window: "closed", error: "עברו יותר מ-24 שעות מההודעה האחרונה של הלקוח: לפי כללי מטא אפשר לשלוח רק תבנית מאושרת. בינתיים לענות מהטלפון או להתקשר." }, 409);
  }

  // send
  const auth = { authorization: `Bearer ${cfg.token}` };
  let payload: Record<string, unknown>, type = "text", mediaId = "";
  if (file) {
    const up = new FormData(); up.append("messaging_product", "whatsapp"); up.append("type", file.type); up.append("file", file, file.name);
    const ur = await fetch(`${GRAPH}/${cfg.phone_number_id}/media`, { method: "POST", headers: auth, body: up });
    const uj = await ur.json().catch(() => ({}));
    if (!ur.ok || !uj.id) return json(req, { ok: false, error: "העלאת הקובץ לוואטסאפ נכשלה" + (uj.error?.message ? ": " + uj.error.message : "") }, 502);
    mediaId = uj.id;
    type = IMAGE_TYPES.includes(file.type) ? "image" : "document";
    payload = { messaging_product: "whatsapp", to, type, [type]: type === "image" ? { id: mediaId, ...(caption ? { caption } : {}) } : { id: mediaId, filename: file.name, ...(caption ? { caption } : {}) } };
  } else {
    payload = { messaging_product: "whatsapp", to, type: "text", text: { body: text, preview_url: false } };
  }
  const sr = await fetch(`${GRAPH}/${cfg.phone_number_id}/messages`, { method: "POST", headers: { ...auth, "content-type": "application/json" }, body: JSON.stringify(payload) });
  const sj = await sr.json().catch(() => ({}));
  const wamid = sj?.messages?.[0]?.id;
  if (!sr.ok || !wamid) {
    await admin.from("crm_audit").insert({ who: email, action: "send_failed", tail9: t9, detail: { status: sr.status, error: sj?.error?.message || null } });
    return json(req, { ok: false, error: "השליחה נכשלה" + (sj?.error?.message ? ": " + sj.error.message : " (" + sr.status + ")") }, 502);
  }

  // record (bot-quiet rule reads source 'crm'); never fail the request after a successful send
  const now = new Date().toISOString();
  const raw: Record<string, unknown> = { graph: sj, crm: { by: email } };
  if (file) raw[type] = { id: mediaId, filename: file.name, mime_type: file.type, ...(caption ? { caption } : {}) };
  const { error: insErr } = await admin.from("wa_messages").upsert({ id: wamid, ts: now, phone: local, dir: "out", type, text: file ? (caption || null) : text, name: staff.name, source: "crm", biz_phone: "972504770040", raw }, { onConflict: "id", ignoreDuplicates: true });
  const { data: lead } = await admin.from("leads").select("id").eq("phone_tail9", t9).eq("stage", "new").order("created_at", { ascending: false }).limit(1).maybeSingle();
  if (lead) await admin.rpc("set_lead_stage", { p_id: lead.id, p_stage: "answered" });
  await admin.from("crm_audit").insert({ who: email, action: "send", tail9: t9, detail: { id: wamid, type, lead: lead?.id || null, insert_error: insErr?.message || null } });
  return json(req, { ok: true, id: wamid, type, lead_answered: !!lead });
});
