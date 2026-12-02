// fin-card-tx (19.11.2026): approved card transactions from Tranzila (terminal avivziso), one row each, for the books' clearing match.
// POST with header x-hook-token (crm_push_keys.hook_token). Body: { days?: 1..40 (default 3), from?: 'YYYY-MM-DD' (start day, with days), write?: true, keys?: false }
// Writes public.fin_card_tx: id, date, time, amount, charge/refund, payments, brand. Reads only; never touches a charge.
// Card data: no card number, token, holder, id, phone or email is read into the table or returned.
import { createClient } from "npm:@supabase/supabase-js@2";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, { auth: { autoRefreshToken: false, persistSession: false } });
const TERMINAL = "avivziso";
const json = (b: unknown, s = 200) => new Response(JSON.stringify(b), { status: s, headers: { "content-type": "application/json" } });
const hex = (b: ArrayBuffer | Uint8Array) => Array.from(new Uint8Array(b as ArrayBuffer)).map((x) => x.toString(16).padStart(2, "0")).join("");
async function hmac(key: string, msg: string) {
  const k = await crypto.subtle.importKey("raw", new TextEncoder().encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return hex(await crypto.subtle.sign("HMAC", k, new TextEncoder().encode(msg)));
}
type Tx = Record<string, unknown>;
async function listPage(from: string, to: string, page: number) {
  const app = Deno.env.get("TRANZILA_APP_KEY")!, secret = Deno.env.get("TRANZILA_SECRET")!;
  const time = String(Math.floor(Date.now() / 1000)), nonce = hex(crypto.getRandomValues(new Uint8Array(40)));
  const r = await fetch("https://api.tranzila.com/v1/transactions", {
    method: "POST",
    headers: { "X-tranzila-api-app-key": app, "X-tranzila-api-request-time": time, "X-tranzila-api-nonce": nonce, "X-tranzila-api-access-token": await hmac(secret + time + nonce, app), "content-type": "application/json" },
    body: JSON.stringify({ terminal_name: TERMINAL, transaction_start_date: from, transaction_end_date: to, page }),
  });
  if (!r.ok) return null;
  const j = await r.json().catch(() => null) as Record<string, unknown> | null;
  return j && Array.isArray(j.transactions) ? { rows: j.transactions as Tx[], total: Number(j.total) || 0 } : null;
}
async function dayList(day: string): Promise<Tx[] | null> {
  const all: Tx[] = [];
  for (let p = 1; p <= 15; p++) {
    const l = await listPage(day, day, p);
    if (!l) return p === 1 ? null : all;
    if (!l.rows.length) break;
    all.push(...l.rows);
    if (all.length >= l.total) break;
  }
  return all;
}
const ilDay = (d = new Date()) => d.toLocaleDateString("en-CA", { timeZone: "Asia/Jerusalem" });
const SAFE = /^(txn_type|amount|processor_response_code|currency|payments|number_of_payments|credit_type|transaction_id|index|id|transaction_date|transaction_time|date|time|created|card_type|card_brand|brand|card_type_name|issuer|acquirer)$/i;
const pick = (t: Tx, names: string[]) => { for (const n of names) if (t[n] != null && t[n] !== "") return t[n]; return null; };

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ ok: false, error: "POST only" }, 405);
  const { data: k } = await admin.from("crm_push_keys").select("hook_token").eq("id", 1).maybeSingle();
  if (!k?.hook_token || req.headers.get("x-hook-token") !== k.hook_token) return json({ ok: false, error: "forbidden" }, 403);
  const body = await req.json().catch(() => ({})) as Record<string, unknown>;
  const days = Math.min(40, Math.max(1, Number(body.days) || 3));
  const write = body.write !== false, keys = body.keys === true;
  const start = typeof body.from === "string" && /^\d{4}-\d{2}-\d{2}$/.test(body.from) ? new Date(body.from + "T10:00:00Z").getTime() : Date.now() - (days - 1) * 864e5;
  const out: Record<string, unknown>[] = [];
  let keyNames: string[] = [], sample: Record<string, unknown> | null = null;
  for (let i = 0; i < days; i++) {
    const dt = new Date(start + i * 864e5);
    if (dt.getTime() > Date.now() + 864e5) break;
    const day = ilDay(dt);
    const l = await dayList(day);
    if (!l) { out.push({ tx_date: day, error: "no answer" }); continue; }
    if (keys && l.length && !sample) {
      keyNames = Object.keys(l[0]).sort();
      sample = {};
      for (const [kk, v] of Object.entries(l[0])) if (SAFE.test(kk)) sample[kk] = v;
    }
    const rows: Record<string, unknown>[] = [];
    let noId = 0;
    for (const t of l) {
      if (String(t.processor_response_code ?? "") !== "000") continue;
      const raw = Number(t.amount), amt = Math.abs(raw) / 100;
      if (!(amt > 0)) continue;
      const type = String(t.txn_type ?? "").toUpperCase();
      const id = pick(t, ["transaction_id", "index", "id"]);
      if (id == null) { noId++; continue; }
      const tm = pick(t, ["transaction_time", "time"]);
      const pay = Number(pick(t, ["number_of_payments", "payments"]));
      const brand = pick(t, ["card_type_name", "card_brand", "brand", "card_type"]);
      rows.push({ tx_id: String(id), tx_date: day, tx_time: tm == null ? null : String(tm).slice(0, 8), amount: Math.round(amt * 100) / 100,
        kind: type === "DEBIT" && raw > 0 ? "charge" : "refund", payments: Number.isFinite(pay) && pay > 0 ? pay : null, brand: brand == null ? null : String(brand).slice(0, 30), fetched_at: new Date().toISOString() });
    }
    let err: string | null = null;
    if (write && rows.length) { const r = await admin.from("fin_card_tx").upsert(rows); if (r.error) err = r.error.message; }
    out.push({ tx_date: day, listed: l.length, saved: rows.length, no_id: noId, ...(err ? { error: err } : {}) });
  }
  return json({ ok: true, days: out, ...(keys ? { keyNames, sample } : {}) });
});
