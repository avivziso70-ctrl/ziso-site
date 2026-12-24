#!/usr/bin/env python3
"""Checks that run on every change before it goes live (GitHub Actions: .github/workflows/checks.yml).
Nothing here needs a password or touches the live system. It catches the mistakes that break a screen for the staff:
  1. every script inside every internal page and every .js file parses (a typo there leaves a white screen);
  2. every cloud function (index.ts) parses;
  3. the pages in src/crm and the published copy in docs/crm are the same files (a fix made in one place only is lost);
  4. every page loads the scripts it needs from files that exist.
Run locally: python3 tools/check.py   (needs node 22+)."""
import os, re, subprocess, sys, tempfile, filecmp

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
bad = []

STRIP = "const fs=require('fs'),m=require('node:module');process.removeAllListeners('warning');fs.writeFileSync(process.argv[2],m.stripTypeScriptTypes(fs.readFileSync(process.argv[1],'utf8')))"

def node_check(path, label, ts=False):
    if ts:  # cloud functions are TypeScript for Deno: take the types off, then check what is left as a module
        out = path + ".mjs"
        r = subprocess.run(["node", "--no-warnings", "-e", STRIP, path, out], capture_output=True, text=True)
        if not r.returncode:
            r = subprocess.run(["node", "--check", out], capture_output=True, text=True)
    else:
        r = subprocess.run(["node", "--check", path], capture_output=True, text=True)
    if r.returncode:
        bad.append("%s: %s" % (label, " ".join(r.stderr.split())[:300]))

def pages():
    for base in ("src/crm", "src/dashboard", "docs/shop", "docs/supplier", "docs/my", "docs/pay"):
        d = os.path.join(ROOT, base)
        for dp, _, fs in os.walk(d):
            for f in fs:
                if f.endswith((".html", ".js")):
                    yield os.path.join(dp, f)

SCRIPT = re.compile(r"<script\b([^>]*)>(.*?)</script>", re.S | re.I)
n_scripts = n_ts = 0
with tempfile.TemporaryDirectory() as tmp:
    for p in pages():
        rel = os.path.relpath(p, ROOT)
        if p.endswith(".js"):
            node_check(p, rel); n_scripts += 1; continue
        html = open(p, encoding="utf8").read()
        for i, m in enumerate(SCRIPT.finditer(html)):
            attrs, body = m.group(1), m.group(2)
            src = re.search(r'\bsrc=["\']([^"\']+)', attrs)
            if src:
                s = src.group(1).split("?")[0]
                if not re.match(r"^(https?:)?//", s) and not os.path.exists(os.path.normpath(os.path.join(os.path.dirname(p), s))):
                    bad.append("%s: loads a script that does not exist: %s" % (rel, s))
                continue
            if re.search(r'type=["\'](application/(ld\+)?json|text/(template|plain))', attrs) or not body.strip():
                continue
            ext = ".mjs" if re.search(r'type=["\']module', attrs) else ".js"
            t = os.path.join(tmp, "s%d%s" % (n_scripts, ext))
            open(t, "w", encoding="utf8").write(body)
            node_check(t, "%s (script %d)" % (rel, i + 1)); n_scripts += 1
    for dp, dn, fs in os.walk(ROOT):
        dn[:] = [x for x in dn if x not in (".git", ".claude", "node_modules", "docs", "dist")]
        for f in fs:
            if f.endswith(".ts"):
                p = os.path.join(dp, f)
                t = os.path.join(tmp, "f%d.ts" % n_ts)
                open(t, "w", encoding="utf8").write(open(p, encoding="utf8").read())
                node_check(t, os.path.relpath(p, ROOT), ts=True); n_ts += 1

for a, b in (("src/crm", "docs/crm"),):
    c = filecmp.dircmp(os.path.join(ROOT, a), os.path.join(ROOT, b))
    for f in c.diff_files: bad.append("%s and %s differ: %s" % (a, b, f))
    for f in c.left_only: bad.append("%s is missing from %s" % (f, b))
    for f in c.right_only: bad.append("%s is missing from %s" % (f, a))

# Both installation orders and the standalone repair must install the exact same capability report.
cap_defs = []
for name in ("crm_caps_fix.sql", "crm_line_release.sql", "crm_journal.sql"):
    sql = open(os.path.join(ROOT, "crm-ai", name), encoding="utf8").read()
    defs = re.findall(r"create or replace function public\.crm_caps\(\) returns jsonb.*?grant execute on function public\.crm_caps\(\) to authenticated, service_role;", sql, re.S)
    if len(defs) != 1:
        bad.append("Expected exactly one crm_caps definition: " + name)
    else:
        cap_defs.append(defs[0])
if len(set(cap_defs)) != 1:
    bad.append("crm_caps definitions drifted between migrations")

print("checked %d scripts, %d cloud functions" % (n_scripts, n_ts))
if bad:
    print("\nFAILED (%d):" % len(bad)); [print(" -", x) for x in bad]; sys.exit(1)
print("all good")
