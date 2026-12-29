// A PDF from the text Claude wrote (the same small Markdown print_page takes), for a staff member's own WhatsApp.
// The office printer's PDF is made by the office worker's browser; here there is none, so the page is laid out by hand:
// headings, paragraphs, lists, tables and **bold**, right to left when the text has Hebrew.
import { PDFDocument, rgb } from "npm:pdf-lib@1.17.1";
import fontkit from "npm:@pdf-lib/fontkit@1.1.1";
import bidiFactory from "npm:bidi-js@1.0.3";
import { BOLD, REGULAR } from "./font.ts";

const bidi = bidiFactory();
const b64 = (s: string) => Uint8Array.from(atob(s), (c) => c.charCodeAt(0));
type Word = { t: string; b: boolean };
type Row = { cells: Word[][]; head: boolean };

export async function mdPdf(title: string, body: string): Promise<Uint8Array> {
  const doc = await PDFDocument.create();
  doc.registerFontkit(fontkit);
  doc.setTitle(title);
  const R = await doc.embedFont(b64(REGULAR)), B = await doc.embedFont(b64(BOLD));
  const known = new Set(R.getCharacterSet());
  const rtl = /[\u0590-\u05ff]/.test(title + body);
  const W = 595.28, H = 841.89, M = 42, ink = rgb(0.1, 0.1, 0.1), line = rgb(0.75, 0.75, 0.75), shade = rgb(0.94, 0.94, 0.94);
  let page = doc.addPage([W, H]), y = H - M;
  const need = (h: number) => { if (y - h < M) { page = doc.addPage([W, H]); y = H - M; return true; } return false; };

  // a character the font has no picture for (an emoji) is left out; checkboxes and arrows become plain signs
  const tidy = (s: string) => [...s.replace(/☐/g, "[ ]").replace(/[☑✓✔]/g, "[x]").replace(/→|←/g, "-").replace(/\u2212/g, "-")].filter((c) => known.has(c.codePointAt(0)!)).join("").replace(/ {2,}/g, " ");
  const words = (s: string, bold = false): Word[] => s.split(/(\*\*.+?\*\*)/).flatMap((p) => {
    const b = /^\*\*.+\*\*$/.test(p);
    return tidy(b ? p.slice(2, -2) : p).split(/(\s+)/).filter(Boolean).map((t) => ({ t, b: b || bold }));
  });
  const width = (ws: Word[], z: number) => ws.reduce((n, w) => n + (w.b ? B : R).widthOfTextAtSize(w.t, z), 0);
  function wrap(ws: Word[], z: number, max: number): Word[][] {
    const out: Word[][] = [[]]; let n = 0;
    for (let w of ws) {
      const f = w.b ? B : R;
      while (f.widthOfTextAtSize(w.t, z) > max && w.t.length > 1) { // one word longer than the line (a link) is cut
        let k = w.t.length; while (k > 1 && f.widthOfTextAtSize(w.t.slice(0, k), z) > max - n) k--;
        if (k <= 1 && n > 0) { out.push([]); n = 0; continue; }
        out[out.length - 1].push({ t: w.t.slice(0, k), b: w.b }); w = { t: w.t.slice(k), b: w.b }; out.push([]); n = 0;
      }
      const l = f.widthOfTextAtSize(w.t, z);
      if (n + l > max && n > 0 && w.t.trim()) { out.push([]); n = 0; }
      if (!n && !w.t.trim()) continue;
      out[out.length - 1].push(w); n += l;
    }
    return out.map((l) => { while (l.length && !l[l.length - 1].t.trim()) l.pop(); return l; });
  }
  // One line in the order the eye reads it. The bidi algorithm gives every character its place; neighbours of one
  // direction and one weight are drawn together. The font library turns a Hebrew run around by itself, so a run goes to
  // it in the order it was typed, and a bracket inside Hebrew text is mirrored here.
  function draw(ws: Word[], z: number, x0: number, x1: number, yy: number) {
    const s = ws.map((w) => w.t).join(""); if (!s) return;
    const bold: boolean[] = []; for (const w of ws) for (let i = 0; i < w.t.length; i++) bold.push(w.b);
    const lv = bidi.getEmbeddingLevels(s, rtl ? "rtl" : "ltr"), order: number[] = bidi.getReorderedIndices(s, lv);
    let x = rtl ? x1 - width(ws, z) : x0;
    for (let i = 0; i < order.length;) {
      const heb = (k: number) => /[\u0590-\u05ff]/.test(s[k]), a = order[i]; let j = i + 1;
      while (j < order.length && heb(order[j]) === heb(a) && bold[order[j]] === bold[a]) j++;
      const run = order.slice(i, j), f = bold[a] ? B : R;
      const t = heb(a) ? run.reverse().map((k) => s[k]).join("") : run.map((k) => (lv.levels[k] & 1 && bidi.getMirroredCharacter(s[k])) || s[k]).join("");
      page.drawText(t, { x, y: yy, size: z, font: f, color: ink });
      x += f.widthOfTextAtSize(t, z); i = j;
    }
  }
  function para(ws: Word[], z: number, after: number, pad = 0, mark = "") {
    const lh = z * 1.4, ls = wrap(ws, z, W - 2 * M - pad);
    ls.forEach((l, i) => {
      need(lh); y -= lh;
      if (!i && mark) draw([{ t: mark, b: false }], z, M, W - M, y + z * 0.3);
      draw(l, z, M + (rtl ? 0 : pad), W - M - (rtl ? pad : 0), y + z * 0.3);
    });
    y -= after;
  }
  function table(rows: Row[]) {
    const n = Math.max(...rows.map((r) => r.cells.length)), z = n > 6 ? 8.5 : 10.5, p = 5, full = W - 2 * M;
    // every column gets at least its longest word and shares what is left by how much it holds
    const min = Array(n).fill(0), max = Array(n).fill(0);
    for (const r of rows) r.cells.forEach((c, i) => { max[i] = Math.max(max[i], width(c, z)); for (const w of c) min[i] = Math.max(min[i], width([w], z)); });
    const sumMin = min.reduce((a, b) => a + b, 0) + 2 * p * n, sumMax = max.reduce((a, b) => a + b, 0) + 2 * p * n;
    const col = sumMin >= full ? min.map((v) => (v + 2 * p) * full / sumMin)
      : sumMax >= full ? min.map((v, i) => v + 2 * p + (full - sumMin) * (max[i] - v) / Math.max(1, sumMax - sumMin))
      : max.map((v) => v + 2 * p + (full - sumMax) / n);
    const put = (r: Row) => {
      const cells = col.map((w, i) => wrap(r.cells[i] || [], z, w - 2 * p)), h = Math.max(...cells.map((c) => c.length)) * z * 1.35 + 2 * p;
      if (need(h) && !r.head && rows[0].head) put(rows[0]); // the heading comes again on every page
      let x = rtl ? W - M : M;
      cells.forEach((c, i) => {
        const x0 = rtl ? x - col[i] : x;
        page.drawRectangle({ x: x0, y: y - h, width: col[i], height: h, borderColor: line, borderWidth: 0.6, ...(r.head ? { color: shade } : {}) });
        c.forEach((l, k) => draw(l, z, x0 + p, x0 + col[i] - p, y - p - (k + 1) * z * 1.35 + z * 0.35));
        x += rtl ? -col[i] : col[i];
      });
      y -= h;
    };
    rows.forEach(put); y -= 8;
  }

  const L = body.split("\n");
  if (!/^\s*#/.test(body)) para(words(title, true), 17, 6);
  for (let i = 0; i < L.length; i++) {
    const l = L[i].trim(); let m: RegExpExecArray | null;
    if (/^\|.*\|/.test(l)) {
      const raw: string[] = []; while (i < L.length && /^\s*\|.*\|/.test(L[i])) raw.push(L[i++].trim()); i--;
      const sep = (r: string) => /^[\s|:-]+$/.test(r) && r.includes("-"), head = raw.length > 1 && sep(raw[1]);
      table(raw.filter((r) => !sep(r)).map((r, k) => ({ head: head && !k, cells: r.replace(/^\|/, "").replace(/\|\s*$/, "").split(/(?<!\\)\|/).map((c) => words(c.replace(/\\\|/g, "|").trim(), head && !k)) })));
    } else if (!l) y -= 4;
    else if (/^([-*_])\1{2,}$/.test(l)) { need(12); y -= 6; page.drawLine({ start: { x: M, y }, end: { x: W - M, y }, thickness: 0.6, color: line }); y -= 6; }
    else if ((m = /^(#{1,6})\s+(.*)$/.exec(l))) { const z = [17, 14, 12][Math.min(m[1].length, 3) - 1]; need(z * 4); para(words(m[2], true), z, 3); }
    else if ((m = /^[-*•]\s+(.*)$/.exec(l))) para(words(m[1]), 11.5, 1.5, 14, "•");
    else if ((m = /^(\d{1,3})[.)]\s+(.*)$/.exec(l))) para(words(m[2]), 11.5, 1.5, 20, m[1] + ".");
    else para(words(l), 11.5, 2);
  }
  const ps = doc.getPages();
  if (ps.length > 1) ps.forEach((p, i) => p.drawText(`${i + 1} / ${ps.length}`, { x: W / 2 - 10, y: 20, size: 9, font: R, color: ink }));
  return doc.save();
}
