// Threads ask staff (Shir, Eilat, Moshe) work questions on WhatsApp from the 050 (Aviv 28.10: "פשוט דבר איתה ישירות").
// A thread calls SQL  select staff_ask('שיר', '<topic>', '<question>', '<thread title>');  which inserts a row in
// wa_staff_asks and POSTs {ask_id} here. Replies are attached to the ask by wa-webhook (quoted reply first, else the
// newest open ask for that number) and read back with  select status, replies from wa_staff_asks where id = <id>;
//   - Inside the 24h window (the person wrote to the 050 in the last 23.5h): the question goes out as free text.
//   - Outside it: the approved utility template ziso_staff_question opens the chat with just the topic; the question
//     itself goes out the moment they answer (wa-webhook POSTs {phone} here). If the template is not approved or Meta
//     refuses it (no payment method), the ask waits as waiting_window and goes out on their next message.
// No auth needed: this function only acts on rows already in wa_staff_asks, which only SQL (service role) can write.
// Sent messages are logged in wa_messages (dir out, source "staff-ask").
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const GRAPH = "https://graph.facebook.com/v23.0";
const TEMPLATE = "ziso_staff_question";
const WINDOW_MS = 23.5 * 3600_000;
const intl = (local: string) => "972" + local.replace(/\D/g, "").replace(/^0/, "");
const oneLine = (s: string) => s.replace(/[\r\n\t]+/g, " ").replace(/ {2,}/g, " ").trim();

async function send(cfg: any, payload: Record<string, unknown>) {
  const r = await fetch(`${GRAPH}/${cfg.phone_number_id}/messages`, {
    method: "POST", headers: { Authorization: `Bearer ${cfg.token}`, "content-type": "application/json" },
    body: JSON.stringify({ messaging_product: "whatsapp", recipient_type: "individual", ...payload }),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) return { error: `${j?.error?.code || r.status}: ${j?.error?.message || "send failed"}` };
  return { id: j.messages?.[0]?.id as string };
}

async function log(id: string, ask: any, type: string, text: string) {
  await db.from("wa_messages").upsert({
    id, ts: new Date().toISOString(), phone: ask.phone, dir: "out", type, text, name: ask.name,
    source: "staff-ask", biz_phone: null, raw: { ask_id: ask.id, thread: ask.thread },
  }, { onConflict: "id", ignoreDuplicates: true });
}

async function windowOpen(phone: string) {
  const { data } = await db.from("wa_messages").select("ts").eq("phone", phone).eq("dir", "in").eq("source", "live")
    .order("ts", { ascending: false }).limit(1);
  return !!data?.length && Date.now() - new Date(data[0].ts).getTime() < WINDOW_MS;
}

async function process(ask: any, cfg: any) {
  if (await windowOpen(ask.phone)) {
    // a question that already opens with a greeting ("היי ...") is sent exactly as written
    const text = /^\s*היי/.test(ask.question) ? ask.question.trim()
      : `${ask.name || ""}, שאלה מהעוזר הדיגיטלי של זיסו (${ask.topic}):\n${ask.question}\n\nאפשר לענות כאן בהודעה כתובה. תודה!`;
    const r = await send(cfg, { to: intl(ask.phone), type: "text", text: { preview_url: false, body: text } });
    if (r.id) {
      await log(r.id, ask, "text", text);
      await db.from("wa_staff_asks").update({ status: "sent", sent_wamid: r.id, sent_at: new Date().toISOString(), error: null }).eq("id", ask.id);
      return { id: ask.id, status: "sent" };
    }
    // 131047 = window closed after all; fall through to the template
    if (!r.error?.startsWith("131047")) {
      await db.from("wa_staff_asks").update({ status: "error", error: r.error }).eq("id", ask.id);
      return { id: ask.id, status: "error", error: r.error };
    }
  }
  if (ask.status === "template_sent") return { id: ask.id, status: "template_sent" };
  // one opener per person: if another ask already sent the template and they have not answered yet, just wait
  const { count } = await db.from("wa_staff_asks").select("id", { count: "exact", head: true }).eq("phone", ask.phone).eq("status", "template_sent");
  if (count) {
    await db.from("wa_staff_asks").update({ status: "waiting_window", error: null }).eq("id", ask.id);
    return { id: ask.id, status: "waiting_window" };
  }
  const params = [oneLine(ask.name || "היי"), oneLine(ask.topic)].map((text) => ({ type: "text", text }));
  const r = await send(cfg, { to: intl(ask.phone), type: "template", template: { name: TEMPLATE, language: { code: "he" }, components: [{ type: "body", parameters: params }] } });
  if (r.id) {
    await log(r.id, ask, "template", `[${TEMPLATE}] ${ask.topic}`);
    await db.from("wa_staff_asks").update({ status: "template_sent", template_wamid: r.id, error: null }).eq("id", ask.id);
    return { id: ask.id, status: "template_sent" };
  }
  await db.from("wa_staff_asks").update({ status: "waiting_window", error: r.error }).eq("id", ask.id);
  return { id: ask.id, status: "waiting_window", error: r.error };
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return new Response("ok");
  const b = await req.json().catch(() => ({}));
  const { data: cfg } = await db.from("wa_config").select("token, phone_number_id").eq("id", 1).maybeSingle();
  let q = db.from("wa_staff_asks").select("*").in("status", ["queued", "waiting_window", "template_sent"]).order("id");
  if (b.ask_id) q = q.eq("id", b.ask_id); else if (b.phone) q = q.eq("phone", b.phone);
  const { data: asks } = await q.limit(20);
  const done = [];
  for (const a of asks || []) done.push(await process(a, cfg));
  return Response.json({ done });
});
