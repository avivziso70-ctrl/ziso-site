// social-sign (19.11.2026, social thread): returns short-lived signed URLs for files in the private bucket marketing-media
// (Shir's WhatsApp media) so Postiz can pull them for scheduled posts. Called only from SQL (net.http_post) with header
// x-social-token, which must match a row in public.social_sign_tokens (RLS on, no policies: readable only by service role).
// POST {paths:[...], expires?:seconds<=86400}. Read-only.
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });
Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const tok = req.headers.get("x-social-token") || "";
  if (tok.length < 20) return json({ error: "forbidden" }, 403);
  const { data: ok } = await db.from("social_sign_tokens").select("token").eq("token", tok).maybeSingle();
  if (!ok) return json({ error: "forbidden" }, 403);
  const body = await req.json().catch(() => ({}));
  const paths: string[] = (Array.isArray(body.paths) ? body.paths : []).slice(0, 30);
  const exp = Math.min(Math.max(Number(body.expires) || 21600, 300), 86400);
  const items = [];
  for (const p of paths) {
    const { data, error } = await db.storage.from("marketing-media").createSignedUrl(String(p), exp);
    items.push({ path: p, url: data?.signedUrl || null, error: error?.message || null });
  }
  return json({ ok: true, items });
});
