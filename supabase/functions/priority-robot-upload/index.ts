// priority-robot-upload: the office Priority robot uploads a PDF it printed from Priority (receipt / invoice copy)
// into the private bucket priority-docs, so the CRM card can send it on WhatsApp.
// POST, headers: x-robot-key (the robot's key; its sha256 is in priority_robot_keys), x-doc (e.g. RC269001031),
// x-kind (receipt | invoice). Body: the PDF bytes. Returns { ok, path, size }.
// Auth is the robot key checked by the SQL function priority_robot_ok (service role). No Supabase JWT.
// Thread: "רובוט פריוריטי במחשב המשרד", 7.11.2026. Plan: priority-master/BRIDGE-V2.md
import { createClient } from "npm:@supabase/supabase-js@2";

const url = Deno.env.get("SUPABASE_URL")!;
const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const admin = createClient(url, service);

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("POST only", { status: 405 });
  const key = req.headers.get("x-robot-key") || "";
  const doc = (req.headers.get("x-doc") || "").trim().toUpperCase();
  const kind = (req.headers.get("x-kind") || "").trim().toLowerCase();
  if (!/^[A-Z]{2}\d{6,12}$/.test(doc) || !(kind === "receipt" || kind === "invoice")) {
    return new Response("bad doc/kind", { status: 400 });
  }
  if (key.length < 32) return new Response("forbidden", { status: 403 });
  const { data: ok, error: e1 } = await admin.rpc("priority_robot_ok", { p_key: key });
  if (e1 || !ok) return new Response("forbidden", { status: 403 });
  const bytes = new Uint8Array(await req.arrayBuffer());
  if (bytes.length < 1000 || bytes.length > 5 * 1024 * 1024) return new Response("bad size", { status: 400 });
  if (!(bytes[0] === 0x25 && bytes[1] === 0x50 && bytes[2] === 0x44 && bytes[3] === 0x46)) {
    return new Response("not a pdf", { status: 400 });
  }
  const path = `${kind}s/${doc}.pdf`;
  const { error } = await admin.storage.from("priority-docs").upload(path, bytes, { contentType: "application/pdf", upsert: true });
  if (error) return new Response("upload failed: " + error.message, { status: 500 });
  return Response.json({ ok: true, path, size: bytes.length });
});
