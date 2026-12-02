// One door into public.leads for sources that are not Meta webhooks (Supabase project ziso-whatsapp).
// Everything ends in public.upsert_lead, so the board's "לידים חדשים" tab sees it. Only people who contacted
// Ziso themselves (privacy law): no lists, no scraping.
//   POST ?src=gads    Google Ads lead form asset webhook. Auth: body.google_key (SHA-256 below). is_test leads are
//                     logged but never written to leads. Google needs a 200 within a few seconds.
//   POST ?src=manual  Quick-add page for the shop (walk-in, phone answered, TikTok / Instagram / Facebook DM read by
//                     hand, Google profile call...). Auth: header x-intake-key.
//   POST ?src=form    Server-to-server (Apps Script "תיק לקוח" form, others later). Auth: header x-intake-key.
// Body for manual/form: { channel, phone?, name?, message?, source_detail?, ref_id?, at? }. At least phone or name.
// Dry run: header x-test-key (same key as wa-export / social-webhook) checks and maps, writes nothing to leads.
// Log: public.lead_intake_log (no names or phones).
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const TEST_SHA256 = "15f12bc1f8ec589ebd19eb0048bb14cc15959889f524e1ae4d01ed9473b58585";
const INTAKE_SHA256 = "6275bb6c48302fa37475a21a2b5044a7cae315181bec2074b142fcdd8cdbda81";
const GADS_SHA256 = "fbc24e381bfdfd66262e49e2cdff4afe776fa7e86e41bdd4f6f9583a8e919a8f";
const CHANNELS = ["whatsapp", "phone", "site_form", "instagram", "facebook", "tiktok", "google_ads", "meta_ads", "gbp", "walk_in", "other"];
const ORIGINS = ["https://www.zisoceramics.com", "https://zisoceramics.com"];

const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b)).map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s || "")));
const clip = (s: unknown, n: number) => (typeof s === "string" ? s.trim().slice(0, n) : "") || null;

function cors(req: Request) {
  const o = req.headers.get("origin") || "";
  return {
    "access-control-allow-origin": ORIGINS.includes(o) ? o : ORIGINS[0],
    "access-control-allow-headers": "content-type, x-intake-key, x-test-key",
    "access-control-allow-methods": "POST, OPTIONS",
    vary: "origin",
  };
}

type Lead = { channel: string; phone: string | null; name: string | null; message: string | null; source: string | null; refTable: string; refId: string; at: string; contactKey: string | null };

async function save(l: Lead, dry: boolean) {
  if (dry) return { dry: true, would_upsert: { ...l, phone: l.phone ? "…" + l.phone.replace(/\D/g, "").slice(-3) : null } };
  const { data, error } = await db.rpc("upsert_lead", {
    p_channel: l.channel, p_phone: l.phone, p_name: l.name, p_source_detail: l.source, p_first_message: l.message,
    p_ref_table: l.refTable, p_ref_id: l.refId, p_at: l.at, p_contact_key: l.contactKey,
  });
  if (error) throw new Error(error.message);
  return { lead_id: data };
}

async function log(src: string, refId: string | null, ok: boolean, error: string | null, isTest: boolean, dry: boolean, leadId: number | null) {
  await db.from("lead_intake_log").insert({ src, ref_id: refId, ok, error, is_test: isTest, dry_run: dry, lead_id: leadId });
}

// Google Ads lead form: user_column_data [{ column_id: "FULL_NAME" | "FIRST_NAME" | "LAST_NAME" | "PHONE_NUMBER" | "EMAIL" | ..., string_value }]
function fromGads(b: any): Lead {
  const col = (id: string) => (b.user_column_data || []).find((c: any) => c.column_id === id)?.string_value || "";
  const name = col("FULL_NAME") || [col("FIRST_NAME"), col("LAST_NAME")].filter(Boolean).join(" ");
  const email = col("EMAIL");
  const extra = (b.user_column_data || []).filter((c: any) => !["FULL_NAME", "FIRST_NAME", "LAST_NAME", "PHONE_NUMBER", "EMAIL"].includes(c.column_id))
    .map((c: any) => `${c.column_name || c.column_id}: ${c.string_value}`).join(" | ");
  return {
    channel: "google_ads", phone: clip(col("PHONE_NUMBER"), 40), name: clip(name, 120), message: clip([extra, email && `email: ${email}`].filter(Boolean).join(" | "), 500),
    source: clip(`Google Ads lead form${b.campaign_id ? ` campaign ${b.campaign_id}` : ""}${b.form_id ? ` form ${b.form_id}` : ""}`, 200),
    refTable: "gads_lead_form", refId: String(b.lead_id), at: new Date().toISOString(), contactKey: email ? `email:${email.toLowerCase()}` : null,
  };
}

function fromBody(b: any, src: string): Lead {
  const channel = CHANNELS.includes(b.channel) ? b.channel : src === "form" ? "site_form" : "other";
  const at = b.at && !isNaN(Date.parse(b.at)) ? new Date(b.at).toISOString() : new Date().toISOString();
  return {
    channel, phone: clip(b.phone, 40), name: clip(b.name, 120), message: clip(b.message, 500),
    source: clip(b.source_detail, 200) || (src === "manual" ? "נרשם ידנית בחנות" : "טופס"),
    refTable: src === "manual" ? "manual_intake" : "intake_form", refId: clip(b.ref_id, 120) || crypto.randomUUID(), at,
    contactKey: clip(b.contact_key, 120),
  };
}

// Quick-add page for the shop: GET ?src=manual. The intake key is pasted once and kept in the browser.
const PAGE = `<!doctype html><html lang="he" dir="rtl"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>רישום פנייה - זיסו קרמיקה</title><meta name="robots" content="noindex">
<style>:root{--bg:#f6f3ee;--ink:#1e1b17;--brass:#a8884e;--line:#d9d2c6}body{font-family:system-ui,Arial,sans-serif;background:var(--bg);color:var(--ink);max-width:460px;margin:0 auto;padding:24px 16px;line-height:1.5}
h1{font-size:20px;font-weight:600;margin:0 0 4px}p.sub{margin:0 0 18px;color:#5c554b;font-size:14px}label{display:block;font-size:14px;margin:12px 0 4px}
input,select,textarea{width:100%;box-sizing:border-box;font:inherit;padding:10px;border:1px solid var(--line);border-radius:8px;background:#fff}textarea{min-height:70px}
button{margin-top:18px;width:100%;font:inherit;font-size:17px;padding:12px;border:0;border-radius:8px;background:var(--brass);color:#fff;cursor:pointer}button:disabled{opacity:.6}
#msg{margin-top:14px;font-size:15px;min-height:22px}#keybox{display:none}.ok{color:#2f6b3a}.err{color:#a3332b}</style></head><body>
<h1>רישום פנייה</h1><p class="sub">מי שפנה אלינו בעצמו: בטלפון, בחנות, בהודעה בטיקטוק, באינסטגרם או בפייסבוק. נכנס ללוח "לידים חדשים".</p>
<form id="f"><div id="keybox"><label>מפתח (פעם אחת)</label><input id="key" autocomplete="off"></div>
<label>מאיפה הפנייה</label><select id="channel"><option value="phone">טלפון</option><option value="walk_in">ביקור בחנות</option><option value="tiktok">טיקטוק</option><option value="instagram">אינסטגרם</option><option value="facebook">פייסבוק</option><option value="gbp">פרופיל העסק בגוגל</option><option value="whatsapp">וואטסאפ</option><option value="other">אחר</option></select>
<label>שם</label><input id="name" autocomplete="off"><label>טלפון</label><input id="phone" inputmode="tel" autocomplete="off">
<label>מה ביקשו (קצר)</label><textarea id="message"></textarea><button id="go">שמור</button><div id="msg"></div></form>
<script>var K='ziso_intake_key',key=localStorage.getItem(K)||'';if(!key)document.getElementById('keybox').style.display='block';
document.getElementById('f').onsubmit=function(e){e.preventDefault();var g=function(i){return document.getElementById(i).value.trim()};var k=key||g('key');if(!k){show('חסר מפתח','err');return}
var b={channel:g('channel'),name:g('name'),phone:g('phone'),message:g('message'),source_detail:'נרשם ידנית: '+document.getElementById('channel').selectedOptions[0].text};
if(!b.name&&!b.phone){show('צריך לפחות שם או טלפון','err');return}document.getElementById('go').disabled=true;
fetch(location.pathname+'?src=manual',{method:'POST',headers:{'content-type':'application/json','x-intake-key':k},body:JSON.stringify(b)}).then(function(r){return r.json().then(function(j){return[r.status,j]})}).then(function(a){
if(a[0]===403){show('המפתח לא נכון','err');localStorage.removeItem(K);key='';document.getElementById('keybox').style.display='block'}
else if(a[1].ok){if(!key){localStorage.setItem(K,k);key=k;document.getElementById('keybox').style.display='none'}show('נשמר. מספר פנייה '+a[1].lead_id,'ok');['name','phone','message'].forEach(function(i){document.getElementById(i).value=''})}
else show(a[1].error||'שגיאה','err')}).catch(function(){show('אין חיבור, נסו שוב','err')}).then(function(){document.getElementById('go').disabled=false})};
function show(t,c){var m=document.getElementById('msg');m.textContent=t;m.className=c}</script></body></html>`;

Deno.serve(async (req) => {
  const h = cors(req);
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  const src = new URL(req.url).searchParams.get("src") || "";
  if (req.method === "GET" && src === "manual") return new Response(PAGE, { headers: { ...h, "content-type": "text/html; charset=utf-8", "cache-control": "no-store" } });
  if (req.method !== "POST") return new Response("lead-intake", { headers: h });
  const dry = (await sha256(req.headers.get("x-test-key") || "")) === TEST_SHA256;
  let b: any; try { b = await req.json(); } catch { return new Response("bad json", { status: 400, headers: h }); }

  try {
    if (src === "gads") {
      if ((await sha256(b.google_key || "")) !== GADS_SHA256) { await log(src, null, false, "bad key", false, dry, null); return new Response("forbidden", { status: 403 }); }
      if (!b.lead_id) return new Response("no lead_id", { status: 400 });
      const lead = fromGads(b);
      if (b.is_test) { await log(src, lead.refId, true, null, true, dry, null); return Response.json({ ok: true, test: true, mapped: dry ? lead : undefined }); }
      const r: any = await save(lead, dry);
      await log(src, lead.refId, true, null, false, dry, r.lead_id ?? null);
      return Response.json({ ok: true, ...r });
    }
    if (src === "manual" || src === "form") {
      if (!dry && (await sha256(req.headers.get("x-intake-key") || "")) !== INTAKE_SHA256) { await log(src, null, false, "bad key", false, dry, null); return new Response("forbidden", { status: 403, headers: h }); }
      const lead = fromBody(b, src);
      if (!lead.phone && !lead.name) return Response.json({ ok: false, error: "צריך לפחות שם או טלפון" }, { status: 400, headers: h });
      if (lead.phone && lead.phone.replace(/\D/g, "").length < 9) return Response.json({ ok: false, error: "מספר הטלפון קצר מדי" }, { status: 400, headers: h });
      const r: any = await save(lead, dry);
      await log(src, lead.refId, true, null, false, dry, r.lead_id ?? null);
      return Response.json({ ok: true, ...r }, { headers: h });
    }
    return new Response("unknown src", { status: 404, headers: h });
  } catch (err) {
    const msg = String((err as Error).message).slice(0, 300);
    await log(src, null, false, msg, false, dry, null);
    return Response.json({ ok: false, error: msg }, { status: 500, headers: h });
  }
});
