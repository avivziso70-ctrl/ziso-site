// Family morning brief on WhatsApp (thread "דוח בוקר בוואטסאפ למשפחה", 28.10.2026).
// Apps Script MorningBrief.gs POSTs the Priority lines once its morning data is in (same no-data-no-send rule as
// Moshe's PDF: no call = no brief). This function adds the leads line, syncs opt-in/opt-out from the family's own
// messages to the 050, and sends the approved utility template to each opted-in number, once per Israel day.
//   POST header x-brief-key: <key in Apps Script Script Properties "familyBrief.key">
//   The key is never typed by a person: while wa_brief_config.enroll_until is open and no key_hash is stored,
//   POST {enroll:true} returns a fresh key once (Apps Script saves it) and closes the window.
//   body {date, orders, money, deliveries, check, prev, dry?, test?}
//     date        "יום רביעי, 28/10"            prev  "2026-10-27" (Israel date the order/money lines cover)
//     orders/money/deliveries/check: one line each, no newlines (Meta refuses newlines in template parameters)
//   dry:  build and return the template parameters, send nothing.
//   test: while not enabled, send only to wa_family.is_test rows (Aviv), no once-a-day guard.
// wa_brief_config.enabled = true (30.10): opted-in family + is_test rows, once a day, whatever test says.
// wa_brief_config.note + note_date (9.11): a one-day line prepended to the "לבדוק" parameter on that Israel date.
// Sent briefs are logged in wa_messages (dir out, source "brief"); errors in wa_events (field "brief_error").
// Family numbers are in wa_config.no_bot_phones, so wa-webhook gives them no bot reply and no lead.
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v23.0";
const OPT_IN = /דוח/;
const OPT_OUT = /^\s*(הפסק|עצור|stop)\b/i;
const CHANNELS: Record<string, string> = {
  google_ads: "גוגל", meta_ads: "פייסבוק ואינסטגרם", whatsapp: "וואטסאפ", site_form: "האתר", phone: "טלפון", social: "הרשתות",
};
const TEST_LEADS = [5, 6];

const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b)).map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s || "")));
const intl = (local: string) => "972" + local.replace(/\D/g, "").replace(/^0/, "");
// Meta: no newlines/tabs and at most 4 spaces in a row inside a parameter; keep each line short
const clean = (s: unknown) => String(s ?? "").replace(/[\r\n\t]+/g, " ").replace(/ {2,}/g, " ").trim().slice(0, 300);
const num = (n: number) => n.toLocaleString("he-IL");

// Israel midnight of a yyyy-mm-dd day, as an ISO instant
function ilStart(day: string) {
  const noon = new Date(day + "T12:00:00Z");
  const h = +new Intl.DateTimeFormat("en-GB", { timeZone: "Asia/Jerusalem", hour: "2-digit", hourCycle: "h23" }).format(noon);
  return new Date(noon.getTime() - h * 3600_000).toISOString();
}
const ilToday = () => new Intl.DateTimeFormat("en-CA", { timeZone: "Asia/Jerusalem" }).format(new Date());

async function briefError(error: string, extra: Record<string, unknown> = {}) {
  await db.from("wa_events").insert({ field: "brief_error", payload: { error: error.slice(0, 500), ...extra } });
}

// New leads since the start of the covered day, and leads still waiting for a first answer (over an hour, last 14 days)
async function leadsLine(prev: string) {
  const { data: fresh } = await db.from("leads").select("id, channel").gte("created_at", ilStart(prev)).not("id", "in", `(${TEST_LEADS})`);
  const since14 = new Date(Date.now() - 14 * 86400_000).toISOString(), hourAgo = new Date(Date.now() - 3600_000).toISOString();
  const { count: waiting } = await db.from("leads").select("id", { count: "exact", head: true })
    .eq("stage", "new").gte("created_at", since14).lt("created_at", hourAgo).not("id", "in", `(${TEST_LEADS})`);
  const by: Record<string, number> = {};
  for (const l of fresh || []) by[l.channel] = (by[l.channel] || 0) + 1;
  const top = Object.entries(by).sort((a, b) => b[1] - a[1]).slice(0, 2).map(([c, n]) => `${num(n)} מ${CHANNELS[c] || c}`).join(", ");
  const n = (fresh || []).length;
  return (n ? `${num(n)} (${top})` : "אין חדשות") + ` · מחכות לתשובה: ${num(waiting || 0)}`;
}

// Opt-in/out from the family's own inbound messages to the 050, oldest first
async function syncOptIns() {
  const { data: fam } = await db.from("wa_family").select("*");
  for (const f of fam || []) {
    const since = [f.opt_in_at, f.opted_out_at].filter(Boolean).sort().pop() || "2026-10-28T00:00:00Z";
    const { data: msgs } = await db.from("wa_messages").select("id, ts, text").eq("phone", f.phone).eq("dir", "in")
      .eq("source", "live").gt("ts", since).order("ts", { ascending: true }).limit(50);
    let patch: Record<string, unknown> | null = null;
    for (const m of msgs || []) {
      if (OPT_OUT.test(m.text || "")) patch = { opted_out_at: m.ts, opt_msg_id: m.id };
      else if (OPT_IN.test(m.text || "")) patch = { opt_in_at: m.ts, opt_msg_id: m.id };
    }
    if (patch) { await db.from("wa_family").update(patch).eq("phone", f.phone); Object.assign(f, patch); }
  }
  return (fam || []).filter((f: any) => f.opt_in_at && (!f.opted_out_at || f.opt_in_at > f.opted_out_at));
}

async function sendTemplate(cfg: any, brief: any, to: string, params: string[]) {
  const r = await fetch(`${GRAPH}/${cfg.phone_number_id}/messages`, {
    method: "POST", headers: { Authorization: `Bearer ${cfg.token}`, "content-type": "application/json" },
    body: JSON.stringify({
      messaging_product: "whatsapp", recipient_type: "individual", to, type: "template",
      template: { name: brief.template, language: { code: brief.lang }, components: [{ type: "body", parameters: params.map((text) => ({ type: "text", text })) }] },
    }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(`send: ${j?.error?.message || r.status}`);
  return j.messages?.[0]?.id as string;
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("ok");
  let b: any; try { b = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
  const { data: brief } = await db.from("wa_brief_config").select("*").eq("id", 1).maybeSingle();
  if (!brief) return new Response("not configured", { status: 503 });
  if (b.enroll) {
    if (brief.key_hash || !brief.enroll_until || new Date(brief.enroll_until) < new Date()) return new Response("forbidden", { status: 403 });
    const key = "zfb_" + hex(crypto.getRandomValues(new Uint8Array(24)).buffer);
    const { data: won } = await db.from("wa_brief_config").update({ key_hash: await sha256(key), enroll_until: null })
      .eq("id", 1).is("key_hash", null).select("id");
    if (!won?.length) return new Response("forbidden", { status: 403 });
    return Response.json({ key });
  }
  if (!brief.key_hash || (await sha256(req.headers.get("x-brief-key") || "")) !== brief.key_hash) return new Response("forbidden", { status: 403 });
  const today = ilToday();
  if (new Date(today + "T12:00:00Z").getUTCDay() === 6) return Response.json({ skipped: "saturday" });
  // wa_brief_config.note: a one-day line (note_date) that goes first in the "לבדוק" parameter
  const check = brief.note && brief.note_date === today && b.check ? `${brief.note} · ${b.check}` : b.check;
  const lines = [b.date, b.orders, b.money, b.deliveries, check].map(clean);
  if (lines.some((l) => !l) || !/^\d{4}-\d{2}-\d{2}$/.test(b.prev || "")) return new Response("missing lines", { status: 400 });

  let params: string[];
  try { params = [...lines.slice(0, 5), clean(await leadsLine(b.prev))]; }
  catch (e) { await briefError("leads: " + (e as Error).message); return new Response("leads failed", { status: 500 }); }
  if (b.dry) return Response.json({ params });

  const { data: cfg } = await db.from("wa_config").select("token, phone_number_id").eq("id", 1).maybeSingle();
  if (!cfg?.token || !cfg?.phone_number_id) { await briefError("not connected"); return new Response("not connected", { status: 503 }); }
  // enabled = live for the family (Aviv's "יאללה" 30.10): opted-in family + the is_test rows (Aviv), once a day,
  // even when Apps Script still sends test:true. Not enabled: test sends go to is_test rows only.
  const live = !!brief.enabled;
  if (!b.test && !live) return Response.json({ skipped: "disabled", params });

  const testRows = (await db.from("wa_family").select("*").eq("is_test", true)).data || [];
  const opted = live ? await syncOptIns() : [];
  const to = live ? [...opted.filter((f: any) => !f.is_test), ...testRows] : testRows;
  const text = params.join(" | ");
  const sent: Record<string, string> = {};
  for (const f of to) {
    if (live) {
      const { count } = await db.from("wa_messages").select("id", { count: "exact", head: true })
        .eq("phone", f.phone).eq("source", "brief").gte("ts", ilStart(today));
      if (count) { sent[f.name] = "already sent today"; continue; }
    }
    try {
      const id = await sendTemplate(cfg, brief, intl(f.phone), params);
      await db.from("wa_messages").upsert({
        id: id || `brief-${crypto.randomUUID()}`, ts: new Date().toISOString(), phone: f.phone, dir: "out", type: "template",
        text, name: f.name, source: "brief", biz_phone: null, raw: { template: brief.template, params, test: !!b.test },
      }, { onConflict: "id", ignoreDuplicates: true });
      sent[f.name] = "sent";
    } catch (e) {
      sent[f.name] = (e as Error).message;
      await briefError((e as Error).message, { phone: f.phone });
    }
  }
  return Response.json({ sent, params });
});
