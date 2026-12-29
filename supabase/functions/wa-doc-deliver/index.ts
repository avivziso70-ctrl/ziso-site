// wa-doc-deliver (7.11): sends Priority receipt/invoice copies that the WhatsApp bot requested (crm_doc_requests with
// channel 'wa-bot'). Called by cron every minute and by wa-webhook right after it creates a request. No input needed:
// it scans for finished requests that were not delivered yet, so it is idempotent and a lost call costs at most a minute.
//   status done            -> download the PDF from the private bucket priority-docs and send it as a document message
//   status skipped/failed  -> customer asked (requested_by 'bot:wa'): one hand-off line, delivery_error 'handoff_sent'
//                             (delivered_at stays empty: nothing was delivered). Office/agent sends the customer never
//                             asked for: nothing is sent, delivery_error 'not_sent:<status>' (10.11, Kalfa OV case).
//   still queued after 23h -> delivery_error 'window_expired' (the 24h customer-service window is closing; staff handle it)
// Since 29.12 a staff member may ask for a copy to their own WhatsApp (crm-mcp send_to_me): deliver_to is then a number in
// wa_family, and outside the 24h window the same PDF goes on the approved template ziso_document.
// Only ever sends to deliver_to, the number that wrote in and matched the customer card. Kill switch: wa_config.doc_bot.
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v23.0";
const DISCLOSURE_SHORT = "היי, כאן העוזר הדיגיטלי (אוטומטי) של זיסו קרמיקה.";
const DOC_HE: Record<string, string> = { receipt: "קבלה", invoice: "חשבונית מס" };
const DOC_HANDOFF = "העברתי את הבקשה לצוות והם יחזרו אליך בשעות הפעילות (א׳–ה׳ 08:00–18:00, ו׳ 08:00–13:30).";
const digits = (s?: string) => (s || "").replace(/\D/g, "");
const local = (s?: string) => { const d = digits(s); return d.startsWith("972") ? "0" + d.slice(3) : d || null; };

async function store(id: string, phone: string, type: string, text: string, raw: Record<string, unknown>) {
  await db.from("wa_messages").upsert({
    id, ts: new Date().toISOString(), phone, dir: "out", type, text, name: null, source: "bot", biz_phone: "972504770040", raw: { bot: true, ...raw },
  }, { onConflict: "id", ignoreDuplicates: true });
}

async function send(cfg: any, body: Record<string, unknown>) {
  const r = await fetch(`${GRAPH}/${cfg.phone_number_id}/messages`, {
    method: "POST", headers: { authorization: `Bearer ${cfg.token}`, "content-type": "application/json" },
    body: JSON.stringify({ messaging_product: "whatsapp", recipient_type: "individual", ...body }),
  });
  const j = await r.json().catch(() => ({}));
  const id = j?.messages?.[0]?.id as string | undefined;
  if (!r.ok || !id) throw new Error("send: " + (j?.error?.message || r.status));
  return id;
}

async function openerFor(phone: string) {
  const month = new Date(Date.now() - 30 * 86400_000).toISOString();
  const { count } = await db.from("wa_messages").select("id", { count: "exact", head: true }).eq("source", "bot").eq("phone", phone).gte("ts", month);
  return count ? "" : DISCLOSURE_SHORT + "\n\n";
}

async function deliver(cfg: any, r: any) {
  const phone = local(r.deliver_to)!;
  const fail = async (msg: string) => { await db.from("crm_doc_requests").update({ delivery_error: msg.slice(0, 300) }).eq("id", r.id); };
  try {
    if (r.status !== "done") {
      await db.from("wa_events").insert({ field: "doc_handoff", payload: { phone, doc: r.doc, reason: `${r.status}: ${String(r.note || "").slice(0, 150)}`, requested_by: r.requested_by } });
      if (r.requested_by !== "bot:wa") { // the customer did not ask: a failure is the office's to handle, never a message to him
        await db.from("crm_doc_requests").update({ delivery_error: `not_sent:${r.status}` }).eq("id", r.id);
        return "not_sent";
      }
      const never = /לא הודפס/.test(r.note || "") ? "את המסמך הזה הצוות ישלח לך ישירות. " : "לא הצלחתי להפיק את המסמך אוטומטית. ";
      const text = (await openerFor(phone)) + never + DOC_HANDOFF;
      const id = await send(cfg, { to: r.deliver_to, type: "text", text: { preview_url: false, body: text } });
      await store(id, phone, "text", text, { doc_request: r.id });
      await db.from("crm_doc_requests").update({ delivery_error: "handoff_sent" }).eq("id", r.id);
      return "handoff";
    }
    const { data: c } = await db.from("crm_docs").select("path").eq("doc", r.doc).maybeSingle();
    if (!c?.path) throw new Error("done but no crm_docs row");
    const { data: blob, error } = await db.storage.from("priority-docs").download(c.path);
    if (error || !blob) throw new Error("download: " + (error?.message || "empty"));
    const bytes = new Uint8Array(await blob.arrayBuffer());
    if (bytes.length < 1000 || bytes.length > 5_000_000 || String.fromCharCode(...bytes.slice(0, 4)) !== "%PDF") throw new Error("not a usable pdf");
    const { data: d } = await db.from(r.kind === "receipt" ? "priority_receipts" : "priority_invoices").select("date").eq("doc", r.doc).maybeSingle();
    const [y, mo, day] = String(d?.date || "").split("-");
    const filename = `ziso-${r.kind}-${r.doc}.pdf`;
    const { data: staff } = await db.from("wa_family").select("name").eq("phone", phone).maybeSingle();
    const caption = staff ? `${DOC_HE[r.kind] || "מסמך"} ${r.doc}` : `${await openerFor(phone)}מצורף העתק ${DOC_HE[r.kind] || "מסמך"} ${r.doc}${d?.date ? ` מתאריך ${day}/${mo}/${y}` : ""}. אם צריך מסמך אחר, כתבו לי את התאריך או את מספר המסמך.`;
    const up = new FormData();
    up.append("messaging_product", "whatsapp"); up.append("type", "application/pdf"); up.append("file", new File([bytes], filename, { type: "application/pdf" }));
    const ur = await fetch(`${GRAPH}/${cfg.phone_number_id}/media`, { method: "POST", headers: { authorization: `Bearer ${cfg.token}` }, body: up });
    const uj = await ur.json().catch(() => ({}));
    if (!ur.ok || !uj.id) throw new Error("media upload: " + (uj?.error?.message || ur.status));
    const { data: last } = staff ? await db.from("wa_messages").select("ts").eq("phone", phone).eq("dir", "in").eq("source", "live").order("ts", { ascending: false }).limit(1) : { data: null };
    const closed = !!staff && !(last?.length && Date.now() - new Date(last[0].ts).getTime() < 23.5 * 3600_000);
    const id = await send(cfg, closed
      ? { to: r.deliver_to, type: "template", template: { name: "ziso_document", language: { code: "he" }, components: [
        { type: "header", parameters: [{ type: "document", document: { id: uj.id, filename } }] },
        { type: "body", parameters: [{ type: "text", text: staff!.name }, { type: "text", text: caption }] }] } }
      : { to: r.deliver_to, type: "document", document: { id: uj.id, filename, caption } });
    await store(id, phone, "document", caption, { doc: r.doc, kind: r.kind, media_id: uj.id, filename, doc_request: r.id });
    await db.from("crm_doc_requests").update({ delivered_at: new Date().toISOString(), delivery_error: null }).eq("id", r.id);
    return "sent";
  } catch (e) {
    const msg = String((e as Error).message);
    await fail(msg);
    await db.from("wa_events").insert({ field: "bot_error", payload: { phone, error: ("doc-deliver: " + msg).slice(0, 500), doc: r.doc } });
    return "error";
  }
}

Deno.serve(async () => {
  const { data: cfg } = await db.from("wa_config").select("token, phone_number_id, bot_enabled, doc_bot").eq("id", 1).maybeSingle();
  if (!cfg?.doc_bot || !cfg?.bot_enabled || !cfg?.token || !cfg?.phone_number_id) return Response.json({ ok: true, off: true });
  const windowStart = new Date(Date.now() - 23 * 3600_000).toISOString();
  // a request that never finished inside the window can no longer be answered with a plain message
  await db.from("crm_doc_requests").update({ delivery_error: "window_expired" })
    .eq("channel", "wa-bot").is("delivered_at", null).is("delivery_error", null).lt("requested_at", windowStart);
  const { data: rows } = await db.from("crm_doc_requests").select("id, doc, kind, status, note, deliver_to, requested_at, requested_by")
    .eq("channel", "wa-bot").is("delivered_at", null).is("delivery_error", null).neq("status", "queued").not("deliver_to", "is", null)
    .gte("requested_at", windowStart).order("id").limit(10);
  const out: Record<string, string> = {};
  for (const r of rows || []) {
    // claim the row so two overlapping runs never send twice; delivered_at / delivery_error replace the claim below
    const { data: claimed } = await db.from("crm_doc_requests").update({ delivery_error: "sending" })
      .eq("id", r.id).is("delivered_at", null).is("delivery_error", null).select("id");
    if (!claimed?.length) continue;
    out[r.id] = await deliver(cfg, r);
  }
  return Response.json({ ok: true, results: out });
});
