// Finishes WhatsApp Embedded Signup (coexistence) for Ziso's own number.
// The signup page posts {code, waba_id, phone_number_id}. We exchange the code for a business token,
// subscribe our app to the WABA's webhooks, then ask Meta to sync contacts and 6 months of history
// (must happen within 24h of onboarding). The token is stored in wa_config (service role only).
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const G = "https://graph.facebook.com/v23.0";
const APP_ID = "1742263687036823";
const ALLOWED_ORIGIN = "https://www.zisoceramics.com";
const cors = { "Access-Control-Allow-Origin": ALLOWED_ORIGIN, "Access-Control-Allow-Headers": "content-type", "Access-Control-Allow-Methods": "POST, OPTIONS" };
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { ...cors, "content-type": "application/json" } });

async function graph(path: string, token: string, method = "GET", body?: unknown) {
  const r = await fetch(`${G}/${path}`, { method, headers: { Authorization: `Bearer ${token}`, "content-type": "application/json" }, body: body ? JSON.stringify(body) : undefined });
  return { status: r.status, body: await r.json().catch(() => ({})) };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "POST") return json({ ok: false }, 405);
  const { code, waba_id, phone_number_id } = await req.json().catch(() => ({}));
  if (!code || !waba_id || !phone_number_id) return json({ ok: false, error: "missing fields" }, 400);
  const secret = Deno.env.get("WA_APP_SECRET");
  if (!secret) return json({ ok: false, error: "WA_APP_SECRET not set" }, 500);
  // Security review 1.12.2026: the number is connected. Without this lock anyone who finished the signup popup with
  // their own WhatsApp account could post a code here and replace our token. To connect again on purpose, clear
  // wa_config.token first (service role only).
  const { data: cur } = await db.from("wa_config").select("token").eq("id", 1).maybeSingle();
  if (cur?.token) return json({ ok: false, error: "already connected" }, 409);

  const tr = await fetch(`${G}/oauth/access_token?client_id=${APP_ID}&client_secret=${secret}&code=${encodeURIComponent(code)}`);
  const tok = await tr.json();
  if (!tok.access_token) return json({ ok: false, step: "token", error: tok.error?.message }, 400);
  const token = tok.access_token as string;

  const steps: Record<string, unknown> = {};
  steps.subscribe = await graph(`${waba_id}/subscribed_apps`, token, "POST");
  steps.contacts = await graph(`${phone_number_id}/smb_app_data`, token, "POST", { messaging_product: "whatsapp", sync_type: "smb_app_state_sync" });
  steps.history = await graph(`${phone_number_id}/smb_app_data`, token, "POST", { messaging_product: "whatsapp", sync_type: "history" });

  await db.from("wa_config").upsert({ id: 1, waba_id, phone_number_id, token, onboarded_at: new Date().toISOString(), steps });
  return json({ ok: true, steps });
});
