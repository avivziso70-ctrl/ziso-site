/* Who is signed in, read from the staff list. Shared by the staff screens (Aviv 22.12.2026: weak internet must not sign a person out).
   zisoStaff(sb, 'email,name,role').then(function (rows) { ... })
   - The promise answers only after the list was really read. Then a person who is not on it is not authorised.
   - While the read fails (no internet, server not answering) a card says so and the read is tried again by itself, and when
     the internet is back, and by the button. Nobody is signed out for it.
   - A session that ended meanwhile: the card goes away and the page shows its own sign-in form. */
(function () {
  'use strict';
  var box = null, WAIT = [2000, 4000, 8000, 15000];
  function card(retry) {
    if (!box) {
      box = document.createElement('div');
      box.id = 'zisoNoNet'; box.setAttribute('role', 'alert'); box.dir = 'rtl';
      box.innerHTML = '<style>#zisoNoNet{position:fixed;inset:0;z-index:9999;display:grid;place-items:center;padding:20px;background:var(--bg,#f6f4ef);color:var(--ink,#1e1b17);font-family:inherit;text-align:center}' +
        '#zisoNoNet h2{font-size:22px;margin:0 0 8px}#zisoNoNet p{font-size:17px;line-height:1.5;margin:0 0 18px}#zisoNoNet button{font:inherit;font-size:17px;font-weight:700;min-height:48px;padding:0 24px;border:0;border-radius:10px;background:var(--ink,#1e1b17);color:var(--bg,#fff);cursor:pointer}' +
        '#zisoNoNet button:focus-visible{outline:3px solid var(--brass,#8a6a35);outline-offset:3px}</style>' +
        '<div><h2>אין חיבור למערכת</h2><p>לא יצאת מהחשבון. מנסים שוב לבד,<br>והמסך ייפתח כשהחיבור יחזור.</p><button type="button">לנסות עכשיו</button></div>';
    }
    box.querySelector('button').onclick = retry;
    if (!box.parentNode) document.body.appendChild(box);
  }
  function hide() { if (box && box.parentNode) box.parentNode.removeChild(box); }
  window.zisoStaff = function (sb, cols) {
    return new Promise(function (done) {
      var n = 0, timer = null, busy = false;
      function again() { clearTimeout(timer); go(); }
      function end() { clearTimeout(timer); removeEventListener('online', again); hide(); }
      function fail() {
        busy = false;
        sb.auth.getSession().then(function (s) { return !!(s && s.data && s.data.session) || !!(s && s.error); }, function () { return true; }).then(function (signed) {
          if (!signed) { end(); return; }
          card(again); timer = setTimeout(go, WAIT[Math.min(n++, WAIT.length - 1)]);
        });
      }
      function go() {
        if (busy) return; busy = true;
        Promise.resolve(sb.from('crm_staff').select(cols)).then(function (r) {
          if (!r || r.error || !r.data) { fail(); return; }
          end(); done(r.data);
        }, fail);
      }
      addEventListener('online', again);
      go();
    });
  };
})();
