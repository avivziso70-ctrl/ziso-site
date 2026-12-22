// wa-media-peek: read-only helper for staff Claude sessions (Aviv 17.11: "אני מאשר משיכה", "מאשר זיהוי תמונה בקטלוגים", "תראה לי את התמונה").
// POST with x-hook-token (crm_push_keys.hook_token).
//   {id}                      -> one WhatsApp media item as base64 JSON (mime,size,b64)
//   {id, mode:"match", q?}    -> compares the customer photo with supplier catalog crops (sp_prices.image_path in
//                                bucket supplier-files) using Claude vision; returns a description + ranked matches with prices.
//   {id, mode:"show", paths?:[catalog paths]} -> saves the photo to supplier-files/customer-photos/<id>.jpg and returns 7-day signed links (Aviv 17.11 "תראה לי את התמונה").
// Sends nothing to customers.
import { createClient } from "npm:@supabase/supabase-js@2";
const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v21.0";
const KEY = Deno.env.get("ANTHROPIC_API_KEY") || "";
const MODEL = Deno.env.get("BOT_MODEL") || "claude-sonnet-5-5";

function b64(buf: Uint8Array) { let s = ""; for (let i = 0; i < buf.length; i += 0x8000) s += String.fromCharCode(...buf.subarray(i, i + 0x8000)); return btoa(s); }
const mt = (p: string) => /\.png$/i.test(p) ? "image/png" : /\.webp$/i.test(p) ? "image/webp" : "image/jpeg";

async function claude(content: unknown[], max = 4000) {
  const r = await fetch("https://api.anthropic.com/v1/messages", {
    method: "POST",
    headers: { "x-api-key": KEY, "anthropic-version": "2023-06-01", "content-type": "application/json" },
    body: JSON.stringify({ model: MODEL, max_tokens: max, output_config: { effort: "high" }, messages: [{ role: "user", content }] }),
  });
  const j = await r.json();
  if (!r.ok) throw new Error("claude " + r.status + " " + JSON.stringify(j).slice(0, 300));
  if (j.stop_reason !== "end_turn") throw new Error("claude stopped: " + j.stop_reason);
  return (j.content || []).map((c: { text?: string }) => c.text || "").join("");
}

async function waMedia(id: string) {
  const { data: cfg } = await admin.from("wa_config").select("token").eq("id", 1).maybeSingle();
  const meta = await fetch(`${GRAPH}/${id}`, { headers: { authorization: `Bearer ${cfg?.token}` } });
  if (!meta.ok) throw new Error("media not found " + meta.status);
  const m = await meta.json();
  const f = await fetch(m.url, { headers: { authorization: `Bearer ${cfg?.token}` } });
  if (!f.ok) throw new Error("fetch failed");
  return { mime: m.mime_type as string, buf: new Uint8Array(await f.arrayBuffer()) };
}

Deno.serve(async (req) => {
  const tok = req.headers.get("x-hook-token") || "";
  const { data: k } = await admin.from("crm_push_keys").select("hook_token").eq("id", 1).maybeSingle();
  if (!tok || tok !== k?.hook_token) return new Response("forbidden", { status: 403 });
  const body = await req.json().catch(() => ({}));
  const id = String(body.id || "");
  if (!/^\d{5,40}$/.test(id)) return new Response("bad id", { status: 400 });
  try {
    const img = await waMedia(id);
    await admin.from("crm_audit").insert({ who: "claude-session", action: "media_view", detail: { id, mode: body.mode || "raw" } });
    if (body.mode === "show") {
      const key = `customer-photos/${id}.jpg`;
      await admin.storage.from("supplier-files").upload(key, img.buf, { contentType: img.mime || "image/jpeg", upsert: true });
      const links: Record<string, string> = {};
      for (const p of [key, ...((body.paths || []) as string[])].slice(0, 6)) {
        const { data } = await admin.storage.from("supplier-files").createSignedUrl(p, 7 * 86400);
        if (data?.signedUrl) links[p] = data.signedUrl;
      }
      return Response.json({ links });
    }
    if (body.mode !== "match") return Response.json({ mime: img.mime, size: img.buf.length, b64: b64(img.buf) });

    const cust = { type: "image", source: { type: "base64", media_type: img.mime || "image/jpeg", data: b64(img.buf) } };
    const description = await claude([cust, { type: "text", text: "תאר בעברית, בפירוט טכני, את ארון האמבטיה בתמונה: תלוי/עומד, חזית (חומר, גוון, חריטות/פסים, ידיות), משטח וכיור (סוג, חומר, צבע), מראה, ברז, חיפוי. 6-8 שורות." }]);

    // catalog crops of bathroom vanities
    const { data: rows } = await admin.from("sp_prices")
      .select("image_path, supplier_code, description, size, price, list_price, vat_included, sp_suppliers(name)")
      .eq("status", "active").not("image_path", "is", null)
      .ilike("description", body.q || "%ארון%").limit(5000);
    const byImg = new Map<string, any[]>();
    for (const r of rows || []) {
      if (!/(תלוי|כיור|עומד)/.test(r.description || "")) continue;
      if (!byImg.has(r.image_path)) byImg.set(r.image_path, []);
      byImg.get(r.image_path)!.push(r);
    }
    const paths = [...byImg.keys()];
    const batches: string[][] = [];
    for (let i = 0; i < paths.length; i += 10) batches.push(paths.slice(i, i + 10));

    const scores: { path: string; score: number; why: string }[] = [];
    const runBatch = async (batch: string[]) => {
      const imgs: unknown[] = [];
      const ok: string[] = [];
      for (const p of batch) {
        const { data } = await admin.storage.from("supplier-files").download(p);
        if (!data) continue;
        const buf = new Uint8Array(await data.arrayBuffer());
        if (buf.length > 3_500_000) continue;
        ok.push(p);
        imgs.push({ type: "text", text: `קטלוג #${ok.length}:` }, { type: "image", source: { type: "base64", media_type: mt(p), data: b64(buf) } });
      }
      if (!ok.length) return;
      const txt = await claude([
        { type: "text", text: "תמונת הלקוחה:" }, cust, ...imgs,
        { type: "text", text: `דרג כל תמונת קטלוג 0-10 לפי כמה ארון האמבטיה בה דומה לארון בתמונת הלקוחה (חזית: חומר/גוון/חריטה, סוג כיור ומשטח, תלוי). החזר JSON בלבד: [{"i":מספר,"score":0-10,"why":"עד 10 מילים"}] לכל ${ok.length} התמונות.` },
      ]);
      const m = txt.match(/\[[\s\S]*\]/);
      if (!m) return;
      for (const s of JSON.parse(m[0])) if (ok[s.i - 1]) scores.push({ path: ok[s.i - 1], score: Number(s.score) || 0, why: s.why || "" });
    };
    for (let i = 0; i < batches.length; i += 5) await Promise.all(batches.slice(i, i + 5).map((b) => runBatch(b).catch(() => {})));

    scores.sort((a, b) => b.score - a.score);
    const top = scores.slice(0, 8).map((s) => ({
      ...s,
      items: (byImg.get(s.path) || []).slice(0, 8).map((r) => ({ sup: r.sp_suppliers?.name, code: r.supplier_code, d: (r.description || "").slice(0, 120), size: r.size, cost: r.price, list: r.list_price, vat: r.vat_included })),
    }));
    return Response.json({ description, compared: scores.length, of: paths.length, top });
  } catch (e) {
    return new Response(String(e), { status: 500 });
  }
});
