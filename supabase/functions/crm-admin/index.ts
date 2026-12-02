// crm-admin: creates or resets the staff logins of zisoceramics.com/crm (Supabase Auth, email + password).
// Called from SQL via pg_net by the CRM thread only. Auth: header x-admin-key (SHA-256 below).
// Body: { users: [{ email, password, name }] }. Users must exist in crm_staff. Nothing else.
import { createClient } from "npm:@supabase/supabase-js@2";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { autoRefreshToken: false, persistSession: false } });
const ADMIN_SHA256 = "b15940ed1f1cb5e22596ba56fdb03e596e68353ed43e989a5aa4175b8c766d03";
const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b)).map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s || "")));

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("POST only", { status: 405 });
  if ((await sha256(req.headers.get("x-admin-key") || "")) !== ADMIN_SHA256) return new Response("forbidden", { status: 403 });
  const body = await req.json().catch(() => ({}));
  const out: Record<string, string> = {};
  for (const u of body.users || []) {
    const email = String(u.email || "").toLowerCase();
    const { data: staff } = await admin.from("crm_staff").select("email,name").eq("active", true).ilike("email", email).maybeSingle();
    if (!staff) { out[email] = "not in crm_staff"; continue; }
    const { data: list } = await admin.auth.admin.listUsers({ page: 1, perPage: 200 });
    const existing = list?.users?.find((x) => (x.email || "").toLowerCase() === email);
    if (existing) {
      const { error } = await admin.auth.admin.updateUserById(existing.id, { password: u.password, email_confirm: true, user_metadata: { name: u.name || staff.name } });
      out[email] = error ? "update failed: " + error.message : "password reset";
    } else {
      const { error } = await admin.auth.admin.createUser({ email, password: u.password, email_confirm: true, user_metadata: { name: u.name || staff.name } });
      out[email] = error ? "create failed: " + error.message : "created";
    }
  }
  return Response.json({ ok: true, out });
});
