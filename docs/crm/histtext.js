/* The change journal in plain Hebrew: one place for the order screen ("היסטוריה") and the owner's journal page.
   It only words what the database wrote (crm-ai/crm_journal.sql); it decides nothing and guesses nothing. A field it has
   no word for is shown by its name, and a hidden value (a secret) is said as hidden. */
(function () {
'use strict';
var METHOD = { card_link: 'אשראי בלינק', card_terminal: 'אשראי במסוף', cash: 'מזומן', cheque: 'צ׳ק', transfer: 'העברה או ביט' };
var VIA = { order: 'מסך ההזמנה', kupa: 'הקופה', chat: 'הצ׳אט', connector: 'קלוד של הצוות', home: 'מסך הבית', status: 'מה פתוח היום', index: 'מסך הלקוחות', delivery: 'מסך ההובלות', prices: 'מסך הרכש', returns: 'מסך ההחזרות', journal: 'יומן השינויים' };
var KIND = { staff: 'איש צוות', ai: 'AI', sync: 'סנכרון', system: 'מערכת' };
var ACTOR = { 'crm-ask': 'קלוד בצ׳אט', 'crm-mcp': 'קלוד של הצוות', 'scheduled job': 'משימה מתוזמנת', service: 'המערכת', 'crm-pay': 'דף התשלום', 'crm-refund': 'ההחזרים', 'crm-po': 'הזמנות לספקים', 'crm-receive': 'קליטת סחורה', shop: 'החנות באתר', 'priority-sync': 'סנכרון פריוריטי', 'terminal-agent': 'המסוף', 'public page': 'דף ללקוחות', 'unknown sign-in': 'כניסה לא מזוהה', system: 'המערכת' };
var FIELD = { qty: 'כמות', sell: 'מחיר', cost: 'עלות', delivered_qty: 'נמסר', note: 'הערה', eta: 'צפי הגעה', cat: 'קטגוריה', stock: 'מהמלאי', internal_note: 'הערה פנימית', public_note: 'הערה ללקוח',
  customer_name: 'שם הלקוח', customer_tail9: 'טלפון', customer_phone: 'טלפון', status: 'מצב', markup: 'אחוז רווח', deliver_to: 'לאן מספקים', amount: 'סכום', method: 'אמצעי תשלום', payer_name: 'שם המשלם',
  payments: 'מספר תשלומים', doc_no: 'קבלה', goods_doc: 'מסמך סחורה', term_job: 'חיוב מסוף', deal_id: 'הזמנה', checked_result: 'הכרעה', cust_no: 'מספר לקוח בפריוריטי', priority_sync: 'סונכרן לפריוריטי',
  role: 'תפקיד', active: 'פעיל', sees_bank: 'רואה בנק', day: 'מועד', address: 'כתובת', cancel_note: 'סיבה', reason: 'עבור מה', goods_taken: 'נלקחה סחורה', tz_index: 'שורה במסוף', last4: '4 ספרות אחרונות', back_at: 'הכסף הוחזר', resolved_by: 'טופל על ידי', error: 'שגיאה', supplier_name: 'ספק', po_no: 'מספר הזמנה לספק', promised_on: 'הובטח ל', placed_on: 'הוזמן ב', verdict: 'תשובת הספק', coord_name: 'איש קשר', win: 'חלון זמן', how: 'איך', fee: 'דמי הובלה', response: 'קוד תשובה',
  unknown: 'תוצאה לא ברורה', message: 'הודעת המסוף', terminal_on: 'מסוף פעיל', value: 'ערך', tranzila_auth: 'מפתח טרנזילה', pay_link: 'קישור תשלום', share_token: 'קישור הלקוח', send_enabled: 'שליחה ללקוחות', print_file_on: 'הדפסת קבצים' };
var QUIET = { cancelled_at: 1, cancelled_by: 1, closed_at: 1, closed_by: 1, checked_at: 1, checked_by: 1, goods_doc_at: 1, goods_doc_by: 1, done_at: 1, delivered_at: 1, delivered_by: 1, back_by: 1, tz_day: 1, desc: 1, updated_by: 1, quote_at: 1, shared_at: 1 };
var TEXT = { note: 1, internal_note: 1, public_note: 1, cancel_note: 1, reason: 1, address: 1, customer_name: 1, payer_name: 1, message: 1 };
var RESULT = { charged: 'חויב', not_charged: 'לא חויב', recorded: 'רשום בקופה' };
var STATUS = { open: 'פתוחה', cancelled: 'מבוטלת', pending: 'ממתין', running: 'בביצוע', approved: 'אושר', failed: 'לא התקבלה תשובה', declined: 'נדחה', done: 'בוצע', draft: 'טיוטה', sent: 'נשלח' };
function esc(s) { return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]; }); }
function money(n) { return '₪' + Number(n).toLocaleString('he-IL', { maximumFractionDigits: 2 }); }
function empty(v) { return v === null || v === undefined || v === ''; }
function val(k, v) {
  if (empty(v)) return 'ריק';
  if (v === true) return 'כן'; if (v === false) return 'לא';
  if (k === 'amount' || k === 'sell' || k === 'cost' || k === 'orig_amount') return money(v);
  if (k === 'method') return METHOD[v] || String(v);
  if (k === 'checked_result') return RESULT[v] || String(v);
  if (k === 'status') return STATUS[v] || String(v);
  if (k === 'role') return v === 'owner' ? 'בעלים' : 'צוות';
  if (typeof v === 'object') return 'שונה';
  if (TEXT[k]) return '"' + String(v) + '"';
  return String(v);
}
/* "כמות מ-10 ל-12, מחיר מ-₪20 ל-₪22" */
function changes(r) {
  var b = r.before || {}, a = r.after || {}, out = [];
  Object.keys(a).forEach(function (k) {
    if (QUIET[k]) return;
    var name = FIELD[k] || k;
    if (a[k] === '•••' || b[k] === '•••') out.push(name + ': שונה, הערך מוסתר');
    else if (empty(b[k])) out.push(name + ': ' + val(k, a[k]));
    else if (empty(a[k])) out.push(name + ': נמחק (היה ' + val(k, b[k]) + ')');
    else out.push(name + ' מ-' + val(k, b[k]) + ' ל-' + val(k, a[k]));
  });
  return out.join(', ') || 'בלי פירוט';
}
function what(r) {
  var a = r.after || {}, b = r.before || {}, d = a.desc || b.desc || 'שורה', line = /_line$/.test(r.entity), e = r.entity.replace(/_line$/, '');
  if (line && e === 'order') {
    if (r.op === 'line_add') return 'נוספה שורה: ' + d + ' × ' + val('qty', a.qty) + (empty(a.sell) ? '' : ', ' + money(a.sell) + ' ליחידה');
    if (r.op === 'line_remove') return 'הוסרה שורה: ' + d + ' × ' + val('qty', b.qty);
    if (r.op === 'delivered') return d + ': נמסר ' + (Number(b.delivered_qty) > 0 ? 'מ-' + b.delivered_qty + ' ל-' : '') + (empty(a.delivered_qty) ? 0 : a.delivered_qty);
    if (b.desc && a.desc && b.desc !== a.desc) return 'שם הפריט שונה מ-"' + b.desc + '" ל-"' + a.desc + '"' + (changes(r) === 'בלי פירוט' ? '' : ', ' + changes(r));
    return d + ': ' + changes(r);
  }
  if (e === 'order') {
    if (r.op === 'create') return 'ההזמנה נפתחה' + (a.customer_name ? ' ללקוח ' + a.customer_name : '');
    if (r.op === 'cancel') return 'ההזמנה בוטלה' + (a.cancel_note ? ': ' + a.cancel_note : '');
    if (r.op === 'restore') return 'ההזמנה שוחזרה';
    if (r.field === 'lines') return 'שורות בלי מזהה השתנו. אי אפשר לפרט מה השתנה בהן';
    return 'ההזמנה עודכנה: ' + changes(r);
  }
  if (e === 'payment') {
    if (r.op === 'create') return 'נרשם תשלום: ' + money(a.amount) + ' ' + (METHOD[a.method] || '') + (a.payer_name ? ', ' + a.payer_name : '');
    if (r.op === 'cancel') return 'תשלום בוטל' + (a.cancel_note ? ': ' + a.cancel_note : '');
    if (r.op === 'restore') return 'תשלום שבוטל שוחזר' + (b.cancel_note ? ' (בוטל קודם: ' + b.cancel_note + ')' : '');
    if (r.op === 'fix') return 'תשלום תוקן: ' + changes(r);
    if (r.op === 'link') return a.doc_no ? 'התשלום נקשר לקבלה ' + a.doc_no : a.term_job ? 'התשלום נקשר לחיוב במסוף' : a.goods_doc ? 'התשלום נקשר למסמך סחורה ' + a.goods_doc : 'התשלום נקשר: ' + changes(r);
    return 'תשלום עודכן: ' + changes(r);
  }
  if (e === 'terminal_charge') {
    if (r.op === 'create') return 'נשלח חיוב למסוף: ' + money(a.amount) + (a.payer_name ? ', ' + a.payer_name : '');
    if (r.op === 'fix') return a.checked_result ? 'ההכרעה על חיוב המסוף שונתה מ"' + val('checked_result', b.checked_result) + '" ל"' + val('checked_result', a.checked_result) + '"' : 'סומן שהכסף של חיוב המסוף הוחזר ללקוח';
    if (a.checked_result) return 'הוכרע על חיוב המסוף: ' + val('checked_result', a.checked_result);
    if (a.status) return 'תשובת המסוף: ' + val('status', a.status) + (a.unknown === true ? ', התוצאה לא ברורה' : '');
    return 'חיוב המסוף עודכן: ' + changes(r);
  }
  if (e === 'refund') return r.op === 'create' ? 'נפתח החזר: ' + money(a.amount) : 'החזר עודכן: ' + changes(r);
  if (e === 'delivery') return r.op === 'create' ? 'נפתחה אספקה' : r.op === 'cancel' ? 'אספקה בוטלה' : 'אספקה עודכנה: ' + changes(r);
  if (e === 'supplier_order') {
    if (line) return r.op === 'line_add' ? 'הזמנה לספק, נוספה שורה: ' + d : r.op === 'line_remove' ? 'הזמנה לספק, הוסרה שורה: ' + d : 'הזמנה לספק, ' + d + ': ' + changes(r);
    return r.op === 'create' ? 'נפתחה הזמנה לספק' + (a.supplier_name ? ' ' + a.supplier_name : '') : r.op === 'cancel' ? 'הזמנה לספק בוטלה' : 'הזמנה לספק עודכנה: ' + changes(r);
  }
  if (e === 'staff') return r.op === 'create' ? 'נוסף איש צוות: ' + (a.name || r.entity_id) : 'הרשאות של ' + r.entity_id + ': ' + changes(r);
  if (e === 'setting') return 'הגדרה שונתה: ' + changes(r);
  return (r.op === 'delete' ? 'נמחק: ' : 'עודכן: ') + changes(r);
}
function who(r) {
  if (r.kind === 'staff') return r.who + (r.role === 'owner' ? ' (בעלים)' : '') + (r.card ? ', בכרטיס פעולה שאושר' : '');
  var n = ACTOR[r.who] || r.who || 'המערכת', by = r.op === 'create' && r.after && typeof r.after.by === 'string' ? r.after.by : '';
  return n + (r.approved_by ? ', בשם ' + r.approved_by : by && by !== 'כתובת לא מוכרת' ? ', נרשם על שם ' + by : '') + (r.card ? ', בכרטיס פעולה שאושר' : '');
}
function time(t) { return new Date(t).toLocaleString('he-IL', { timeZone: 'Asia/Jerusalem', day: 'numeric', month: 'numeric', hour: '2-digit', minute: '2-digit' }); }
function clock(t) { return new Date(t).toLocaleTimeString('he-IL', { timeZone: 'Asia/Jerusalem', hour: '2-digit', minute: '2-digit' }); }
function day(t) { return new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Jerusalem' }).format(new Date(t)); }
function row(r, o) {
  o = o || {};
  var when = o.clockOnly ? clock(r.at) : time(r.at);
  return '<li class="hrow"><p class="hwhat">' + esc(what(r)) + '</p>' +
    '<p class="hmeta"><span class="hk ' + esc(r.kind) + '">' + (KIND[r.kind] || 'מערכת') + '</span> ' + esc(who(r)) + (r.via && VIA[r.via] ? ' · דרך ' + VIA[r.via] : '') + ' · <span class="num">' + when + '</span></p>' +
    (r.src_at ? '<p class="hmeta hsrc">קרה ב-' + time(r.src_at) + ', ונרשם כאן ב-' + time(r.at) + '</p>' : '') +
    (o.extra ? o.extra(r) : '') + '</li>';
}
window.ZisoHist = { what: what, who: who, row: row, time: time, day: day, esc: esc };
})();
