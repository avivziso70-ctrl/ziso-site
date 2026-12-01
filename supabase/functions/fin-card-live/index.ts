// fin-card-live (16.11.2026): card sales per day straight from Tranzila's own transaction list (terminal avivziso),
// so the cash forecast sees this week's card sales during the day instead of waiting for the nightly mail.
// POST with header x-hook-token (crm_push_keys.hook_token). Body: { days?: 1..14 (default 8), write?: true, debug?: false }
// Writes public.fin_card_live (one row per day: approved charges, refunds, net). Reads only; never touches a charge.
// Card data: only amount, type, response code and date are read; nothing else is stored or returned.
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
const r2 = (n: number) => Math.round(n * 100) / 100;
const SAFE = /type|mode|amount|date|time|response|status|cancel|credit_type|payments|currency/i;
const UNSAFE = /token|card_number|last|expir|cvv|id_number|holder|name|phone|email|auth/i;

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return json({ ok: false, error: "POST only" }, 405);
  const { data: k } = await admin.from("crm_push_keys").select("hook_token").eq("id", 1).maybeSingle();
  if (!k?.hook_token || req.headers.get("x-hook-token") !== k.hook_token) return json({ ok: false, error: "forbidden" }, 403);
  const body = await req.json().catch(() => ({})) as Record<string, unknown>;
  const days = Math.min(14, Math.max(1, Number(body.days) || 8));
  const write = body.write !== false, debug = body.debug === true;
  const out: Record<string, unknown>[] = [];
  const types: Record<string, number> = {};
  const odd: Record<string, unknown>[] = [];
  for (let i = days - 1; i >= 0; i--) {
    const day = ilDay(new Date(Date.now() - i * 864e5));
    const l = await dayList(day);
    if (!l) { out.push({ tx_date: day, error: "no answer" }); continue; }
    let charges = 0, credits = 0, cc = 0, rc = 0;
    for (const t of l) {
      const type = String(t.txn_type ?? "").toUpperCase(), ok = String(t.processor_response_code ?? "") === "000";
      types[type + (ok ? ":ok" : ":x")] = (types[type + (ok ? ":ok" : ":x")] || 0) + 1;
      if (debug && type !== "DEBIT") {
        const s: Record<string, unknown> = { day };
        for (const [kk, v] of Object.entries(t)) if (SAFE.test(kk) && !UNSAFE.test(kk)) s[kk] = v;
        odd.push(s);
      }
      if (!ok) continue;
      const raw = Number(t.amount), amt = Math.abs(raw) / 100;
      if (!(amt > 0)) continue;
      // a refund shows as txn_type CREDIT, or (seen 15.11) with no txn_type; count anything not DEBIT as a refund
      if (type === "DEBIT" && raw > 0) { charges += amt; cc++; } else { credits += amt; rc++; }
    }
    const row = { tx_date: day, charges: r2(charges), credits: r2(credits), net: r2(charges - credits), charge_count: cc, credit_count: rc, fetched_at: new Date().toISOString() };
    out.push(row);
    if (write) await admin.from("fin_card_live").upsert(row);
  }
  return json({ ok: true, days: out, types, ...(debug ? { odd } : {}) });
});
