// crm-mcp: the "Ziso CRM" connector for the staff Claude project (Aviv 17.12.2026: "שהם יוכלו לבצע את כל התהליכים
// העסקיים דרך קלוד ... שיהיה גם וגם"). A remote MCP server (Streamable HTTP, JSON answers, no session state).
//
// Who: every call carries the staff member's own sign-in. Claude gets it through the Supabase OAuth 2.1 server of this
// project (Authentication > OAuth Server, the owner's switch): the staff member signs in to the CRM on
// zisoceramics.com/crm/oauth.html and presses "לאשר". The token is a normal Supabase token of that person; this function
// accepts it only for an ACTIVE row in crm_staff. Nobody shares a key and nothing here acts as "the system".
//
// What: two tools, nothing else.
//   ask_crm        - the same "תשאלו את קלוד" brain as the CRM chat (crm-ask), asked with surface "staff": no bank, cash,
//                    card, cheque, debt, till or payroll tool exists there, for anyone (Moshe's bank view included).
//                    It writes nothing. When it prepares an action (a task, an order, a delivery...), the card goes into
//                    that person's own CRM chat, and only their press on "אשר" there does it, exactly as today.
//   my_open_items  - what is open and waiting for this person (the same list the reminders come from).
// Phone numbers and customer ids never leave the CRM through here: answers come as text, cards stay in the CRM.
// verify_jwt is off on purpose: the discovery document and the 401 that starts the sign-in must answer without a token.
import { createClient } from "npm:@supabase/supabase-js@2";

const URL_ = Deno.env.get("SUPABASE_URL")!;
const admin = createClient(URL_, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { autoRefreshToken: false, persistSession: false } });
const RESOURCE = URL_ + "/functions/v1/crm-mcp";
const META = RESOURCE + "/.well-known/oauth-protected-resource";
const CRM = "https://www.zisoceramics.com/crm/index.html#ask";
const VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26"];

const H = { "content-type": "application/json", "access-control-allow-origin": "*", "access-control-allow-headers": "authorization, content-type, mcp-protocol-version, mcp-session-id", "access-control-expose-headers": "www-authenticate" };
const out = (body: unknown, status = 200, extra: Record<string, string> = {}) => new Response(body == null ? null : JSON.stringify(body), { status, headers: { ...H, ...extra } });
const rpc = (id: unknown, result: unknown) => ({ jsonrpc: "2.0", id, result });
const rpcErr = (id: unknown, code: number, message: string) => ({ jsonrpc: "2.0", id: id ?? null, error: { code, message } });
const text = (t: string, isError = false) => ({ content: [{ type: "text", text: t }], ...(isError ? { isError: true } : {}) });
const clean = (s: unknown, n: number) => String(s ?? "").replace(/[\u0000-\u001f\u007f]/g, " ").trim().slice(0, n);

const INSTRUCTIONS = "המחבר הזה הוא ה-CRM של זיסו קרמיקה (אולם קרמיקה וכלים סניטריים בטירת כרמל). " +
  "ask_crm עונה על כל שאלת עבודה מתוך הנתונים: לקוחות, וואטסאפ, הזמנות, הובלות, סחורה, ספקים, פגישות, משימות, ומכין פעולות. " +
  "פעולה לעולם לא מתבצעת מכאן: היא מופיעה לאיש הצוות ככרטיס בצ׳אט של ה-CRM, ושם לוחצים \"אשר\". " +
  "אין כאן מידע על בנק, תזרים, אשראי, שיקים, חובות, קופה או שכר. " +
  "my_open_items מראה מה מחכה לאיש הצוות שמחובר. עונים בעברית פשוטה וקצרה.";

const TOOLS = [
  {
    name: "ask_crm",
    title: "לשאול את ה-CRM",
    description: "שאלה או בקשה בעברית ל-CRM של זיסו קרמיקה, בשם איש הצוות שמחובר. דוגמאות: 'מה סיכמנו עם משפחת כהן?', 'מתי מגיעה הסחורה של הזמנה D1234?', 'אילו הובלות יש השבוע?', 'תכין משימה לחזור מחר ב-10 לדינה', 'מה מחיר מקלחון 90 אצל הספקים?'. " +
      "התשובה היא טקסט. כשהתבקשה פעולה (משימה, הערה, הזמנה, הובלה, שליחת מסמך ללקוח), היא רק מוכנה: איש הצוות מאשר אותה בצ׳אט של ה-CRM. " +
      "לשלוח שאלה אחת שלמה בכל פעם, עם השם או מספר ההזמנה שבשיחה. אין כאן מידע על כסף (בנק, אשראי, שיקים, חובות, קופה).",
    inputSchema: {
      type: "object",
      properties: {
        question: { type: "string", description: "השאלה או הבקשה, במשפט מלא בעברית" },
        context: { type: "string", description: "רשות: מה כבר נאמר בשיחה שנוגע לשאלה (שם לקוח, מספר הזמנה, מה סוכם), בקצרה" },
      },
      required: ["question"],
    },
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: false },
  },
  {
    name: "my_open_items",
    title: "מה מחכה לי",
    description: "הדברים הפתוחים שמחכים לאיש הצוות שמחובר: מעגלים שלא נסגרו (למשל קבלה שעוד לא יצאה, הובלה שלא נקבעה, סחורה שלא הגיעה) ומשימות שהוקצו לו ועבר מועדן. בלי סכומי כסף.",
    inputSchema: { type: "object", properties: {} },
    annotations: { readOnlyHint: true, destructiveHint: false, idempotentHint: true, openWorldHint: false },
  },
];

async function who(req: Request): Promise<{ email: string; name: string; jwt: string } | null> {
  const jwt = (req.headers.get("authorization") || "").replace(/^Bearer\s+/i, "").trim();
  if (!jwt) return null;
  const { data: u } = await admin.auth.getUser(jwt);
  const email = u?.user?.email?.toLowerCase();
  if (!email) return null;
  const { data: s } = await admin.from("crm_staff").select("email,name").eq("active", true).ilike("email", email).maybeSingle();
  return s ? { email, name: String(s.name || ""), jwt } : null;
}

async function askCrm(me: { email: string; jwt: string }, a: any) {
  const q = clean(a?.question, 1000), ctx = clean(a?.context, 600);
  if (q.length < 2) return text("חסרה שאלה.", true);
  const r = await fetch(URL_ + "/functions/v1/crm-ask", {
    method: "POST",
    headers: { "content-type": "application/json", authorization: "Bearer " + me.jwt },
    body: JSON.stringify({ q: ctx ? q + "\n(מה שכבר נאמר: " + ctx + ")" : q, surface: "staff" }),
  }).catch(() => null);
  const j: any = r ? await r.json().catch(() => null) : null;
  if (!j || !j.ok) return text(j && typeof j.error === "string" ? j.error : "ה-CRM לא ענה הפעם. לנסות שוב בעוד רגע.", true);
  const acts: any[] = Array.isArray(j.actions) ? j.actions : [];
  const choices: string[] = Array.isArray(j.choices) ? j.choices.map((c: unknown) => clean(c, 80)).filter(Boolean) : [];
  let tail = "";
  if (acts.length) {
    // the card waits in the person's own CRM chat; the press there is the approval, with their own session
    const msgs = [
      { role: "user", content: "(מפרויקט קלוד) " + q },
      { role: "assistant", content: String(j.answer || ""), actions: acts.slice(0, 3), ...(choices.length ? { choices } : {}), from: "mcp" },
    ];
    const { error } = await admin.rpc("crm_ask_hist_append", { p_email: me.email, p_msgs: msgs });
    tail = error
      ? "\n\nלא הצלחתי להעביר את הכרטיס לצ׳אט של ה-CRM. אפשר לבקש את אותו דבר ישירות בצ׳אט של ה-CRM."
      : "\n\nמוכן לאישור בצ׳אט של ה-CRM (" + CRM + "):\n" + acts.slice(0, 3).map((x) => "• " + clean(x.title, 80) + (Array.isArray(x.lines) && x.lines[0] ? ": " + clean(x.lines[0], 120) : "")).join("\n") + "\nשום דבר לא קורה לפני שלוחצים שם \"אשר\".";
  }
  if (choices.length && !acts.length) tail += "\n\nתשובות אפשריות: " + choices.join(" / ");
  await admin.from("crm_audit").insert({ who: me.email, action: "mcp_ask", detail: { cards: acts.map((x) => x.kind) } }).then(() => {}, () => {});
  return text(String(j.answer || "") + tail);
}

async function myOpen(me: { email: string }) {
  const { data, error } = await admin.rpc("crm_chase_items_for", { p_email: me.email });
  if (error) return text("לא הצלחתי לקרוא את הרשימה כרגע.", true);
  const rows: any[] = data || [];
  if (!rows.length) return text("אין כרגע שום דבר פתוח שמחכה לך. 👏");
  const day = (t: string) => new Intl.DateTimeFormat("he-IL", { timeZone: "Asia/Jerusalem", day: "numeric", month: "numeric" }).format(new Date(t));
  return text("מה שמחכה לך (" + rows.length + "):\n" + rows.slice(0, 25).map((x) => "• " + clean(x.label, 40) + ": " + clean(x.title, 140) + " (פתוח מ-" + day(x.opened_at) + ")").join("\n") +
    (rows.length > 25 ? "\n…ועוד " + (rows.length - 25) : "") + "\n\nהרשימה המלאה עם כפתורים: https://www.zisoceramics.com/crm/status.html");
}

Deno.serve(async (req: Request) => {
  if (req.method === "OPTIONS") return new Response(null, { headers: H });
  const path = new URL(req.url).pathname;
  if (req.method === "GET" && path.endsWith("/.well-known/oauth-protected-resource")) {
    return out({ resource: RESOURCE, authorization_servers: [URL_ + "/auth/v1"], bearer_methods_supported: ["header"], scopes_supported: ["openid", "email"], resource_name: "Ziso CRM" });
  }
  const me = await who(req);
  if (!me) return out({ error: "unauthorized" }, 401, { "www-authenticate": `Bearer resource_metadata="${META}"` });
  if (req.method === "GET") return out({ error: "no stream" }, 405, { allow: "POST" });
  if (req.method !== "POST") return out({ error: "POST only" }, 405);

  const body: any = await req.json().catch(() => undefined);
  if (body === undefined) return out(rpcErr(null, -32700, "parse error"), 400);
  const one = async (m: any): Promise<unknown | null> => {
    if (!m || m.jsonrpc !== "2.0" || typeof m.method !== "string") return rpcErr(m?.id, -32600, "invalid request");
    const isNote = m.id === undefined || m.id === null;
    if (m.method === "initialize") {
      const asked = String(m.params?.protocolVersion || "");
      return rpc(m.id, { protocolVersion: VERSIONS.includes(asked) ? asked : VERSIONS[0], capabilities: { tools: { listChanged: false } }, serverInfo: { name: "ziso-crm", title: "Ziso CRM", version: "1.0.0" }, instructions: INSTRUCTIONS });
    }
    if (isNote) return null; // notifications/initialized, cancelled...
    if (m.method === "ping") return rpc(m.id, {});
    if (m.method === "tools/list") return rpc(m.id, { tools: TOOLS });
    if (m.method === "tools/call") {
      const name = String(m.params?.name || ""), args = m.params?.arguments || {};
      try {
        if (name === "ask_crm") return rpc(m.id, await askCrm(me, args));
        if (name === "my_open_items") return rpc(m.id, await myOpen(me));
      } catch (_) { return rpc(m.id, text("משהו נתקע בדרך ל-CRM. לנסות שוב.", true)); }
      return rpcErr(m.id, -32602, "unknown tool");
    }
    if (m.method === "resources/list") return rpc(m.id, { resources: [] });
    if (m.method === "prompts/list") return rpc(m.id, { prompts: [] });
    return rpcErr(m.id, -32601, "method not found");
  };
  if (Array.isArray(body)) {
    const res = (await Promise.all(body.slice(0, 10).map(one))).filter((x) => x !== null);
    return res.length ? out(res) : new Response(null, { status: 202, headers: H });
  }
  const res = await one(body);
  return res === null ? new Response(null, { status: 202, headers: H }) : out(res);
});
