// Connects Ziso's Facebook Page + linked Instagram professional account to the comment auto-reply.
// POST {access_token} from https://www.zisoceramics.com/social-connect.html (Facebook Login popup).
// Exchanges it for a long-lived user token, takes the Page token (does not expire), subscribes the Page
// to this app's webhooks, and stores page/IG ids + token in social_config (never returned to the browser).
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v23.0";
const APP_ID = "1742263687036823";
const ORIGIN = "https://www.zisoceramics.com";
const cors = { "access-control-allow-origin": ORIGIN, "access-control-allow-methods": "POST, OPTIONS", "access-control-allow-headers": "content-type" };
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "content-type": "application/json" } });

async function get(path: string, params: Record<string, string>) {
  const r = await fetch(`${GRAPH}/${path}?${new URLSearchParams(params)}`);
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(`${path}: ${j?.error?.message || r.status}`);
  return j;
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors });
  if (req.method !== "POST") return json({ error: "POST only" }, 405);
  const steps: Record<string, unknown> = {};
  try {
    const { access_token } = await req.json();
    if (!access_token) return json({ error: "missing access_token" }, 400);
    // the token must belong to this app
    const dbg = await get("debug_token", { input_token: access_token, access_token: `${APP_ID}|${Deno.env.get("WA_APP_SECRET")}` });
    if (dbg?.data?.app_id !== APP_ID || !dbg?.data?.is_valid) return json({ error: "token not for this app" }, 403);
    steps.scopes = dbg.data.scopes;
    const long = await get("oauth/access_token", {
      grant_type: "fb_exchange_token", client_id: APP_ID, client_secret: Deno.env.get("WA_APP_SECRET")!, fb_exchange_token: access_token,
    });
    const pages = (await get("me/accounts", { fields: "id,name,access_token,instagram_business_account{id,username}", access_token: long.access_token })).data || [];
    steps.pages = pages.map((p: any) => ({ id: p.id, name: p.name, ig: p.instagram_business_account?.username || null }));
    const page = pages.find((p: any) => /ziso|זיסו/i.test(`${p.name} ${p.instagram_business_account?.username || ""}`)) || pages[0];
    if (!page) return json({ error: "no Facebook Page was shared with the app", steps }, 400);
    // Security review 1.12.2026: once a Page is connected, only the same Page may reconnect (token renewal).
    // Without this, anyone who logs in to the app with their own Page could replace ours.
    const { data: cur } = await db.from("social_config").select("page_id").eq("id", 1).maybeSingle();
    if (cur?.page_id && cur.page_id !== page.id) return json({ error: "a different Page is already connected" }, 409);
    const sub = await fetch(`${GRAPH}/${page.id}/subscribed_apps?${new URLSearchParams({ subscribed_fields: "feed,messages", access_token: page.access_token })}`, { method: "POST" });
    steps.subscribed = (await sub.json().catch(() => ({})));
    await db.from("social_config").upsert({
      id: 1, page_id: page.id, page_name: page.name, ig_user_id: page.instagram_business_account?.id || null,
      ig_username: page.instagram_business_account?.username || null, page_token: page.access_token,
      connected_at: new Date().toISOString(), steps,
    });
    return json({ ok: true, page: page.name, instagram: page.instagram_business_account?.username || null, subscribed: steps.subscribed });
  } catch (e) {
    return json({ error: String((e as Error).message), steps }, 500);
  }
});
