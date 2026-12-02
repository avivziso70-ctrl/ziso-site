// marketing-media (17.11.2026, Aviv: "תגיד לשיר שהיא יכולה לשלוח לך גם מדיה חדשה ועדכנית לצורכי שיווק ישירות בוואטסאפ -
// ותיקח את זה משם לדרייב שלנו"). Photos/videos that a sender in mm_senders (Shir) sends to the business WhatsApp are queued
// in marketing_media by the trigger mm_queue_from_wa on wa_messages. This function never sends anything.
//   POST {} (cron, every 3 min): copies queued media from WhatsApp (deleted there after 30 days) into the private bucket
//        marketing-media as <sender>/<YYYY-MM-DD_HHMM>_<sender>_<id>.<ext> (Israel time). status new -> stored.
//   POST with x-import-key (Apps Script "Ziso Priority Bridge", MarketingMedia.gs, same key as crm-po):
//        {action:'pending'} -> stored items with a 1h signed URL; {action:'done', id, drive_file_id}; {action:'fail', id, error}.
// v2 18.11: batch 15 instead of 5 (Shir sent 64 files at once).
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const IMPORT_SHA256 = "f34768d670cc85ef42eb41294bd0d101707b94e00ad2659ecf28439dbc6852d0"; // same key as crm-po / crm-import
const BUCKET = "marketing-media";
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { "content-type": "application/json" } });
const sha256 = async (s: string) => Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)))).map((b) => b.toString(16).padStart(2, "0")).join("");
const EXT: Record<string, string> = { "image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/heic": "heic", "image/heif": "heif", "image/gif": "gif", "video/mp4": "mp4", "video/3gpp": "3gp", "video/quicktime": "mov", "video/webm": "webm" };
const ilStamp = (iso: string) => {
  const p = Object.fromEntries(new Intl.DateTimeFormat("en-GB", { timeZone: "Asia/Jerusalem", year: "numeric", month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit", hourCycle: "h23" }).formatToParts(new Date(iso)).map((x) => [x.type, x.value]));
  return `${p.year}-${p.month}-${p.day}_${p.hour}${p.minute}`;
};

async function store() {
  const { data: rows } = await db.from("marketing_media").select("*").eq("status", "new").lt("tries", 5).order("created_at").limit(15);
  if (!rows?.length) return 0;
  const { data: cfg } = await db.from("wa_config").select("token").limit(1).maybeSingle();
  const auth = { authorization: `Bearer ${cfg?.token || ""}` };
  for (const m of rows) {
    await db.from("marketing_media").update({ tries: m.tries + 1, updated_at: new Date().toISOString() }).eq("id", m.id);
    try {
      const info = await fetch(`https://graph.facebook.com/v23.0/${m.media_id}`, { headers: auth }).then((r) => r.json()).catch(() => null);
      if (!info?.url) throw new Error("הקובץ כבר לא זמין בוואטסאפ");
      const r = await fetch(info.url, { headers: auth });
      if (!r.ok) throw new Error("הורדה מוואטסאפ נכשלה " + r.status);
      const bytes = new Uint8Array(await r.arrayBuffer());
      if (!bytes.length) throw new Error("קובץ ריק");
      const mime = m.mime || info.mime_type || "application/octet-stream";
      const ext = EXT[mime.split(";")[0].trim()] || (mime.startsWith("video/") ? "mp4" : "jpg");
      const name = `${ilStamp(m.ts)}_${m.sender}_${m.id}.${ext}`;
      const path = `${m.sender}/${name}`;
      const { error } = await db.storage.from(BUCKET).upload(path, bytes, { contentType: mime, upsert: true });
      if (error) throw new Error("store " + error.message);
      await db.from("marketing_media").update({ status: "stored", storage_path: path, file_name: name, size_bytes: bytes.length, note: null, updated_at: new Date().toISOString() }).eq("id", m.id);
    } catch (e) {
      const last = m.tries + 1 >= 5;
      await db.from("marketing_media").update({ status: last ? "error" : "new", note: String((e as Error).message || e).slice(0, 200), updated_at: new Date().toISOString() }).eq("id", m.id);
    }
  }
  return rows.length;
}

async function bridge(body: any) {
  if (body.action === "pending") {
    const { data: rows } = await db.from("marketing_media").select("id, file_name, storage_path, caption, ts, sender, size_bytes, mime")
      .eq("status", "stored").order("created_at").limit(15);
    const items = [];
    for (const m of rows || []) {
      const { data: s } = await db.storage.from(BUCKET).createSignedUrl(m.storage_path, 3600);
      if (!s?.signedUrl) continue;
      const when = new Date(m.ts).toLocaleString("he-IL", { timeZone: "Asia/Jerusalem" });
      items.push({ id: m.id, file_name: m.file_name, url: s.signedUrl, size_bytes: m.size_bytes, mime: m.mime,
        description: `נשלח בוואטסאפ ע"י ${m.sender} ב-${when}` + (m.caption ? `\n${m.caption}` : "") });
    }
    return json({ ok: true, items });
  }
  if (body.action === "done" && body.id) {
    await db.from("marketing_media").update({ status: "in_drive", drive_file_id: String(body.drive_file_id || "").slice(0, 100), note: null, updated_at: new Date().toISOString() }).eq("id", body.id);
    return json({ ok: true });
  }
  if (body.action === "fail" && body.id) {
    await db.from("marketing_media").update({ note: "drive: " + String(body.error || "").slice(0, 190), updated_at: new Date().toISOString() }).eq("id", body.id);
    return json({ ok: true });
  }
  return json({ ok: false, error: "unknown action" }, 400);
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const k = req.headers.get("x-import-key");
  if (k) {
    if ((await sha256(k)) !== IMPORT_SHA256) return json({ ok: false, error: "forbidden" }, 403);
    return await bridge(await req.json().catch(() => ({})));
  }
  // @ts-ignore EdgeRuntime is provided by Supabase
  EdgeRuntime.waitUntil(store().catch(() => 0));
  return json({ ok: true }, 202);
});
