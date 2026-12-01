/* Sign-in with a fingerprint or a face (Aviv 1.12.2026: "שיהיה אפשר עם טביעת אצבע או זיהוי פנים").
   Supabase Auth passkeys (WebAuthn). The fingerprint or the face never leaves the device and nothing biometric is stored with us:
   the device keeps a private key behind its own lock and the server keeps only the public key.
   Loaded by nav.js on every internal page; no page is edited.
   - Signed in with a password on a phone or a laptop that has a fingerprint or face lock: one small card offers to turn it on.
   - Next time on that device the sign-in screen shows one big button, and the password stays one tap away.
   The shared station PC never gets the offer. Until LIVE is true the offer shows only after opening a page with ?passkey=1
   (so the owner tries it first); ?passkey=0 turns it off on this device. */
(function () {
  'use strict';
  var LIVE = false;
  var SB_URL = 'https://ppnjosyraosrdephsksu.supabase.co';
  var SB_KEY = 'sb_publishable_yjpTHQkvH5-l4v-HCcEj4w_ofAYpQmV';
  var TOKEN = 'sb-ppnjosyraosrdephsksu-auth-token';
  var LIB = 'lib/supabase-2.120.0.js';
  var OFFER_ON = { 'home.html': 1, 'books.html': 1 };
  var SNOOZE_DAYS = 30;

  if (!window.PublicKeyCredential || !navigator.credentials || !window.fetch) return;
  if (/\/dashboard\//.test(location.pathname)) return;

  function get(k) { try { return localStorage.getItem(k); } catch (e) { return null; } }
  function set(k, v) { try { if (v === null) localStorage.removeItem(k); else localStorage.setItem(k, v); } catch (e) {} }

  var q = /[?&]passkey=([01])\b/.exec(location.search);
  if (q && q[1] === '1') { set('zisoPasskeyTry', '1'); set('zisoPasskeySnooze', null); }
  if (q && q[1] === '0') { set('zisoPasskeyTry', null); set('zisoPasskey', null); set('zisoPasskeySnooze', null); }

  var file = location.pathname.split('/').pop() || 'index.html';
  var known = get('zisoPasskey') === '1';
  var allowed = LIVE || get('zisoPasskeyTry') === '1';
  var station = get('zisoStation') === '1';

  /* our own client, apart from the page's: the page keeps the library version it was built with */
  var clientP = null;
  function client() {
    if (clientP) return clientP;
    clientP = fetch(LIB).then(function (r) {
      if (!r.ok) throw new Error('lib ' + r.status);
      return r.text();
    }).then(function (src) {
      var lib = new Function(src + '\n;return supabase;')();
      return lib.createClient(SB_URL, SB_KEY, {
        auth: { persistSession: true, autoRefreshToken: false, detectSessionInUrl: false, experimental: { passkey: true } }
      });
    });
    clientP.catch(function () { clientP = null; });
    return clientP;
  }

  function kind(err) {
    var c = String((err && (err.code || err.name)) || ''), m = String((err && err.message) || '');
    if (c === 'passkey_disabled') return 'off';
    if (c === 'webauthn_credential_not_found') return 'unknown';
    if (c === 'webauthn_credential_exists' || c === 'ERROR_AUTHENTICATOR_PREVIOUSLY_REGISTERED' || err && err.name === 'InvalidStateError') return 'exists';
    if (c === 'session_not_found' || err && err.name === 'AuthSessionMissingError') return 'nosession';
    if (c === 'ERROR_CEREMONY_ABORTED' || err && (err.name === 'NotAllowedError' || err.name === 'AbortError') || /not allowed|timed out|abort/i.test(m)) return 'cancel';
    return 'other';
  }

  var ICON = '<svg class="zpk-ic" viewBox="0 0 24 24" width="26" height="26" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" aria-hidden="true">'
    + '<path d="M6.2 6.6A8.6 8.6 0 0 1 12 4.4c2.3 0 4.3.8 5.8 2.2"/>'
    + '<path d="M4.4 15.2c-.3-1-.4-2-.4-3 0-1.3.3-2.5.8-3.6"/>'
    + '<path d="M19.2 8.8c.5 1 .8 2.2.8 3.4 0 1.7-.1 3.3-.4 4.8"/>'
    + '<path d="M7.3 18.9c-.5-2-.8-4.2-.8-6.5a5.5 5.5 0 0 1 11 0c0 2.5-.2 4.7-.7 6.7"/>'
    + '<path d="M10.3 20.4c-.7-2.5-1.1-5.2-1.1-8a2.8 2.8 0 0 1 5.6 0c0 3-.3 5.7-.9 8.1"/>'
    + '<path d="M12 12.3c0 2.2.1 4.2.4 6"/>'
    + '</svg>';
  var SPIN = '<span class="zpk-spin" aria-hidden="true"></span>';

  var css = ''
    + '.zpk{display:grid;gap:10px;margin:0}'
    + '.zpk-go{display:flex!important;width:100%;min-height:60px;align-items:center;justify-content:center;gap:10px;font-size:18px;cursor:pointer;margin:0;transition:transform .12s ease,opacity .16s ease}'
    + '.zpk-go:active{transform:scale(.985)}'
    + '.zpk-go[disabled]{opacity:.7;cursor:default}'
    + '.zpk-go:focus-visible,.zpk-alt:focus-visible,.zpk-card button:focus-visible{outline:2px solid var(--ink,#1b1d1f);outline-offset:3px}'
    + '.zpk-ic{flex:none}'
    + '.zpk-msg{min-height:1.4em;font-size:15px;line-height:1.4;color:var(--red,#a83422);text-align:center}'
    + '.zpk-msg:empty{display:none}'
    + '.zpk-alt{justify-self:center;min-height:44px;padding:0 14px;border:0;background:none;font:inherit;font-size:16px;font-weight:600;color:var(--mute,#555b60);text-decoration:underline;text-underline-offset:4px;cursor:pointer;border-radius:10px}'
    + '.zpk-alt:hover{color:var(--ink,#1b1d1f)}'
    + 'form.zpk-on>label,form.zpk-on>input,form.zpk-on>button[type=submit]{display:none!important}'
    + 'form:not(.zpk-on) .zpk-alt{display:none}'
    + 'form:not(.zpk-on) .zpk-go{background:transparent!important;color:var(--ink,#1b1d1f)!important;border:1.5px solid var(--deep,var(--brass,#7a5c2c))!important;min-height:52px;font-size:16px}'
    + 'form:not(.zpk-on) .zpk{padding-bottom:6px}'
    + '.zpk-spin{width:20px;height:20px;border-radius:50%;border:2.5px solid currentColor;border-inline-start-color:transparent;animation:zpk-turn .7s linear infinite;flex:none}'
    + '@keyframes zpk-turn{to{transform:rotate(360deg)}}'
    + '.zpk-card{position:fixed;z-index:2147481000;bottom:calc(16px + env(safe-area-inset-bottom,0px));inset-inline-start:16px;inset-inline-end:86px;max-width:400px;'
    + 'background:var(--surface,var(--tile,#fff));color:var(--ink,#1b1d1f);border:1px solid var(--line,var(--grout,#d3d8da));border-radius:16px;padding:16px;'
    + 'box-shadow:0 10px 30px rgba(15,17,19,.18);font-family:var(--body,"Assistant","Segoe UI",Arial,sans-serif);direction:rtl;text-align:start;'
    + 'display:grid;gap:10px;animation:zpk-up .28s cubic-bezier(.2,.8,.2,1) both}'
    + '.zpk-card.zpk-bye{animation:zpk-down .2s ease both}'
    + '.zpk-card.zpk-flow{position:static;max-width:560px;margin:0 0 20px;box-shadow:0 2px 10px rgba(15,17,19,.07)}'
    + '.zpk-head{display:flex;align-items:center;gap:10px}'
    + '.zpk-head .zpk-ic{color:var(--deep,var(--brass,#7a5c2c))}'
    + '.zpk-card h2{margin:0;font-family:inherit;font-size:18px;font-weight:700;line-height:1.3}'
    + '.zpk-card p{margin:0;font-size:16px;line-height:1.45}'
    + '.zpk-card .zpk-fine{font-size:14px;color:var(--mute,#555b60)}'
    + '.zpk-row{display:flex;gap:8px;align-items:center;margin-top:2px}'
    + '.zpk-yes{flex:1;min-height:50px;border:0;border-radius:999px;background:var(--brass,#7a5c2c);color:var(--brass-ink,#fff);font:inherit;font-size:17px;font-weight:700;cursor:pointer;'
    + 'display:flex;align-items:center;justify-content:center;gap:8px;transition:transform .12s ease,opacity .16s ease}'
    + '.zpk-yes:active{transform:scale(.985)}.zpk-yes[disabled]{opacity:.7;cursor:default}'
    + '.zpk-no{min-height:50px;padding:0 14px;border:0;background:none;font:inherit;font-size:16px;font-weight:600;color:var(--mute,#555b60);cursor:pointer;border-radius:999px}'
    + '.zpk-no:hover{color:var(--ink,#1b1d1f)}'
    + '.zpk-card .zpk-msg{text-align:start}'
    + '.zpk-done{display:flex;align-items:center;gap:10px;font-size:17px;font-weight:600}'
    + '.zpk-done svg{color:var(--green,#2a7048);flex:none}'
    + '@keyframes zpk-up{from{opacity:0;transform:translateY(14px)}to{opacity:1;transform:none}}'
    + '@keyframes zpk-down{to{opacity:0;transform:translateY(10px)}}'
    + '@media (prefers-reduced-motion:reduce){.zpk-card,.zpk-card.zpk-bye{animation-duration:.01s}.zpk-go,.zpk-yes{transition:none}.zpk-spin{animation-duration:1.6s}}'
    + '@media print{.zpk,.zpk-card{display:none!important}}';
  var st = document.createElement('style'); st.textContent = css; document.head.appendChild(st);

  var box = document.getElementById('login');
  function loginShown() { return !!box && box.getClientRects().length > 0; }
  function signedIn() {
    try { var t = JSON.parse(get(TOKEN) || 'null'); return !!(t && t.access_token && t.user); } catch (e) { return false; }
  }

  /* ---- the sign-in screen: one big button when this device was set up ---- */
  function dressLogin() {
    if (!box || !known) return;
    var form = box.tagName === 'FORM' ? box : box.querySelector('form');
    if (!form || form.querySelector('.zpk')) return;
    var submit = form.querySelector('button[type=submit]');
    var wrap = document.createElement('div'); wrap.className = 'zpk';
    var go = document.createElement('button'); go.type = 'button';
    go.className = ((submit && submit.className) || '') + ' zpk-go';
    var LABEL = ICON + '<span>כניסה עם אצבע או פנים</span>';
    go.innerHTML = LABEL;
    var msg = document.createElement('div'); msg.className = 'zpk-msg'; msg.setAttribute('role', 'alert');
    var alt = document.createElement('button'); alt.type = 'button'; alt.className = 'zpk-alt'; alt.textContent = 'כניסה עם סיסמה';
    wrap.appendChild(go); wrap.appendChild(msg); wrap.appendChild(alt);
    var first = form.querySelector('label');
    if (first && first.parentNode === form) form.insertBefore(wrap, first); else form.insertBefore(wrap, form.firstChild);
    form.classList.add('zpk-on');

    function password(focus) {
      form.classList.remove('zpk-on');
      var em = form.querySelector('input[type=email]');
      if (focus && em) { try { em.focus(); } catch (e) {} }
    }
    alt.addEventListener('click', function () { msg.textContent = ''; password(true); });

    var busy = false;
    go.addEventListener('click', function () {
      if (busy) return;
      busy = true; go.disabled = true; go.setAttribute('aria-busy', 'true'); go.innerHTML = SPIN + '<span>רגע…</span>'; msg.textContent = '';
      function back(text, showPassword) {
        busy = false; go.disabled = false; go.removeAttribute('aria-busy'); go.innerHTML = LABEL; msg.textContent = text || '';
        if (showPassword) password(false);
      }
      client().then(function (c) { return c.auth.signInWithPasskey(); }).then(function (r) {
        if (r && r.data && r.data.session) { location.reload(); return; }
        var k = kind(r && r.error);
        if (k === 'cancel') back('לא זוהה. אפשר לנסות שוב או להיכנס עם סיסמה.');
        else if (k === 'off') back('הכניסה המהירה לא פועלת כרגע. נכנסים עם סיסמה.', true);
        else if (k === 'unknown') { set('zisoPasskey', null); back('המכשיר הזה לא מוכר. נכנסים פעם אחת עם סיסמה ומפעילים מחדש.', true); }
        else back('לא הצלחנו להתחבר. אפשר לנסות שוב או להיכנס עם סיסמה.', true);
      }).catch(function () { back('לא הצלחנו להתחבר. אפשר לנסות שוב או להיכנס עם סיסמה.', true); });
    });

    if (loginShown()) client().catch(function () {}); /* ready before the tap, so the device prompt opens at once */
  }

  /* ---- after a password sign-in: one small card that offers to turn it on ---- */
  var card = null, offered = false;
  function closeCard() {
    if (!card) return;
    var c = card; card = null; c.classList.add('zpk-bye');
    setTimeout(function () { if (c.parentNode) c.parentNode.removeChild(c); }, 220);
  }
  function offer() {
    if (offered || card || known || station || !allowed || !OFFER_ON[file]) return;
    if (!signedIn() || loginShown()) return;
    var until = +get('zisoPasskeySnooze') || 0;
    if (until > Date.now()) return;
    offered = true;
    var ask = PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable;
    if (!ask) return;
    ask.call(PublicKeyCredential).then(function (ok) {
      if (!ok || card || !signedIn() || loginShown()) { offered = false; return; }
      client().catch(function () {});
      card = document.createElement('section'); card.className = 'zpk-card'; card.setAttribute('aria-labelledby', 'zpkH');
      card.innerHTML = '<div class="zpk-head">' + ICON + '<h2 id="zpkH">כניסה מהירה במכשיר הזה</h2></div>'
        + '<p>מהפעם הבאה נכנסים עם טביעת אצבע או זיהוי פנים, בלי סיסמה.</p>'
        + '<p class="zpk-fine">הטביעה והפנים נשארות במכשיר בלבד.</p>'
        + '<div class="zpk-msg" role="alert"></div>'
        + '<div class="zpk-row"><button type="button" class="zpk-yes">להפעיל</button><button type="button" class="zpk-no">לא עכשיו</button></div>';
      /* on the home screen the card sits in the page, above the chat, so it never covers the typing box */
      var app = file === 'home.html' ? document.getElementById('app') : null;
      if (app) { card.classList.add('zpk-flow'); app.insertBefore(card, app.firstChild); } else document.body.appendChild(card);
      var yes = card.querySelector('.zpk-yes'), no = card.querySelector('.zpk-no'), msg = card.querySelector('.zpk-msg'), me = card;
      no.addEventListener('click', function () { set('zisoPasskeySnooze', String(Date.now() + SNOOZE_DAYS * 864e5)); closeCard(); });
      var busy = false;
      yes.addEventListener('click', function () {
        if (busy) return;
        busy = true; yes.disabled = true; yes.setAttribute('aria-busy', 'true'); yes.innerHTML = SPIN + '<span>רגע…</span>'; msg.textContent = '';
        function back(text) { busy = false; yes.disabled = false; yes.removeAttribute('aria-busy'); yes.textContent = 'לנסות שוב'; msg.textContent = text; }
        function done() {
          set('zisoPasskey', '1'); known = true;
          me.innerHTML = '<div class="zpk-done" role="status"><svg viewBox="0 0 24 24" width="26" height="26" fill="none" stroke="currentColor" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg><span>הופעל. מהפעם הבאה נכנסים עם אצבע או פנים.</span></div>';
          setTimeout(function () { if (card === me) closeCard(); }, 4200);
        }
        client().then(function (c) { return c.auth.registerPasskey(); }).then(function (r) {
          if (r && r.data && !r.error) { done(); return; }
          var k = kind(r && r.error);
          if (k === 'exists') done();
          else if (k === 'cancel') back('לא הופעל. אפשר לנסות שוב.');
          else if (k === 'off') { set('zisoPasskeySnooze', String(Date.now() + 864e5)); back('הכניסה המהירה עוד לא פועלת. ננסה שוב מחר.'); yes.style.display = 'none'; no.textContent = 'סגירה'; }
          else if (k === 'nosession') closeCard();
          else back('לא הצלחנו להפעיל. אפשר לנסות שוב.');
        }).catch(function () { back('לא הצלחנו להפעיל. אפשר לנסות שוב.'); });
      });
    }).catch(function () { offered = false; });
  }

  function start() {
    box = document.getElementById('login');
    dressLogin();
    setTimeout(offer, 1500);
    if (box && window.MutationObserver) {
      var t = 0;
      new MutationObserver(function () {
        clearTimeout(t);
        t = setTimeout(function () { if (loginShown()) closeCard(); else offer(); }, 900);
      }).observe(box, { attributes: true, attributeFilter: ['class', 'style', 'hidden'] });
    }
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();
