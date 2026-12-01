// Instagram + Facebook Page comment auto-reply for Ziso Ceramics (Supabase project ziso-whatsapp).
// Someone comments a keyword (table social_rules, e.g. "צ'קליסט") -> public reply under the comment
// + one private reply (DM) with the lead magnet and the free design consultation CTA.
// GET  = Meta verification (hub.verify_token == WA_VERIFY_TOKEN, same as wa-webhook, or the social token whose
//        sha256 is SOCIAL_VERIFY_SHA256, used for the Page/Instagram webhook setup in the app dashboard, 01.11.2026).
// POST = webhooks: object "instagram" field "comments", object "page" field "feed" (item comment),
//        and DMs (entry.messaging) on both: a keyword DM gets the DM text + image (inside Meta's 24h window);
//        any later DM from someone who got the checklist marks replied_at / replied_with_photo for scoring.
// Every other top-level comment (v4): classify.ts sorts it (compliment / price / question / negative / unclear / tag / emoji).
//   compliment, price, question -> public reply from social_reply_templates (rotating variants; price also gets a private
//   reply pointing to WhatsApp); price + question also become a lead (upsert_lead). negative + unclear -> Shir's queue
//   (view social_review_queue). Emoji-only and tagging a friend count as praise; poll answers and laughter are left
//   alone. Wording: social-media/round-7/comment-replies.md (loaded 19.10). Logged in social_comments.
//   Guards against looking like spam: replies to replies are skipped, one auto reply per person per post per 24h,
//   daily cap social_config.daily_reply_cap (overflow goes to the queue), master switch social_config.auto_reply_all
//   (off = classify and log only).
// Meta limits: one private reply per comment, within 7 days; no automated follow-up outside the 24h window.
// Signature: x-hub-signature-256 with WA_APP_SECRET (same Meta app).
// Dry run: header x-test-key (same key as wa-export) skips the signature and makes no Graph calls.
import { createClient } from "npm:@supabase/supabase-js@2";
import { classify } from "./classify.ts";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v23.0";
const KEY_SHA256 = "15f12bc1f8ec589ebd19eb0048bb14cc15959889f524e1ae4d01ed9473b58585";
const SOCIAL_VERIFY_SHA256 = "2c961165c73ebe7f1f29885097d1c2de0166e1c400794bd43265b72728c58901";

const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b)).map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)));
const norm = (s: string) => (s || "").toLowerCase().replace(/[\s'"`’‘״׳\-_.!?,:;()]/g, "");

async function validSignature(req: Request, body: string) {
  const secret = Deno.env.get("WA_APP_SECRET");
  if (!secret) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  const mac = await crypto.subtle.sign("HMAC", key, new TextEncoder().encode(body));
  return "sha256=" + hex(mac) === (req.headers.get("x-hub-signature-256") || "");
}

async function graph(path: string, token: string, body: Record<string, unknown>) {
  const r = await fetch(`${GRAPH}/${path}?access_token=${encodeURIComponent(token)}`, {
    method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(`${path}: ${j?.error?.message || r.status}`);
  return j;
}

type Comment = { platform: "instagram" | "facebook"; id: string; text: string; userId?: string; username?: string; mediaId?: string; ts: string; isReply: boolean };

function comments(p: any): Comment[] {
  const out: Comment[] = [];
  for (const e of p.entry || []) for (const ch of e.changes || []) {
    const v = ch.value || {};
    if (p.object === "instagram" && ch.field === "comments" && v.id && v.from?.id !== e.id)
      out.push({ platform: "instagram", id: v.id, text: v.text || "", userId: v.from?.id, username: v.from?.username, mediaId: v.media?.id, ts: new Date((e.time || Date.now() / 1000) * 1000).toISOString(), isReply: !!v.parent_id });
    if (p.object === "page" && ch.field === "feed" && v.item === "comment" && v.verb === "add" && v.from?.id !== e.id)
      out.push({ platform: "facebook", id: v.comment_id, text: v.message || "", userId: v.from?.id, username: v.from?.name, mediaId: v.post_id, ts: new Date((v.created_time || Date.now() / 1000) * 1000).toISOString(), isReply: !!v.parent_id && v.parent_id !== v.post_id });
  }
  return out;
}

type Dm = { platform: "instagram" | "facebook"; mid: string; from: string; text: string; photo: boolean; ts: string };

function dms(p: any): Dm[] {
  const out: Dm[] = [];
  for (const e of p.entry || []) for (const m of e.messaging || []) {
    if (!m.message || m.message.is_echo || m.sender?.id === e.id) continue;
    out.push({
      platform: p.object === "instagram" ? "instagram" : "facebook", mid: m.message.mid, from: m.sender?.id,
      text: m.message.text || "", photo: (m.message.attachments || []).some((a: any) => a.type === "image"),
      ts: new Date(m.timestamp || Date.now()).toISOString(),
    });
  }
  return out;
}

// Any non-keyword top-level comment: classify, then reply, queue for Shir, or leave alone.
async function handleComment(c: Comment, cfg: any, dry: boolean) {
  let category: string = classify(c.text);
  const { data: claimed } = await db.from("social_comments").upsert({
    comment_id: c.id, platform: c.platform, ts: c.ts, user_id: c.userId, username: c.username, text: c.text,
    media_id: c.mediaId, category, action: "logged", dry_run: dry,
  }, { onConflict: "comment_id", ignoreDuplicates: true }).select("comment_id");
  if (!claimed?.length) return { comment: c.id, duplicate: true };
  const upd: Record<string, unknown> = {};
  let action = "logged";
  if (category === "tag" || category === "emoji") action = "ignored";
  else if (category === "negative" || category === "unclear") action = "queued";
  else {
    const since = new Date(Date.now() - 24 * 3600e3).toISOString();
    const { count: repeat } = await db.from("social_comments").select("comment_id", { count: "exact", head: true })
      .eq("user_id", c.userId || "").eq("media_id", c.mediaId || "").eq("action", "replied").eq("dry_run", dry).gte("created_at", since);
    const { count: today } = await db.from("social_comments").select("comment_id", { count: "exact", head: true })
      .eq("action", "replied").eq("dry_run", dry).gte("created_at", since);
    let tq = db.from("social_reply_templates").select("*").eq("category", category);
    if (!dry) tq = tq.eq("active", true); // dry runs exercise the draft wording too
    const { data: tpl } = await tq
      .order("last_used_at", { ascending: true, nullsFirst: true }).limit(1).maybeSingle();
    if ((category === "price" || category === "question") && !dry) {
      const { data: lead } = await db.rpc("upsert_lead", {
        p_channel: c.platform, p_name: c.username || null, p_source_detail: `${c.platform}-comment ${category} media:${c.mediaId || ""}`,
        p_first_message: c.text, p_ref_table: "social_comments", p_ref_id: c.id, p_at: c.ts,
        p_contact_key: c.userId ? `${c.platform}:${c.userId}` : null,
      });
      if (lead) upd.lead_id = lead;
    }
    if (c.userId && (repeat || 0) > 0) { category = "repeat"; action = "ignored"; }
    else if (!dry && !cfg?.auto_reply_all) action = "logged"; // switch off: classify only
    else if ((today || 0) >= (cfg?.daily_reply_cap ?? 40)) action = "capped";
    else if (!tpl) action = "logged"; // no approved wording yet
    else {
      action = "replied"; upd.template_id = tpl.id;
      const errors: string[] = [];
      if (dry) { upd.public_replied = true; if (category === "price" && tpl.dm_text) upd.dm_sent = true; }
      else if (!cfg?.page_token || !cfg?.page_id) { errors.push("not connected (social_config empty)"); action = "queued"; }
      else {
        try { await graph(c.platform === "instagram" ? `${c.id}/replies` : `${c.id}/comments`, cfg.page_token, { message: tpl.public_reply }); upd.public_replied = true; }
        catch (err) { errors.push(String((err as Error).message)); action = "queued"; }
        if (category === "price" && tpl.dm_text) {
          try { await graph(`${cfg.page_id}/messages`, cfg.page_token, { recipient: { comment_id: c.id }, message: { text: tpl.dm_text } }); upd.dm_sent = true; }
          catch (err) { errors.push(String((err as Error).message)); }
        }
      }
      if (errors.length) upd.error = errors.join(" | ");
      await db.from("social_reply_templates").update({ last_used_at: new Date().toISOString() }).eq("id", tpl.id);
    }
  }
  upd.category = category; upd.action = action;
  await db.from("social_comments").update(upd).eq("comment_id", c.id);
  return { comment: c.id, platform: c.platform, dry, ...upd };
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (req.method === "GET") {
    const vt = url.searchParams.get("hub.verify_token") || "";
    const ok = url.searchParams.get("hub.mode") === "subscribe" && !!vt &&
      (vt === Deno.env.get("WA_VERIFY_TOKEN") || (await sha256(vt)) === SOCIAL_VERIFY_SHA256);
    return ok ? new Response(url.searchParams.get("hub.challenge") || "") : new Response("forbidden", { status: 403 });
  }
  if (req.method !== "POST") return new Response("ok");
  const body = await req.text();
  const testKey = req.headers.get("x-test-key");
  const dry = !!testKey && (await sha256(testKey)) === KEY_SHA256;
  if (!dry && !(await validSignature(req, body))) return new Response("bad signature", { status: 401 });
  let p: any; try { p = JSON.parse(body); } catch { return new Response("ok"); }
  for (const e of p.entry || []) {
    for (const ch of e.changes || []) await db.from("social_events").insert({ object: p.object, field: ch.field, payload: { id: e.id, time: e.time, ...ch } });
    for (const m of e.messaging || []) await db.from("social_events").insert({ object: p.object, field: "messaging", payload: { id: e.id, ...m } });
  }

  const found = comments(p);
  const inbox = dms(p);
  if (!found.length && !inbox.length) return new Response("ok");
  const { data: rules } = await db.from("social_rules").select("*").eq("active", true);
  const { data: cfg } = await db.from("social_config").select("*").eq("id", 1).maybeSingle();
  const results: any[] = [];

  for (const c of found) {
    const rule = (rules || []).find((r: any) => norm(c.text).includes(norm(r.keyword)));
    if (!rule) { if (!c.isReply) results.push(await handleComment(c, cfg, dry)); continue; }
    await db.from("social_comments").upsert({
      comment_id: c.id, platform: c.platform, ts: c.ts, user_id: c.userId, username: c.username, text: c.text,
      media_id: c.mediaId, category: "keyword", action: "keyword", dry_run: dry,
    }, { onConflict: "comment_id", ignoreDuplicates: true });
    // claim the comment once (Meta can redeliver the same webhook)
    const { data: claimed } = await db.from("social_leads").upsert({
      comment_id: c.id, platform: c.platform, ts: c.ts, user_id: c.userId, username: c.username,
      text: c.text, keyword: rule.keyword, media_id: c.mediaId, dry_run: dry, channel: `${c.platform}-comment`,
    }, { onConflict: "comment_id", ignoreDuplicates: true }).select("comment_id");
    if (!claimed?.length) continue;
    const upd: Record<string, unknown> = {};
    const errors: string[] = [];
    if (!dry) {
      if (!cfg?.page_token || !cfg?.page_id) errors.push("not connected (social_config empty)");
      else {
        try { await graph(c.platform === "instagram" ? `${c.id}/replies` : `${c.id}/comments`, cfg.page_token, { message: rule.public_reply }); upd.public_replied = true; }
        catch (err) { errors.push(String((err as Error).message)); }
        try { await graph(`${cfg.page_id}/messages`, cfg.page_token, { recipient: { comment_id: c.id }, message: { text: rule.dm_text } }); upd.dm_sent = true; }
        catch (err) { errors.push(String((err as Error).message)); }
      }
    } else { upd.public_replied = true; upd.dm_sent = true; }
    if (errors.length) upd.error = errors.join(" | ");
    if (Object.keys(upd).length) await db.from("social_leads").update(upd).eq("comment_id", c.id);
    results.push({ comment: c.id, platform: c.platform, keyword: rule.keyword, dry, ...upd });
  }
  for (const d of inbox) {
    const rule = (rules || []).find((r: any) => norm(d.text).includes(norm(r.keyword)));
    const { data: prior } = await db.from("social_leads").select("comment_id,replied_at").eq("user_id", d.from).eq("dm_sent", true).eq("dry_run", dry).limit(1);
    if (prior?.length) {
      // a reply from someone who already got the checklist: score it, never resend
      const upd: Record<string, unknown> = {};
      if (!prior[0].replied_at) upd.replied_at = d.ts;
      if (d.photo) upd.replied_with_photo = true;
      if (Object.keys(upd).length) await db.from("social_leads").update(upd).eq("user_id", d.from).eq("dm_sent", true).eq("dry_run", dry);
      results.push({ dm: d.mid, reply_from_lead: true, ...upd });
      continue;
    }
    if (!rule) continue;
    const { data: claimed } = await db.from("social_leads").upsert({
      comment_id: d.mid, platform: d.platform, ts: d.ts, user_id: d.from, text: d.text, keyword: rule.keyword,
      dry_run: dry, channel: `${d.platform}-dm`,
    }, { onConflict: "comment_id", ignoreDuplicates: true }).select("comment_id");
    if (!claimed?.length) continue;
    const upd: Record<string, unknown> = {};
    const errors: string[] = [];
    if (dry) upd.dm_sent = true;
    else if (!cfg?.page_token || !cfg?.page_id) errors.push("not connected (social_config empty)");
    else {
      // image first, then the text that points up at it (dm_inbox_text; falls back to dm_text)
      if (rule.image_url) try { await graph(`${cfg.page_id}/messages`, cfg.page_token, { recipient: { id: d.from }, message: { attachment: { type: "image", payload: { url: rule.image_url, is_reusable: true } } } }); }
      catch (err) { errors.push(String((err as Error).message)); }
      try { await graph(`${cfg.page_id}/messages`, cfg.page_token, { recipient: { id: d.from }, message: { text: rule.dm_inbox_text || rule.dm_text } }); upd.dm_sent = true; }
      catch (err) { errors.push(String((err as Error).message)); }
    }
    if (errors.length) upd.error = errors.join(" | ");
    if (Object.keys(upd).length) await db.from("social_leads").update(upd).eq("comment_id", d.mid);
    results.push({ dm: d.mid, platform: d.platform, keyword: rule.keyword, dry, ...upd });
  }
  return dry ? Response.json({ results }) : new Response("ok");
});
