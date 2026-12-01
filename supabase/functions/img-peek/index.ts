// img-peek (18.11.2026, social thread): returns base64 of shop product pictures so the social thread can check a picture
// (no price text, clean crop, right product) before using it in a post. Only supplier-files hd/ and img/ paths, which the
// public shop already serves as signed URLs. Read-only. POST {paths:[...], width?:number<=600, raw?:bool}.
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });
function b64(u8: Uint8Array) { let s = ""; for (let i = 0; i < u8.length; i += 0x8000) s += String.fromCharCode(...u8.subarray(i, i + 0x8000)); return btoa(s); }
Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const body = await req.json().catch(() => ({}));
  const paths: string[] = (Array.isArray(body.paths) ? body.paths : []).slice(0, 12);
  const width = Math.min(Math.max(Number(body.width) || 360, 64), 600);
  const out = [];
  for (const p of paths) {
    if (typeof p !== "string" || !/^(hd|img)\/[\w\-\/.]+\.(jpg|jpeg|png|webp)$/i.test(p) || p.includes("..")) { out.push({ path: p, error: "bad path" }); continue; }
    let data: Blob | null = null, error: any = null;
    if (!body.raw) ({ data, error } = await db.storage.from("supplier-files").download(p, { transform: { width, quality: 70, resize: "contain" } }));
    if (body.raw || error || !data) ({ data, error } = await db.storage.from("supplier-files").download(p));
    if (error || !data) { out.push({ path: p, error: String(error?.message || "none") }); continue; }
    const u8 = new Uint8Array(await data.arrayBuffer());
    out.push({ path: p, bytes: u8.length, b64: b64(u8) });
  }
  return json({ ok: true, items: out });
});
