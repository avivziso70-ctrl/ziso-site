/* What still has to be ordered from suppliers (Aviv 10.12.2026: inventory and purchasing at world level; every customer order
   opens a supplier order). Shared by tobuy.html (the screen) and home.html (the count in "מחכה לך עכשיו").
   A line waits when it belongs to an open customer order, is not marked in stock, still has a balance, has no supplier order
   (po_no) and was not marked as ordered on this screen (sup_order). Lines whose stock covers the balance are set aside.
   Reads only; the screen writes sup_order on the customer order line (the Priority sync keeps extra keys on a line). */
(function () {
  'use strict';
  function num(v) { var n = Number(v); return v !== null && v !== '' && isFinite(n) ? n : null; }
  function uniq(a) { var s = {}; return a.filter(function (x) { if (!x || s[x]) return false; s[x] = 1; return true; }); }
  function soft(p) { return Promise.resolve(p).then(function (r) { return r && !r.error ? r.data || [] : []; }, function () { return []; }); }
  function mobile(k) { k = String(k || '').replace(/\D/g, '').replace(/^972/, '').replace(/^0/, ''); return k.length === 9 && k.charAt(0) === '5' ? k : null; }
  window.zisoToBuy = function (sb) {
    return sb.from('crm_deals').select('id,deal_no,customer_name,lines,created_at').eq('status', 'open').order('created_at').limit(300).then(function (r) {
      if (r.error) throw r.error;
      var need = [];
      (r.data || []).forEach(function (d) {
        (d.lines || []).forEach(function (l) {
          if (!l || l.po_no || l.po_id || l.sup_order || l.stock || l.delivered_at) return;
          var q = num(l.bal) != null ? num(l.bal) : num(l.qty);
          if (!(q > 0)) return;
          var code = String(l.item || l.sku || '').trim();
          if (!code && !l.desc) return;
          need.push({ deal: d, l: l, code: code, qty: q, since: l.so_date || d.created_at });
        });
      });
      var codes = uniq(need.map(function (x) { return x.code; }));
      return Promise.all([
        codes.length ? soft(sb.rpc('crm_stock_for', { p_codes: codes })) : [],
        codes.length ? soft(sb.from('crm_items').select('code,supplier_id').in('code', codes).not('supplier_id', 'is', null)) : []
      ]).then(function (x) {
        var stock = {}, sup = {};
        x[0].forEach(function (s) { stock[s.code] = Number(s.available); });
        x[1].forEach(function (i) { if (!sup[i.code]) sup[i.code] = i.supplier_id; });
        /* stock covers a line only when it covers every open balance of that code together */
        var wait = [], have = [], want = {};
        need.forEach(function (n) { if (n.code) want[n.code] = (want[n.code] || 0) + n.qty; });
        need.forEach(function (n) {
          n.sid = n.l.supplier_id || sup[n.code] || null;
          if (n.code && stock[n.code] != null && stock[n.code] >= want[n.code]) { n.stock = stock[n.code]; have.push(n); } else wait.push(n);
        });
        var sids = uniq(wait.map(function (n) { return n.sid; }));
        return Promise.all([
          sids.length ? soft(sb.from('sp_suppliers').select('id,name,order_wa_phone,order_contact').in('id', sids)) : [],
          sids.length ? soft(sb.from('sp_supplier_phones').select('phone_key,supplier_id,source').in('supplier_id', sids)) : []
        ]).then(function (y) {
          var sups = {}, phone = {};
          y[0].forEach(function (s) { sups[s.id] = s; });
          y[1].forEach(function (p) { var m = mobile(p.phone_key); if (m && !/לא של הספק/.test(p.source || '') && !phone[p.supplier_id]) phone[p.supplier_id] = m; });
          var by = {};
          wait.forEach(function (n) {
            var k = n.sid || '?';
            if (!by[k]) {
              var s = sups[n.sid] || {}, wa = mobile(s.order_wa_phone) || phone[n.sid] || null;
              by[k] = { sid: n.sid, name: n.sid ? s.name || 'ספק' : 'ספק לא ידוע', contact: s.order_contact || '', wa: wa, lines: [], oldest: n.since };
            }
            by[k].lines.push(n);
            if (n.since && (!by[k].oldest || n.since < by[k].oldest)) by[k].oldest = n.since;
          });
          var groups = Object.keys(by).map(function (k) { return by[k]; }).sort(function (a, b) {
            if (!a.sid !== !b.sid) return a.sid ? -1 : 1;
            return String(a.oldest || '') < String(b.oldest || '') ? -1 : 1;
          });
          return { groups: groups, lines: wait.length, have: have };
        });
      });
    });
  };
})();
