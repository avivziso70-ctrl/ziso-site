// Finishes the coexistence onboarding of 050-4770040 without the Embedded Signup code (28.10.2026: the signup
// succeeded at Meta but the page never posted the code). Uses a ziso_ceramics system-user token that Aviv pastes
// into the Supabase secret WA_SYSTEM_TOKEN, finds the number on the shared WABA, subscribes our app to its webhooks,
// runs the one-time contacts and history syncs (within 24h of onboarding) and stores the token in wa_config.
// Auth: header x-test-key (same admin key as wa-export / social-webhook). Body {dry:true} only reads;
// {refresh:true} checks the secret's token (type, expiry, access to the number) and swaps it into wa_config, no syncs.
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const G = "https://graph.facebook.com/v23.0";
const WABA_ID = "197259438885042";
const PHONE_TAIL = "504770040";
const KEY_SHA256 = "15f12bc1f8ec589ebd19eb0048bb14cc15959889f524e1ae4d01ed9473b58585";
const hex = (b: ArrayBuffer) => [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s || "")));
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });

async function graph(path: string, token: string, method = "GET", body?: unknown) {
  const r = await fetch(`${G}/${path}`, { method, headers: { Authorization: `Bearer ${token}`, "content-type": "application/json" }, body: body ? JSON.stringify(body) : undefined });
  return { status: r.status, body: await r.json().catch(() => ({})) };
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ ok: false }, 405);
  if ((await sha256(req.headers.get("x-test-key") || "")) !== KEY_SHA256) return json({ ok: false }, 403);
  const { dry, refresh } = await req.json().catch(() => ({}));
  const token = Deno.env.get("WA_SYSTEM_TOKEN");
  if (!token) return json({ ok: false, error: "WA_SYSTEM_TOKEN not set" }, 500);

  const steps: Record<string, unknown> = {};
  steps.numbers = await graph(`${WABA_ID}/phone_numbers?fields=id,display_phone_number,verified_name,is_on_biz_app,platform_type,status`, token);
  const num = ((steps.numbers as any).body?.data || []).find((n: any) => (n.display_phone_number || "").replace(/\D/g, "").endsWith(PHONE_TAIL));
  if (!num) return json({ ok: false, error: "number not found on WABA", steps });
  if (dry) return json({ ok: true, dry: true, phone_number_id: num.id, steps });
  if (refresh) {
    // A short-lived user token is exchanged here for a ~60-day one (needs WA_APP_SECRET), so nobody has to hunt
    // for the right "Extend" string in Meta's tools.
    let tok = token;
    const secret = Deno.env.get("WA_APP_SECRET");
    if (secret) {
      const ex = await fetch(`${G}/oauth/access_token?grant_type=fb_exchange_token&client_id=1742263687036823&client_secret=${secret}&fb_exchange_token=${encodeURIComponent(token)}`);
      const ej = await ex.json().catch(() => ({}));
      if (ej.access_token) tok = ej.access_token;
    }
    const dbg = await graph(`debug_token?input_token=${encodeURIComponent(tok)}`, tok);
    const d = (dbg.body as any)?.data || {};
    const info = { type: d.type, app_id: d.app_id, is_valid: d.is_valid, expires_at: d.expires_at, scopes: d.scopes };
    // never swap in a short-lived token (28.10: a 1-hour user token replaced the 60-day one); 0 = never expires
    if (!d.is_valid || (d.expires_at && d.expires_at * 1000 < Date.now() + 7 * 86400_000)) return json({ ok: false, refreshed: false, exchanged: tok !== token, has_app_secret: !!secret, error: "token invalid or expires within 7 days", token_info: info });
    const { error } = await db.from("wa_config").update({ token: tok, phone_number_id: num.id, waba_id: WABA_ID }).eq("id", 1);
    return json({ ok: !error, refreshed: !error, exchanged: tok !== token, has_app_secret: !!secret, token_info: info, error: error?.message });
  }

  steps.subscribe = await graph(`${WABA_ID}/subscribed_apps`, token, "POST");
  steps.contacts = await graph(`${num.id}/smb_app_data`, token, "POST", { messaging_product: "whatsapp", sync_type: "smb_app_state_sync" });
  steps.history = await graph(`${num.id}/smb_app_data`, token, "POST", { messaging_product: "whatsapp", sync_type: "history" });
  await db.from("wa_config").upsert({ id: 1, waba_id: WABA_ID, phone_number_id: num.id, token, onboarded_at: new Date().toISOString(), steps });
  return json({ ok: true, phone_number_id: num.id, steps });
});
