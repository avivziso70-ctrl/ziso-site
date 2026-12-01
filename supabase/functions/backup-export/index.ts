// Read-only backup export for the office robot. Auth: x-robot-key verified via priority_robot_ok.
import { createClient } from "npm:@supabase/supabase-js@2";
const url = Deno.env.get("SUPABASE_URL")!;
const service = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;
const admin = createClient(url, service);
Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("POST only", { status: 405 });
  const key = req.headers.get("x-robot-key") || "";
  if (key.length < 32) return new Response("forbidden", { status: 403 });
  const { data: ok, error: e1 } = await admin.rpc("priority_robot_ok", { p_key: key });
  if (e1 || !ok) return new Response("forbidden", { status: 403 });
  let body: any;
  try { body = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
  const op = body?.op;
  if (op === "tables") {
    const { data, error } = await admin.rpc("backup_tables");
    if (error) return new Response(error.message, { status: 500 });
    return Response.json(data);
  }
  if (op === "page" || op === "objects") {
    const lim = Math.min(Number(body.limit) || 1000, 5000);
    const off = Number(body.offset) || 0;
    const p = op === "objects"
      ? { p_schema: "storage", p_table: "objects", p_offset: off, p_limit: lim }
      : { p_schema: String(body.schema), p_table: String(body.table), p_offset: off, p_limit: lim };
    const { data, error } = await admin.rpc("backup_table_page", p);
    if (error) return new Response(error.message, { status: 500 });
    return Response.json(data);
  }
  if (op === "sign") {
    const items: { bucket: string; name: string }[] = Array.isArray(body.items) ? body.items.slice(0, 100) : [];
    const out: any[] = [];
    const byBucket: Record<string, string[]> = {};
    for (const it of items) (byBucket[String(it.bucket)] ||= []).push(String(it.name));
    for (const [bucket, names] of Object.entries(byBucket)) {
      const { data, error } = await admin.storage.from(bucket).createSignedUrls(names, 600);
      if (error) { for (const n of names) out.push({ bucket, name: n, error: error.message }); continue; }
      for (const d of data || []) out.push({ bucket, name: d.path, url: d.signedUrl, error: d.error });
    }
    return Response.json(out);
  }
  return new Response("unknown op", { status: 400 });
});
