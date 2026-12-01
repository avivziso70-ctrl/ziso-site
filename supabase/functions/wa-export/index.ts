// Read-only export for the Apps Script that writes Drive "Ziso Dashboard/ziso-comms.json".
// GET ?days=90 with header x-export-key; its SHA-256 must equal KEY_SHA256 (the key itself lives only in the Apps Script).
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);

const KEY_SHA256 = "15f12bc1f8ec589ebd19eb0048bb14cc15959889f524e1ae4d01ed9473b58585";
async function sha256(s: string) {
  const d = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
  return Array.from(d).map((b) => b.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  if (await sha256(req.headers.get("x-export-key") || "") !== KEY_SHA256) return new Response("forbidden", { status: 403 });
  const days = Math.min(Number(new URL(req.url).searchParams.get("days") || 90), 400);
  const since = new Date(Date.now() - days * 864e5).toISOString();
  const out: any[] = [];
  for (let from = 0; ; from += 1000) {
    const { data, error } = await db.from("wa_messages").select("id,ts,phone,dir,text,name,source")
      .gte("ts", since).order("ts").range(from, from + 999);
    if (error) return new Response(JSON.stringify({ ok: false, error: error.message }), { status: 500 });
    out.push(...data.map((m) => ({ id: m.id, ts: m.ts, phone: m.phone, dir: m.dir, text: m.text, chat: m.name || m.phone, ...(m.dir === "out" ? { by: m.source } : {}) })));
    if (data.length < 1000) break;
  }
  return new Response(JSON.stringify({ updatedAt: new Date().toISOString(), source: "whatsapp-cloud", messages: out }), { headers: { "content-type": "application/json" } });
});
