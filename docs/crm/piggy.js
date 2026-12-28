/* The money pig: after money comes in (a payment saved, a link paid, a card charge approved) a piggy bank
   eats banknotes and fills up against the day's receipts target.
   window.zisoPiggy(src) plays it. src is optional: a number, {pct}, or a promise of one of them (also the
   {data:{pct}} shape supabase returns). With no src the pig asks the database itself (rpc crm_piggy, which
   gives every signed-in staff member one number: percent of today's target, never a sum of money).
   It never blocks anything: no pointer events, no focus change, hidden from screen readers, gone in about
   4 s. With "reduce motion" on (IS 5568 / WCAG 2.3.3) the pig sits still, already filled, with no movement. */
(function () {
  'use strict';
  var EAT = 1750, RISE = 900, HOLD = 1500, OUT = 320, FULL = EAT + RISE + HOLD + OUT, SHORT = 2400;
  var timers = [], raf = 0, styled = false, plays = 0;

  var CSS = '' +
    '.zpig{position:fixed;left:50%;bottom:calc(20px + env(safe-area-inset-bottom));width:200px;height:236px;margin-left:-100px;pointer-events:none;z-index:2147483000;direction:ltr;transform-origin:50% 100%}' +
    '@media (min-width:1000px){.zpig{transform:scale(1.45);bottom:28px}}' +
    '.zpig svg{position:absolute;overflow:visible}' +
    '.zpig .zpPig{left:10px;bottom:0;width:180px;height:180px}' +
    '.zpig .zpIt{position:absolute;left:75px;bottom:16px;width:50px;height:50px;opacity:0}.zpig .zpIt svg{position:static;width:100%;height:100%}' +
    '.zpig .zpSay{position:absolute;top:0;left:50%;white-space:nowrap;background:#fff;color:#7a2340;font:700 17px/1 "Assistant","Segoe UI",Arial,sans-serif;font-variant-numeric:tabular-nums;padding:8px 13px;border-radius:14px;border:2px solid #e07aa0;box-shadow:0 6px 16px -8px rgba(122,35,64,.45);direction:rtl;opacity:0;transform:translateX(-50%) scale(.6);transform-origin:50% 100%}' +
    '.zpig .zpSay.on{opacity:1;transform:translateX(-50%)}' +
    '.zpig .zpMouth,.zpig .zpBody{transform-box:fill-box;transform-origin:50% 50%}' +
    '.zpig .zpSpark{opacity:0;transform-box:fill-box;transform-origin:50% 50%}' +
    '@media (prefers-reduced-motion: no-preference){' +
      '.zpig .zpPig{animation:zpIn 420ms cubic-bezier(.3,1.4,.5,1) both}' +
      '.zpig.bye .zpPig{animation:zpOut ' + OUT + 'ms cubic-bezier(.5,0,.9,.4) both}' +
      '.zpig .zpBody{animation:zpPuff ' + EAT + 'ms ease-out both}' +
      '.zpig .zpMouth{animation:zpOpen 520ms ease-out both,zpBite 230ms linear 520ms 5,zpShut 240ms ease-out 1670ms both}' +
      '.zpig .zpIt{animation:zpFall 520ms cubic-bezier(.5,0,.9,.6) both}' +
      '.zpig .zpLv{transition:transform ' + RISE + 'ms cubic-bezier(.16,1,.3,1)}' +
      '.zpig .zpWv{animation:zpWave 1500ms linear infinite}' +
      '.zpig .zpSay{transition:opacity 180ms ease-out,transform 260ms cubic-bezier(.3,1.5,.5,1)}' +
      '.zpig.bye .zpSay{transition-duration:160ms;opacity:0}' +
      '.zpig.top .zpBody{animation:zpHop 620ms cubic-bezier(.3,1.3,.5,1) both}' +
      '.zpig.top .zpSpark{animation:zpSpark 900ms ease-out both}' +
    '}' +
    '@media (prefers-reduced-motion: reduce){.zpig .zpBody{transform:scale(1.06)}.zpig.top .zpSpark{opacity:1}}' +
    '@keyframes zpIn{0%{transform:translateY(60px) scale(.5);opacity:0}100%{transform:none;opacity:1}}' +
    '@keyframes zpOut{0%{transform:none;opacity:1}100%{transform:translateY(40px) scale(.7);opacity:0}}' +
    '@keyframes zpPuff{0%,40%{transform:none}46%{transform:scale(1.03)}59%{transform:scale(1.06)}72%{transform:scale(1.08)}85%{transform:scale(1.1)}96%{transform:scale(1.14,1.11)}100%{transform:scale(1.06)}}' +
    '@keyframes zpOpen{0%{transform:scaleY(.5)}100%{transform:scaleY(1.3)}}' +
    '@keyframes zpBite{0%,62%{transform:scaleY(1.3)}86%{transform:scaleY(.15)}100%{transform:scaleY(1.3)}}' +
    '@keyframes zpShut{0%{transform:scaleY(1.3)}45%{transform:scaleY(.15)}100%{transform:scaleY(.5)}}' +
    '@keyframes zpFall{0%{transform:translate(var(--dx),-190px) rotate(var(--r)) scale(1);opacity:0}10%{opacity:1}85%{opacity:1}100%{transform:translate(0,0) rotate(0) scale(.25);opacity:0}}' +
    '@keyframes zpWave{0%{transform:translateX(0)}100%{transform:translateX(-80px)}}' +
    '@keyframes zpHop{0%{transform:scale(1.06)}35%{transform:translateY(-16px) scale(1.04,1.1)}70%{transform:scale(1.12,1.02)}100%{transform:scale(1.06)}}' +
    '@keyframes zpSpark{0%{opacity:0;transform:scale(.2) rotate(-30deg)}35%{opacity:1;transform:scale(1.15) rotate(10deg)}100%{opacity:0;transform:scale(.7) rotate(40deg)}}';

  // Front-facing fat pink piggy bank. The gold inside (zpLv) is clipped to the body and rises with the day's money.
  var STAR = 'M0 -9 L2.4 -2.4 L9 0 L2.4 2.4 L0 9 L-2.4 2.4 L-9 0 L-2.4 -2.4 Z';
  var PIG = '<svg class="zpPig" viewBox="0 0 200 200" aria-hidden="true" focusable="false">' +
    '<defs><clipPath id="zpClip"><ellipse cx="100" cy="115" rx="82.5" ry="68.5"/></clipPath></defs>' +
    '<g class="zpBody">' +
    '<path d="M40 70 L52 26 L82 54 Z" fill="#f48fb1" stroke="#d96b93" stroke-width="3" stroke-linejoin="round"/>' +
    '<path d="M160 70 L148 26 L118 54 Z" fill="#f48fb1" stroke="#d96b93" stroke-width="3" stroke-linejoin="round"/>' +
    '<ellipse cx="62" cy="180" rx="18" ry="11" fill="#e98bb0"/><ellipse cx="138" cy="180" rx="18" ry="11" fill="#e98bb0"/>' +
    '<ellipse cx="100" cy="115" rx="84" ry="70" fill="#f9b4cd" stroke="#d96b93" stroke-width="3"/>' +
    '<g clip-path="url(#zpClip)"><g class="zpLv" style="transform:translateY(190px)">' +
      '<path class="zpWv" d="M-80 0 q20 -7 40 0 t40 0 t40 0 t40 0 t40 0 t40 0 t40 0 t40 0 t40 0 V160 H-80 Z" fill="#f2bd2e"/>' +
      '<path class="zpWv" d="M-80 5 q20 -7 40 0 t40 0 t40 0 t40 0 t40 0 t40 0 t40 0 t40 0 t40 0 V160 H-80 Z" fill="#f8d463"/>' +
    '</g></g>' +
    '<rect x="84" y="49" width="32" height="7" rx="3.5" fill="#b9456f"/>' +
    '<ellipse cx="52" cy="128" rx="13" ry="8" fill="#f27fa8" opacity=".7"/><ellipse cx="148" cy="128" rx="13" ry="8" fill="#f27fa8" opacity=".7"/>' +
    '<circle cx="70" cy="96" r="7" fill="#2b1a22"/><circle cx="130" cy="96" r="7" fill="#2b1a22"/>' +
    '<circle cx="72.5" cy="93.5" r="2.4" fill="#fff"/><circle cx="132.5" cy="93.5" r="2.4" fill="#fff"/>' +
    '<ellipse cx="100" cy="122" rx="27" ry="18" fill="#f48fb1" stroke="#d96b93" stroke-width="3"/>' +
    '<ellipse cx="91" cy="122" rx="4.5" ry="6.5" fill="#b9456f"/><ellipse cx="109" cy="122" rx="4.5" ry="6.5" fill="#b9456f"/>' +
    '<g class="zpMouth"><ellipse cx="100" cy="156" rx="17" ry="11" fill="#7a2340"/><ellipse cx="100" cy="161" rx="9" ry="4.5" fill="#f06292"/></g>' +
    '</g>' +
    '<g fill="#f6c945" stroke="#c99a1a" stroke-width="1.5" stroke-linejoin="round">' +
      '<path class="zpSpark" d="' + STAR + '" transform="translate(18 52)"/>' +
      '<path class="zpSpark" d="' + STAR + '" transform="translate(184 60) scale(.8)" style="animation-delay:120ms"/>' +
      '<path class="zpSpark" d="' + STAR + '" transform="translate(30 14) scale(.65)" style="animation-delay:220ms"/>' +
      '<path class="zpSpark" d="' + STAR + '" transform="translate(172 16) scale(.7)" style="animation-delay:300ms"/>' +
    '</g></svg>';

  // What the pig eats: shekel notes in their real colours, and one treat (a shawarma in laffa or a Romanian kebab).
  function bill(n, paper, ink, light) {
    return '<svg viewBox="0 0 60 60" aria-hidden="true" focusable="false"><rect x="3" y="15" width="54" height="30" rx="4" fill="' + paper + '" stroke="' + ink + '" stroke-width="2.5"/>' +
      '<circle cx="17" cy="30" r="7.5" fill="' + light + '"/><path d="M9 21 h5 M46 39 h5" stroke="' + ink + '" stroke-width="2" stroke-linecap="round"/>' +
      '<text x="38" y="35" text-anchor="middle" font-size="' + (n > 99 ? 14 : 16) + '" font-weight="700" fill="' + ink + '" font-family="Arial,sans-serif">' + n + '</text></svg>';
  }
  var B200 = bill(200, '#8fb8e8', '#2c5a96', '#cfe1f6'), B100 = bill(100, '#f3c27a', '#9a5a12', '#fae3bf'),
      B50 = bill(50, '#8fd19c', '#2f7a43', '#cfeed5'), B20 = bill(20, '#f0a0a0', '#a33a3a', '#f9d6d6');
  var SHAWARMA = '<svg viewBox="0 0 60 60" aria-hidden="true" focusable="false"><path d="M14 14 L46 14 L33 56 L27 56 Z" fill="#f2d39b" stroke="#c9a165" stroke-width="2.5" stroke-linejoin="round"/><path d="M18 24 L42 24 M21 34 L39 34 M24 44 L36 44" stroke="#c9a165" stroke-width="2"/><ellipse cx="30" cy="13" rx="17" ry="7" fill="#9c5a2e"/><circle cx="21" cy="9" r="3.2" fill="#e53935"/><circle cx="38" cy="10" r="3" fill="#43a047"/><circle cx="30" cy="7" r="2.6" fill="#7cb342"/></svg>';
  var KEBAB = '<svg viewBox="0 0 60 60" aria-hidden="true" focusable="false"><line x1="6" y1="54" x2="54" y2="6" stroke="#9e9e9e" stroke-width="3" stroke-linecap="round"/><g fill="#8d4a22" stroke="#5d2e12" stroke-width="2"><rect x="10" y="36" width="18" height="10" rx="5" transform="rotate(-45 19 41)"/><rect x="21" y="25" width="18" height="10" rx="5" transform="rotate(-45 30 30)"/><rect x="32" y="14" width="18" height="10" rx="5" transform="rotate(-45 41 19)"/></g><circle cx="47" cy="13" r="2" fill="#e53935"/></svg>';

  function style() {
    if (styled) return; styled = true;
    var s = document.createElement('style'); s.textContent = CSS; document.head.appendChild(s);
  }
  function later(fn, ms) { timers.push(setTimeout(fn, ms)); }
  function stop() {
    timers.forEach(clearTimeout); timers = []; cancelAnimationFrame(raf);
    var o = document.querySelector('.zpig'); if (o) o.remove();
  }

  // Where the pig stood last time today, so it shows up as full as it was and rises from there.
  function today() { try { return new Date().toLocaleDateString('en-CA', { timeZone: 'Asia/Jerusalem' }); } catch (_) { return new Date().toDateString(); } }
  function recall() { try { var j = JSON.parse(localStorage.getItem('zpig') || 'null'); return j && j.d === today() && j.p >= 0 ? Number(j.p) : null; } catch (_) { return null; } }
  function keep(p) { try { localStorage.setItem('zpig', JSON.stringify({ d: today(), p: p })); } catch (_) {} }

  // The body is an ellipse, so a level drawn by height would show 10% as a thin sliver. Fill by area instead:
  // find the height whose slice of the ellipse is pct of the whole, and return its y in the drawing (185 empty, 45 full).
  function levelY(pct) {
    var f = Math.max(0, Math.min(100, pct)) / 100, lo = 0, hi = 1, i, t, a;
    for (i = 0; i < 24; i++) {
      t = (lo + hi) / 2; a = 2 * Math.acos(1 - 2 * t);
      if ((a - Math.sin(a)) / (2 * Math.PI) < f) lo = t; else hi = t;
    }
    return 185 - 140 * ((lo + hi) / 2) - (f > 0 && f < 1 ? 3 : f >= 1 ? 12 : -8);
  }
  function pctOf(v) {
    if (v && typeof v === 'object' && v.data !== undefined) v = v.data;
    if (v && typeof v === 'object') v = v.pct;
    if (v === null || v === undefined || v === '') return null;   // no number today (Saturday, or the answer did not come)
    v = Number(v); return v >= 0 ? Math.round(v) : null;
  }
  function words(p) { return p >= 100 ? 'עברנו את היעד היומי!' : p + '% מהיעד היומי'; }

  window.zisoPiggy = function (src) {
    try {
      style(); stop();
      var calm = !!(window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches);
      var was = recall(), w = document.createElement('div'), n = plays++;
      w.className = 'zpig'; w.setAttribute('aria-hidden', 'true');
      var h = PIG + '<div class="zpSay"></div>';
      if (!calm) [B200, B100, n % 2 ? KEBAB : SHAWARMA, B50, B20].forEach(function (svg, i) {
        var dx = [-70, 60, -40, 70, -55][i], r = [-25, 20, -35, 30, -15][i];
        h += '<div class="zpIt" style="--dx:' + dx + 'px;--r:' + r + 'deg;animation-delay:' + (230 + i * 230) + 'ms">' + svg + '</div>';
      });
      w.innerHTML = h;
      var lv = w.querySelector('.zpLv'), say = w.querySelector('.zpSay'), ate = calm, got, done = false;
      function level(p) { lv.style.transform = 'translateY(' + levelY(p).toFixed(1) + 'px)'; }
      if (was !== null) level(was);
      document.body.appendChild(w);

      function bye(ms) { later(function () { w.classList.add('bye'); later(stop, calm ? 0 : OUT + 40); }, ms); }
      function plain() { if (done) return; done = true; say.textContent = 'יאמי!'; say.classList.add('on'); bye(calm ? 1400 : SHORT - EAT - OUT); }
      function show() {
        if (done || !ate || got === undefined) return;
        if (got === null) return plain();
        done = true;
        var from = was === null ? 0 : Math.min(was, got), t0 = 0;
        keep(got); level(got);
        if (got >= 100) w.classList.add('top');
        say.classList.add('on');
        if (calm || got <= from) { say.textContent = words(got); return bye(calm ? 2600 : RISE + HOLD); }
        (function count(t) {
          if (!t0) t0 = t; var k = Math.min(1, (t - t0) / RISE); k = 1 - Math.pow(1 - k, 4);
          var p = Math.round(from + (got - from) * k);
          say.textContent = p >= 100 && k < 1 ? '100% מהיעד היומי' : words(p);
          if (k < 1) raf = requestAnimationFrame(count);
        })(performance.now());
        raf = requestAnimationFrame(function () {}); bye(RISE + HOLD);
      }

      if (src === undefined && window.sb && typeof window.sb.rpc === 'function') src = window.sb.rpc('crm_piggy');
      if (src && typeof src.then === 'function') {
        src.then(function (v) { got = pctOf(v); show(); }, function () { got = null; show(); });
        later(function () { if (got === undefined) { got = null; show(); } }, EAT + 2500);   // a slow network never leaves the pig standing
      } else got = pctOf(src);
      if (calm) show(); else later(function () { ate = true; show(); }, EAT);
    } catch (_) { /* a treat, never a failure */ }
  };
})();
