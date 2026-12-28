// crm-setpw: a staff member sets their own CRM password with the one-time link the owner made (crm_pw_links, crm/setpw.html).
// No sign-in: the token in the link is the proof, kept only as a hash, good once and for 24 hours. The password is written
// straight to Supabase Auth with the service role and is never stored, logged or returned. Deployed with verify_jwt off.
import { createClient } from "npm:@supabase/supabase-js@2";
const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { autoRefreshToken: false, persistSession: false } });
const ORIGINS = ["https://www.zisoceramics.com", "https://zisoceramics.com"];
const cors = (req: Request) => { const o = req.headers.get("origin") || ""; return { "access-control-allow-origin": ORIGINS.includes(o) ? o : ORIGINS[0], "access-control-allow-headers": "content-type, authorization, apikey, x-client-info", "access-control-allow-methods": "POST, OPTIONS", vary: "origin" }; };
const sha = async (s: string) => Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s)))).map((b) => b.toString(16).padStart(2, "0")).join("");
Deno.serve(async (req) => {
  const h = { ...cors(req), "content-type": "application/json" };
  const out = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: h });
  if (req.method === "OPTIONS") return new Response(null, { headers: h });
  if (req.method !== "POST") return out({ ok: false, error: "method" }, 405);
  const b: any = await req.json().catch(() => null);
  const token = String(b?.token || ""), pw = typeof b?.password === "string" ? b.password : "";
  const BAD = "הקישור כבר לא בתוקף. לבקש מאביב קישור חדש.";
  if (!/^[0-9a-f]{48}$/.test(token)) return out({ ok: false, error: BAD });
  const { data: l } = await admin.from("crm_pw_links").select("id,email,used_at,expires_at").eq("token_hash", await sha(token)).maybeSingle();
  if (!l || l.used_at || new Date(l.expires_at).getTime() < Date.now()) return out({ ok: false, error: BAD });
  const { data: st } = await admin.from("crm_staff").select("name,role,active").ilike("email", l.email).maybeSingle();
  if (!st || !st.active || st.role === "owner") return out({ ok: false, error: BAD });
  if (b?.check === true) return out({ ok: true, name: st.name, email: l.email });   // the page shows whose link this is
  if (pw.length < 8 || pw.length > 72) return out({ ok: false, error: "הסיסמה צריכה להיות באורך 8 תווים לפחות." });
  const { data: us } = await admin.auth.admin.listUsers({ page: 1, perPage: 200 });
  const u = (us?.users || []).find((x: any) => String(x.email || "").toLowerCase() === String(l.email).toLowerCase());
  if (!u) return out({ ok: false, error: "החשבון לא נמצא. לבקש מאביב." });
  // the link is spent before the password is written, so it can never be used twice
  const { data: mine } = await admin.from("crm_pw_links").update({ used_at: new Date().toISOString() }).eq("id", l.id).is("used_at", null).select("id").maybeSingle();
  if (!mine) return out({ ok: false, error: BAD });
  const r = await admin.auth.admin.updateUserById(u.id, { password: pw, user_metadata: { ...(u.user_metadata || {}), pw_changed_at: new Date().toISOString() } });
  if (r.error) {
    await admin.from("crm_pw_links").update({ used_at: null }).eq("id", l.id);
    return out({ ok: false, error: /weak|pwned|characters/i.test(r.error.message) ? "הסיסמה חלשה מדי. לבחור סיסמה ארוכה יותר, לא מוכרת." : "לא נשמר. לנסות שוב." });
  }
  await admin.from("crm_audit").insert({ who: l.email, action: "pw_link_used", detail: { link: l.id } });
  return out({ ok: true, email: l.email });
});
