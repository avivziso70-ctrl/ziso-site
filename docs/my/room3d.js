/* ZisoRoom3D: a live 3D bathroom built from the products of one order.
   Each order line is read by its words (category, size, colour, finish) and becomes a piece of the room.
   A product already with us or delivered is solid; one still on its way is a glass ghost with a gold edge.
   update(lines) is called on every refresh, so the room fills in as goods arrive.
   Needs THREE (r128) and THREE.OrbitControls on window. No data leaves the page. */
(function () {
'use strict';
var CATS = [
  ['cabinets', /ארון|ארונות|מזנון|קונסול/],
  ['showers', /מקלחון|דלת מקלחת|ויטרינ|קיר זכוכית|מחיצת/],
  ['mirrors', /מראה|מראות/],
  ['toilet', /אסל|מיכל הדחה/],
  ['sink', /כיור/],
  ['tub', /אמבט|ג'?קוזי/],
  ['faucets', /ברז|סוללה|מערבל|ראש מקלחת|מוט מקלחת|מזלף/],
  ['tiles', /אריח|ריצוף|חיפוי|פורצלן|גרניט|פסיפס|פרקט|שיש|\d{2,3}\s*[\/x*×]\s*\d{2,3}/i],
  ['acc', /מתקן|מחזיק|מתלה|סבון|נייר|מגבת|מדף|אביזר|תעלה/]];
function classify(t) {
  t = String(t || ''); var best = null, at = 1e9;
  CATS.forEach(function (c) { var m = t.search(c[1]); if (m > -1 && m < at) { at = m; best = c[0]; } });
  return best;
}
var RANK = { chosen: 0, ordered: 1, confirmed: 2, partial: 2.5, ready: 3, delivered: 4 };
function here(l) { return (RANK[l.stage] || 0) >= 3; }

/* ---------- reading a product's words ---------- */
function look(t) {
  t = String(t || '');
  var c = /שחור/.test(t) ? 'black' : /אנטרציט|אפור כהה|גרפיט/.test(t) ? 'dark' : /אפור/.test(t) ? 'grey' : /אגוז/.test(t) ? 'walnut' : /אלון|עץ|פרקט/.test(t) ? 'oak'
    : /שיש|קלקט|קרר|מרבל/.test(t) ? 'marble' : /בז'|שמנת|קרם|חול/.test(t) ? 'beige' : /זהב|ברונזה|ברס|נחושת/.test(t) ? 'gold' : /ניקל|נירוסטה|מוברש/.test(t) ? 'nickel' : /לבן/.test(t) ? 'white' : '';
  return { c: c, matte: /מט|מאט/.test(t), gloss: /מבריק|פוליש/.test(t) };
}
function tileSize(t) { var m = String(t || '').match(/(\d{2,3})\s*[\/x*×]\s*(\d{2,3})/); return m ? [Number(m[1]) / 100, Number(m[2]) / 100] : [0.6, 0.6]; }
function widthOf(t, d) { var m = String(t || '').match(/(\d{2,3})\s*(ס"?מ|cm)/i) || String(t || '').match(/\b(\d{2,3})\b/); var w = m ? Number(m[1]) / 100 : d; return w >= 0.4 && w <= 1.8 ? w : d; }
var HEX = { black: '#1e1f21', dark: '#55585b', grey: '#85837e', walnut: '#6b4a32', oak: '#b08a5e', marble: '#e9e7e2', beige: '#d6c9b1', gold: '#b8955a', nickel: '#b9bcbf', white: '#efede8' };

/* ---------- textures drawn on a canvas, no pictures needed ---------- */
function rnd(seed) { var s = seed || 7; return function () { s = (s * 16807) % 2147483647; return (s - 1) / 2147483646; }; }
function canvasTex(T, w, h, paint) { var cv = document.createElement('canvas'); cv.width = w; cv.height = h; paint(cv.getContext('2d'), w, h); var tx = new T.CanvasTexture(cv); tx.encoding = T.sRGBEncoding; tx.anisotropy = 4; return tx; }
function tileTex(T, lk, tw, th) {
  var r = rnd(11), base = HEX[lk.c] || '#c9c6bf', W = 512, H = Math.round(512 * th / tw);
  if (H > 1024) H = 1024; if (H < 256) H = 256;
  var tx = canvasTex(T, W, H, function (g) {
    g.fillStyle = base; g.fillRect(0, 0, W, H);
    for (var i = 0; i < 2600; i++) { g.fillStyle = 'rgba(' + (r() > .5 ? '255,255,255' : '0,0,0') + ',' + (r() * .05) + ')'; g.fillRect(r() * W, r() * H, 2 + r() * 5, 2 + r() * 5); }
    if (lk.c === 'marble') { g.strokeStyle = 'rgba(120,118,112,.35)'; g.lineWidth = 1.4; for (var v = 0; v < 6; v++) { g.beginPath(); var x = r() * W, y = 0; g.moveTo(x, y); while (y < H) { x += (r() - .5) * 40; y += 20 + r() * 30; g.lineTo(x, y); } g.stroke(); } }
    if (lk.c === 'oak' || lk.c === 'walnut') { g.strokeStyle = 'rgba(40,25,10,.18)'; for (var k = 0; k < 40; k++) { g.beginPath(); var yy = r() * H; g.moveTo(0, yy); g.bezierCurveTo(W / 3, yy + (r() - .5) * 20, 2 * W / 3, yy + (r() - .5) * 20, W, yy + (r() - .5) * 10); g.stroke(); } }
    g.fillStyle = lk.c === 'black' || lk.c === 'dark' ? 'rgba(20,20,20,.9)' : 'rgba(180,176,168,.95)';
    g.fillRect(0, 0, W, 3); g.fillRect(0, 0, 3, H);
  });
  tx.wrapS = tx.wrapT = T.RepeatWrapping; return tx;
}
function woodTex(T, hex) {
  var r = rnd(5); return canvasTex(T, 512, 256, function (g, W, H) {
    g.fillStyle = hex; g.fillRect(0, 0, W, H);
    for (var k = 0; k < 70; k++) { g.strokeStyle = 'rgba(30,18,8,' + (.05 + r() * .12) + ')'; g.lineWidth = .6 + r() * 1.6; g.beginPath(); var y = r() * H; g.moveTo(0, y); g.bezierCurveTo(W / 3, y + (r() - .5) * 14, 2 * W / 3, y + (r() - .5) * 14, W, y + (r() - .5) * 8); g.stroke(); }
  });
}
function mirrorTex(T) {
  return canvasTex(T, 256, 256, function (g, W, H) {
    var gr = g.createLinearGradient(0, 0, W, H); gr.addColorStop(0, '#dfe6e8'); gr.addColorStop(.45, '#aab6ba'); gr.addColorStop(.55, '#c9d3d6'); gr.addColorStop(1, '#8e9a9e');
    g.fillStyle = gr; g.fillRect(0, 0, W, H);
  });
}

/* ---------- the room ---------- */
var RW = 2.6, RD = 2.2, RH = 2.5, X0 = -RW / 2, Z0 = -RD / 2;

function mount(el, lines, opt) {
  var T = window.THREE; opt = opt || {};
  if (!T || !T.OrbitControls) { el.textContent = ''; return null; }
  var reduce = window.matchMedia && matchMedia('(prefers-reduced-motion: reduce)').matches;
  var renderer;
  try { renderer = new T.WebGLRenderer({ antialias: true, alpha: true, powerPreference: 'low-power' }); } catch (e) { return null; }
  renderer.setPixelRatio(Math.min(window.devicePixelRatio || 1, 2));
  renderer.outputEncoding = T.sRGBEncoding; renderer.toneMapping = T.ACESFilmicToneMapping; renderer.toneMappingExposure = 0.92;
  renderer.shadowMap.enabled = true; renderer.shadowMap.type = T.PCFSoftShadowMap;
  el.appendChild(renderer.domElement);
  var scene = new T.Scene(), cam = new T.PerspectiveCamera(42, 1, 0.05, 50);
  var target = new T.Vector3(-0.05, 0.95, -0.25), home = { az: 0.72, pol: 1.13, r: 4.3 };
  var ctl = new T.OrbitControls(cam, renderer.domElement);
  ctl.target.copy(target); ctl.enableDamping = true; ctl.dampingFactor = 0.08; ctl.enablePan = false;
  ctl.minDistance = 2.4; ctl.maxDistance = 6.5; ctl.minPolarAngle = 0.55; ctl.maxPolarAngle = 1.5; ctl.minAzimuthAngle = -0.05; ctl.maxAzimuthAngle = 1.62;
  function place(az, pol, r) { cam.position.set(target.x + r * Math.sin(pol) * Math.sin(az), target.y + r * Math.cos(pol), target.z + r * Math.sin(pol) * Math.cos(az)); cam.lookAt(target); }
  place(home.az, home.pol, home.r);

  scene.add(new T.HemisphereLight(0xfff8ee, 0x8a8478, 0.62));
  var sun = new T.DirectionalLight(0xfff1dc, 1.15); sun.position.set(2.2, 3.6, 2.6); sun.castShadow = true;
  sun.shadow.mapSize.set(1024, 1024); sun.shadow.camera.left = -2; sun.shadow.camera.right = 2; sun.shadow.camera.top = 2; sun.shadow.camera.bottom = -2; sun.shadow.bias = -0.0005; sun.shadow.radius = 4;
  scene.add(sun);
  var fill = new T.PointLight(0xffe6c4, 0.35, 6); fill.position.set(0.6, 2.3, 0.2); scene.add(fill);

  var shell = new T.Group(); scene.add(shell);
  var floorM = new T.MeshStandardMaterial({ color: 0xd9d5cd, roughness: 0.85 }), wallM = new T.MeshStandardMaterial({ color: 0xece8e1, roughness: 0.95 });
  var floor = new T.Mesh(new T.PlaneGeometry(RW, RD), floorM); floor.rotation.x = -Math.PI / 2; floor.receiveShadow = true; shell.add(floor);
  var back = new T.Mesh(new T.PlaneGeometry(RW, RH), wallM); back.position.set(0, RH / 2, Z0); back.receiveShadow = true; shell.add(back);
  var left = new T.Mesh(new T.PlaneGeometry(RD, RH), wallM); left.rotation.y = Math.PI / 2; left.position.set(X0, RH / 2, 0); left.receiveShadow = true; shell.add(left);
  var plinth = new T.Mesh(new T.BoxGeometry(RW + 0.16, 0.08, RD + 0.16), new T.MeshStandardMaterial({ color: 0x3a3631, roughness: 0.9 })); plinth.position.set(0.04, -0.041, 0.04); shell.add(plinth);
  var groundShadow = new T.Mesh(new T.PlaneGeometry(9, 9), new T.ShadowMaterial({ opacity: 0.12 })); groundShadow.rotation.x = -Math.PI / 2; groundShadow.position.y = -0.081; groundShadow.receiveShadow = true; scene.add(groundShadow);

  var pieces = [], pick = [], built = '';
  function std(hex, rough, metal) { return new T.MeshStandardMaterial({ color: new T.Color(hex), roughness: rough == null ? 0.5 : rough, metalness: metal || 0 }); }
  function metalM(lk) { var h = HEX[lk.c] || '#c7cbce'; var black = lk.c === 'black' || lk.c === 'dark'; return std(h, black ? (lk.gloss ? 0.3 : 0.45) : 0.18, black ? 0.5 : 0.95); }
  function box(w, h, d, m) { var o = new T.Mesh(new T.BoxGeometry(w, h, d), m); o.castShadow = o.receiveShadow = true; return o; }
  function cyl(rt, rb, h, m, seg) { var o = new T.Mesh(new T.CylinderGeometry(rt, rb, h, seg || 32), m); o.castShadow = true; return o; }
  function ceramic() { return std('#f6f5f2', 0.2, 0); }

  var make = {
    cabinets: function (l, lk) {
      var g = new T.Group(), w = widthOf((l.size || '') + ' ' + l.desc, 0.8), hung = !/עומד|רגליים/.test(l.desc);
      var hex = HEX[lk.c] || '#efede8', m = (lk.c === 'walnut' || lk.c === 'oak') ? new T.MeshStandardMaterial({ map: woodTex(T, hex), roughness: 0.6 }) : std(hex, lk.gloss ? 0.25 : 0.6);
      var y0 = hung ? 0.36 : 0.08, bh = 0.5, d = 0.46;
      var body = box(w, bh, d, m); body.position.set(0, y0 + bh / 2, d / 2); g.add(body);
      var gap = std('#14120f', 0.8); var seam = box(w - 0.04, 0.006, 0.004, gap); seam.position.set(0, y0 + bh / 2, d + 0.002); g.add(seam);
      [y0 + bh * 0.78, y0 + bh * 0.28].forEach(function (y) { var hd = box(w * 0.42, 0.012, 0.012, std('#2a2a2a', 0.4, 0.6)); hd.position.set(0, y, d + 0.01); g.add(hd); });
      var top = box(w + 0.01, 0.03, d + 0.01, ceramic()); top.position.set(0, y0 + bh + 0.015, d / 2); g.add(top);
      var bowl = new T.Mesh(new T.CylinderGeometry(0.17, 0.13, 0.02, 40), std('#e3e1dc', 0.15)); bowl.scale.z = 0.72; bowl.position.set(0, y0 + bh + 0.031, d / 2 + 0.02); g.add(bowl);
      if (!hung) [-1, 1].forEach(function (s) { var leg = box(0.03, 0.08, 0.03, std('#222', 0.4, 0.6)); leg.position.set(s * (w / 2 - 0.05), 0.04, d - 0.05); g.add(leg); });
      g.position.set(0.72, 0, Z0); g.userData.w = w; return g;
    },
    sink: function (l, lk) {
      var g = new T.Group(); if (has.cabinets) return null;
      var top = new T.Mesh(new T.CylinderGeometry(0.24, 0.2, 0.14, 48), ceramic()); top.scale.z = 0.8; top.castShadow = true; top.position.set(0, 0.8, 0.26); g.add(top);
      var ped = cyl(0.07, 0.1, 0.72, ceramic()); ped.position.set(0, 0.37, 0.16); g.add(ped);
      g.position.set(0.72, 0, Z0); return g;
    },
    mirrors: function (l, lk) {
      var g = new T.Group(), w = Math.min(widthOf((l.size || '') + ' ' + l.desc, 0.7), 1.2), round = /עגול/.test(l.desc);
      var glass = new T.MeshStandardMaterial({ map: mirrorTex(T), roughness: 0.08, metalness: 0.35 });
      var m = round ? new T.Mesh(new T.CircleGeometry(w / 2, 64), glass) : new T.Mesh(new T.PlaneGeometry(w, 0.8), glass);
      m.position.set(0, 0, 0.022); g.add(m);
      var frame = round ? new T.Mesh(new T.TorusGeometry(w / 2, 0.012, 12, 64), metalM(lk.c ? lk : { c: 'black' })) : box(w + 0.02, 0.82, 0.02, metalM(lk.c ? lk : { c: 'black' }));
      frame.position.z = round ? 0.022 : 0.01; g.add(frame);
      if (/מואר|לד|תאורה/.test(l.desc)) { var halo = new T.Mesh(round ? new T.RingGeometry(w / 2, w / 2 + 0.05, 64) : new T.PlaneGeometry(w + 0.1, 0.9), new T.MeshBasicMaterial({ color: 0xfff1d6, transparent: true, opacity: 0.35 })); halo.position.z = 0.003; g.add(halo); }
      g.position.set(0.72, 1.45, Z0); return g;
    },
    toilet: function (l, lk) {
      var g = new T.Group(), hung = !/עומד|מונובלוק/.test(l.desc), c = ceramic();
      var pts = []; for (var i = 0; i <= 10; i++) { var t = i / 10; pts.push(new T.Vector2(0.1 + 0.09 * Math.sin(t * Math.PI * 0.55), t * 0.34)); }
      var bowl = new T.Mesh(new T.LatheGeometry(pts, 40), c); bowl.scale.set(0.95, 1, 1.45); bowl.castShadow = true;
      var y0 = hung ? 0.06 : 0; bowl.position.set(0, (hung ? 0.42 : 0.4) - 0.34 + y0, 0.3); g.add(bowl);
      var back = box(0.36, 0.3, 0.16, c); back.position.set(0, hung ? 0.33 : 0.28, 0.08); g.add(back);
      var seat = new T.Mesh(new T.CylinderGeometry(0.19, 0.19, 0.025, 40), std('#fafafa', 0.3)); seat.scale.z = 1.35; seat.position.set(0, (hung ? 0.42 : 0.4) + y0 - 0.02, 0.3); seat.castShadow = true; g.add(seat);
      if (!hung) { var foot = cyl(0.1, 0.12, 0.08, c); foot.position.set(0, 0.04, 0.3); g.add(foot); }
      var plate = box(0.24, 0.16, 0.012, metalM(has.faucetLook || { c: 'nickel' })); plate.position.set(0, 1.02, 0.006); g.add(plate);
      g.position.set(-0.08, 0, Z0); return g;
    },
    tub: function (l, lk) {
      var g = new T.Group(), c = ceramic(), outer = box(0.78, 0.56, 1.7, c); outer.position.set(0.39, 0.28, 0.85); g.add(outer);
      var inner = box(0.64, 0.02, 1.54, std('#e7e5e0', 0.2)); inner.position.set(0.39, 0.565, 0.85); g.add(inner);
      g.position.set(X0, 0, Z0 + 0.05); return g;
    },
    faucets: function (l, lk) {
      var g = new T.Group(), m = metalM(lk), concealed = /סמוי|גוף פנימי|קיר/.test(l.desc) || /מקלחת/.test(l.desc);
      if (concealed) {
        var plate = cyl(0.08, 0.08, 0.012, m, 48); plate.rotation.z = Math.PI / 2; plate.position.set(X0 + 0.006, 1.12, -0.6); g.add(plate);
        var lever = box(0.03, 0.02, 0.12, m); lever.position.set(X0 + 0.03, 1.12, -0.6); g.add(lever);
        var arm = cyl(0.012, 0.012, 0.38, m); arm.rotation.x = Math.PI / 2; arm.position.set(-0.85, 2.14, Z0 + 0.19); g.add(arm);
        var head = cyl(0.15, 0.15, 0.012, m, 48); head.position.set(-0.85, 2.13, Z0 + 0.38); g.add(head);
        var hand = cyl(0.016, 0.02, 0.2, m); hand.position.set(X0 + 0.04, 1.3, -0.82); hand.rotation.z = -0.25; g.add(hand);
        if (/3 דרך|3 דרכ|שלוש/.test(l.desc)) { var b2 = cyl(0.028, 0.028, 0.03, m); b2.rotation.z = Math.PI / 2; b2.position.set(X0 + 0.02, 1.0, -0.6); g.add(b2); }
      } else {
        var y = has.cabinets ? 0.89 : 0.87, body = cyl(0.022, 0.025, 0.2, m); body.position.set(0.72, y + 0.1, Z0 + 0.09); g.add(body);
        var spout = cyl(0.012, 0.012, 0.13, m); spout.rotation.x = Math.PI / 2; spout.position.set(0.72, y + 0.19, Z0 + 0.15); g.add(spout);
      }
      return g;
    },
    showers: function (l, lk) {
      var g = new T.Group(), glassM = new T.MeshStandardMaterial({ color: 0xcfe3e6, transparent: true, opacity: 0.2, roughness: 0.05, metalness: 0.1, depthWrite: false, side: T.DoubleSide });
      var w = widthOf((l.size || '') + ' ' + l.desc, 0.9), fr = metalM(lk.c ? lk : { c: 'nickel' }), h = 2.0, x = X0 + w;
      var pane = new T.Mesh(new T.PlaneGeometry(RD * 0.48, h), glassM); pane.rotation.y = Math.PI / 2; pane.position.set(x, h / 2 + 0.01, Z0 + RD * 0.24); g.add(pane);
      var top = box(0.02, 0.02, RD * 0.48, fr); top.position.set(x, h, Z0 + RD * 0.24); g.add(top);
      var post = box(0.02, h, 0.02, fr); post.position.set(x, h / 2, Z0 + RD * 0.48); g.add(post);
      var bar = cyl(0.008, 0.008, 0.62, fr); bar.rotation.z = Math.PI / 4; bar.position.set(x - 0.2, h - 0.2, Z0 + RD * 0.47); g.add(bar);
      var drain = box(0.5, 0.004, 0.06, std('#7d7f80', 0.3, 0.9)); drain.position.set(X0 + w / 2, 0.002, Z0 + 0.12); g.add(drain);
      return g;
    },
    acc: function (l, lk) {
      var g = new T.Group(), m = metalM(lk);
      var rail = cyl(0.01, 0.01, 0.5, m); rail.rotation.z = Math.PI / 2; rail.position.set(0.72, 1.15, Z0 + 0.07); if (has.mirrors) rail.position.set(1.12, 1.05, Z0 + 0.07); rail.scale.y = 0.7;
      [-1, 1].forEach(function (s) { var p = cyl(0.008, 0.008, 0.07, m); p.rotation.x = Math.PI / 2; p.position.set(rail.position.x + s * 0.17, rail.position.y, Z0 + 0.035); g.add(p); });
      var towel = box(0.3, 0.42, 0.02, std('#d8cdbb', 0.95)); towel.position.set(rail.position.x, rail.position.y - 0.2, Z0 + 0.075); g.add(rail); g.add(towel);
      return g;
    }
  };
  var has = {};

  /* ghosting: on its way = glass with a gold edge, here = solid */
  var GOLD = new T.Color('#cfae74');
  function setState(g, solid, instant) {
    g.userData.solid = solid;
    g.traverse(function (o) {
      if (!o.isMesh || o.userData.edge) return;
      if (!o.userData.mat) o.userData.mat = o.material;
      if (!o.userData.ghost) { var gm = o.material.clone(); gm.transparent = true; gm.depthWrite = false; gm.emissive = GOLD.clone(); gm.emissiveIntensity = 0.22; o.userData.ghost = gm; }
      o.userData.goal = solid ? 1 : 0.34;
      if (instant || o.userData.op == null) o.userData.op = o.userData.goal;
      if (!o.userData.edgeLine && o.geometry) { var e = new T.LineSegments(new T.EdgesGeometry(o.geometry, 30), new T.LineBasicMaterial({ color: GOLD, transparent: true, opacity: 0 })); e.userData.edge = true; o.add(e); o.userData.edgeLine = e; }
    });
  }
  function tickState(dt) {
    pieces.forEach(function (g) { g.obj.traverse(function (o) {
      if (!o.isMesh || o.userData.edge || o.userData.op == null) return;
      var d = o.userData.goal - o.userData.op; if (Math.abs(d) > 0.002) o.userData.op += d * Math.min(1, dt * 4); else o.userData.op = o.userData.goal;
      var op = o.userData.op, solid = op > 0.995;
      o.material = solid ? o.userData.mat : o.userData.ghost;
      if (!solid) o.userData.ghost.opacity = (o.userData.mat.transparent ? o.userData.mat.opacity : 1) * op;
      o.castShadow = solid;
      if (o.userData.edgeLine) o.userData.edgeLine.material.opacity = (1 - op) * 0.9;
    }); });
  }

  function surfaces(L) {
    var tiles = L.map(function (l, i) { return { l: l, i: i }; }).filter(function (x) { return x.l._cat === 'tiles'; });
    var fl = tiles[0], wl = tiles[1] || tiles[0];
    [[floor, floorM, fl, RW, RD], [back, wallM, wl, RW, RH], [left, wallM, wl, RD, RH]].forEach(function (s) {
      var mesh = s[0], it = s[2];
      if (!it) { mesh.material = s[1]; mesh.userData.i = null; return; }
      var lk = look(it.l.desc), sz = tileSize((it.l.size || '') + ' ' + it.l.desc), tw = Math.max(sz[0], sz[1]), th = Math.min(sz[0], sz[1]);
      var key = it.i + '|' + mesh.uuid, tex = mesh.userData.key === key && mesh.material.map ? mesh.material.map : tileTex(T, lk, tw, th);
      if (mesh === floor) tex.repeat.set(s[3] / tw, s[4] / th); else tex.repeat.set(s[3] / tw, s[4] / th);
      var m = new T.MeshStandardMaterial({ map: tex, roughness: lk.gloss ? 0.18 : lk.matte ? 0.82 : 0.5 });
      if (!here(it.l)) { m.color = new T.Color('#ffffff').lerp(new T.Color('#fbf4e6'), 0.5); m.transparent = true; m.opacity = 0.55; }
      mesh.material = m; mesh.userData.key = key; mesh.userData.i = it.i;
    });
  }

  var seen = {};   // pieces already shown once do not drop in again when the list changes (staff add lines one by one)
  function build(L) {
    pieces.forEach(function (p) { scene.remove(p.obj); }); pieces = []; has = {};
    L.forEach(function (l) { l._cat = classify(l.desc); });
    var first = {}; L.forEach(function (l, i) { if (l._cat && first[l._cat] == null) first[l._cat] = i; });
    Object.keys(first).forEach(function (k) { has[k] = true; });
    if (first.faucets != null) has.faucetLook = look(L[first.faucets].desc);
    surfaces(L);
    var order = ['showers', 'tub', 'cabinets', 'sink', 'toilet', 'mirrors', 'faucets', 'acc'], n = 0;
    order.forEach(function (k) {
      var i = first[k]; if (i == null || !make[k]) return;
      var obj = make[k](L[i], look(L[i].desc)); if (!obj) return;
      obj.userData.i = i; obj.traverse(function (o) { o.userData.i = i; });
      var key = k + '|' + L[i].desc + '|' + (L[i].size || ''), fresh = !seen[key] && !reduce; seen[key] = 1;
      scene.add(obj); var p = { obj: obj, i: i, k: k, born: performance.now() + (fresh ? 260 + n * 170 : 0), y: obj.position.y }; pieces.push(p); if (fresh) n++;
      setState(obj, here(L[i]), true);
      if (fresh) { obj.scale.setScalar(0.001); }
    });
    pick = pieces.map(function (p) { return p.obj; }).concat([floor, back, left]);
  }
  function sig(L) { return L.map(function (l) { return l.desc + '|' + (l.size || ''); }).join('§'); }

  var api = {
    update: function (L) {
      L = L || [];
      if (sig(L) !== built) { built = sig(L); build(L); }
      else { L.forEach(function (l) { l._cat = classify(l.desc); }); surfaces(L); pieces.forEach(function (p) { setState(p.obj, here(L[p.i])); }); }
      api.lines = L; api.shown = pieces.map(function (p) { return p.i; }).concat([floor.userData.i, back.userData.i]).filter(function (x, i, a) { return x != null && a.indexOf(x) === i; });
      if (opt.onShown) opt.onShown(api.shown);
    },
    focus: function (i) { var p = pieces.filter(function (x) { return x.i === i; })[0]; flash = p ? { obj: p.obj, t: 0 } : null; },
    home: function () { anim = { t: 0, from: sph(), to: home }; },
    destroy: function () { stop = true; ro.disconnect(); renderer.dispose(); if (renderer.domElement.parentNode) renderer.domElement.parentNode.removeChild(renderer.domElement); }
  };

  /* pointer: tap a piece to name it */
  var ray = new T.Raycaster(), ptr = new T.Vector2(), down = null, flash = null;
  renderer.domElement.addEventListener('pointerdown', function (e) { down = [e.clientX, e.clientY]; idleAt = performance.now(); });
  renderer.domElement.addEventListener('pointerup', function (e) {
    if (!down || Math.abs(e.clientX - down[0]) + Math.abs(e.clientY - down[1]) > 6) return;
    var r = renderer.domElement.getBoundingClientRect(); ptr.set((e.clientX - r.left) / r.width * 2 - 1, -(e.clientY - r.top) / r.height * 2 + 1);
    ray.setFromCamera(ptr, cam); var hit = ray.intersectObjects(pick, true).filter(function (h) { return !h.object.userData.edge; })[0];
    var i = hit ? hit.object.userData.i : null; if (i == null && hit && hit.object.parent) i = hit.object.parent.userData.i;
    api.focus(i); if (opt.onPick) opt.onPick(i == null ? null : i);
  });
  ctl.addEventListener('start', function () { idleAt = performance.now(); anim = null; });

  function sph() { var v = cam.position.clone().sub(target), r = v.length(); return { az: Math.atan2(v.x, v.z), pol: Math.acos(v.y / r), r: r }; }
  var anim = reduce ? null : { t: 0, from: { az: 1.25, pol: 0.95, r: 6.2 }, to: home }, idleAt = performance.now(), last = performance.now(), stop = false, swayT = 0;
  function ease(t) { return 1 - Math.pow(1 - t, 3); }
  function back2(t) { var c = 1.4; return 1 + (c + 1) * Math.pow(t - 1, 3) + c * Math.pow(t - 1, 2); }
  function frame(now) {
    if (stop) return; requestAnimationFrame(frame);
    var dt = Math.min(0.05, (now - last) / 1000); last = now;
    if (document.hidden || !visible) return;
    if (anim) { anim.t = Math.min(1, anim.t + dt / 1.6); var k = ease(anim.t); place(anim.from.az + (anim.to.az - anim.from.az) * k, anim.from.pol + (anim.to.pol - anim.from.pol) * k, anim.from.r + (anim.to.r - anim.from.r) * k); if (anim.t >= 1) { anim = null; idleAt = now; } }
    else if (!reduce && now - idleAt > 5000) { swayT += dt * 0.22; var s = sph(); place(home.az + Math.sin(swayT) * 0.32, s.pol + (home.pol - s.pol) * dt, s.r + (home.r - s.r) * dt * 0.5); }
    pieces.forEach(function (p) {
      if (p.obj.scale.x >= 1) return; var t = Math.max(0, Math.min(1, (now - p.born) / 650));
      p.obj.scale.setScalar(Math.max(0.001, back2(t))); p.obj.position.y = p.y + (1 - ease(t)) * 0.25;
    });
    if (flash) { flash.t += dt; var e = Math.max(0, Math.sin(Math.min(flash.t, 1.6) / 1.6 * Math.PI)) * 0.35; flash.obj.traverse(function (o) { if (o.isMesh && o.material.emissive) { o.material.emissive.copy(GOLD); o.material.emissiveIntensity = (o.material === o.userData.ghost ? 0.22 : 0) + e; } }); if (flash.t > 1.6) flash = null; }
    tickState(dt); ctl.update(); renderer.render(scene, cam);
  }
  var visible = true, io = 'IntersectionObserver' in window ? new IntersectionObserver(function (en) { visible = en[0].isIntersecting; }) : null; if (io) io.observe(el);
  var ro = new ResizeObserver(function () { var w = el.clientWidth, h = el.clientHeight; if (!w || !h) return; renderer.setSize(w, h, false); renderer.domElement.style.width = w + 'px'; renderer.domElement.style.height = h + 'px'; cam.aspect = w / h; cam.fov = w < 520 ? 52 : 42; cam.updateProjectionMatrix(); });
  ro.observe(el);
  api.update(lines); requestAnimationFrame(frame);
  return api;
}
window.ZisoRoom3D = { mount: mount, classify: classify };
})();
