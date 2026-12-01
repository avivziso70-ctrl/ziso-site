// One-shot helper (2.11.2026, Aviv approved in the CRM receipts thread): submits the UTILITY template ziso_document
// (Hebrew, DOCUMENT header, body with 2 variables) to Meta for review, or reports its status if it already exists.
// Takes no input, never prints the token. Safe to call again: it only reads when the template is already there.
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const G = "https://graph.facebook.com/v23.0";
const APP_ID = "1742263687036823";
const NAME = "ziso_document";
const json = (o: unknown) => new Response(JSON.stringify(o), { headers: { "content-type": "application/json" } });

Deno.serve(async () => {
  const { data: cfg } = await db.from("wa_config").select("token, waba_id").eq("id", 1).maybeSingle();
  if (!cfg?.token || !cfg?.waba_id) return json({ ok: false, error: "wa_config empty" });
  const h = { Authorization: `Bearer ${cfg.token}` };
  const ex = await (await fetch(`${G}/${cfg.waba_id}/message_templates?name=${NAME}&fields=name,status,category,language,rejected_reason`, { headers: h })).json().catch(() => ({}));
  if (ex.data?.length) return json({ ok: true, exists: true, templates: ex.data });
  if (ex.error) return json({ ok: false, step: "lookup", error: ex.error.message });
  // sample document for the header example (Meta wants an uploaded example handle)
  const pdf = new TextEncoder().encode("%PDF-1.4\n1 0 obj<</Type/Catalog/Pages 2 0 R>>endobj\n2 0 obj<</Type/Pages/Kids[3 0 R]/Count 1>>endobj\n3 0 obj<</Type/Page/Parent 2 0 R/MediaBox[0 0 200 200]>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF\n");
  const s = await (await fetch(`${G}/${APP_ID}/uploads?file_length=${pdf.length}&file_type=application/pdf&file_name=sample.pdf`, { method: "POST", headers: h })).json().catch(() => ({}));
  if (!s.id) return json({ ok: false, step: "upload-session", error: s.error?.message });
  const up = await (await fetch(`${G}/${s.id}`, { method: "POST", headers: { Authorization: `OAuth ${cfg.token}`, file_offset: "0" }, body: pdf })).json().catch(() => ({}));
  if (!up.h) return json({ ok: false, step: "upload", error: up.error?.message });
  const body = {
    name: NAME, language: "he", category: "UTILITY",
    components: [
      { type: "HEADER", format: "DOCUMENT", example: { header_handle: [up.h] } },
      { type: "BODY", text: "שלום {{1}}, מצורף העתק {{2}} מזיסו קרמיקה. לשאלות אפשר להשיב להודעה הזו.", example: { body_text: [["דנה", "קבלה מספר 1234"]] } },
    ],
  };
  const r = await fetch(`${G}/${cfg.waba_id}/message_templates`, { method: "POST", headers: { ...h, "content-type": "application/json" }, body: JSON.stringify(body) });
  const j = await r.json().catch(() => ({}));
  return json({ ok: r.ok, http: r.status, id: j.id, status: j.status, category: j.category, error: j.error ? { message: j.error.message, user_msg: j.error.error_user_msg, code: j.error.code } : null });
});
