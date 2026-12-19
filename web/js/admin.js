// ממשק הניהול של ועד הבית.
import { adminRpc as A, adminAuth, isConfigured, rpc } from './api.js';
import {
  html, raw, mount, $, $$, toast, openModal, confirmDialog, downloadFile, toCSV, copyText, onActions, busy,
  fmtMin, fmtRange, parseYMD, ymd, dow, daysInMonth, addDays, HE_MONTHS, HE_DAYS, fmtDateShort, fmtDateLong, fmtDateTimeIL,
  STATUS, PAY, DEP, badge, money, bookingTimeText,
} from './common.js';
import { pageVotes, initAdminVotes } from './admin-votes.js?v=20261208a';

const S = { me: null, facs: [], fac: null, page: 'dashboard', pending: 0, apts: null, today: null, cal: null };
const app = $('#app');
const PAGES = [
  ['dashboard', 'לוח בקרה'], ['bookings', 'הזמנות'], ['calendar', 'לוח שנה'], ['blocks', 'חסימות'],
  ['residents', 'דירות ודיירים'], ['votes', 'הצבעות'], ['rules', 'תקנון'], ['settings', 'הגדרות'], ['activity', 'יומן פעילות'],
  ['admins', 'מנהלים'], ['backup', 'גיבוי ושחזור'],
];
const isOwner = () => S.me && S.me.role === 'owner';
// שעה: מקבל 18:00, 18.00, 1800, 930, 9 (=09:00)
const parseT = (s) => {
  const t = String(s).trim().replace(/[.,;׃]/g, ':'); let h, mi;
  let m = /^(\d{1,2}):(\d{2})$/.exec(t);
  if (m) { h = +m[1]; mi = +m[2]; }
  else if ((m = /^(\d{1,2})$/.exec(t))) { h = +m[1]; mi = 0; }
  else if ((m = /^(\d{1,2})(\d{2})$/.exec(t))) { h = +m[1]; mi = +m[2]; }
  else return null;
  const v = h * 60 + mi; return mi < 60 && v <= 1440 ? v : null;
};
const err = (e) => { if (e.detail === 'admin_signed_out') { showLogin(); } toast(e.message || 'אירעה שגיאה', 'err', 6500); };
const todayStr = () => S.today;
const appBase = () => location.href.replace(/admin\.html.*$/, '').replace(/[#?].*$/, '');

// ------------------------------------------------------------------ אתחול והתחברות
async function boot() {
  if (!isConfigured) { mount(app, html`<div class="wrap"><div class="card login-box"><h1>האתר טרם הוגדר</h1><p>יש להזין את פרטי Supabase בקובץ <code>web/config.js</code>.</p></div></div>`); return; }
  if (/(^#|&)error=/.test(location.hash)) {
    const p = new URLSearchParams(location.hash.slice(1)); history.replaceState(null, '', location.pathname);
    return showLogin(p.get('error_code') === 'otp_expired'
      ? 'קישור האיפוס כבר נוצל או שפג תוקפו. הזינו אימייל ולחצו "שכחתי סיסמה" לקבלת קישור חדש.'
      : 'הקישור מהמייל לא תקין. נסו לבקש קישור חדש.');
  }
  const rec = adminAuth.adopt(location.hash);
  if (rec) { history.replaceState(null, '', location.pathname); if (rec === 'recovery') return showNewPassword(); }
  if (!adminAuth.session) return showLogin();
  await enter();
}

function showLogin(msg = '') {
  mount($('#adminchip'), '');
  mount(app, html`<div class="wrap"><form class="card login-box" id="lf" novalidate>
    <h1>כניסת ועד הבית</h1>
    ${msg ? html`<div class="notice">${msg}</div>` : ''}
    <div class="form-error hidden" id="lf-err" role="alert"></div>
    <label class="field"><span>אימייל</span><input type="email" id="lf-email" autocomplete="username" required autofocus></label>
    <label class="field"><span>סיסמה</span><input type="password" id="lf-pass" autocomplete="current-password" required></label>
    <button class="btn btn-primary btn-block" type="submit">כניסה</button>
    <p class="center" style="margin:1rem 0 0"><a href="#" id="lf-forgot">שכחתי סיסמה</a></p>
  </form></div>`);
  const f = $('#lf'), eb = $('#lf-err');
  f.addEventListener('submit', async (e) => {
    e.preventDefault(); eb.classList.add('hidden');
    await busy(f.querySelector('[type=submit]'), async () => {
      try { await adminAuth.signIn($('#lf-email').value.trim(), $('#lf-pass').value); await enter(); }
      catch (ex) { eb.textContent = ex.message; eb.classList.remove('hidden'); }
    });
  });
  $('#lf-forgot').addEventListener('click', async (e) => {
    e.preventDefault();
    const em = $('#lf-email').value.trim(); if (!em) { eb.textContent = 'הזינו את כתובת האימייל ולחצו שוב'; eb.classList.remove('hidden'); return; }
    try { await adminAuth.resetPassword(em, location.origin + location.pathname); toast('אם האימייל קיים במערכת, נשלח אליו קישור לאיפוס סיסמה'); } catch (ex) { toast(ex.message, 'err'); }
  });
}

function showNewPassword() {
  mount(app, html`<div class="wrap"><form class="card login-box" id="npf"><h1>קביעת סיסמה חדשה</h1>
    <label class="field"><span>סיסמה חדשה (לפחות 8 תווים)</span><input type="password" id="np" minlength="8" autocomplete="new-password" required autofocus></label>
    <button class="btn btn-primary btn-block" type="submit">שמירה</button></form></div>`);
  $('#npf').addEventListener('submit', async (e) => {
    e.preventDefault(); const p = $('#np').value;
    if (p.length < 8) return toast('הסיסמה קצרה מדי', 'err');
    try { await adminAuth.changePassword(p); toast('הסיסמה עודכנה'); await enter(); } catch (ex) { toast(ex.message, 'err'); }
  });
}

async function enter() {
  mount(app, html`<div class="loading-screen"><div><div class="spinner"></div>טוען…</div></div>`);
  try {
    S.me = await A('admin_whoami');
  } catch (e) {
    if (e.status === 403) {
      mount(app, html`<div class="wrap"><div class="card login-box"><h1>אין הרשאת ניהול</h1>
        <p>המשתמש <b>${adminAuth.email || ''}</b> אינו מוגדר כמנהל במערכת. יש לפנות למנהל הראשי.</p>
        <button class="btn btn-ghost" data-act="logout">יציאה</button></div></div>`);
      return;
    }
    return err(e);
  }
  try {
    S.facs = await A('admin_list_facilities'); S.fac = S.facs.find((f) => f.active) || S.facs[0];
    S.today = (await rpc('get_public_config')).today;
  } catch (e) { return err(e); }
  mount($('#adminchip'), html`<span class="pill">${S.me.name}</span><button class="btn btn-ghost btn-sm" data-act="logout">יציאה</button>`);
  route();
}
window.addEventListener('hashchange', () => { if (S.me) route(); });

function route() {
  const [h0, deepNo] = (location.hash.replace(/^#\/?/, '') || 'dashboard').split('/');
  const h = h0;
  if (h === 'bookings' && /^\d{1,12}$/.test(deepNo || '')) { S.deep = deepNo; Object.assign(BF, { status: 'all', from: '', to: '', q: deepNo, offset: 0 }); history.replaceState(null, '', '#/bookings'); }
  S.page = PAGES.some(([k]) => k === h) ? h : 'dashboard';
  mount(app, html`<div class="admin-shell">
    <nav class="sidenav" aria-label="ניווט ניהול">${PAGES.filter(([k]) => k !== 'backup' || isOwner()).map(([k, l]) =>
      html`<button data-act="go" data-p="${k}" ${S.page === k ? raw('aria-current="page"') : ''}>${l}${k === 'votes' ? html`<span class="beta">BETA</span>` : ''}${k === 'bookings' && S.pending ? html`<span class="cnt" title="ממתינות לאישור">${S.pending}</span>` : ''}</button>`)}</nav>
    <section id="page" aria-live="polite"></section></div>`);
  render();
}
async function render() {
  const el = $('#page'); if (!el) return;
  mount(el, html`<div class="loading-screen"><div class="spinner"></div></div>`);
  try { await PAGE_FN[S.page](el); } catch (e) { mount(el, html`<div class="card"><p>${e.message}</p></div>`); err(e); }
}
async function refreshPending() {
  try { const d = await A('admin_dashboard'); S.pending = d.pending; const b = $('.sidenav [data-p=bookings]'); if (b) { const c = b.querySelector('.cnt'); if (c) c.remove(); if (d.pending) b.insertAdjacentHTML('beforeend', `<span class="cnt">${d.pending}</span>`); } return d; } catch { return null; }
}
const facSelector = () => S.facs.length > 1 ? html`<label class="field" style="margin:0;min-width:160px"><span class="sr-only">מתקן</span>
  <select data-change="fac">${S.facs.map((f) => html`<option value="${f.id}" ${f.id === S.fac.id ? 'selected' : ''}>${f.name}</option>`)}</select></label>` : '';

// ------------------------------------------------------------------ לוח בקרה
async function pageDashboard(el) {
  const d = await A('admin_dashboard'); S.pending = d.pending;
  const stat = (n, l, alert) => html`<div class="stat ${alert ? 'alert' : ''}"><b>${n}</b><span>${l}</span></div>`;
  mount(el, html`<div class="page-head"><h1>לוח בקרה</h1><button class="btn btn-primary" data-act="newbooking">+ הזמנה חדשה</button></div>
    <div class="stats">
      ${stat(d.bookings_this_month, 'הזמנות החודש')}${stat(d.upcoming, 'הזמנות עתידיות')}
      ${stat(d.pending, 'ממתינות לאישור', d.pending > 0)}${stat(d.cancellations_month, 'ביטולים החודש')}
      ${S.fac.payment_required ? stat(d.unpaid, 'מאושרות וטרם שולמו', d.unpaid > 0) : ''}
    </div>
    <div class="card" style="margin-bottom:1rem"><h2>האירוע הקרוב</h2>
      ${d.next_event ? html`<div class="row-wrap"><div class="grow"><b>${fmtDateLong(d.next_event.event_date)}</b>, ${bookingTimeText(d.next_event)}<br>
        ${d.next_event.event_type} · ${d.next_event.full_name} (דירה ${d.next_event.apt_number}) · ${d.next_event.guests} משתתפים</div>
        <button class="btn btn-outline btn-sm" data-act="open" data-id="${d.next_event.id}" data-b="${JSON.stringify(d.next_event)}">פרטים</button></div>` : html`<p class="muted" style="margin:0">אין אירועים קרובים.</p>`}</div>
    <div class="card"><h2>הזמנות הממתינות לאישור</h2>
      ${d.pending_list.length ? html`<div class="tbl-wrap cards" style="box-shadow:none"><table><tbody>${d.pending_list.map((b) => html`<tr>
        <td data-l="תאריך"><b>${fmtDateShort(b.event_date)}</b> <span class="ltr">${fmtRange(b.start_min, b.end_min)}</span></td>
        <td data-l="דירה">דירה ${b.apt_number} · ${b.full_name}</td><td data-l="אירוע">${b.event_type} (${b.guests})</td>
        <td style="white-space:nowrap"><button class="btn btn-sm" data-act="approve" data-id="${b.id}">אישור</button>
          <button class="btn btn-danger-outline btn-sm" data-act="reject" data-id="${b.id}">דחייה</button>
          <button class="btn btn-ghost btn-sm" data-act="open" data-id="${b.id}" data-b="${JSON.stringify(b)}">פרטים</button></td></tr>`)}</tbody></table></div>` : html`<p class="muted" style="margin:0">אין הזמנות הממתינות לאישור. 🎉</p>`}</div>`);
}

// ------------------------------------------------------------------ הזמנות
const BF = { status: 'upcoming', from: '', to: '', q: '', offset: 0, sort: 'date_asc' };
const PAGE_SIZE = 50;
const listArgs = (limit, offset) => ({ p_status: BF.status, p_from: BF.from || null, p_to: BF.to || null, p_q: BF.q || null, p_facility: S.fac.id, p_limit: limit, p_offset: offset, p_sort: BF.sort });

async function pageBookings(el) {
  mount(el, html`<div class="page-head"><h1>הזמנות</h1>${facSelector()}<button class="btn btn-outline" data-act="csv">ייצוא ל-CSV (אקסל)</button><button class="btn btn-primary" data-act="newbooking">+ הזמנה חדשה</button></div>
    <form class="filters" id="bf">
      <label class="field"><span>סטטוס</span><select name="status">${[['upcoming', 'עתידיות פעילות'], ['pending', 'ממתינות לאישור'], ['approved', 'מאושרות'], ['rejected', 'נדחו'], ['cancelled', 'בוטלו'], ['active', 'כל הפעילות'], ['all', 'הכול (כולל עבר)']].map(([v, l]) => html`<option value="${v}" ${BF.status === v ? 'selected' : ''}>${l}</option>`)}</select></label>
      <label class="field"><span>מתאריך</span><input type="date" name="from" value="${BF.from}"></label>
      <label class="field"><span>עד תאריך</span><input type="date" name="to" value="${BF.to}"></label>
      <label class="field" style="flex:2"><span>חיפוש (שם, דירה, טלפון, מספר הזמנה)</span><input type="search" name="q" value="${BF.q}"></label>
      <label class="field"><span>מיון</span><select name="sort"><option value="date_asc" ${BF.sort === 'date_asc' ? 'selected' : ''}>תאריך – מהקרוב</option><option value="date_desc" ${BF.sort === 'date_desc' ? 'selected' : ''}>תאריך – מהרחוק</option></select></label>
      <button class="btn btn-primary" type="submit">סינון</button>
    </form><div id="blist"></div>`);
  $('#bf').addEventListener('submit', (e) => { e.preventDefault(); const f = new FormData(e.target); Object.assign(BF, { status: f.get('status'), from: f.get('from'), to: f.get('to'), q: f.get('q'), sort: f.get('sort'), offset: 0 }); loadBookings(); });
  await loadBookings();
}

async function loadBookings() {
  const box = $('#blist'); if (!box) return;
  const r = await A('admin_list_bookings', listArgs(PAGE_SIZE, BF.offset));
  const pages = Math.ceil(r.total / PAGE_SIZE), cur = Math.floor(BF.offset / PAGE_SIZE) + 1;
  mount(box, html`<p class="muted small">${r.total} הזמנות</p>
    ${r.rows.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>תאריך</th><th>שעות</th><th>הזמנה</th><th>דירה / שם</th><th>אירוע</th><th>משתתפים</th><th>סטטוס</th><th>תשלום</th></tr></thead><tbody>
      ${r.rows.map((b) => html`<tr class="click" data-act="open" data-id="${b.id}" data-b="${JSON.stringify(b)}">
        <td data-l="תאריך"><b>${fmtDateShort(b.event_date)}</b> ${HE_DAYS[dow(b.event_date)]}</td><td data-l="שעות" >${bookingTimeText(b)}</td>
        <td data-l="הזמנה"><span class="mono">${b.booking_no}</span></td><td data-l="דירה">דירה ${b.apt_number} · ${b.full_name}</td>
        <td data-l="אירוע">${b.event_type}</td><td data-l="משתתפים">${b.guests}</td><td data-l="סטטוס">${badge(b)}</td>
        <td data-l="תשלום">${Number(b.payment_amount) > 0 ? html`<span class="badge ${b.payment_status === 'paid' ? 'paid' : 'unpaid'}">${PAY[b.payment_status]}</span>` : '—'}</td></tr>`)}</tbody></table></div>
      ${pages > 1 ? html`<div class="pager"><button class="btn btn-ghost btn-sm" data-act="bpage" data-d="-1" ${cur <= 1 ? 'disabled' : ''}>הקודם</button><span>עמוד ${cur} מתוך ${pages}</span><button class="btn btn-ghost btn-sm" data-act="bpage" data-d="1" ${cur >= pages ? 'disabled' : ''}>הבא</button></div>` : ''}`
    : html`<div class="card empty">לא נמצאו הזמנות.</div>`}`);
  if (S.deep) { const d = S.deep; S.deep = null; const hit = r.rows.find((x) => String(x.booking_no) === d); if (hit) bookingModal(hit); }
}

async function exportCSV(btn) {
  await busy(btn, async () => {
    const r = await A('admin_list_bookings', listArgs(5000, 0));
    const head = ['מספר הזמנה', 'סטטוס', 'תאריך', 'שעת התחלה', 'שעת סיום', 'יום שלם', 'סוג אירוע', 'משתתפים', 'שם', 'דירה', 'טלפון', 'הערות', 'הערות פנימיות', 'דמי שימוש', 'סטטוס תשלום', 'פיקדון', 'סטטוס פיקדון', 'נוצרה ע"י', 'נוצרה בתאריך', 'גרסת תקנון', 'אישור תקנון'];
    const rows = r.rows.map((b) => [b.booking_no, STATUS[b.status]?.short, fmtDateShort(b.event_date), fmtMin(b.start_min), fmtMin(b.end_min), b.full_day ? 'כן' : 'לא', b.event_type, b.guests, b.full_name, b.apt_number, b.phone, b.notes || '', b.admin_notes || '', b.payment_amount, PAY[b.payment_status], b.deposit_amount, DEP[b.deposit_status], b.created_by === 'admin' ? 'ועד' : 'דייר', fmtDateTimeIL(b.created_at), b.rules_version || '', fmtDateTimeIL(b.rules_accepted_at)]);
    downloadFile(`nemal12-bookings-${todayStr()}.csv`, toCSV([head, ...rows]), 'text/csv;charset=utf-8');
    toast(`יוצאו ${rows.length} הזמנות`);
  });
}

// ----- חלון הזמנה (פרטים/עריכה/פעולות)
function bookingModal(b) {
  const active = ['pending', 'approved'].includes(b.status);
  const m = openModal(html`
    <div class="modal-head"><h2>הזמנה <span class="mono">${b.booking_no}</span> ${badge(b)}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="bm" novalidate><div class="modal-body">
      <div class="form-error hidden" id="bm-err" role="alert"></div>
      <p class="muted small">נוצרה ${fmtDateTimeIL(b.created_at)} ע"י ${b.created_by === 'admin' ? 'הוועד' : 'הדייר'}${b.rules_version ? ` · תקנון גרסה ${b.rules_version} אושר ב-${fmtDateTimeIL(b.rules_accepted_at)}` : ' · ללא אישור תקנון (הוזמן ע"י הוועד)'}
        ${b.decided_by ? ` · טופל ע"י ${b.decided_by}` : ''}${b.cancel_reason ? ` · סיבה: ${b.cancel_reason}` : ''}</p>
      <div class="grid2">
        <label class="field"><span>שם מלא</span><input name="full_name" value="${b.full_name}" required></label>
        <label class="field"><span>טלפון</span><input name="phone" type="tel" value="${b.phone}" required></label>
        <label class="field"><span>דירה</span><input value="${b.apt_number}" readonly></label>
        <label class="field"><span>תאריך</span><input type="date" name="event_date" value="${b.event_date}" required></label>
        <label class="field"><span>שעת התחלה (HH:MM)</span><input name="start" dir="ltr" inputmode="text" value="${fmtMin(b.start_min)}" required></label>
        <label class="field"><span>שעת סיום (HH:MM)</span><input name="end" dir="ltr" inputmode="text" value="${fmtMin(b.end_min)}" required></label>
        <label class="field"><span>סוג אירוע</span><input name="event_type" value="${b.event_type}" required></label>
        <label class="field"><span>משתתפים</span><input type="number" name="guests" min="0" value="${b.guests}"></label>
      </div>
      <label class="field"><span>הערות הדייר</span><textarea name="notes" rows="2">${b.notes || ''}</textarea></label>
      <label class="field"><span>הערות פנימיות (לא נראות לדיירים)</span><textarea name="admin_notes" rows="2">${b.admin_notes || ''}</textarea></label>
      <fieldset class="fieldset"><legend>תשלום ופיקדון (מעקב ידני)</legend><div class="grid2">
        <label class="field"><span>דמי שימוש (₪)</span><input type="number" name="payment_amount" min="0" step="0.01" value="${b.payment_amount}"></label>
        <label class="field"><span>סטטוס תשלום</span><select name="payment_status">${Object.entries(PAY).map(([k, v]) => html`<option value="${k}" ${b.payment_status === k ? 'selected' : ''}>${v}</option>`)}</select></label>
        <label class="field"><span>פיקדון (₪)</span><input type="number" name="deposit_amount" min="0" step="0.01" value="${b.deposit_amount}"></label>
        <label class="field"><span>סטטוס פיקדון</span><select name="deposit_status">${Object.entries(DEP).map(([k, v]) => html`<option value="${k}" ${b.deposit_status === k ? 'selected' : ''}>${v}</option>`)}</select></label>
      </div></fieldset>
    </div>
    <div class="modal-foot">
      <button class="btn btn-primary" type="submit" id="bm-save">שמירת שינויים</button>
      ${b.status === 'pending' ? html`<button type="button" class="btn" data-st="approved">אישור הזמנה</button><button type="button" class="btn btn-danger-outline" data-st="rejected">דחייה</button>` : ''}
      ${['cancelled', 'rejected'].includes(b.status) ? html`<button type="button" class="btn btn-outline" data-st="approved">החזרה לפעילות (מאושרת)</button>` : ''}
      ${active ? html`<button type="button" class="btn btn-danger-outline" data-st="cancelled">ביטול הזמנה</button>` : ''}
    </div></form>`, { cls: 'modal-lg', label: 'פרטי הזמנה' });
  const q = (s) => m.el.querySelector(s), eb = q('#bm-err');
  const show = (t) => { eb.textContent = t; eb.classList.remove('hidden'); eb.scrollIntoView({ block: 'nearest' }); };
  q('#bm').addEventListener('submit', async (e) => {
    e.preventDefault(); eb.classList.add('hidden');
    const f = Object.fromEntries(new FormData(e.target)); const s = parseT(f.start), en = parseT(f.end);
    if (s == null || en == null) return show('שעות לא תקינות. הזינו בפורמט HH:MM');
    await busy(q('#bm-save'), async () => {
      try {
        await A('admin_update_booking', { p_id: b.id, p_data: { full_name: f.full_name, phone: f.phone, event_date: f.event_date, start_min: s, end_min: en, event_type: f.event_type,
          guests: Number(f.guests), notes: f.notes, admin_notes: f.admin_notes, payment_amount: Number(f.payment_amount), payment_status: f.payment_status, deposit_amount: Number(f.deposit_amount), deposit_status: f.deposit_status } });
        m.close(); toast('ההזמנה עודכנה'); afterChange();
      } catch (ex) { if (ex.detail === 'admin_signed_out') { m.close(); err(ex); } else show(ex.message); }
    });
  });
  m.el.addEventListener('click', async (e) => {
    const st = e.target.closest('[data-st]'); if (!st) return;
    await setStatus(b.id, st.dataset.st, () => m.close());
  });
}

async function setStatus(id, status, closeFn) {
  let note = null;
  if (status === 'rejected' || status === 'cancelled') {
    note = await confirmDialog({ title: status === 'rejected' ? 'דחיית הזמנה' : 'ביטול הזמנה', danger: true, ok: status === 'rejected' ? 'דחייה' : 'ביטול ההזמנה', cancel: 'חזרה',
      body: 'המועד ישוחרר לדיירים אחרים. מומלץ לציין סיבה (תוצג לדייר).', input: { label: 'סיבה', textarea: true } });
    if (note === null) return;
  }
  try { await A('admin_set_booking_status', { p_id: id, p_status: status, p_note: note || null }); closeFn && closeFn(); toast({ approved: 'ההזמנה אושרה', rejected: 'ההזמנה נדחתה', cancelled: 'ההזמנה בוטלה' }[status] || 'עודכן'); afterChange(); }
  catch (e) { err(e); }
}
const afterChange = () => { render(); refreshPending(); };

// ----- הזמנה חדשה ע"י הוועד
async function newBookingModal(date) {
  let apts; try { apts = await A('admin_list_apartments'); } catch (e) { return err(e); }
  const f = S.fac;
  const m = openModal(html`<div class="modal-head"><h2>הזמנה חדשה (בשם דייר)</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="nb" novalidate autocomplete="off"><div class="modal-body">
      <div class="form-error hidden" id="nb-err" role="alert"></div>
      <div class="notice">הזמנה שנוצרת ע"י הוועד אינה כפופה למכסות, שעות פעילות ומגבלות מראש – רק לכפילויות וחסימות.</div>
      <div class="grid2">
        <label class="field"><span>מספר דירה (אפשר להקליד כל מספר)</span><input name="apt_number" list="nb-apts" maxlength="10" autocomplete="off" required placeholder="למשל 12">
          <datalist id="nb-apts">${apts.map((a) => html`<option value="${a.number}"></option>`)}</datalist>
          <span class="hint" id="nb-apt-hint">דירה שאינה ברשימה תיווצר אוטומטית.</span></label>
        <label class="field"><span>דייר רשום (לא חובה)</span><select name="resident_id"><option value="">—</option></select></label>
        <label class="field"><span>שם מלא (אפשר להקליד כל שם)</span><input name="full_name" required></label>
        <label class="field"><span>טלפון (לא חובה)</span><input name="phone" type="tel"></label>
        <label class="field"><span>תאריך</span><input type="date" name="event_date" value="${date || ''}" required></label>
        <label class="field"><span>סוג אירוע</span><input name="event_type" required placeholder="למשל יום הולדת" autocomplete="off"></label>
        <label class="field"><span>שעת התחלה</span><input name="start" dir="ltr" inputmode="text" required placeholder="18:00" autocomplete="off"></label>
        <label class="field"><span>שעת סיום</span><input name="end" dir="ltr" inputmode="text" required placeholder="22:00" autocomplete="off"></label>
        <label class="field"><span>משתתפים</span><input type="number" name="guests" min="0" placeholder="0" autocomplete="off"></label>
        <label class="field"><span>סטטוס</span><select name="status"><option value="approved">מאושרת</option><option value="pending">ממתינה לאישור</option></select></label>
      </div>
      <label class="field"><span>הערות פנימיות</span><textarea name="admin_notes" rows="2"></textarea></label>
    </div><div class="modal-foot"><button class="btn btn-primary" type="submit" id="nb-save">יצירת הזמנה</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg', label: 'הזמנה חדשה' });
  const q = (s) => m.el.querySelector(s), form = q('#nb');
  const aptByNum = (n) => apts.find((x) => x.number === String(n).trim());
  form.elements.apt_number.addEventListener('input', (e) => {
    const a = aptByNum(e.target.value);
    q('#nb-apt-hint').textContent = !e.target.value.trim() ? 'דירה שאינה ברשימה תיווצר אוטומטית.' : a ? `דירה קיימת${a.residents.length ? '' : ' (ללא דיירים רשומים)'}` : 'דירה חדשה – תיווצר אוטומטית';
    form.elements.resident_id.innerHTML = '<option value="">—</option>' + (a ? a.residents.map((r) => `<option value="${r.id}">${r.full_name.replace(/</g, '&lt;')}</option>`).join('') : '');
  });
  form.elements.resident_id.addEventListener('change', (e) => {
    const a = aptByNum(form.elements.apt_number.value); const r = a && a.residents.find((x) => x.id === e.target.value);
    if (r) { form.elements.full_name.value = r.full_name; form.elements.phone.value = r.phone || ''; }
  });
  form.addEventListener('submit', async (e) => {
    e.preventDefault(); const eb = q('#nb-err'); eb.classList.add('hidden');
    const v = Object.fromEntries(new FormData(form)); const s = parseT(v.start), en = parseT(v.end);
    const show = (t) => { eb.textContent = t; eb.classList.remove('hidden'); eb.scrollIntoView({ block: 'nearest' }); };
    const num = (v.apt_number || '').trim();
    if (!num) return show('יש להזין מספר דירה'); if (s == null || en == null) return show('שעות לא תקינות (HH:MM)');
    await busy(q('#nb-save'), async () => {
      try {
        let ap = aptByNum(num);
        if (!ap) { ap = await A('admin_upsert_apartment', { p_id: null, p_number: num }); ap = { id: ap.id }; }
        else if (!ap.active) throw new Error('דירה זו מסומנת כלא פעילה – הפעילו אותה במסך "דירות ודיירים"');
        v.apartment_id = ap.id; if (!aptByNum(num)) v.resident_id = '';
        await A('admin_create_booking', { p_data: { facility_id: f.id, apartment_id: v.apartment_id, resident_id: v.resident_id || null, full_name: v.full_name, phone: v.phone, event_date: v.event_date, start_min: s, end_min: en, event_type: v.event_type, guests: Number(v.guests), status: v.status, admin_notes: v.admin_notes } });
        m.close(); toast('ההזמנה נוצרה'); afterChange(); } catch (ex) { show(ex.message); }
    });
  });
}

// ------------------------------------------------------------------ לוח שנה
async function pageCalendar(el) {
  if (!S.cal) { const t = parseYMD(todayStr()); S.cal = { y: t.y, m: t.m }; }
  const { y, m } = S.cal, from = ymd(y, m, 1), to = ymd(y, m, daysInMonth(y, m));
  const [bk, bl] = await Promise.all([
    A('admin_list_bookings', { p_status: 'active', p_from: from, p_to: to, p_facility: S.fac.id, p_limit: 1000, p_sort: 'date_asc' }),
    A('admin_list_blocks', { p_facility: S.fac.id })]);
  S.calData = { bookings: bk.rows, blocks: bl.blocks, recurring: bl.recurring };
  const itemsFor = (d) => ({
    bookings: bk.rows.filter((b) => b.event_date === d),
    blocks: bl.blocks.filter((x) => x.date_from <= d && x.date_to >= d),
    rec: bl.recurring.filter((r) => r.weekday === dow(d) && (!r.valid_from || r.valid_from <= d) && (!r.valid_until || r.valid_until >= d)),
  });
  S.itemsFor = itemsFor;
  const cells = HE_DAYS.map((d) => html`<div class="dh">${d}</div>`);
  for (let i = 0; i < dow(from); i++) cells.push(html`<div class="day empty"></div>`);
  for (let d = 1; d <= daysInMonth(y, m); d++) {
    const date = ymd(y, m, d), it = itemsFor(date);
    cells.push(html`<button class="day ${date < todayStr() ? 'past' : ''} ${date === todayStr() ? 'today' : ''}" data-act="calday" data-date="${date}"><span class="n">${d}</span>
      ${it.bookings.slice(0, 3).map((b) => html`<span class="ev ${b.status}">${fmtMin(b.start_min)} · ד' ${b.apt_number}</span>`)}
      ${it.bookings.length > 3 ? html`<span class="ev blocked">+${it.bookings.length - 3} נוספות</span>` : ''}
      ${it.blocks.length || it.rec.length ? html`<span class="ev blocked">חסום${(it.blocks[0] || it.rec[0]).reason ? ': ' + (it.blocks[0] || it.rec[0]).reason : ''}</span>` : ''}</button>`);
  }
  mount(el, html`<div class="page-head"><h1>לוח שנה</h1>${facSelector()}<button class="btn btn-primary" data-act="newbooking">+ הזמנה חדשה</button></div>
    <div class="cal-toolbar"><button class="btn btn-ghost icon-btn" data-act="cprev" aria-label="חודש קודם">›</button><div class="cal-head grow" style="justify-content:center;margin:0"><div class="title">${HE_MONTHS[m - 1]} ${y}</div></div><button class="btn btn-ghost icon-btn" data-act="cnext" aria-label="חודש הבא">‹</button><button class="btn btn-outline btn-sm" data-act="ctoday">היום</button></div>
    <div class="legend"><span><i style="background:var(--busy-bg)"></i>מאושרת</span><span><i style="background:var(--pend-bg)"></i>ממתינה</span><span><i style="background:var(--gray-bg)"></i>חסום</span></div>
    <div class="cal admin-cal">${cells}</div>`);
}
function dayModal(date) {
  const it = S.itemsFor(date);
  const m = openModal(html`<div class="modal-head"><h2>${fmtDateLong(date)}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body">
      ${it.bookings.length ? it.bookings.map((b) => html`<div class="card" style="margin-bottom:.6rem"><div class="row-wrap"><div class="grow"><b class="ltr">${fmtRange(b.start_min, b.end_min)}</b> ${badge(b)}<br>${b.event_type} · דירה ${b.apt_number} · ${b.full_name} · ${b.guests} משתתפים</div>
        <button class="btn btn-outline btn-sm" data-open="${b.id}">פרטים</button></div></div>`) : html`<p class="muted">אין הזמנות בתאריך זה.</p>`}
      ${[...it.blocks.map((x) => `חסימה: ${x.start_min == null ? 'יום שלם' : fmtRange(x.start_min, x.end_min)}${x.reason ? ' – ' + x.reason : ''}`), ...it.rec.map((x) => `חסימה חוזרת: ${fmtRange(x.start_min, x.end_min)}${x.reason ? ' – ' + x.reason : ''}`)].map((t) => html`<div class="notice">${t}</div>`)}
    </div>
    <div class="modal-foot"><button class="btn btn-primary" data-nb>+ הזמנה ליום זה</button><button class="btn btn-outline" data-blk>חסימת יום זה</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { label: 'יום בלוח' });
  m.el.addEventListener('click', async (e) => {
    const o = e.target.closest('[data-open]');
    if (o) { m.close(); return bookingModal(it.bookings.find((b) => b.id === o.dataset.open)); }
    if (e.target.closest('[data-nb]')) { m.close(); return newBookingModal(date); }
    if (e.target.closest('[data-blk]')) {
      const reason = await confirmDialog({ title: `חסימת ${fmtDateShort(date)}`, ok: 'חסימה', body: 'היום ייחסם להזמנות חדשות.', input: { label: 'סיבה (לא חובה)' } });
      if (reason === null) return;
      try { const r = await A('admin_create_block', { p_facility: S.fac.id, p_from: date, p_reason: reason || null }); m.close(); conflictToast(r); render(); } catch (ex) { err(ex); }
    }
  });
}
const conflictToast = (r) => r.conflicts > 0 ? toast(`החסימה נוצרה, אך קיימות ${r.conflicts} הזמנות פעילות בטווח – יש לטפל בהן ידנית.`, 'err', 9000) : toast('החסימה נוצרה');

// ------------------------------------------------------------------ חסימות
async function pageBlocks(el) {
  const r = await A('admin_list_blocks', { p_facility: S.fac.id });
  mount(el, html`<div class="page-head"><h1>חסימת תאריכים ושעות</h1>${facSelector()}</div>
    <div class="notice">חסימה מונעת הזמנות חדשות בתאריכים/שעות שנבחרו. הזמנות קיימות אינן מבוטלות אוטומטית – אם יש כאלה תוצג אזהרה.</div>
    <div class="grid2" style="align-items:start">
    <form class="card" id="bf1"><h2>חסימה חד-פעמית</h2>
      <div class="row keep"><label class="field"><span>מתאריך</span><input type="date" name="from" required min="${todayStr()}"></label><label class="field"><span>עד תאריך (אופציונלי)</span><input type="date" name="to"></label></div>
      <div class="seg"><label><input type="radio" name="kind" value="full" checked>יום שלם</label><label><input type="radio" name="kind" value="hours">שעות מסוימות</label></div>
      <div class="row keep hidden" id="bf1-h"><label class="field"><span>משעה</span><input name="s" dir="ltr" value="08:00"></label><label class="field"><span>עד שעה</span><input name="e" dir="ltr" value="23:00"></label></div>
      <label class="field"><span>סיבה (לא חובה)</span><input name="reason" maxlength="100" placeholder="למשל: שיפוץ, אסיפת דיירים"></label>
      <button class="btn btn-primary" type="submit">הוספת חסימה</button></form>
    <form class="card" id="bf2"><h2>חסימה חוזרת (כל שבוע)</h2>
      <label class="field"><span>יום בשבוע</span><select name="wd">${HE_DAYS.map((d, i) => html`<option value="${i}">יום ${d}</option>`)}</select></label>
      <div class="row keep"><label class="field"><span>משעה</span><input name="s" dir="ltr" value="00:00"></label><label class="field"><span>עד שעה</span><input name="e" dir="ltr" value="24:00"></label></div>
      <div class="row keep"><label class="field"><span>תקף מתאריך</span><input type="date" name="vf"></label><label class="field"><span>עד תאריך</span><input type="date" name="vu"></label></div>
      <label class="field"><span>סיבה (לא חובה)</span><input name="reason" maxlength="100" placeholder="למשל: סגור בשבת"></label>
      <button class="btn btn-primary" type="submit">הוספת חסימה חוזרת</button></form></div>
    <h2 style="margin-top:1.5rem">חסימות חד-פעמיות</h2>
    ${r.blocks.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>תאריכים</th><th>שעות</th><th>סיבה</th><th></th></tr></thead><tbody>${r.blocks.map((b) => html`<tr>
      <td data-l="תאריכים">${fmtDateShort(b.date_from)}${b.date_to !== b.date_from ? ' עד ' + fmtDateShort(b.date_to) : ''}</td><td data-l="שעות">${b.start_min == null ? 'יום שלם' : fmtRange(b.start_min, b.end_min)}</td>
      <td data-l="סיבה">${b.reason || '—'}</td><td><button class="btn btn-danger-outline btn-sm" data-act="delblock" data-id="${b.id}">הסרה</button></td></tr>`)}</tbody></table></div>` : html`<div class="card empty">אין חסימות.</div>`}
    <h2 style="margin-top:1.5rem">חסימות חוזרות</h2>
    ${r.recurring.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>יום</th><th>שעות</th><th>תוקף</th><th>סיבה</th><th></th></tr></thead><tbody>${r.recurring.map((b) => html`<tr>
      <td data-l="יום">יום ${HE_DAYS[b.weekday]}</td><td data-l="שעות">${b.start_min === 0 && b.end_min === 1440 ? 'כל היום' : fmtRange(b.start_min, b.end_min)}</td>
      <td data-l="תוקף">${b.valid_from ? fmtDateShort(b.valid_from) : 'תמיד'}${b.valid_until ? ' עד ' + fmtDateShort(b.valid_until) : ''}</td><td data-l="סיבה">${b.reason || '—'}</td>
      <td><button class="btn btn-danger-outline btn-sm" data-act="delrec" data-id="${b.id}">הסרה</button></td></tr>`)}</tbody></table></div>` : html`<div class="card empty">אין חסימות חוזרות.</div>`}`);
  const f1 = $('#bf1'), f2 = $('#bf2');
  f1.addEventListener('change', (e) => { if (e.target.name === 'kind') $('#bf1-h').classList.toggle('hidden', e.target.value !== 'hours'); });
  f1.addEventListener('submit', async (e) => {
    e.preventDefault(); const v = Object.fromEntries(new FormData(f1)); let s = null, en = null;
    if (v.kind === 'hours') { s = parseT(v.s); en = parseT(v.e); if (s == null || en == null) return toast('שעות לא תקינות (HH:MM)', 'err'); }
    await busy(f1.querySelector('[type=submit]'), async () => { try { conflictToast(await A('admin_create_block', { p_facility: S.fac.id, p_from: v.from, p_to: v.to || null, p_start_min: s, p_end_min: en, p_reason: v.reason || null })); render(); } catch (ex) { err(ex); } });
  });
  f2.addEventListener('submit', async (e) => {
    e.preventDefault(); const v = Object.fromEntries(new FormData(f2)); const s = parseT(v.s), en = parseT(v.e);
    if (s == null || en == null) return toast('שעות לא תקינות (HH:MM)', 'err');
    await busy(f2.querySelector('[type=submit]'), async () => { try { conflictToast(await A('admin_create_recurring_block', { p_facility: S.fac.id, p_weekday: Number(v.wd), p_start_min: s, p_end_min: en, p_valid_from: v.vf || null, p_valid_until: v.vu || null, p_reason: v.reason || null })); render(); } catch (ex) { err(ex); } });
  });
}

// ------------------------------------------------------------------ דירות ודיירים
const waPhone = (p) => { const d = String(p || '').replace(/[^0-9]/g, ''); return d.startsWith('0') ? '972' + d.slice(1) : d; };
function codeModal({ name, apt, phone, code, title = 'קוד אישי חדש' }) {
  const msg = `שלום ${name}, זהו הקוד האישי שלך להזמנת חדר הדיירים של נמל 12:\nדירה: ${apt}\nקוד: ${code}\nקישור: ${appBase()}`;
  const wa = phone ? `https://wa.me/${waPhone(phone)}?text=${encodeURIComponent(msg)}` : `https://wa.me/?text=${encodeURIComponent(msg)}`;
  const m = openModal(html`<div class="modal-head"><h2>${title}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><p><b>${name}</b> · דירה ${apt}</p><div class="codebox" id="the-code">${code}</div>
      <div class="notice warn" style="margin-top:1rem">הקוד מוצג <b>פעם אחת בלבד</b> ולא נשמר בצורה קריאה. העבירו אותו לדייר עכשיו (אם תאבדו אותו – אפשר להפיק קוד חדש).</div></div>
    <div class="modal-foot"><button class="btn btn-outline" data-copy>העתקת ההודעה</button><a class="btn btn-wa" target="_blank" rel="noopener" href="${wa}">שליחה בוואטסאפ</a><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-sm', label: title });
  m.el.querySelector('[data-copy]').addEventListener('click', async () => toast((await copyText(msg)) ? 'ההודעה הועתקה' : 'ההעתקה נכשלה', 'ok'));
}

let resFilter = '';
async function pageResidents(el) {
  S.apts = await A('admin_list_apartments');
  mount(el, html`<div class="page-head"><h1>דירות ודיירים</h1>${isOwner() ? html`<button class="btn btn-outline" data-act="verifyall">אימות כל הדיירים</button>` : ''}<button class="btn btn-outline" data-act="import">ייבוא רשימה</button><button class="btn btn-primary" data-act="addapt">+ הוספת דירה</button></div>
    <label class="field"><span class="sr-only">חיפוש</span><input type="search" id="res-q" placeholder="חיפוש לפי מספר דירה, שם או טלפון…" value="${resFilter}"></label>
    <p class="muted small" id="res-count"></p><div id="res-list" class="blist"></div>`);
  const draw = () => {
    const q = resFilter.trim().toLowerCase();
    const list = S.apts.filter((a) => !q || a.number.toLowerCase().includes(q) || a.residents.some((r) => r.full_name.toLowerCase().includes(q) || (r.phone || '').includes(q)));
    $('#res-count').textContent = `${list.length} דירות`;
    mount($('#res-list'), list.length ? html`${list.map((a) => html`<article class="card apt-card"><h3>דירה ${a.number} ${a.active ? '' : html`<span class="badge cancelled">מושבתת</span>`}${a.is_demo ? html`<span class="badge pending">דוגמה</span>` : ''}
      <span class="muted small" style="font-weight:400;margin-inline-start:auto">${a.bookings_future} עתידיות · ${a.bookings_total} סה"כ</span></h3>
      ${a.notes ? html`<p class="muted small">${a.notes}</p>` : ''}
      ${a.residents.length ? a.residents.map((r) => html`<div class="res-row"><div class="grow"><b>${r.full_name}</b> ${r.blocked ? html`<span class="badge rejected">חסום להזמנות</span>` : ''} ${!('verified' in r) ? '' : r.verified ? html`<span class="badge approved" title="אומת ע&quot;י ${r.verified_by || ''}">✔ מאומת להצבעות</span>` : html`<span class="badge pending">ממתין לאימות להצבעות</span>`}<br><span class="muted small"><span class="ltr">${r.phone || 'ללא טלפון'}</span>${r.email ? html` · <span class="ltr">${r.email}</span>` : ''}${r.last_login_at ? ` · כניסה אחרונה ${fmtDateTimeIL(r.last_login_at)}` : ' · טרם נכנס'}${r.blocked && r.blocked_reason ? ` · ${r.blocked_reason}` : ''}</span></div>
        <button class="btn btn-outline btn-sm" data-act="newcode" data-id="${r.id}" data-name="${r.full_name}" data-apt="${a.number}" data-phone="${r.phone || ''}">קוד חדש</button>
        ${'verified' in r ? html`<button class="btn ${r.verified ? 'btn-ghost' : 'btn-primary'} btn-sm" data-act="verifyres" data-id="${r.id}" data-on="${r.verified ? '0' : '1'}" data-name="${r.full_name}" data-apt="${a.number}">${r.verified ? 'ביטול אימות' : 'אימות לדירה'}</button>` : ''}
        <button class="btn btn-ghost btn-sm" data-act="editres" data-id="${r.id}" data-apt-id="${a.id}">עריכה</button>
        <button class="btn ${r.blocked ? 'btn-outline' : 'btn-danger-outline'} btn-sm" data-act="blockres" data-id="${r.id}" data-apt-id="${a.id}">${r.blocked ? 'שחרור חסימה' : 'חסימה'}</button></div>`) : html`<p class="muted small">אין דיירים רשומים בדירה.</p>`}
      <div class="row-wrap" style="margin-top:.6rem"><button class="btn btn-outline btn-sm" data-act="addres" data-apt-id="${a.id}">+ הוספת דייר</button>
        <button class="btn btn-ghost btn-sm" data-act="editapt" data-id="${a.id}">עריכת דירה</button></div></article>`)}` : html`<div class="card empty">לא נמצאו דירות. הוסיפו דירה או ייבאו רשימה.</div>`);
  };
  $('#res-q').addEventListener('input', (e) => { resFilter = e.target.value; draw(); });
  draw();
}
const aptById = (id) => S.apts.find((a) => a.id === id);

function aptModal(a) {
  const m = openModal(html`<div class="modal-head"><h2>${a ? `עריכת דירה ${a.number}` : 'הוספת דירה'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="af"><div class="modal-body"><label class="field"><span>מספר דירה</span><input name="number" required maxlength="10" value="${a ? a.number : ''}"></label>
      <label class="field"><span>הערות (לא חובה)</span><input name="notes" maxlength="200" value="${a ? a.notes || '' : ''}"></label>
      ${a ? html`<label class="check"><input type="checkbox" name="active" ${a.active ? 'checked' : ''}><span>דירה פעילה (דירה מושבתת לא יכולה להתחבר)</span></label>` : ''}</div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${a ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקת דירה</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-sm' });
  m.el.querySelector('#af').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    try { await A('admin_upsert_apartment', { p_id: a ? a.id : null, p_number: f.number.value, p_notes: f.notes.value, p_active: a ? f.active.checked : true }); m.close(); toast('נשמר'); render(); } catch (ex) { toast(ex.message, 'err'); }
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת דירה ${a.number}`, danger: true, ok: 'מחיקה', body: 'הדירה וכל הדיירים שלה יימחקו. לא ניתן למחוק דירה שיש לה הזמנות (אפשר להשבית אותה).' }))) return;
    try { await A('admin_delete_apartment', { p_id: a.id }); m.close(); toast('הדירה נמחקה'); render(); } catch (ex) { toast(ex.message, 'err'); }
  });
}

function residentModal(aptId, r) {
  const a = aptById(aptId); const full = r && a.residents.find((x) => x.id === r);
  const m = openModal(html`<div class="modal-head"><h2>${full ? 'עריכת דייר' : `הוספת דייר לדירה ${a.number}`}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="rf"><div class="modal-body"><label class="field"><span>שם מלא</span><input name="name" required value="${full ? full.full_name : ''}"></label>
      <label class="field"><span>טלפון (לשליחת הקוד בוואטסאפ)</span><input name="phone" type="tel" value="${full ? full.phone || '' : ''}"></label>
      <label class="field"><span>אימייל (אופציונלי, להתראות בעתיד)</span><input name="email" type="email" dir="ltr" value="${full ? full.email || '' : ''}"></label>
      ${full ? html`<label class="field"><span>סיבת חסימה (אם הדייר חסום)</span><input name="reason" value="${full.blocked_reason || ''}"></label>` : html`<p class="muted small">לאחר השמירה יופק קוד אישי בן 6 ספרות.</p>`}</div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${full ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקת דייר</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-sm' });
  m.el.querySelector('#rf').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    try {
      const res = await A('admin_upsert_resident', { p_id: full ? full.id : null, p_apartment: aptId, p_full_name: f.name.value, p_phone: f.phone.value || null, p_email: f.email.value || null, p_blocked: full ? full.blocked : false, p_blocked_reason: full ? f.reason.value || null : null });
      m.close(); render();
      if (res.code) codeModal({ name: f.name.value, apt: a.number, phone: f.phone.value, code: res.code, title: 'הדייר נוסף – קוד אישי' }); else toast('נשמר');
    } catch (ex) { toast(ex.message, 'err'); }
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת ${full.full_name}`, danger: true, ok: 'מחיקה', body: 'הדייר יימחק ולא יוכל להתחבר. ההזמנות ההיסטוריות שלו נשמרות.' }))) return;
    try { await A('admin_delete_resident', { p_id: full.id }); m.close(); toast('נמחק'); render(); } catch (ex) { toast(ex.message, 'err'); }
  });
}

function importModal() {
  const m = openModal(html`<div class="modal-head"><h2>ייבוא דיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="imf"><div class="modal-body"><p>הדביקו שורה לכל דייר בפורמט: <b>מספר דירה, שם מלא, טלפון, אימייל</b> (טלפון ואימייל אופציונליים). אפשר להדביק ישירות מאקסל.</p>
      <textarea name="t" rows="9" dir="rtl" placeholder="1, ישראל ישראלי, 050-1234567&#10;2, רונית כהן, 052-7654321" required></textarea>
      <p class="muted small">דירות שאינן קיימות ייווצרו אוטומטית. לכל דייר יופק קוד אישי – הקודים יוצגו פעם אחת בלבד.</p></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">ייבוא והפקת קודים</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg' });
  m.el.querySelector('#imf').addEventListener('submit', async (e) => {
    e.preventDefault();
    const rows = e.target.elements.t.value.split(/\r?\n/).map((l) => l.trim()).filter(Boolean).map((l) => { const p = l.split(/\t|,|;/).map((x) => x.trim()); return { apt: p[0], name: p[1], phone: p[2] || '', email: p[3] || '' }; });
    if (!rows.length) return;
    try {
      const out = await A('admin_import_residents', { p_rows: rows }); render();
      m.set(html`<div class="modal-head"><h2>נוספו ${out.length} דיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
        <div class="modal-body"><div class="notice warn">שמרו את הקודים עכשיו – הם לא יוצגו שוב.</div>
        <div class="tbl-wrap"><table><thead><tr><th>דירה</th><th>שם</th><th>טלפון</th><th>קוד</th></tr></thead><tbody>${out.map((r) => html`<tr><td>${r.apt}</td><td>${r.name}</td><td class="ltr">${r.phone || ''}</td><td><b class="mono">${r.code}</b></td></tr>`)}</tbody></table></div></div>
        <div class="modal-foot"><button class="btn btn-primary" data-dl>הורדת קובץ CSV עם הקודים</button><button class="btn btn-ghost" data-close>סגירה</button></div>`);
      m.el.querySelector('[data-dl]').addEventListener('click', () => downloadFile(`nemal12-codes-${todayStr()}.csv`, toCSV([['דירה', 'שם', 'טלפון', 'קוד אישי'], ...out.map((r) => [r.apt, r.name, r.phone || '', r.code])]), 'text/csv;charset=utf-8'));
    } catch (ex) { toast(ex.message, 'err', 8000); }
  });
}

// ------------------------------------------------------------------ תקנון
async function pageRules(el) {
  const r = await rpc('get_rules');
  mount(el, html`<div class="page-head"><h1>תקנון חדר הדיירים</h1></div>
    <div class="notice">גרסה נוכחית: <b>${r.version}</b> (פורסמה ${fmtDateTimeIL(r.created_at)}). כל שינוי מפורסם כגרסה חדשה; כל הזמנה שומרת את הגרסה שהדייר אישר ואת מועד האישור.</div>
    <form class="card rules-edit" id="rf"><label class="field"><span>סעיפי התקנון – סעיף בכל שורה</span><textarea name="t" rows="14">${r.items.join('\n')}</textarea>
      <span class="hint">אפשר להוסיף, לערוך ולמחוק סעיפים. שורות ריקות יוסרו.</span></label>
      <button class="btn btn-primary" type="submit">פרסום גרסה חדשה</button></form>`);
  $('#rf').addEventListener('submit', async (e) => {
    e.preventDefault(); const items = e.target.elements.t.value.split(/\r?\n/).map((x) => x.trim()).filter(Boolean);
    if (!(await confirmDialog({ title: 'פרסום תקנון חדש', ok: 'פרסום', body: `יפורסמו ${items.length} סעיפים כגרסה ${r.version + 1}. דיירים יצטרכו לאשר את הגרסה החדשה בהזמנה הבאה.` }))) return;
    try { const v = await A('admin_publish_rules', { p_items: items }); toast(`גרסה ${v.version} פורסמה`); render(); } catch (ex) { err(ex); }
  });
}

// ------------------------------------------------------------------ הגדרות
const MODES = { both: 'הדייר בוחר: טווח שעות או יום שלם', hours: 'טווח שעות בלבד', full_day: 'יום שלם בלבד' };
async function pageSettings(el) {
  const [facs, app0] = await Promise.all([A('admin_list_facilities'), A('admin_get_app_settings')]);
  S.facs = facs; S.fac = facs.find((f) => f.id === S.fac.id) || facs[0]; const f = S.fac;
  const num = (name, label, v, o = {}) => html`<label class="field"><span>${label}</span><input type="number" name="${name}" value="${v}" min="${o.min ?? 0}" ${o.step ? raw(`step="${Number(o.step)}"`) : ''} required>${o.hint ? html`<span class="hint">${o.hint}</span>` : ''}</label>`;
  const chk = (name, label, v, hint) => html`<label class="check" style="margin-bottom:1rem"><input type="checkbox" name="${name}" ${v ? 'checked' : ''}><span><b>${label}</b>${hint ? html`<br><span class="muted small">${hint}</span>` : ''}</span></label>`;
  mount(el, html`<div class="page-head"><h1>הגדרות</h1>${facSelector()}<button class="btn btn-outline btn-sm" data-act="addfac">+ מתקן נוסף</button></div>
    <form id="ff"><fieldset class="fieldset"><legend>${f.name}</legend><div class="grid2">
      <label class="field"><span>שם המתקן</span><input name="name" value="${f.name}" required></label>
      <label class="field"><span>תיאור</span><input name="description" value="${f.description || ''}"></label></div>
      ${chk('active', 'המתקן פעיל ומוצג לדיירים', f.active)}</fieldset>
    <fieldset class="fieldset"><legend>שעות ומשך</legend><div class="grid2">
      <label class="field"><span>שעת פתיחה (HH:MM)</span><input name="open" dir="ltr" value="${fmtMin(f.open_min)}" required></label>
      <label class="field"><span>שעת סגירה (HH:MM, עד 24:00)</span><input name="close" dir="ltr" value="${fmtMin(f.close_min)}" required></label>
      <label class="field"><span>סוג הזמנה</span><select name="booking_mode">${Object.entries(MODES).map(([k, v]) => html`<option value="${k}" ${f.booking_mode === k ? 'selected' : ''}>${v}</option>`)}</select></label>
      <label class="field"><span>רזולוציית שעות</span><select name="time_step_min">${[15, 30, 60].map((n) => html`<option value="${n}" ${f.time_step_min === n ? 'selected' : ''}>${n} דקות</option>`)}</select></label>
      ${num('max_duration_h', 'משך הזמנה מקסימלי (שעות)', f.max_duration_min / 60, { step: '0.5', min: 0.5, hint: 'חל על הזמנת שעות (לא על יום שלם)' })}
      ${num('buffer_min', 'זמן ניקיון מינימלי בין הזמנות (דקות)', f.buffer_min)}
      ${num('max_guests', 'מספר משתתפים מקסימלי', f.max_guests, { min: 1 })}</div></fieldset>
    <fieldset class="fieldset"><legend>מכסות ומועדים</legend><div class="grid2">
      ${num('max_bookings_per_apt_month', 'הזמנות מקסימליות לדירה בחודש', f.max_bookings_per_apt_month, { hint: '0 = ללא הגבלה. נספרות הזמנות פעילות בחודש האירוע' })}
      ${num('max_advance_days', 'כמה ימים מראש ניתן להזמין', f.max_advance_days)}
      ${num('min_advance_hours', 'מינימום שעות מראש להזמנה', f.min_advance_hours)}
      ${num('cancel_deadline_hours', 'ביטול/עריכה עד X שעות לפני האירוע', f.cancel_deadline_hours, { hint: 'אחרי מועד זה רק הוועד יכול לבטל' })}</div>
      ${chk('allow_resident_edit', 'לאפשר לדיירים לערוך הזמנה בעצמם', f.allow_resident_edit)}
      ${chk('allow_short_notice', 'לאפשר בקשה בהתראה קצרה (פחות מהמינימום שעות מראש)', f.allow_short_notice, 'דייר יוכל לשלוח בקשה גם למועד קרוב יותר – היא תמיד תמתין לאישור ידני שלכם, גם כשהאישור האוטומטי פעיל, ותסומן בהערות הניהול. לא ניתן להזמין מועד שכבר עבר.')}</fieldset>
    <fieldset class="fieldset"><legend>אישור ותשלום</legend>
      ${chk('require_approval', 'נדרש אישור ועד הבית', f.require_approval, 'כשכבוי – הזמנות מאושרות אוטומטית. הזמנה שנערכה ע"י דייר חוזרת לאישור כשהאישור נדרש')}
      ${chk('payment_required', 'הזמנה כרוכה בתשלום / פיקדון', f.payment_required, 'המערכת עוקבת אחר הסטטוס ידנית – אין סליקה אוטומטית')}
      <div class="grid2">${num('fee_amount', 'דמי שימוש (₪)', f.fee_amount, { step: '0.01' })}${num('deposit_amount', 'פיקדון (₪)', f.deposit_amount, { step: '0.01' })}</div>
      <label class="field"><span>הוראות תשלום (יוצגו לדייר)</span><textarea name="payment_instructions" rows="2" placeholder="למשל: העברה בביט למספר 050-0000000">${f.payment_instructions || ''}</textarea></label></fieldset>
    <button class="btn btn-primary" type="submit" id="ff-save">שמירת הגדרות המתקן</button></form>
    <form id="af2" style="margin-top:2rem"><fieldset class="fieldset"><legend>הודעות וטקסטים כלליים</legend>
      <label class="field"><span>הודעה כללית במסך הראשי (ריק = ללא הודעה)</span><textarea name="announcement" rows="2" maxlength="500">${app0.announcement || ''}</textarea></label>
      <label class="field"><span>פרטי קשר לוועד (מופיע בתחתית האתר)</span><input name="contact_info" maxlength="300" value="${app0.contact_info || ''}"></label>
      <label class="field"><span>שם הבניין</span><input name="building_name" maxlength="60" value="${app0.building_name || 'נמל 12'}"></label></fieldset>
      <button class="btn btn-primary" type="submit">שמירת הודעות</button></form>
    <form id="af3" style="margin-top:2rem"><fieldset class="fieldset"><legend>הרשמת דיירים</legend>
      <label class="field"><span>מצב הרשמה עצמית</span><select name="registration_mode">
        <option value="open"${app0.registration_mode === 'code' || app0.registration_mode === 'off' ? '' : ' selected'}>פתוחה – כל מי שיש לו את הקישור יכול להירשם</option>
        <option value="code"${app0.registration_mode === 'code' ? ' selected' : ''}>דורשת קוד בניין (מפרסמים פעם אחת בקבוצה)</option>
        <option value="off"${app0.registration_mode === 'off' ? ' selected' : ''}>כבויה – רק הוועד מוסיף דיירים</option></select>
        <span class="hint">בהרשמה פתוחה כל אחד יכול להירשם ולהזמין על שם כל דירה. אם חשוב לכם לשלוט – הפעילו "נדרש אישור ועד הבית" בהגדרות המתקן, או עברו לקוד בניין.</span></label>
      <label class="field"><span>קוד בניין</span><input name="building_code" maxlength="32" autocomplete="off" value="${app0.building_code || ''}"><span class="hint">נדרש רק במצב "קוד בניין". 4-32 תווים. אפשר להחליף בכל עת.</span></label></fieldset>
      <fieldset class="fieldset"><legend>חיווי ליומן גוגל</legend>
        <p class="muted">בכל הזמנה, עדכון או ביטול – אירוע מתווסף/מתעדכן ביומן הגוגל שלכם ונשלח אליכם מייל. ההגדרה חד-פעמית (ראו README, פרק "חיווי ליומן גוגל").</p>
        <label class="field"><span>כתובת Web App של Google Apps Script</span><input name="notify_webhook_url" dir="ltr" maxlength="500" placeholder="https://script.google.com/macros/s/.../exec" value="${app0.notify_webhook_url || ''}"></label>
        <label class="field"><span>סוד משותף (אותו ערך שהוגדר כ-SECRET בסקריפט)</span><input name="notify_webhook_secret" dir="ltr" maxlength="100" autocomplete="off" value="${app0.notify_webhook_secret || ''}"></label></fieldset>
      <button class="btn btn-primary" type="submit">שמירת הגדרות הרשמה ויומן</button></form>`);
  $('#ff').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements; const o = parseT(v.open.value), c = parseT(v.close.value);
    if (o == null || c == null) return toast('שעות פתיחה/סגירה לא תקינות (HH:MM)', 'err');
    const p = { name: v.name.value, description: v.description.value, active: v.active.checked, open_min: o, close_min: c, booking_mode: v.booking_mode.value, time_step_min: Number(v.time_step_min.value),
      max_duration_min: Math.round(Number(v.max_duration_h.value) * 60), buffer_min: Number(v.buffer_min.value), max_guests: Number(v.max_guests.value),
      max_bookings_per_apt_month: Number(v.max_bookings_per_apt_month.value), max_advance_days: Number(v.max_advance_days.value), min_advance_hours: Number(v.min_advance_hours.value), allow_short_notice: v.allow_short_notice.checked,
      cancel_deadline_hours: Number(v.cancel_deadline_hours.value), allow_resident_edit: v.allow_resident_edit.checked, require_approval: v.require_approval.checked,
      payment_required: v.payment_required.checked, fee_amount: Number(v.fee_amount.value), deposit_amount: Number(v.deposit_amount.value), payment_instructions: v.payment_instructions.value };
    await busy($('#ff-save'), async () => { try { await A('admin_update_facility', { p_id: f.id, p }); toast('ההגדרות נשמרו והן חלות מיד'); render(); } catch (ex) { err(ex); } });
  });
  $('#af2').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements;
    try { await A('admin_update_app_settings', { p: { announcement: v.announcement.value, contact_info: v.contact_info.value, building_name: v.building_name.value } }); toast('נשמר'); } catch (ex) { err(ex); }
  });
  $('#af3').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements;
    try { await A('admin_update_app_settings', { p: { registration_mode: v.registration_mode.value, building_code: v.building_code.value, notify_webhook_url: v.notify_webhook_url.value, notify_webhook_secret: v.notify_webhook_secret.value } }); toast('נשמר'); } catch (ex) { err(ex); }
  });
}

// ------------------------------------------------------------------ יומן פעילות
const AL = { 'booking.create': 'יצירת הזמנה', 'booking.update': 'עדכון הזמנה', 'booking.cancel': 'ביטול הזמנה (ע"י דייר)', 'booking.status.approved': 'אישור הזמנה', 'booking.status.rejected': 'דחיית הזמנה', 'booking.status.cancelled': 'ביטול הזמנה (ע"י ועד)', 'booking.status.pending': 'החזרה להמתנה',
  'block.create': 'הוספת חסימה', 'block.delete': 'הסרת חסימה', 'block.recurring.create': 'הוספת חסימה חוזרת', 'block.recurring.delete': 'הסרת חסימה חוזרת', 'apartment.create': 'הוספת דירה', 'apartment.update': 'עדכון דירה', 'apartment.delete': 'מחיקת דירה',
  'resident.create': 'הוספת דייר', 'resident.update': 'עדכון דייר', 'resident.block': 'חסימת דייר', 'resident.delete': 'מחיקת דייר', 'resident.reset_code': 'איפוס קוד אישי', 'resident.import': 'ייבוא דיירים', 'resident.register': 'הרשמה עצמית של דייר',
  'rules.publish': 'פרסום תקנון', 'facility.update': 'עדכון הגדרות מתקן', 'facility.create': 'הוספת מתקן', 'settings.update': 'עדכון הודעות', 'admin.add': 'הוספת מנהל', 'admin.enable': 'הפעלת מנהל', 'admin.disable': 'השבתת מנהל', 'backup.restore': 'שחזור מגיבוי', 'demo.remove': 'הסרת נתוני דוגמה' };
let actQ = '', actOff = 0;
async function pageActivity(el) {
  mount(el, html`<div class="page-head"><h1>יומן פעילות</h1></div><form class="filters" id="af3"><label class="field" style="flex:3"><span>חיפוש</span><input type="search" name="q" value="${actQ}" placeholder="פעולה, משתמש, מספר הזמנה…"></label><button class="btn btn-primary">חיפוש</button></form><div id="act"></div>`);
  $('#af3').addEventListener('submit', (e) => { e.preventDefault(); actQ = new FormData(e.target).get('q'); actOff = 0; loadAct(); });
  await loadAct();
}
async function loadAct() {
  const r = await A('admin_activity', { p_limit: 50, p_offset: actOff, p_q: actQ || null });
  const pages = Math.max(1, Math.ceil(r.total / 50)), cur = Math.floor(actOff / 50) + 1;
  mount($('#act'), html`<div class="tbl-wrap cards"><table><thead><tr><th>זמן</th><th>מבצע</th><th>פעולה</th><th>פרטים</th></tr></thead><tbody>
    ${r.rows.map((x) => html`<tr><td data-l="זמן" style="white-space:nowrap">${fmtDateTimeIL(x.at)}</td><td data-l="מבצע">${x.actor_type === 'admin' ? '🛡️' : x.actor_type === 'resident' ? '🏠' : '⚙️'} ${x.actor || ''}</td>
      <td data-l="פעולה">${AL[x.action] || x.action}</td><td data-l="פרטים"><code>${JSON.stringify(x.details).slice(0, 220)}</code></td></tr>`)}</tbody></table></div>
    <div class="pager"><button class="btn btn-ghost btn-sm" data-act="apage" data-d="-1" ${cur <= 1 ? 'disabled' : ''}>הקודם</button><span>עמוד ${cur} מתוך ${pages} · ${r.total} רשומות</span><button class="btn btn-ghost btn-sm" data-act="apage" data-d="1" ${cur >= pages ? 'disabled' : ''}>הבא</button></div>`);
}

// ------------------------------------------------------------------ מנהלים
async function pageAdmins(el) {
  const list = await A('admin_list_admins');
  mount(el, html`<div class="page-head"><h1>מנהלים</h1></div>
    <div class="tbl-wrap cards"><table><thead><tr><th>שם</th><th>אימייל</th><th>תפקיד</th><th>סטטוס</th><th></th></tr></thead><tbody>${list.map((a) => html`<tr>
      <td data-l="שם">${a.name}${a.user_id === S.me.user_id ? ' (אתם)' : ''}</td><td data-l="אימייל" class="ltr">${a.email || ''}</td><td data-l="תפקיד">${a.role === 'owner' ? 'מנהל ראשי' : 'מנהל'}</td>
      <td data-l="סטטוס">${a.active ? html`<span class="badge approved">פעיל</span>` : html`<span class="badge cancelled">מושבת</span>`}</td>
      <td>${isOwner() && a.user_id !== S.me.user_id ? html`<button class="btn btn-ghost btn-sm" data-act="admtoggle" data-id="${a.user_id}" data-on="${a.active ? '0' : '1'}">${a.active ? 'השבתה' : 'הפעלה'}</button>` : ''}</td></tr>`)}</tbody></table></div>
    ${isOwner() ? html`<form class="card" id="addadm" style="margin-top:1.2rem;max-width:560px"><h2>הוספת מנהל</h2>
      <div class="notice">שלב 1: ב-Supabase ← Authentication ← Users ← <b>Add user</b> (סמנו Auto Confirm). שלב 2: הזינו כאן את אותו אימייל.</div>
      <label class="field"><span>אימייל</span><input type="email" name="email" required dir="ltr"></label>
      <label class="field"><span>שם</span><input name="name" required></label>
      <label class="field"><span>תפקיד</span><select name="role"><option value="admin">מנהל</option><option value="owner">מנהל ראשי (גיבוי, ניהול מנהלים)</option></select></label>
      <button class="btn btn-primary">הוספה</button></form>` : ''}
    <form class="card" id="chpw" style="margin-top:1.2rem;max-width:560px"><h2>שינוי הסיסמה שלי</h2>
      <label class="field"><span>סיסמה חדשה (לפחות 8 תווים)</span><input type="password" name="p" minlength="8" autocomplete="new-password" required></label><button class="btn btn-outline">עדכון סיסמה</button></form>`);
  const add = $('#addadm');
  if (add) add.addEventListener('submit', async (e) => { e.preventDefault(); const v = Object.fromEntries(new FormData(add)); try { await A('admin_add_admin', { p_email: v.email, p_name: v.name, p_role: v.role }); toast('המנהל נוסף'); render(); } catch (ex) { err(ex); } });
  $('#chpw').addEventListener('submit', async (e) => { e.preventDefault(); try { await adminAuth.changePassword(new FormData(e.target).get('p')); toast('הסיסמה עודכנה'); e.target.reset(); } catch (ex) { err(ex); } });
}

// ------------------------------------------------------------------ גיבוי ושחזור
async function pageBackup(el) {
  if (!isOwner()) { mount(el, html`<div class="card"><p>הגיבוי והשחזור זמינים למנהל ראשי בלבד.</p></div>`); return; }
  mount(el, html`<div class="page-head"><h1>גיבוי ושחזור</h1></div>
    <div class="card" style="margin-bottom:1rem"><h2>הורדת גיבוי</h2><p>קובץ JSON עם כל הנתונים: הזמנות, דירות, דיירים (הקודים שמורים מוצפנים), הגדרות, תקנון, חסימות ויומן פעילות. מומלץ לגבות אחת לחודש ולשמור במקום בטוח. <b>הקובץ מכיל פרטים אישיים – שמרו אותו בזהירות.</b></p>
      <button class="btn btn-primary" data-act="backup">הורדת גיבוי עכשיו</button></div>
    <div class="card" style="margin-bottom:1rem"><h2>שחזור מגיבוי</h2><div class="notice bad"><b>זהירות:</b> שחזור מוחק את כל הנתונים הנוכחיים ומחליף אותם בתוכן הקובץ. כל הדיירים המחוברים ינותקו (הקודים שלהם יישארו תקפים). מנהלים לא מושפעים.</div>
      <label class="field"><span>קובץ גיבוי (.json)</span><input type="file" id="rfile" accept=".json,application/json"></label><button class="btn btn-danger" data-act="restore">שחזור</button></div>
    <div class="card"><h2>נתוני דוגמה</h2><p>הסרת דירות 901–906, הדיירים וההזמנות שנוצרו מנתוני הדוגמה. מומלץ לבצע לפני תחילת שימוש אמיתי.</p><button class="btn btn-danger-outline" data-act="demo">הסרת נתוני דוגמה</button></div>`);
}

// ------------------------------------------------------------------ ניתוב אירועים
const PAGE_FN = { dashboard: pageDashboard, bookings: pageBookings, calendar: pageCalendar, blocks: pageBlocks, residents: pageResidents, votes: pageVotes, rules: pageRules, settings: pageSettings, activity: pageActivity, admins: pageAdmins, backup: pageBackup };
initAdminVotes({ err, S, render: () => render() });
const findB = (d) => { try { return JSON.parse(d.b); } catch { return null; } };

onActions(document, {
  logout: async () => { await adminAuth.signOut(); S.me = null; showLogin('התנתקתם בהצלחה'); },
  go: (d) => { location.hash = `#/${d.p}`; },
  newbooking: () => newBookingModal(),
  open: (d, t) => { const b = findB(t.dataset); if (b) bookingModal(b); },
  approve: (d) => setStatus(d.id, 'approved'),
  reject: (d) => setStatus(d.id, 'rejected'),
  csv: (d, t) => exportCSV(t),
  bpage: (d) => { BF.offset = Math.max(0, BF.offset + Number(d.d) * PAGE_SIZE); loadBookings(); },
  apage: (d) => { actOff = Math.max(0, actOff + Number(d.d) * 50); loadAct(); },
  cprev: () => { S.cal.m--; if (S.cal.m < 1) { S.cal.m = 12; S.cal.y--; } render(); },
  cnext: () => { S.cal.m++; if (S.cal.m > 12) { S.cal.m = 1; S.cal.y++; } render(); },
  ctoday: () => { S.cal = null; render(); },
  calday: (d) => dayModal(d.date),
  delblock: async (d) => { if (await confirmDialog({ title: 'הסרת חסימה', ok: 'הסרה', body: 'התאריך/השעות ייפתחו שוב להזמנות.' })) { try { await A('admin_delete_block', { p_id: d.id }); toast('החסימה הוסרה'); render(); } catch (e) { err(e); } } },
  delrec: async (d) => { if (await confirmDialog({ title: 'הסרת חסימה חוזרת', ok: 'הסרה' })) { try { await A('admin_delete_recurring_block', { p_id: d.id }); toast('החסימה הוסרה'); render(); } catch (e) { err(e); } } },
  addapt: () => aptModal(null), editapt: (d) => aptModal(aptById(d.id)),
  addres: (d) => residentModal(d.aptId), editres: (d) => residentModal(d.aptId, d.id),
  blockres: async (d) => {
    const a = aptById(d.aptId), r = a.residents.find((x) => x.id === d.id), block = !r.blocked;
    const reason = block ? await confirmDialog({ title: `חסימת ${r.full_name}`, danger: true, ok: 'חסימה', body: 'הדייר לא יוכל לבצע הזמנות חדשות (הזמנות קיימות לא יבוטלו).', input: { label: 'סיבה (לא חובה)' } }) : '';
    if (reason === null) return;
    try { await A('admin_upsert_resident', { p_id: r.id, p_apartment: a.id, p_full_name: r.full_name, p_phone: r.phone, p_email: r.email, p_blocked: block, p_blocked_reason: reason || null }); toast(block ? 'הדייר נחסם' : 'החסימה הוסרה'); render(); } catch (e) { err(e); }
  },
  verifyres: async (d) => {
    const on = d.on === '1';
    if (!(await confirmDialog({ title: on ? `אימות ${d.name}` : `ביטול אימות ${d.name}`, ok: on ? 'אימות' : 'ביטול אימות', danger: !on,
      body: on ? `לאמת ש"${d.name}" אכן מתגורר/ת בדירה ${d.apt}? רק דיירים מאומתים יכולים להצביע, וכל דירה מקבלת קול אחד.` : 'הדייר לא יוכל להצביע עד לאימות מחדש.' }))) return;
    try { await A('admin_set_resident_verified', { p_id: d.id, p_verified: on }); toast(on ? 'הדייר אומת' : 'האימות בוטל'); render(); } catch (e) { err(e); }
  },
  verifyall: async () => {
    if (!isOwner()) return toast('פעולה זו זמינה למנהל ראשי בלבד', 'err');
    if (!(await confirmDialog({ title: 'אימות כל הדיירים', ok: 'אימות כולם', body: 'כל הדיירים הרשומים כרגע יסומנו כמאומתים להצבעות. השתמשו בזה רק אם בדקתם שהרשימה נכונה (במיוחד אם קיימת הרשמה עצמית פתוחה).' }))) return;
    try { const n = await A('admin_verify_all_residents'); toast(`אומתו ${n} דיירים`); render(); } catch (e) { err(e); }
  },
  newcode: async (d) => {
    if (!(await confirmDialog({ title: `קוד חדש ל${d.name}`, ok: 'הפקת קוד', body: 'הקוד הישן יפסיק לעבוד והדייר ינותק מכל המכשירים.' }))) return;
    try { const r = await A('admin_reset_code', { p_id: d.id }); codeModal({ name: d.name, apt: d.apt, phone: d.phone, code: r.code }); } catch (e) { err(e); }
  },
  import: () => importModal(),
  addfac: async () => { const n = await confirmDialog({ title: 'הוספת מתקן', ok: 'יצירה', body: 'מתקן חדש (למשל "מועדון", "חדר כושר") נוצר עם הגדרות ברירת מחדל שאפשר לשנות.', input: { label: 'שם המתקן', required: true } }); if (!n) return; try { const f = await A('admin_create_facility', { p_name: n }); S.facs.push(f); S.fac = f; toast('המתקן נוצר – עדכנו את ההגדרות שלו'); render(); } catch (e) { err(e); } },
  admtoggle: async (d) => { try { await A('admin_set_admin_active', { p_user: d.id, p_active: d.on === '1' }); toast('עודכן'); render(); } catch (e) { err(e); } },
  backup: async (d, t) => busy(t, async () => { try { const b = await A('admin_export_backup'); downloadFile(`nemal12-backup-${todayStr()}.json`, JSON.stringify(b), 'application/json'); toast('הגיבוי הורד'); } catch (e) { err(e); } }),
  restore: async () => {
    const file = $('#rfile').files[0]; if (!file) return toast('בחרו קובץ גיבוי', 'err');
    let data; try { data = JSON.parse(await file.text()); } catch { return toast('הקובץ אינו JSON תקין', 'err'); }
    const t = data && data.tables; if (!t) return toast('הקובץ אינו קובץ גיבוי של המערכת', 'err');
    const v = await confirmDialog({ title: 'אישור שחזור', danger: true, ok: 'שחזור', body: `הגיבוי מכיל ${(t.bookings || []).length} הזמנות ו-${(t.residents || []).length} דיירים (נוצר ${fmtDateTimeIL(data.exported_at)}). כל הנתונים הנוכחיים יימחקו. להמשך הקלידו: שחזור`, input: { label: 'הקלידו "שחזור"', required: true } });
    if (v === null) return; if (v !== 'שחזור') return toast('לא הוקלד "שחזור" – הפעולה בוטלה', 'err');
    try { const c = await A('admin_restore_backup', { p: data }); toast(`שוחזרו ${c.bookings ?? 0} הזמנות`); render(); } catch (e) { err(e); }
  },
  demo: async () => { if (!(await confirmDialog({ title: 'הסרת נתוני דוגמה', danger: true, ok: 'הסרה', body: 'דירות 901–906 והזמנותיהן יימחקו.' }))) return; try { const r = await A('admin_remove_demo_data'); toast(`הוסרו ${r.bookings} הזמנות, ${r.residents} דיירים, ${r.apartments} דירות`); } catch (e) { err(e); } },
});
document.addEventListener('change', (e) => {
  if (e.target.dataset.change === 'fac') { S.fac = S.facs.find((f) => f.id === e.target.value); render(); }
});

boot();
