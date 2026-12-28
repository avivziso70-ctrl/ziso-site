/* askdock.js: the chat on every screen (Aviv 30.11.2026: "i want it to be the main idea of the whole system - on chat").
   One small round button in the corner of every internal screen opens the same chat over the screen: full screen on a phone,
   a panel at the side on a wide screen, so the screen underneath stays in view. The chat itself is index.html in its
   embed mode (one code, one look, the same cards and animations, the same conversation of the signed-in person).
   - What is open: a screen sets window.crmCtx = { screen, label, deal_id, deal_no, tail9, cust_name, taking_id } for the
     item in front of the user; without it the screen's name is sent. "תבטל", "מה פתוח פה?" then act on that item.
   - Live: when a press in the chat went through, the screen underneath reloads its data (window.crmRefresh, set by the
     screen) and gets the 'crm:changed' event. What the screen changes is read fresh by the chat on the next question.
   A screen with a [data-ask-inline] box (the home screen) gets the chat inside that box instead.
   Loaded by nav.js. Not on index.html (the chat lives there), not inside the chat itself, not for the bookkeeper. */
(function () {
  'use strict';
  if (window.parent !== window || window.__askDock) return;
  window.__askDock = true;
  var file = (location.pathname.split('/').pop() || 'index.html');
  if (file === 'index.html' || file === '') return;
  var base = /\/dashboard\//.test(location.pathname) ? '../crm/' : '';
  var NAMES = { 'home.html': 'מסך הבית', 'order.html': 'הזמנות', 'kupa.html': 'קופה', 'receive.html': 'קליטת סחורה', 'delivery.html': 'הובלות והתקנות',
    'cheques.html': 'צ׳קים', 'cheque.html': 'צילום צ׳ק', 'paper.html': 'צ׳קים ואסמכתאות', 'books.html': 'הנהלת חשבונות', 'status.html': 'מה פתוח היום', 'returns.html': 'החזרות וזיכויים',
    'prices.html': 'מחירונים והזמנות מספקים', 'shop.html': 'ניהול החנות', 'perf.html': 'המספרים שלי', 'dashboard': 'לוח הבקרה' };

  var css = document.createElement('style');
  css.textContent =
    '.zd-b{position:fixed;z-index:2147482000;inset-inline-end:16px;bottom:max(16px,env(safe-area-inset-bottom));width:58px;height:58px;border-radius:999px;border:0;' +
      'background:#7a5c2c;color:#fff;display:grid;place-items:center;cursor:pointer;box-shadow:0 8px 24px rgba(40,30,10,.28);-webkit-tap-highlight-color:transparent}' +
    '.zd-b:hover{background:#6a4f25}.zd-b:focus-visible{outline:3px solid #23282c;outline-offset:3px}.zd-b svg{width:28px;height:28px;fill:none;stroke:currentColor;stroke-width:1.8;stroke-linecap:round;stroke-linejoin:round}' +
    '.zd-b[hidden]{display:none}' +
    '.zd-p{position:fixed;z-index:2147482500;inset:0;background:#eceff0;display:flex;flex-direction:column;box-shadow:0 0 0 rgba(0,0,0,0)}' +
    '.zd-p[hidden]{display:none}.zd-p iframe{flex:1;width:100%;border:0;background:#eceff0}[data-ask-inline] iframe{display:block;width:100%;height:100%;border:0;background:#eceff0}' +
    '.zd-load{position:absolute;inset:0;display:grid;place-items:center;color:#555b60;font:600 17px "Assistant","Segoe UI",Arial,sans-serif;pointer-events:none}' +
    '@media (min-width:900px){.zd-p{inset:0 auto 0 0;width:min(460px,42vw);border-inline-start:1px solid #c9cfd2;box-shadow:12px 0 40px rgba(0,0,0,.18)}' +
      'html[dir="rtl"] .zd-p,body[dir="rtl"] .zd-p{inset:0 auto 0 0}}' +
    '@media (prefers-reduced-motion:no-preference){@keyframes zdIn{from{opacity:0;transform:translateY(18px)}}@keyframes zdSide{from{opacity:0;transform:translateX(-26px)}}' +
      '.zd-p.in{animation:zdIn .26s cubic-bezier(.2,.7,.2,1) both}@media (min-width:900px){.zd-p.in{animation-name:zdSide}}' +
      '@keyframes zdPop{from{opacity:0;transform:scale(.6)}}.zd-b{animation:zdPop .35s .2s cubic-bezier(.2,.7,.2,1) both;transition:transform .12s ease}.zd-b:active{transform:scale(.94)}}';
  document.head.appendChild(css);

  var btn = document.createElement('button');
  btn.type = 'button'; btn.className = 'zd-b'; btn.setAttribute('aria-label', 'הצ׳אט עם קלוד: לשאול או לבקש על מה שעל המסך'); btn.title = 'הצ׳אט עם קלוד';
  btn.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 3.5l1.9 4.6 4.6 1.9-4.6 1.9L12 16.5l-1.9-4.6L5.5 10l4.6-1.9z"/><path d="M18.5 15.5l.8 1.9 1.9.8-1.9.8-.8 1.9-.8-1.9-1.9-.8 1.9-.8z"/></svg>';
  var panel = document.createElement('div');
  panel.className = 'zd-p'; panel.hidden = true; panel.setAttribute('role', 'dialog'); panel.setAttribute('aria-label', 'הצ׳אט עם קלוד');
  var frame = null, ready = false, opener = null, host = null;

  function ctx() {
    var c = {}, w = window.crmCtx;
    if (w && typeof w === 'object') Object.keys(w).forEach(function (k) { if (w[k] != null && w[k] !== '') c[k] = w[k]; });
    if (!c.screen) c.screen = NAMES[file] || (document.title || '').split(/[·|–-]/)[0].trim();
    if (!c.deal_id) { var d = /[?&]d=(\d+)/.exec(location.search); if (d && /^(order|delivery|returns|cheque)\.html$/.test(file)) c.deal_id = Number(d[1]); }
    return c;
  }
  function post(m) { if (frame && frame.contentWindow) try { frame.contentWindow.postMessage(m, location.origin); } catch (e) {} }
  function open() {
    if (host) { host.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); if (frame) { frame.focus(); post({ crm: 'ask-focus' }); } return; }
    opener = document.activeElement;
    if (!frame) {
      panel.innerHTML = '<div class="zd-load">פותח את הצ׳אט…</div>';
      frame = document.createElement('iframe');
      frame.title = 'הצ׳אט עם קלוד'; frame.setAttribute('allow', 'microphone; camera; clipboard-write; payment');
      frame.src = base + 'index.html?embed=1#ask';
      panel.appendChild(frame);
    } else if (ready) { post({ crm: 'ask-ctx', ctx: ctx() }); post({ crm: 'ask-sync' }); }
    panel.hidden = false; btn.hidden = true;
    panel.classList.remove('in'); void panel.offsetWidth; panel.classList.add('in');
    if (innerWidth < 900) document.documentElement.style.overflow = 'hidden';
    if (ready && frame) frame.focus();
  }
  function close() {
    if (host) return;
    panel.hidden = true; btn.hidden = false; document.documentElement.style.overflow = '';
    if (opener && opener.focus) opener.focus(); else btn.focus();
  }
  window.addEventListener('message', function (e) {
    if (e.origin !== location.origin || !frame || e.source !== frame.contentWindow || !e.data || typeof e.data !== 'object') return;
    var m = e.data;
    if (m.crm === 'ask-ready') { ready = true; var l = (host || panel).querySelector('.zd-load'); if (l) l.remove(); post({ crm: 'ask-ctx', ctx: host ? null : ctx() }); }
    else if (m.crm === 'ask-close') close();
    else if (m.crm === 'ask-act') { try { document.dispatchEvent(new Event('pointerdown')); } catch (x) {} }
    else if (m.crm === 'changed') {
      try { document.dispatchEvent(new CustomEvent('crm:changed', { detail: { kind: m.kind } })); } catch (x) {}
      if (typeof window.crmRefresh === 'function') try { window.crmRefresh(m.kind); } catch (x) {}
    }
  });
  document.addEventListener('keydown', function (e) { if (e.key === 'Escape' && !panel.hidden) close(); });
  btn.addEventListener('click', open);
  /* the home screen's big "ask Claude" box opens this same chat instead of leaving the screen */
  document.addEventListener('click', function (e) {
    var a = e.target.closest && e.target.closest('a[href$="index.html#ask"], [data-ask-open]');
    if (!a) return; e.preventDefault(); open();
  });
  window.zisoAsk = { open: open, close: close, ctx: function () { if (ready && !panel.hidden) post({ crm: 'ask-ctx', ctx: ctx() }); } };
  /* keep the button above a screen's own bottom bar (the order's totals, the till's pay bar) */
  function lift() {
    if (btn.hidden) return;
    var h = 0, H = innerHeight, els = document.querySelectorAll('body > *, body > * > *, body > * > * > *');
    for (var i = 0; i < els.length; i++) {
      var el = els[i]; if (el === btn || el === panel || el.offsetParent === null && getComputedStyle(el).position !== 'fixed') continue;
      var cs = getComputedStyle(el); if ((cs.position !== 'fixed' && cs.position !== 'sticky') || cs.display === 'none' || cs.visibility === 'hidden') continue;
      var r = el.getBoundingClientRect(); if (r.height > 0 && r.height < H * 0.4 && r.bottom >= H - 2 && r.top > H * 0.5) h = Math.max(h, H - r.top);
    }
    btn.style.bottom = h ? 'calc(' + Math.round(h + 12) + 'px + env(safe-area-inset-bottom))' : '';
  }
  /* a screen that IS the chat (the home screen) gives a place for it: the chat sits there, with no corner button */
  function mountInline(h) {
    host = h; host.innerHTML = '<div class="zd-load">פותח את הצ׳אט…</div>';
    frame = document.createElement('iframe');
    frame.title = 'הצ׳אט עם קלוד'; frame.setAttribute('allow', 'microphone; camera; clipboard-write; payment');
    frame.src = base + 'index.html?embed=1&inline=1#ask'; host.style.position = host.style.position || 'relative';
    host.appendChild(frame);
  }
  function mount() {
    var h = document.querySelector('[data-ask-inline]');
    if (h) { mountInline(h); return; }
    document.body.appendChild(panel); document.body.appendChild(btn); lift(); setInterval(lift, 1500); addEventListener('resize', lift);
  }
  if (document.body) mount(); else document.addEventListener('DOMContentLoaded', mount);
})();
