// crm-import: the Priority mirror for the CRM (Supabase project ziso-whatsapp).
// The Apps Script "Ziso Priority Bridge" POSTs the `data` + `sources` of ziso-dashboard.json here after every
// change (CrmPush.gs). The function upserts priority_customers / priority_orders / priority_aging /
// priority_invoices / priority_receipts and marks priority_sync. Priority itself is never written.
// Auth: header x-import-key (SHA-256 below; the plain key is in the bridge's script property CRM_IMPORT_KEY).
// Dry run: header x-test-key (same key as lead-intake) returns the counts it would write and writes nothing.
// Body: { data: { customers, orders, aging, invoices, receipts, orders_all, quotes }, sources: { key: { at, seed } } } — any subset.
// orders_all (robot TTS, BRIDGE-V2): upsert into priority_orders_all on so; never deletes (windows and the seed are partial).
// quotes: the full list of active quotes; upsert into priority_quotes on pq, quotes missing from the push become active=false.
// suppliers: the full supplier list; upsert into priority_suppliers on sup, suppliers missing from the push become active=false.
// bank: full snapshot in chunks; upsert into priority_bank on key (acct|page|line) stamped push_at = sources.bank.at (same value on
//   every chunk of one push, required). The chunk with sources.bank.last = true deletes rows from older pushes, so re-paged lines
//   never leave duplicates and a failed push never leaves the table half empty. Owner-only read (bank data).
// supplier_orders: open supplier PO lines, same snapshot contract as bank (key = po|line), into priority_supplier_orders. Staff read.
// Cash-flow snapshots (same contract as bank, owner-only read; table + typed fields in SNAP below): supplier_checks, supplier_aging,
//   till, customer_aging.
// Same rules as crm/import_dashboard.py: walk-in 1000001 not a customer, drafts (T…) skipped, an open order that
// vanished from the report is marked "(נסגר/סופק)", one invoice row per document, receipts summed per document.
import { createClient } from "npm:@supabase/supabase-js@2";

const db = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const IMPORT_SHA256 = "f34768d670cc85ef42eb41294bd0d101707b94e00ad2659ecf28439dbc6852d0";
const TEST_SHA256 = "15f12bc1f8ec589ebd19eb0048bb14cc15959889f524e1ae4d01ed9473b58585";

const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b)).map((x) => x.toString(16).padStart(2, "0")).join("");
const sha256 = async (s: string) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s || "")));
const tail9 = (p: unknown) => { const s = String(p || "").replace(/\D/g, ""); return s.length >= 9 ? s.slice(-9) : null; };
const iso = (d: unknown) => (typeof d === "string" && /^\d{4}-\d\d-\d\d$/.test(d) ? d : null);
const nz = (v: unknown) => (typeof v === "string" && v.trim() ? v.trim() : null);
const num = (v: unknown) => (typeof v === "number" && isFinite(v) ? v : 0);
const draft = (doc: unknown) => !doc || /^t/i.test(String(doc));

const SNAP: Record<string, { table: string; fields: string }> = {
  supplier_checks: { table: "priority_supplier_checks", fields: "pay t,line i,pay_date d,check_due d,bank t,check_no t,sup t,sup_name t,inv_internal t,inv_supplier t,inv_date d,details t,amount n,discount n,wht_pct n,wht n,net n,currency t" },
  supplier_aging: { table: "priority_supplier_aging", fields: "sup t,sup_name t,seq i,due d,days_late i,doc t,sup_doc t,type t,doc_date d,details t,doc_amount n,open n,cumulative n,currency t" },
  till: { table: "priority_till", fields: "till t,till_name t,method t,seq i,due d,confirmed b,receipt t,cust_name t,details t,bank t,branch t,check_no t,amount n,currency t" },
  customer_aging: { table: "priority_customer_aging", fields: "acct t,name t,seq i,due d,days_late i,doc t,type t,doc_date d,details t,amount n" },
};

async function snapshot(kind: string, rowsIn: any[], src: any, dry: boolean): Promise<number> {
  const { table, fields } = SNAP[kind];
  const pushAt = src?.at;
  if (!pushAt || isNaN(Date.parse(pushAt))) throw new Error(`${kind}: sources.${kind}.at is required (same value on every chunk)`);
  const spec = fields.split(",").map((f) => f.trim().split(" "));
  const now = new Date().toISOString();
  const m = new Map<string, any>();
  for (const r of rowsIn) {
    const key = r?.key == null ? null : nz(String(r.key));
    if (!key) continue;
    const row: Record<string, unknown> = { key, push_at: pushAt, updated_at: now };
    for (const [c, t] of spec) {
      const v = r[c];
      row[c] = t === "d" ? iso(v) : t === "n" ? (typeof v === "number" && isFinite(v) ? v : null)
        : t === "i" ? (isFinite(parseInt(String(v ?? ""), 10)) ? parseInt(String(v), 10) : null)
        : t === "b" ? (typeof v === "boolean" ? v : null) : (v == null ? null : nz(String(v)));
    }
    m.set(key, row);
  }
  const rows = [...m.values()];
  if (!dry && rows.length) await upsert(table, rows, "key", 500);
  if (!dry && src?.last === true) {
    const { count } = await db.from(table).select("key", { count: "exact", head: true }).eq("push_at", pushAt);
    if (count && count > 0) {
      const { error } = await db.from(table).delete().lt("push_at", pushAt);
      if (error) throw new Error(`${kind} clear old: ${error.message}`);
    }
  }
  return rows.length;
}

async function upsert(table: string, rows: Record<string, unknown>[], key: string, chunk = 300) {
  for (let i = 0; i < rows.length; i += chunk) {
    const { error } = await db.from(table).upsert(rows.slice(i, i + chunk), { onConflict: key });
    if (error) throw new Error(`${table}: ${error.message}`);
  }
}

Deno.serve(async (req: Request) => {
  if (req.method !== "POST") return new Response("POST only", { status: 405 });
  const dry = (await sha256(req.headers.get("x-test-key") || "")) === TEST_SHA256;
  if (!dry && (await sha256(req.headers.get("x-import-key") || "")) !== IMPORT_SHA256) return new Response("forbidden", { status: 403 });
  let body: any;
  try { body = await req.json(); } catch { return new Response("bad json", { status: 400 }); }
  const D = body?.data || {}, S = body?.sources || {};
  const out: Record<string, number> = {};
  const now = new Date().toISOString();
  try {
    if (D.customers && typeof D.customers === "object") {
      const rows = Object.entries(D.customers as Record<string, any>).filter(([no]) => no && no !== "1000001").map(([no, c]) => ({
        cust_no: no, name: nz(c.name), phone: nz(c.phone), tail9: tail9(c.phone), address: nz(c.address), city: nz(c.city), agent: nz(c.agent), updated_at: now,
      }));
      out.customers = rows.length;
      if (!dry) await upsert("priority_customers", rows, "cust_no");
    }
    if (Array.isArray(D.orders)) {
      const rows = D.orders.filter((o: any) => !draft(o?.so)).map((o: any) => ({
        so: o.so, date: iso(o.date), cust_no: nz(o.cust?.no), cust_name: nz(o.cust?.name), tail9: tail9(o.cust?.phone), status: nz(o.status),
        agent: nz(o.agent), quote: nz(o.quote), owner: nz(o.owner), open_total: (o.lines || []).reduce((s: number, l: any) => s + num(l.total), 0),
        lines: o.lines || [], updated_at: now,
      }));
      out.orders = rows.length;
      if (!dry && rows.length) {
        await upsert("priority_orders", rows, "so", 80);
        const { error } = await db.rpc("priority_orders_close_missing", { p_open: rows.map((r: any) => r.so) });
        if (error) throw new Error("close missing: " + error.message);
      }
    }
    if (D.aging && typeof D.aging === "object") {
      const rows = Object.entries(D.aging as Record<string, any>).map(([no, a]) => ({
        cust_no: no, name: nz(a.name), phone: nz(a.mobile || a.phone), tail9: tail9(a.mobile || a.phone), total: num(a.total),
        d30: num(a.d30), d60: num(a.d60), d90: num(a.d90), d90p: num(a.d90p), future: num(a.future), updated_at: now,
      }));
      out.aging = rows.length;
      if (!dry) {
        const { error } = await db.from("priority_aging").delete().neq("cust_no", "");
        if (error) throw new Error("aging clear: " + error.message);
        if (rows.length) await upsert("priority_aging", rows, "cust_no");
      }
    }
    if (Array.isArray(D.invoices)) {
      const seen = new Set<string>(), rows: any[] = [];
      for (const r of D.invoices) {
        if (!Array.isArray(r) || draft(r[0]) || seen.has(r[0])) continue;
        seen.add(r[0]);
        rows.push({ doc: r[0], date: iso(r[1]), cust_no: nz(r[2]), cust_name: nz(r[3]), amount: num(r[4]), updated_at: now });
      }
      out.invoices = rows.length;
      if (!dry) await upsert("priority_invoices", rows, "doc");
    }
    if (Array.isArray(D.receipts)) {
      const agg = new Map<string, any>();
      for (const r of D.receipts) {
        if (!Array.isArray(r) || draft(r[1])) continue;
        const a = agg.get(r[1]) || { doc: r[1], date: iso(r[0]), cust_no: nz(r[2]), cust_name: nz(r[3]), methods: [] as string[], amount: 0, register: nz(r[6]) };
        if (r[4] && !a.methods.includes(r[4])) a.methods.push(r[4]);
        a.amount = Math.round((a.amount + num(r[5])) * 100) / 100;
        agg.set(r[1], a);
      }
      const rows = [...agg.values()].map(({ methods, ...a }) => ({ ...a, method: methods.join(", ") || null, updated_at: now }));
      out.receipts = rows.length;
      if (!dry) await upsert("priority_receipts", rows, "doc");
    }
    if (Array.isArray(D.orders_all)) {
      const rows = D.orders_all.filter((o: any) => nz(o?.so) && !draft(o.so)).map((o: any) => ({
        so: String(o.so).trim(), cust_no: nz(String(o.cust ?? "")), cust_name: nz(o.name), date: iso(o.date), status: nz(o.status),
        amount: num(o.amount), currency: nz(o.currency), details: nz(o.details), debit: num(o.debit), credit: num(o.credit),
        docs: Array.isArray(o.docs) ? o.docs.slice(0, 200) : [], updated_at: now,
      }));
      out.orders_all = rows.length;
      if (!dry && rows.length) await upsert("priority_orders_all", rows, "so", 200);
    }
    if (Array.isArray(D.quotes)) {
      const rows = D.quotes.filter((q: any) => nz(q?.pq)).map((q: any) => ({
        pq: String(q.pq).trim(), cust_no: nz(String(q.cust ?? "")), cust_name: nz(q.name), date: iso(q.date), valid_to: iso(q.valid_to), status: nz(q.status),
        details: nz(q.details), type: nz(q.type), total: num(q.total), currency: nz(q.currency), active: true, updated_at: now,
      }));
      out.quotes = rows.length;
      if (!dry && rows.length) {
        await upsert("priority_quotes", rows, "pq");
        const { error } = await db.rpc("priority_quotes_mark_inactive", { p_active: rows.map((r: any) => r.pq) });
        if (error) throw new Error("quotes inactive: " + error.message);
      }
    }
    if (Array.isArray(D.suppliers)) {
      const m = new Map<string, any>();
      for (const s of D.suppliers) {
        const sup = nz(s?.sup == null ? "" : String(s.sup));
        if (!sup) continue;
        m.set(sup, { sup, name: nz(s.name), address: nz(s.address), city: nz(s.city), zip: nz(s.zip == null ? "" : String(s.zip)), country: nz(s.country),
          phone: nz(s.phone == null ? "" : String(s.phone)), fax: nz(s.fax == null ? "" : String(s.fax)), active: true, updated_at: now });
      }
      const rows = [...m.values()];
      out.suppliers = rows.length;
      if (!dry && rows.length) {
        await upsert("priority_suppliers", rows, "sup");
        const { error } = await db.rpc("priority_suppliers_mark_inactive", { p_active: rows.map((r: any) => r.sup) });
        if (error) throw new Error("suppliers inactive: " + error.message);
      }
    }
    if (Array.isArray(D.bank)) {
      const pushAt = S.bank?.at;
      if (!pushAt || isNaN(Date.parse(pushAt))) throw new Error("bank: sources.bank.at is required (same value on every chunk)");
      const int = (v: unknown) => { const n = parseInt(String(v ?? ""), 10); return isFinite(n) ? n : null; };
      const m = new Map<string, any>();
      for (const b of D.bank) {
        const key = nz(b?.key == null ? "" : String(b.key));
        if (!key) continue;
        m.set(key, { key, acct: nz(String(b.acct ?? "")), acct_name: nz(b.acct_name), branch: nz(String(b.branch ?? "")), acct_no: nz(String(b.acct_no ?? "")),
          year: int(b.year), page: nz(String(b.page ?? "")), line: int(b.line), date: iso(b.date), value_date: iso(b.value_date), ref: nz(String(b.ref ?? "")),
          details: nz(b.details), debit: num(b.debit), credit: num(b.credit), amount: num(b.amount), balance: num(b.balance), currency: nz(b.currency),
          push_at: pushAt, updated_at: now });
      }
      const rows = [...m.values()];
      out.bank = rows.length;
      if (!dry && rows.length) await upsert("priority_bank", rows, "key", 500);
      if (!dry && S.bank?.last === true) {
        const { count } = await db.from("priority_bank").select("key", { count: "exact", head: true }).eq("push_at", pushAt);
        if (count && count > 0) {
          const { error } = await db.from("priority_bank").delete().lt("push_at", pushAt);
          if (error) throw new Error("bank clear old: " + error.message);
        }
      }
    }
    if (Array.isArray(D.supplier_orders)) {
      const pushAt = S.supplier_orders?.at;
      if (!pushAt || isNaN(Date.parse(pushAt))) throw new Error("supplier_orders: sources.supplier_orders.at is required (same value on every chunk)");
      const int = (v: unknown) => { const n = parseInt(String(v ?? ""), 10); return isFinite(n) ? n : null; };
      const t = (v: unknown) => nz(v == null ? "" : String(v));
      const m = new Map<string, any>();
      for (const r of D.supplier_orders) {
        const key = t(r?.key);
        if (!key) continue;
        m.set(key, { key, po: t(r.po), line: int(r.line), sup: t(r.sup), sup_name: t(r.sup_name), date: iso(r.date), sku: t(r.sku), item: t(r.item),
          p1: t(r.p1), p2: t(r.p2), p3: t(r.p3), due: iso(r.due), qty: num(r.qty), supplied: num(r.supplied), open_qty: num(r.open_qty), unit: t(r.unit),
          open_value: num(r.open_value), currency: t(r.currency), open_value_ils: num(r.open_value_ils), push_at: pushAt, updated_at: now });
      }
      const rows = [...m.values()];
      out.supplier_orders = rows.length;
      if (!dry && rows.length) await upsert("priority_supplier_orders", rows, "key", 500);
      if (!dry && S.supplier_orders?.last === true) {
        const { count } = await db.from("priority_supplier_orders").select("key", { count: "exact", head: true }).eq("push_at", pushAt);
        if (count && count > 0) {
          const { error } = await db.from("priority_supplier_orders").delete().lt("push_at", pushAt);
          if (error) throw new Error("supplier_orders clear old: " + error.message);
        }
      }
    }
    for (const kind of Object.keys(SNAP)) {
      if (Array.isArray(D[kind])) out[kind] = await snapshot(kind, D[kind], S[kind], dry);
    }
    if (!dry) {
      const marks = Object.keys(out).map((k) => ({ key: k, rows: out[k], source_at: S[k]?.at || null, synced_at: now }));
      if (marks.length) await upsert("priority_sync", marks, "key");
    }
    return Response.json({ ok: true, dry, counts: out });
  } catch (e) {
    return Response.json({ ok: false, dry, counts: out, error: String(e).slice(0, 300) }, { status: 500 });
  }
});
