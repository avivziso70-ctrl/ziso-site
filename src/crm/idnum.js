/* ת.ז. / ח.פ. / עוסק מורשה of a customer (Aviv 17.12.2026, with Eran: a tax invoice above ₪5,000 before VAT carries the
   customer's number, private customers too). One place for the rules, used by the order page, the customer card and the till.
   - kept only in crm_customers.vat_id, digits only, padded to 9 (the contract with the books thread's sumit-docs)
   - the check digit is the Israeli one (weights 1,2,1,2..., digits of each product summed); company numbers use it too
   - shown masked everywhere (last 4 digits). The full number is typed, saved and never drawn back on a screen, never logged,
     never put in a URL, a push, a WhatsApp text or the chat's context. */
(function () {
  function clean(s) {
    var d = String(s || '').replace(/\D/g, '');
    return d.length >= 5 && d.length <= 9 ? ('000000000' + d).slice(-9) : null;
  }
  function ok(s) {
    var d = clean(s); if (!d || /^0+$/.test(d)) return false;
    for (var i = 0, sum = 0; i < 9; i++) { var v = Number(d[i]) * (i % 2 + 1); sum += v > 9 ? v - 9 : v; }
    return sum % 10 === 0;
  }
  function mask(s) { s = String(s || '').replace(/\D/g, ''); return s ? '\u2066•••••' + s.slice(-4) + '\u2069' : ''; }  /* isolated, so it reads the same inside Hebrew text */
  /* above this total (including VAT) an invoice needs the number: 5,000 before VAT at 18% */
  function need(totalWithVat) { return Number(totalWithVat) / 1.18 > 5000; }
  window.zisoId = { clean: clean, ok: ok, mask: mask, need: need, BAD: 'המספר לא תקין. לבדוק שוב את הספרות (ת.ז. או ח.פ. של 9 ספרות).' };
})();
