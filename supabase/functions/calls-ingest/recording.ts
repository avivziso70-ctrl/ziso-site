// Recording upload + Gemini transcription for calls-ingest. POST ?mode=recording, raw audio body.
// Headers: x-ingest-token, x-file-name (URL-encoded), x-file-mtime (ms epoch).
import { SupabaseClient } from "npm:@supabase/supabase-js@2.45.4";

const GEMINI_MODEL = Deno.env.get("GEMINI_MODEL") || "gemini-flash-latest";
const MONTH_CAP_SEC = 60 * 60 * 40; // ~40 hours audio/month ≈ well under ₪30

const PROMPT = `זו הקלטת שיחת טלפון של זיסו קרמיקה (אולם תצוגה לריצוף, חיפוי, כלים סניטריים וארונות אמבטיה בטירת כרמל) עם לקוח או ספק.
החזר JSON בלבד:
{"transcript": "תמלול מלא בעברית, כל דובר בשורה חדשה עם 'צוות:' או 'מתקשר:'",
 "summary": "2-4 משפטים: מי מתקשר (לקוח/ספק/קבלן/אחר), מה ביקש, מה סוכם, תאריכים, כמויות, סכומים, מועדי הובלה או פגישה. בלי מספרי כרטיס אשראי או תעודת זהות.",
 "commitments": [{"what": "משימה קצרה וברורה לצוות, למשל 'הובלה ללקוח: כיור + ברז' או 'לחזור ללקוח עם תשובה על המקלחון'", "due": "YYYY-MM-DDTHH:MM שעון ישראל, או null אם לא נקבע מועד"}]}
commitments = כל דבר שסוכם שמישהו מהצוות או הלקוח צריך לעשות: הובלה, איסוף, פגישה, חזרה ללקוח, בדיקת מלאי, שליחת הצעה/קבלה, תשלום. רשימה ריקה אם אין.
לחישוב תאריכים יחסיים ("מחר", "ביום חמישי", "בעוד שעה") השיחה התקיימה ב: {{CALL_TIME}}. "חזרה בהמשך היום" בלי שעה = שעתיים אחרי השיחה.
אם נאמרו מספר כרטיס אשראי, תוקף, CVV או תעודת זהות, החלף אותם ב-[הוסר] גם בתמלול.`;

function digits(s: string) { return (s || "").replace(/\D/g, ""); }
const TZ = "Asia/Jerusalem";
function ilLocal(d: Date) { return d.toLocaleString("sv-SE", { timeZone: TZ }).slice(0, 16).replace(" ", "T"); }
function ilToUtc(local: string): Date | null {
  if (!/^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2})?/.test(local || "")) return null;
  const l = local.length >= 16 ? local.slice(0, 16) : local.slice(0, 10) + "T09:00";
  const guess = new Date(l + ":00Z");
  const off = new Date(guess.toLocaleString("en-US", { timeZone: TZ })).getTime() - new Date(guess.toLocaleString("en-US", { timeZone: "UTC" })).getTime();
  return new Date(guess.getTime() - off);
}
const DAYS = ["ראשון", "שני", "שלישי", "רביעי", "חמישי", "שישי", "שבת"];

type InsertCall = (o: { device_call_id: string; at: Date; number: string; name: string | null; direction: string; duration: number }) => Promise<any>;
export async function handleRecording(req: Request, sb: SupabaseClient, insertCall?: InsertCall) {
  // PC script: x-file-name (URI-encoded) + x-file-mtime. Phone app (MacroDroid): ?name=<file name>, no mtime;
  // it uploads ~3s after the call ends, so receipt time is the call end.
  const qName = new URL(req.url).searchParams.get("name");
  const name = qName ? qName : decodeURIComponent(req.headers.get("x-file-name") || "");
  const fromPhone = !req.headers.get("x-file-mtime");
  const mtime = Number(req.headers.get("x-file-mtime") || 0) || Date.now();
  if (!name || !mtime) return Response.json({ ok: false, error: "missing headers" }, { status: 400 });
  const audio = new Uint8Array(await req.arrayBuffer());
  if (audio.length < 1000 || audio.length > 19_000_000) return Response.json({ ok: false, error: "size" }, { status: 400 });
  const path = `galaxy-a13/${new Date(mtime).toISOString().slice(0, 10)}/${name.replace(/[^\w.\-]+/g, "_")}`;
  const { data: dup } = await sb.from("calls").select("id").eq("recording_ref", path).maybeSingle();
  if (dup) return Response.json({ ok: true, duplicate: true });

  // match to a call: Samsung names files "...<number or contact>_YYMMDD_HHMMSS.m4a"; file mtime = call end.
  const num = digits(name.replace(/_\d{6}_\d{6}.*$/, "")).slice(-9);
  const from = new Date(mtime - 3 * 3600_000).toISOString(), to = new Date(mtime + 120_000).toISOString();
  let q = sb.from("calls").select("id, occurred_at, duration_sec, phone_tail9, contact_name, lead_id, direction").gte("occurred_at", from).lte("occurred_at", to).is("recording_ref", null).order("occurred_at", { ascending: false }).limit(10);
  let { data: cands } = await q;
  // phone app: the call-ended event may land a few seconds after the recording; wait for it briefly.
  for (let i = 0; fromPhone && i < 3 && !(cands || []).some((c: any) => (num.length === 9 && c.phone_tail9 === num) || (c.contact_name && name.includes(c.contact_name))); i++) {
    await new Promise((r) => setTimeout(r, 5000));
    ({ data: cands } = await sb.from("calls").select("id, occurred_at, duration_sec, phone_tail9, contact_name, lead_id, direction").gte("occurred_at", from).lte("occurred_at", new Date(Date.now() + 120_000).toISOString()).is("recording_ref", null).order("occurred_at", { ascending: false }).limit(10));
  }
  const best = (cands || []).map((c: any) => {
    const end = new Date(c.occurred_at).getTime() + (c.duration_sec || 0) * 1000;
    let score = -Math.abs(end - mtime) / 1000;
    if (num.length === 9 && c.phone_tail9 === num) score += 10000;
    if (c.contact_name && name.includes(c.contact_name)) score += 10000;
    return { c, score };
  }).sort((a, b) => b.score - a.score)[0];
  let call: any = best && best.score >= -600 ? best.c : null;
  if (!call && insertCall) {
    // No call row (the phone's call-ended event never arrived): build the call from the file name itself,
    // "הקלטת שיחה <number or contact>_YYMMDD_HHMMSS.m4a" = call START in Israel time; the upload time is the end.
    const m = name.match(/^(?:הקלטת שיחה\s*)?(.*?)_(\d{2})(\d{2})(\d{2})_(\d{2})(\d{2})(\d{2})/);
    const start = m ? ilToUtc(`20${m[2]}-${m[3]}-${m[4]}T${m[5]}:${m[6]}`) : null;
    if (m && start) {
      start.setUTCSeconds(Number(m[7]));
      const who = m[1].trim();
      const isNum = digits(who).length >= 9 && /^[+\d\s-]+$/.test(who);
      const dur = Math.max(0, Math.min(4 * 3600, Math.round((mtime - start.getTime()) / 1000)));
      const r = await insertCall({ device_call_id: "ev:" + mtime + ":" + (isNum ? digits(who).slice(-9) : "rec"), at: start, number: isNum ? who : "", name: isNum ? null : (who || null), direction: "other", duration: dur });
      if (r?.id) ({ data: call } = await sb.from("calls").select("id, occurred_at, duration_sec, phone_tail9, contact_name, lead_id, direction").eq("id", r.id).maybeSingle());
    }
  }
  if (!call) return Response.json({ ok: false, error: "no matching call yet", retry: true }, { status: 409 });

  const up = await sb.storage.from("call-recordings").upload(path, audio, { contentType: name.endsWith(".amr") ? "audio/amr" : "audio/mp4", upsert: true });
  if (up.error) return Response.json({ ok: false, error: up.error.message }, { status: 500 });
  await sb.from("calls").update({ recording_ref: path }).eq("id", call.id);

  // Transcription runs after the response (phone uploads over cellular must not wait for Gemini).
  const transcribe = async () => {
  // monthly cap
  const monthStart = new Date(); monthStart.setUTCDate(1); monthStart.setUTCHours(0, 0, 0, 0);
  const { data: used } = await sb.from("calls").select("duration_sec").gte("transcribed_at", monthStart.toISOString()).limit(5000);
  const usedSec = (used || []).reduce((s: number, r: any) => s + (r.duration_sec || 0), 0);
  const key = Deno.env.get("GEMINI_API_KEY");
  if (!key || usedSec > MONTH_CAP_SEC) return { transcribed: false, reason: !key ? "no key" : "cap" };

  let b64 = ""; const CH = 0x8000;
  for (let i = 0; i < audio.length; i += CH) b64 += String.fromCharCode(...audio.subarray(i, i + CH));
  b64 = btoa(b64);
  const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODEL}:generateContent`, {
    method: "POST", headers: { "content-type": "application/json", "x-goog-api-key": key },
    body: JSON.stringify({
      contents: [{ parts: [{ text: PROMPT.replace("{{CALL_TIME}}", "יום " + DAYS[new Date(new Date(call.occurred_at).toLocaleString("en-US", { timeZone: TZ })).getDay()] + " " + ilLocal(new Date(call.occurred_at))) }, { inline_data: { mime_type: name.endsWith(".amr") ? "audio/amr" : "audio/mp4", data: b64 } }] }],
      generationConfig: { responseMimeType: "application/json", temperature: 0.2 },
    }),
  });
  if (!r.ok) return { transcribed: false, reason: "gemini " + r.status };
  const g = await r.json();
  let v: any = {};
  try { v = JSON.parse(g.candidates?.[0]?.content?.parts?.[0]?.text || "{}"); } catch { /* keep empty */ }
  const summary = String(v.summary || "").slice(0, 2000);
  const commitments = (Array.isArray(v.commitments) ? v.commitments : []).slice(0, 8)
    .map((c: any) => ({ what: String(c?.what || "").trim().slice(0, 300), due: c?.due ? String(c.due) : null })).filter((c: any) => c.what);
  await sb.from("calls").update({ transcript: String(v.transcript || "").slice(0, 60000), summary, commitments, transcribed_at: new Date().toISOString() }).eq("id", call.id);
  await postToCrm(sb, call, summary, commitments);
    return { transcribed: true, commitments: commitments.length };
  };
  const er = (globalThis as any).EdgeRuntime;
  if (er?.waitUntil) {
    er.waitUntil(transcribe().catch((e) => console.log("transcribe failed", String(e))));
    return Response.json({ ok: true, stored: true, queued: true, call: call.id });
  }
  return Response.json({ ok: true, stored: true, call: call.id, ...(await transcribe()) });
}


// Push a transcribed call into the customer's CRM card: a note with the summary, and a task per commitment.
// Tasks only for calls from the last 7 days (no reminders from the historical backfill); already-past dues are kept as "due now".
export async function postToCrm(sb: SupabaseClient, call: any, summary: string, commitments: { what: string; due: string | null }[]) {
  const tail9 = call.phone_tail9;
  if (!tail9) return;
  const dirHe: Record<string, string> = { in: "שיחה נכנסת", out: "שיחה יוצאת", missed: "שיחה", rejected: "שיחה" };
  const when = ilLocal(new Date(call.occurred_at)).replace("T", " ");
  if (summary) {
    const { data: n } = await sb.from("crm_notes").select("id").eq("tail9", tail9).eq("by", "תמלול שיחה").ilike("text", `%${when}%`).limit(1);
    if (!n?.length) await sb.from("crm_notes").insert({ tail9, by: "תמלול שיחה", text: `📞 ${dirHe[call.direction] || "שיחה"} ${when}: ${summary}`, at: call.occurred_at });
  }
  const recent = Date.now() - new Date(call.occurred_at).getTime() < 7 * 86400000;
  if (!recent) return;
  for (const c of commitments) {
    const due = c.due ? ilToUtc(c.due) : null;
    const text = `${c.what} (מתוך שיחה ${when})`;
    const { data: t } = await sb.from("crm_tasks").select("id").eq("tail9", tail9).eq("text", text).limit(1);
    if (!t?.length) await sb.from("crm_tasks").insert({ tail9, text, due: due ? due.toISOString() : null, by: "תמלול שיחה" });
  }
}
