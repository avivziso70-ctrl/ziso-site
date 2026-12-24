// Run: node --test --experimental-strip-types supabase/functions/sumit-docs/index.test.mjs   (Node 22.6+)
// A mocked SUMIT and an in-memory database, dummy data only. Nothing here reaches the network.
import { test, beforeEach } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, writeFileSync, mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const src = readFileSync(new URL("./index.ts", import.meta.url), "utf8")
  .replace(/^import \{ createClient \}.*$/m, "const createClient = (globalThis as any).__createClient;");
const file = join(mkdtempSync(join(tmpdir(), "sumit-docs-")), "fn.ts");
writeFileSync(file, src);

let db, sumitDocs, script, creates, handler, nextId, me, approver;
const tick = () => new Promise((r) => setTimeout(r, 1));

class Q {
  constructor(t) { this.t = t; this.f = []; this.op = "select"; }
  select() { return this; } order() { return this; } limit(n) { this.n = n; return this; }
  insert(v) { this.op = "insert"; this.v = v; return this; }
  update(v) { this.op = "update"; this.v = v; return this; }
  eq(k, v) { this.f.push((r) => r[k] === v); return this; }
  is(k, v) { this.f.push((r) => (r[k] ?? null) === v); return this; }
  in(k, v) { this.f.push((r) => v.includes(r[k])); return this; }
  single() { this.one = 1; return this; } maybeSingle() { this.one = 1; return this; }
  async run() {
    await tick();
    const rows = (db[this.t] ??= []);
    let hit;
    if (this.op === "insert") {
      if (this.t === "acc_sales_docs" && this.v.our_ref && rows.some((r) => r.our_ref === this.v.our_ref)) return { data: null, error: { code: "23505", message: "duplicate" } };
      const r = { id: ++nextId, created_at: new Date().toISOString(), ...structuredClone(this.v) };
      rows.push(r); hit = [r];
    } else {
      hit = rows.filter((r) => this.f.every((f) => f(r)));
      if (this.op === "update") {
        if (script.failSave && this.v.sumit_document_id && script.failSave-- > 0) return { data: null, error: { message: "db down" } };
        hit.forEach((r) => Object.assign(r, structuredClone(this.v)));
      }
    }
    hit = structuredClone(hit);
    return { data: this.one ? hit[0] ?? null : hit, error: null };
  }
  then(a, b) { return this.run().then(a, b); }
}
globalThis.__createClient = () => ({
  from: (t) => new Q(t),
  rpc: async (n, a) => {
    if (n === "crm_me") return { data: me };
    if (n === "acc_can_approve") return { data: approver };
    if (n === "acc_sales_doc_ingest") {
      const known = db.acc_sales_docs.find((r) => r.sumit_document_id === a.p.sumit_document_id);
      if (!known) db.acc_sales_docs.push({ id: ++nextId, our_ref: "sumit:" + a.p.sumit_document_id, status: "created", ...a.p });
      return { data: { new: !known, credits_linked: 0, link_state: null } };
    }
    return { data: null };
  },
  storage: { from: () => ({ upload: async () => ({ error: null }) }) },
});
globalThis.Deno = { env: { get: (k) => (k === "SUMIT_COMPANY_ID" ? "1" : "x") }, serve: (h) => { handler = h; } };
globalThis.fetch = async (url, init) => {
  const path = new URL(url).pathname;
  const b = JSON.parse(init.body);
  await tick();
  const ok = (Data) => new Response(JSON.stringify({ Status: 0, Data }));
  if (path.endsWith("/create/")) {
    creates.push(b);
    const how = script.create.shift() ?? "ok";
    if (how === "refuse") return new Response(JSON.stringify({ Status: 1, UserErrorMessage: "no" }));
    const d = { DocumentID: 1000 + creates.length, DocumentNumber: b.Details.IsDraft ? null : creates.length, Type: b.Details.Type, IsDraft: b.Details.IsDraft, ExternalReference: b.Details.ExternalReference, CustomerID: 7 };
    if (how !== "lost-not-created") sumitDocs.push(d);
    if (how === "lost" || how === "lost-not-created") throw new TypeError("connection reset");
    if (how === "html") return new Response("<html>502</html>", { status: 502 });
    return ok(d);
  }
  if (path.endsWith("/list/")) {
    if (script.listDown) return new Response("", { status: 503 });
    return ok({ Documents: sumitDocs.filter((d) => b.IncludeDrafts || !d.IsDraft), HasNextPage: false });
  }
  if (path.endsWith("/getdetails/")) return ok({ Document: sumitDocs.find((d) => d.DocumentID === b.DocumentID) ?? {} });
  return new Response("%PDF-1.4 dummy");
};
await import(file);

const RealDate = Date;
const setNow = (iso) => {
  const shift = RealDate.parse(iso) - RealDate.now();
  globalThis.Date = class extends RealDate {
    constructor(...a) { super(...(a.length ? a : [RealDate.now() + shift])); }
    static now() { return RealDate.now() + shift; }
  };
};
const call = async (body) => {
  const r = await handler(new Request("http://x", { method: "POST", headers: { Authorization: "Bearer t" }, body: JSON.stringify(body) }));
  return { http: r.status, ...(await r.json()) };
};
const live = (v) => { db.acc_settings.find((r) => r.key === "sumit_live_issuing").value = v; };
const doc = (o = {}) => ({ action: "create", kind: "invoice", our_ref: "deal:T1:x", customer: { name: "TEST" }, items: [{ name: "TEST", qty: 2, unit_price: 10, line_key: "T1:abcd1234" }], ...o });
const staffDoc = (o = {}) => ({ action: "staff", kind: "receipt", our_ref: "staff:1", customer: { name: "TEST" }, payments: [{ amount: 10, method: "cash" }], description: "TEST", ...o });
const ISSUE = { confirm: "ISSUE", draft: false };
const ageRows = () => db.acc_sales_docs.forEach((r) => { r.updated_at = new Date(Date.now() - 10 * 60000).toISOString(); });

beforeEach(() => {
  setNow("2027-02-02T10:00:00Z");
  db = { acc_sales_docs: [], acc_settings: [{ key: "sumit_live_issuing", value: "off" }, { key: "auto_docs_trial", value: "on" }], crm_settings: [{ auto_docs_tail9: ["500000000"] }], crm_customers: [], crm_takings: [], crm_deals: [{ id: 5, deal_no: "T1" }] };
  sumitDocs = []; creates = []; script = { create: [] }; nextId = 0; me = "test@example.com"; approver = true;
});

for (const [name, req] of [["create", doc()], ["staff", staffDoc()]]) {
  for (const how of ["lost", "html"]) test(`${name}: answer lost (${how}), document exists: the repeat finds it and creates nothing`, async () => {
    script.create = [how];
    const a = await call(req);
    assert.equal(a.http, 409); assert.equal(a.code, "unknown_state");
    const b = await call(req);
    assert.equal(b.ok, true); assert.equal(b.existing, true);
    assert.equal(db.acc_sales_docs[0].sumit_document_id, 1001);
    assert.equal(creates.length, 1);
  });
  test(`${name}: answer lost and not found: blocked until an approver releases it`, async () => {
    script.create = ["lost-not-created"];
    await call(req);
    for (let i = 0; i < 3; i++) assert.equal((await call(req)).code, "unknown_state");
    assert.equal(creates.length, 1);
    approver = false;
    assert.equal((await call({ action: "resolve", id: 1, decision: "release" })).http, 403);
    approver = true;
    assert.equal((await call({ action: "resolve", id: 1, decision: "release" })).ok, true);
    assert.equal((await call(req)).ok, true);
    assert.equal(creates.length, 2);
  });
  test(`${name}: the list is down: still blocked`, async () => {
    script.create = ["lost"]; script.listDown = true;
    await call(req);
    assert.equal((await call(req)).code, "unknown_state");
    assert.equal(creates.length, 1);
  });
  test(`${name}: SUMIT refused: a retry is allowed`, async () => {
    script.create = ["refuse"];
    assert.equal((await call(req)).ok, false);
    assert.equal((await call(req)).ok, true);
    assert.equal(db.acc_sales_docs.length, 1);
  });
  test(`${name}: calls at the same moment create one document`, async () => {
    const r = await Promise.all([1, 2, 3, 4, 5].map(() => call(req)));
    assert.equal(creates.length, 1);
    assert.equal(r.filter((x) => x.ok && !x.existing).length, 1);
    assert.ok(r.filter((x) => !x.ok).every((x) => x.code === "in_progress"));
  });
  test(`${name}: retries at the same moment after a refusal create one document`, async () => {
    script.create = ["refuse"];
    await call(req);
    await Promise.all([1, 2, 3].map(() => call(req)));
    assert.equal(creates.length, 2);
    assert.equal(sumitDocs.length, 1);
  });
  test(`${name}: created but our row was not saved: the later repeat links it`, async () => {
    script.failSave = 1;
    assert.equal((await call(req)).row_not_saved, true);
    assert.equal((await call(req)).code, "in_progress");
    ageRows();
    assert.equal((await call(req)).existing, true);
    assert.equal(creates.length, 1);
  });
}

test("January: nothing makes a final document, even with the flag on", async () => {
  setNow("2027-01-31T21:59:00Z"); // 23:59 in Israel
  live("on");
  await call(doc(ISSUE));
  await call(doc({ ...ISSUE, our_ref: "deal:T1:y", date: "2027-02-01" }));
  await call(staffDoc({ confirm: "ISSUE", draft: false, final: true }));
  assert.equal(creates.length, 3);
  assert.ok(creates.every((c) => c.Details.IsDraft === true && c.Details.SendByEmail === null));
  assert.equal((await call({ action: "send", id: 1, email: "test@example.com" })).ok, false);
});
test("1.2 in Israel with the flag on: final", async () => {
  setNow("2027-01-31T22:01:00Z");
  live("on");
  assert.equal((await call(staffDoc())).mode, "final");
  assert.equal((await call(doc(ISSUE))).draft, false);
});
test("flag off after 1.2: drafts only", async () => {
  await call(doc(ISSUE)); await call(staffDoc());
  assert.ok(creates.every((c) => c.Details.IsDraft));
});
test("final: needs our_ref, no date before 1.2, a credit needs its original", async () => {
  live("on");
  assert.equal((await call(doc({ ...ISSUE, our_ref: undefined }))).code, "our_ref_required");
  assert.equal((await call(doc({ ...ISSUE, date: "2027-01-31" }))).code, "date_before_start");
  assert.equal((await call(doc({ ...ISSUE, kind: "credit_invoice" }))).code, "original_required");
  db.acc_sales_docs.push({ id: 99, our_ref: "z", status: "pending", updated_at: new Date().toISOString() });
  assert.equal((await call(doc({ ...ISSUE, kind: "credit_invoice", original_id: 99 }))).code, "original_not_ready");
  assert.equal(creates.length, 0);
  assert.equal((await call(doc({ ...ISSUE, kind: "credit_invoice", original_text: "IN26000001" }))).ok, true);
  assert.match(creates[0].Details.Description, /IN26000001/);
});
test("line keys are kept on our side and never sent", async () => {
  await call(doc());
  await call(staffDoc({ kind: "invoice", items: [{ name: "TEST", qty: 3, unit_price: 5, line_key: "T1:zz" }, { name: "X", qty: 1, unit_price: 5 }], payments: [] }));
  assert.deepEqual(db.acc_sales_docs[0].request._lines, [{ line_key: "T1:abcd1234", qty: 2 }]);
  assert.deepEqual(db.acc_sales_docs[1].request._lines, [{ line_key: "T1:zz", qty: 3 }]);
  assert.ok(!JSON.stringify(creates).includes("line_key") && !JSON.stringify(creates).includes("_lines"));
});
test("auto: draft, order-line key by name, an ambiguous name gets none", async () => {
  db.crm_takings.push({ id: 8, amount: 30, method: "cash", tail9: "500000000", goods_taken: true, deal_id: 5, goods_items: [{ lid: "a1", name: "A", qty: 1 }, { lid: "b1", name: "B", qty: 1 }, { lid: "b2", name: "B", qty: 1 }] });
  const r = await call({ action: "auto", taking_id: 8, lines: [{ description: "A", qty: 1, unit_price: 10 }, { description: "B", qty: 1, unit_price: 20 }] });
  assert.equal(r.ok, true); assert.equal(r.draft, true);
  assert.deepEqual(db.acc_sales_docs[0].request._lines, [{ line_key: "T1:a1", qty: 1 }]);
  assert.equal((await call({ action: "auto", taking_id: 8 , lines: [{ description: "A", qty: 1, unit_price: 30 }] })).existing, true);
  assert.equal(creates.length, 1);
});
test("pull: manual documents once, a lost one of ours is finished and not added twice", async () => {
  live("on");
  script.create = ["lost"];
  await call(doc(ISSUE));
  sumitDocs.push({ DocumentID: 5000, Type: 0, IsDraft: false, DocumentNumber: 9 }, { DocumentID: 5001, Type: 9, IsDraft: false });
  const a = await call({ action: "pull" });
  assert.deepEqual([a.adopted, a.added, a.skipped.length], [1, 1, 1]);
  const b = await call({ action: "pull" });
  assert.deepEqual([b.adopted, b.added, b.known], [0, 0, 2]);
  assert.equal(db.acc_sales_docs.length, 2);
  approver = false;
  assert.equal((await call({ action: "pull" })).http, 403);
});
test("pull check: writes nothing", async () => {
  await call(doc());
  const r = await call({ action: "pull", check: true });
  assert.deepEqual([r.read, r.with_reference, db.acc_sales_docs.length], [1, 1, 1]);
});
test("not staff: refused", async () => { me = null; assert.equal((await call(doc())).http, 403); assert.equal(creates.length, 0); });
