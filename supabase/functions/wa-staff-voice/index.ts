// wa-staff-voice: transcribe a staff member's WhatsApp voice reply (Gemini, same key as calls-ingest). Approved by Aviv 17.11.2026.
// POST {wamid}. Acts only on an inbound audio row in wa_messages whose wamid is a reply in wa_staff_asks.replies,
// so it cannot be used on customer messages. Stores the transcript in wa_messages.raw.transcript and returns it.
import { createClient } from "npm:@supabase/supabase-js@2";
const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v23.0";
const MODEL = Deno.env.get("GEMINI_MODEL") || "gemini-flash-latest";
Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("ok");
  const { wamid } = await req.json().catch(() => ({}));
  if (!wamid) return Response.json({ ok: false, error: "wamid" }, { status: 400 });
  const { data: asks } = await db.from("wa_staff_asks").select("id").filter("replies", "cs", JSON.stringify([{ id: wamid }])).limit(1);
  if (!asks?.length) return Response.json({ ok: false, error: "not a staff reply" }, { status: 403 });
  const { data: m } = await db.from("wa_messages").select("id, raw, type, dir").eq("id", wamid).maybeSingle();
  if (!m || m.dir !== "in" || m.type !== "audio") return Response.json({ ok: false, error: "not inbound audio" }, { status: 400 });
  if (m.raw?.transcript) return Response.json({ ok: true, cached: true, transcript: m.raw.transcript });
  const { data: cfg } = await db.from("wa_config").select("token").eq("id", 1).maybeSingle();
  const auth = { Authorization: `Bearer ${cfg?.token}` };
  const meta = await (await fetch(`${GRAPH}/${m.raw.audio.id}`, { headers: auth })).json();
  if (!meta?.url) return Response.json({ ok: false, error: "media url", detail: meta?.error?.message || null }, { status: 502 });
  const audio = new Uint8Array(await (await fetch(meta.url, { headers: auth })).arrayBuffer());
  let b64 = ""; for (let i = 0; i < audio.length; i += 0x8000) b64 += String.fromCharCode(...audio.subarray(i, i + 0x8000));
  b64 = btoa(b64);
  const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${MODEL}:generateContent`, {
    method: "POST", headers: { "content-type": "application/json", "x-goog-api-key": Deno.env.get("GEMINI_API_KEY")! },
    body: JSON.stringify({ contents: [{ parts: [{ text: "תמלל במדויק בעברית את ההודעה הקולית הזו של עובדת בזיסו קרמיקה (אולם קרמיקה וכלים סניטריים). החזר רק את התמלול." }, { inline_data: { mime_type: "audio/ogg", data: b64 } }] }], generationConfig: { temperature: 0.1 } }),
  });
  const g = await r.json().catch(() => ({}));
  const transcript = g?.candidates?.[0]?.content?.parts?.[0]?.text?.trim();
  if (!transcript) return Response.json({ ok: false, error: "gemini " + r.status }, { status: 502 });
  await db.from("wa_messages").update({ raw: { ...m.raw, transcript } }).eq("id", wamid);
  return Response.json({ ok: true, transcript });
});
