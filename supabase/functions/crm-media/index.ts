// crm-media: shows a WhatsApp photo / file inside the staff page (zisoceramics.com/crm).
// GET ?id=<media id from wa_messages.raw.image.id | document.id | audio.id>. Needs the signed-in staff user's
// Supabase JWT (Authorization: Bearer …); the function checks the email against crm_staff, then fetches the
// media through the Graph API with the business token (wa_config, service role only) and streams it back.
// Nothing is stored; the browser caches it for an hour. Token never reaches the page.
import { createClient } from "npm:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL")!, service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const admin = createClient(url, service);
const ORIGINS = ["https://www.zisoceramics.com", "https://zisoceramics.com", "http://localhost:8000"];
const GRAPH = "https://graph.facebook.com/v21.0";

function cors(req: Request) {
  const o = req.headers.get("origin") || "";
  return { "access-control-allow-origin": ORIGINS.includes(o) ? o : ORIGINS[0], "access-control-allow-headers": "authorization, content-type", "access-control-allow-methods": "GET, OPTIONS", vary: "origin" };
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: cors(req) });
  const id = new URL(req.url).searchParams.get("id") || "";
  if (!/^\d{5,40}$/.test(id)) return new Response("bad id", { status: 400, headers: cors(req) });
  const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "");
  const { data: u } = await admin.auth.getUser(jwt);
  const email = u?.user?.email?.toLowerCase();
  if (!email) return new Response("sign in", { status: 401, headers: cors(req) });
  const { data: staff } = await admin.from("crm_staff").select("email").eq("active", true).ilike("email", email).maybeSingle();
  if (!staff) return new Response("not staff", { status: 403, headers: cors(req) });
  const { data: cfg } = await admin.from("wa_config").select("token").eq("id", 1).maybeSingle();
  if (!cfg?.token) return new Response("no token", { status: 503, headers: cors(req) });
  const meta = await fetch(`${GRAPH}/${id}`, { headers: { authorization: `Bearer ${cfg.token}` } });
  if (!meta.ok) return new Response("media not found (" + meta.status + ")", { status: 404, headers: cors(req) });
  const m = await meta.json();
  const file = await fetch(m.url, { headers: { authorization: `Bearer ${cfg.token}` } });
  if (!file.ok) return new Response("media fetch failed", { status: 502, headers: cors(req) });
  await admin.from("crm_audit").insert({ who: email, action: "media_view", detail: { id } });
  return new Response(file.body, { headers: { ...cors(req), "content-type": m.mime_type || "application/octet-stream", "cache-control": "private, max-age=3600" } });
});
