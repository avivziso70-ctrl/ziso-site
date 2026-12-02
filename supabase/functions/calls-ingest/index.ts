// calls-ingest: receives the business phone call log (and later recordings) from the main office PC.
// Auth: header x-ingest-token; its SHA-256 must be an active row in public.ingest_tokens (RLS on, no policies). Writes with service role.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import { handleRecording } from "./recording.ts";

const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const RETENTION_DAYS = 90;
// Android CallLog.Calls.TYPE
const TYPES: Record<string, string> = { "1": "in", "2": "out", "3": "missed", "5": "rejected", "6": "blocked" };

function e164(raw: string): string | null {
  const d = (raw || "").replace(/\D/g, "");
  if (d.length < 9) return null;
  if (d.startsWith("972")) return "+" + d;
  if (d.startsWith("0")) return "+972" + d.slice(1);
  return "+" + d;
}

// Calls are matched by END time (occurred_at + duration): the phone app (mode=event) only knows "a call just ended",
// while the PC call-log row has the true start, direction and duration.
async function nearby(tail9: string | null, end: Date) {
  if (!tail9) return [];
  const { data } = await sb.from("calls").select("id, device_call_id, occurred_at, duration_sec, contact_name").eq("phone_tail9", tail9)
    .gte("occurred_at", new Date(end.getTime() - 4 * 3600000).toISOString()).lte("occurred_at", new Date(end.getTime() + 120000).toISOString()).limit(20);
  return (data || []).filter((c: any) => Math.abs(new Date(c.occurred_at).getTime() + (c.duration_sec || 0) * 1000 - end.getTime()) <= 120000);
}

export async function insertCall(o: { device_call_id: string; at: Date; number: string; name: string | null; direction: string; duration: number }) {
  const phone = e164(o.number);
  const tail9 = phone ? phone.replace(/\D/g, "").slice(-9) : null;
  const { data: existing } = await sb.from("calls").select("id").eq("source", "galaxy-a13").eq("device_call_id", o.device_call_id).maybeSingle();
  if (existing) return { inserted: false, lead: false };
  const isEvent = o.device_call_id.startsWith("ev:");
  const near = await nearby(tail9, new Date(o.at.getTime() + o.duration * 1000));
  if (near.length) {
    // PC call-log row arriving after a phone event: upgrade the event row with the real start/direction/duration.
    const ev = near.find((c: any) => String(c.device_call_id).startsWith("ev:"));
    if (!isEvent && ev) {
      await sb.from("calls").update({ device_call_id: o.device_call_id, occurred_at: o.at.toISOString(), direction: o.direction, duration_sec: o.duration, contact_name: ev.contact_name ?? o.name }).eq("id", ev.id);
      return { inserted: false, merged: true, lead: false };
    }
    return { inserted: false, lead: false };
  }
  let lead_id: number | null = null; let lead = false;
  const recent = Date.now() - o.at.getTime() < 2 * 86400000; // no leads from historical backfill
  if (recent && tail9 && !o.name && o.direction !== "out" && o.direction !== "blocked") {
    const { data } = await sb.rpc("upsert_lead", { p_channel: "phone", p_phone: phone, p_source_detail: "call:" + o.direction, p_ref_table: "calls", p_ref_id: "galaxy-a13:" + o.device_call_id, p_at: o.at.toISOString() });
    lead_id = data ?? null; lead = !!lead_id;
  } else if (tail9) {
    const { data } = await sb.from("leads").select("id").eq("phone_tail9", tail9).order("last_contact_at", { ascending: false }).limit(1).maybeSingle();
    lead_id = data?.id ?? null;
  }
  const { data: ins, error } = await sb.from("calls").insert({
    device_call_id: o.device_call_id, occurred_at: o.at.toISOString(), direction: o.direction, phone_e164: phone, phone_tail9: tail9,
    contact_name: o.name, duration_sec: o.duration, source: "galaxy-a13", lead_id,
    delete_after: new Date(o.at.getTime() + RETENTION_DAYS * 86400000).toISOString(),
  }).select("id").maybeSingle();
  return { inserted: !error, lead, id: ins?.id ?? null };
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("method", { status: 405 });
  // trim: the phone app reads the token from a file and may keep a trailing newline / BOM
  const tok = (req.headers.get("x-ingest-token") ?? "").replace(/^﻿/, "").trim();
  const hash = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(tok)))).map((b) => b.toString(16).padStart(2, "0")).join("");
  const { data: ok } = await sb.from("ingest_tokens").select("name").eq("token_sha256", hash).eq("active", true).maybeSingle();
  if (!tok || !ok) {
    console.log("calls-ingest 401", JSON.stringify({ len: tok.length, brace: tok.startsWith("{"), ua: req.headers.get("user-agent") }));
    return new Response("unauthorized", { status: 401 });
  }
  if (new URL(req.url).searchParams.get("mode") === "ping") {
    const key = Deno.env.get("GEMINI_API_KEY");
    if (!key) return Response.json({ ok: true, gemini: "missing" });
    const r = await fetch("https://generativelanguage.googleapis.com/v1beta/models/" + (Deno.env.get("GEMINI_MODEL") || "gemini-flash-latest") + ":generateContent", { method: "POST", headers: { "content-type": "application/json", "x-goog-api-key": key }, body: JSON.stringify({ contents: [{ parts: [{ text: "ping" }] }], generationConfig: { maxOutputTokens: 5 } }) });
    return Response.json({ ok: true, gemini: r.status });
  }
  if (new URL(req.url).searchParams.get("mode") === "event") {
    // one call from the phone automation app: {number, name, type: in|out|missed|rejected, duration, ended_at (ms)}
    const e = await req.json().catch(() => ({}));
    // ignore manual "test action" runs from the phone app (unexpanded {call_number} / empty number)
    if (String(e.number || "").replace(/\D/g, "").length < 7 || /^\{/.test(String(e.name || ""))) return Response.json({ ok: true, skipped: "no number" });
    // MacroDroid sends type "ended", duration 0 and no ended_at: use receipt time as the end.
    const ended = Number(e.ended_at) || Date.now();
    const duration = Math.max(0, Number(e.duration) || 0);
    const t = String(e.type || "").toLowerCase();
    const direction = ["in", "out", "missed", "rejected", "blocked"].includes(t) ? t : (t.includes("miss") ? "missed" : t.includes("out") ? "out" : t.startsWith("in") ? "in" : "other");
    const name = e.name && String(e.name).trim() && !/^(null|unknown|לא ידוע)$/i.test(String(e.name).trim()) && !/^[+\d\s-]+$/.test(String(e.name)) ? String(e.name).trim() : null;
    const at = new Date(ended - duration * 1000);
    const res = await insertCall({ device_call_id: "ev:" + ended + ":" + String(e.number || "").replace(/\D/g, "").slice(-9), at, number: String(e.number || ""), name, direction, duration });
    return Response.json({ ok: true, ...res });
  }
  if (new URL(req.url).searchParams.get("mode") === "recording") return await handleRecording(req, sb, insertCall);
  const body = await req.json().catch(() => null);
  const rows: any[] = Array.isArray(body?.calls) ? body.calls : [];
  let inserted = 0, leads = 0, merged = 0;
  for (const r of rows.slice(0, 500)) {
    const id = String(r.id ?? "");
    const at = new Date(Number(r.date));
    if (!id || isNaN(at.getTime())) continue;
    const name = r.name && String(r.name).trim() && String(r.name) !== "NULL" ? String(r.name).trim() : null;
    const res = await insertCall({ device_call_id: id, at, number: String(r.number ?? ""), name, direction: TYPES[String(r.type)] ?? "other", duration: Number(r.duration) || 0 });
    if (res.inserted) inserted++; if (res.lead) leads++; if ((res as any).merged) merged++;
  }
  return Response.json({ ok: true, received: rows.length, inserted, leads, merged });
});
