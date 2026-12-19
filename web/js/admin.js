// ממשק הניהול של ועד הבית.
import { adminRpc as A, adminAuth, isConfigured, rpc } from './api.js';
import {
  html, raw, mount, $, $$, toast, openModal, confirmDialog, downloadFile, toCSV, copyText, onActions, busy,
  fmtMin, fmtRange, parseYMD, ymd, dow, daysInMonth, addDays, HE_MONTHS, HE_DAYS, fmtDateShort, fmtDateLong, fmtDateTimeIL,
  STATUS, PAY, DEP, badge, money, bookingTimeText,
} from './common.js';
import { pageVotes, initAdminVotes } from './admin-votes.js?v=20261208a';
import { initBuilding, pageSuppliers, pageExpenses, pageIncomes, pageReports, pageBylaws, pageTickets, resetSettingsCache, payFor, showMatrix } from './admin-building.js?v=20261219n';
import { ROLES, OCC, TSTATUS, barsChart } from './finance.js?v=20261219n';

const S = { me: null, facs: [], fac: null, page: 'dashboard', pending: 0, apts: null, today: null, cal: null };
const app = $('#app');
const PAGES = [
  ['dashboard', 'לוח בקרה'],
  ['-', 'דיירים וקהילה'], ['residents', 'דירות ודיירים'], ['tickets', 'פניות דיירים'], ['votes', 'הצבעות'], ['bylaws', 'תקנוני הבניין'],
  ['-', 'כספים'], ['incomes', 'הכנסות וקבלות'], ['expenses', 'הוצאות'], ['suppliers', 'ספקים'], ['reports', 'דוחות'],
  ['-', 'חדר דיירים'], ['bookings', 'הזמנות'], ['calendar', 'לוח שנה'], ['blocks', 'חסימות'], ['rules', 'תקנון חדר דיירים'],
  ['-', 'מערכת'], ['settings', 'הגדרות'], ['admins', 'מנהלים'], ['activity', 'יומן פעילות'], ['backup', 'גיבוי ושחזור'],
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
    try { await adminAuth.resetPassword(em); toast('אם האימייל קיים במערכת, נשלח אליו קישור לאיפוס סיסמה'); } catch (ex) { toast(ex.message, 'err'); }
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
    const pc = await rpc('get_public_config'); S.today = pc.today; S.bname = pc.building_name;
  } catch (e) { return err(e); }
  mount($('#adminchip'), html`<span class="pill">${S.me.name}</span><button class="btn btn-ghost btn-sm" data-act="logout">יציאה</button>`);
  route();
}
window.addEventListener('hashchange', () => { if (S.me) route(); });

function route() {
  const [h0, deepNo] = (location.hash.replace(/^#\/?/, '') || 'dashboard').split('/');
  const h = h0;
  if (h === 'bookings' && /^\d{1,12}$/.test(deepNo || '')) { S.deep = deepNo; Object.assign(BF, { status: 'all', from: '', to: '', q: deepNo, offset: 0 }); history.replaceState(null, '', '#/bookings'); }
  S.page = PAGES.some(([k]) => k === h && k !== '-') ? h : 'dashboard';
  mount(app, html`<div class="admin-shell">
    <button class="navtoggle" type="button" data-act="navtoggle" aria-expanded="false" aria-controls="sidenav"><span aria-hidden="true">☰</span> תפריט<b>${(PAGES.find(([k]) => k === S.page) || [])[1]}</b>${S.pending || S.tickets ? html`<span class="cnt">${(S.pending || 0) + (S.tickets || 0)}</span>` : ''}</button>
    <nav class="sidenav" id="sidenav" aria-label="ניווט ניהול">${PAGES.filter(([k]) => k !== 'backup' || isOwner()).map(([k, l]) => k === '-' ? html`<span class="navgrp">${l}</span>` :
      html`<button data-act="go" data-p="${k}" ${S.page === k ? raw('aria-current="page"') : ''}>${l}${k === 'votes' ? html`<span class="beta">BETA</span>` : ''}${k === 'bookings' && S.pending ? html`<span class="cnt" title="ממתינות לאישור">${S.pending}</span>` : ''}${k === 'tickets' && S.tickets ? html`<span class="cnt" title="פניות פתוחות">${S.tickets}</span>` : ''}</button>`)}</nav>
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
  const d = await A('admin_overview'); S.pending = d.pending; S.tickets = d.tickets_open;
  const stat = (n, l, alert, act) => html`<div class="stat ${alert ? 'alert' : ''} ${act ? 'click' : ''}" ${act ? raw(`data-act="go" data-p="${act}"`) : ''}><b>${n}</b><span>${l}</span></div>`;
  const pct = d.apts_active ? Math.round((d.apts_paid_month / d.apts_active) * 100) : 0;
  const [yy, mm] = d.ym.split('-').map(Number);
  mount(el, html`<div class="page-head"><h1>לוח בקרה</h1><button class="btn btn-outline" data-act="go" data-p="expenses">+ הוצאה</button><button class="btn btn-primary" data-act="go" data-p="incomes">+ תשלום</button></div>
    <h2 class="sec">מצב כספי</h2>
    <div class="stats">
      ${stat(money(d.balance), 'יתרה בקופה', d.balance < 0, 'reports')}
      ${stat(money(d.income_month), `הכנסות ${HE_MONTHS[mm - 1]}`, false, 'incomes')}${stat(money(d.expense_month), `הוצאות ${HE_MONTHS[mm - 1]}`, false, 'expenses')}
      ${stat(money(d.income_year), `הכנסות ${yy}`)}${stat(money(d.expense_year), `הוצאות ${yy}`)}
    </div>
    <div class="dash-grid">
      <div class="card"><h2>גביית ועד בית – ${HE_MONTHS[mm - 1]} ${yy}</h2>
        <div class="pbar-wrap"><div class="pbar"><i style="width:${pct}%"></i></div><p style="margin:.2rem 0 .8rem"><b>${d.apts_paid_month}</b> מתוך ${d.apts_active} דירות שילמו (${pct}%)</p></div>
        ${d.owing_month.length ? html`<p class="muted small" style="margin:.2rem 0">טרם שילמו החודש:</p><div class="owing">${d.owing_month.map((a) => html`<button class="chip pending" data-act="dashpay" data-apt="${a.id}" data-ym="${d.ym}" title="רישום תשלום">דירה ${a.number}${a.payer ? ` · ${a.payer}` : ''}</button>`)}</div>`
          : html`<p class="muted" style="margin:0">כל הדירות שילמו החודש. 🎉</p>`}
        <div class="row-wrap" style="margin-top:.8rem"><button class="btn btn-ghost btn-sm" data-act="dashmatrix">טבלת ועד בית שנתית</button></div></div>
      <div class="card"><h2>הכנסות מול הוצאות – 12 חודשים</h2>${barsChart(d.months)}</div>
    </div>
    <div class="dash-grid">
      <div class="card"><h2>תנועות אחרונות</h2>${d.recent.length ? html`<ul class="txlist">${d.recent.slice(0, 8).map((t) => html`<li class="${t.type}">
        <span class="grow"><b>${t.label}</b><br><span class="muted small">${fmtDateShort(t.date)}${t.sub ? ` · ${t.sub}` : ''}${t.receipt_no ? ` · קבלה #${t.receipt_no}` : ''}</span></span>
        <b class="amt">${t.type === 'income' ? '+' : '−'}${money(t.amount)}</b></li>`)}</ul>` : html`<p class="muted" style="margin:0">עדיין אין תנועות. התחילו ברישום תשלום או הוצאה.</p>`}</div>
      <div class="card"><h2>פניות פתוחות (${d.tickets_open})</h2>${d.tickets_new.length ? html`<ul class="txlist">${d.tickets_new.map((t) => html`<li><span class="grow"><b>#${t.ticket_no} ${t.subject}</b><br><span class="muted small">דירה ${t.apt_number} · ${t.full_name} · ${fmtDateTimeIL(t.created_at)}</span></span>
        <span class="badge ${TSTATUS[t.status][1]}">${TSTATUS[t.status][0]}</span></li>`)}</ul><button class="btn btn-ghost btn-sm" data-act="go" data-p="tickets">לכל הפניות</button>` : html`<p class="muted" style="margin:0">אין פניות פתוחות. 🎉</p>`}</div>
    </div>
    ${d.residents_pending.length ? html`<div class="card" style="margin-bottom:1rem"><h2>דיירים שנרשמו וממתינים לאישור (${d.residents_pending.length})</h2>
      <p class="muted small">דייר מאושר רואה את הקבלות של הדירה ויכול להצביע. ודאו שהפרטים נכונים לפני האישור.</p>
      <div class="tbl-wrap cards" style="box-shadow:none"><table><tbody>${d.residents_pending.map((r) => html`<tr><td data-l="דייר"><b>${r.full_name}</b> · דירה ${r.apt} · ${ROLES[r.role] || ''}</td>
        <td data-l="פרטים"><span class="ltr">${r.email || ''}</span> · <span class="ltr">${r.phone || ''}</span></td><td data-l="נרשם">${fmtDateTimeIL(r.registered_at)}</td>
        <td style="white-space:nowrap"><button class="btn btn-sm" data-act="dashverify" data-id="${r.id}" data-name="${r.full_name}" data-apt="${r.apt}">אישור</button><button class="btn btn-ghost btn-sm" data-act="go" data-p="residents">לדירות</button></td></tr>`)}</tbody></table></div></div>` : ''}
    <h2 class="sec">חדר דיירים</h2>
    <div class="stats">
      ${stat(d.bookings_this_month, 'הזמנות החודש')}${stat(d.upcoming, 'הזמנות עתידיות')}
      ${stat(d.pending, 'ממתינות לאישור', d.pending > 0, 'bookings')}${stat(d.residents_registered + '/' + d.residents_total, 'דיירים עם חשבון באתר', false, 'residents')}
      ${S.fac.payment_required ? stat(d.unpaid, 'מאושרות וטרם שולמו', d.unpaid > 0) : ''}
    </div>
    <div class="card" style="margin-bottom:1rem"><h2>האירוע הקרוב</h2>
      ${d.next_event ? html`<div class="row-wrap"><div class="grow"><b>${fmtDateLong(d.next_event.event_date)}</b>, ${bookingTimeText(d.next_event)}<br>
        ${d.next_event.event_type} · ${d.next_event.full_name} (דירה ${d.next_event.apt_number}) · ${d.next_event.guests} משתתפים</div>
        <button class="btn btn-outline btn-sm" data-act="open" data-id="${d.next_event.id}" data-b="${JSON.stringify(d.next_event)}">פרטים</button></div>` : html`<p class="muted" style="margin:0">אין אירועים קרובים.</p>`}</div>
    ${d.pending_list.length ? html`<div class="card"><h2>הזמנות הממתינות לאישור</h2>
      <div class="tbl-wrap cards" style="box-shadow:none"><table><tbody>${d.pending_list.map((b) => html`<tr>
        <td data-l="תאריך"><b>${fmtDateShort(b.event_date)}</b> <span class="ltr">${fmtRange(b.start_min, b.end_min)}</span></td>
        <td data-l="דירה">דירה ${b.apt_number} · ${b.full_name}</td><td data-l="אירוע">${b.event_type} (${b.guests})</td>
        <td style="white-space:nowrap"><button class="btn btn-sm" data-act="approve" data-id="${b.id}">אישור</button>
          <button class="btn btn-danger-outline btn-sm" data-act="reject" data-id="${b.id}">דחייה</button>
          <button class="btn btn-ghost btn-sm" data-act="open" data-id="${b.id}" data-b="${JSON.stringify(b)}">פרטים</button></td></tr>`)}</tbody></table></div></div>` : ''}`);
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
function inviteModal({ name, apt, phone, email }) {
  const msg = `שלום ${name}, הוזמנת לאזור האישי של דיירי ${S.bname || 'נמל 12'} 🏢\nשם תוכלו לראות קבלות על תשלומי ועד הבית, לפתוח פניות לוועד, לראות את תקנוני הבניין, להשתתף בהצבעות ולהזמין את חדר הדיירים.\n\nלהרשמה (פעם אחת): ${appBase()}\nבחרו "הרשמה" ומלאו דירה ${apt}${phone ? ', אותו מספר טלפון' : ''}${email ? ` והאימייל ${email}` : ''}, והגדירו סיסמה.`;
  const wa = `https://wa.me/${phone ? waPhone(phone) : ''}?text=${encodeURIComponent(msg)}`;
  const m = openModal(html`<div class="modal-head"><h2>הזמנת ${name} לאזור האישי</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><p class="muted">שלחו לדייר את ההודעה. בהרשמה המערכת מזהה אותו לפי הדירה והטלפון או האימייל ומשייכת את החשבון לרשומה שיצרתם.</p><div class="vbg">${msg}</div></div>
    <div class="modal-foot"><a class="btn btn-wa" target="_blank" rel="noopener" href="${wa}">שליחה בוואטסאפ</a>${email ? html`<a class="btn btn-outline" href="mailto:${email}?subject=${encodeURIComponent('הצטרפות לאזור האישי של הדיירים')}&body=${encodeURIComponent(msg)}">מייל</a>` : ''}<button class="btn btn-ghost" data-copy>העתקה</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-sm' });
  m.el.querySelector('[data-copy]').addEventListener('click', async () => toast((await copyText(msg)) ? 'ההודעה הועתקה' : 'ההעתקה נכשלה'));
}
async function pageResidents(el) {
  S.apts = await A('admin_list_apartments');
  const all = S.apts.flatMap((a) => a.residents);
  mount(el, html`<div class="page-head"><h1>דירות ודיירים</h1>${isOwner() ? html`<button class="btn btn-ghost" data-act="verifyall">אישור כל הדיירים</button>` : ''}<button class="btn btn-outline" data-act="rescsv">ייצוא לאקסל</button><button class="btn btn-outline" data-act="import">ייבוא רשימה</button><button class="btn btn-outline" data-act="addres">+ הוספת דייר</button><button class="btn btn-primary" data-act="addapt">+ הוספת דירה</button></div>
    <div class="stats"><div class="stat"><b>${S.apts.filter((a) => a.active).length}</b><span>דירות פעילות</span></div>
      <div class="stat"><b>${S.apts.filter((a) => a.occupancy === 'rented').length}</b><span>דירות מושכרות</span></div>
      <div class="stat"><b>${all.length}</b><span>דיירים רשומים</span></div>
      <div class="stat"><b>${all.filter((r) => r.has_account).length}</b><span>עם חשבון באזור האישי</span></div></div>
    <div class="card filters"><label class="field"><span>חיפוש</span><input type="search" id="res-q" placeholder="מספר דירה, שם, טלפון או אימייל…" value="${resFilter}"></label>
      <label class="field"><span>תצוגה</span><select id="res-view"><option value="cards">כרטיסים</option><option value="table" ${S.resView === 'table' ? 'selected' : ''}>טבלה</option></select></label></div>
    <p class="muted small" id="res-count"></p><div id="res-list" class="blist"></div>`);
  const badges = (r) => html`<span class="badge role-${r.role}">${ROLES[r.role] || r.role}</span>
    ${r.has_account ? (r.verified ? html`<span class="badge approved" title="אושר ע&quot;י ${r.verified_by || ''}">✔ חשבון מאושר</span>` : html`<span class="badge pending">נרשם – ממתין לאישור</span>`) : html`<span class="badge cancelled">טרם נרשם לאתר</span>`}
    ${r.blocked ? html`<span class="badge rejected">חסום</span>` : ''}`;
  const draw = () => {
    const q = resFilter.trim().toLowerCase();
    const list = S.apts.filter((a) => !q || a.number.toLowerCase().includes(q) || a.residents.some((r) => r.full_name.toLowerCase().includes(q) || (r.phone || '').includes(q) || (r.email || '').includes(q)));
    $('#res-count').textContent = `${list.length} דירות`;
    if (S.resView === 'table') {
      mount($('#res-list'), html`<div class="tbl-wrap cards"><table><thead><tr><th>דירה</th><th>קומה</th><th>אכלוס</th><th>דמי ועד</th><th>דייר</th><th>סוג</th><th>טלפון</th><th>אימייל</th><th>חשבון</th></tr></thead><tbody>
        ${list.flatMap((a) => (a.residents.length ? a.residents : [null]).map((r, k) => html`<tr class="${a.active ? '' : 'dim'}">
          <td data-l="דירה">${k ? '' : html`<button class="linkbtn" data-act="editapt" data-id="${a.id}"><b>${a.number}</b></button>`}</td><td data-l="קומה">${k ? '' : a.floor || ''}</td><td data-l="אכלוס">${k ? '' : OCC[a.occupancy]}</td><td data-l="דמי ועד">${k ? '' : money(a.fee)}</td>
          <td data-l="דייר">${r ? html`<button class="linkbtn" data-act="editres" data-id="${r.id}" data-apt-id="${a.id}">${r.full_name}</button>` : html`<button class="btn btn-ghost btn-sm" data-act="addres" data-apt-id="${a.id}">+ דייר</button>`}</td>
          <td data-l="סוג">${r ? ROLES[r.role] : ''}</td><td data-l="טלפון" class="ltr">${r?.phone || ''}</td><td data-l="אימייל" class="ltr">${r?.email || ''}</td>
          <td data-l="חשבון">${r ? (r.has_account ? (r.verified ? '✔ מאושר' : 'ממתין') : '—') : ''}</td></tr>`))}</tbody></table></div>`);
      return;
    }
    mount($('#res-list'), list.length ? html`${list.map((a) => html`<article class="card apt-card"><h3>דירה ${a.number} ${a.active ? '' : html`<span class="badge cancelled">מושבתת</span>`}${a.is_demo ? html`<span class="badge pending">דוגמה</span>` : ''}
      <span class="chip occ-${a.occupancy}">${OCC[a.occupancy]}</span>
      <span class="muted small" style="font-weight:400;margin-inline-start:auto">${a.floor ? `קומה ${a.floor} · ` : ''}${a.parking ? `חניה ${a.parking} · ` : ''}ועד ${money(a.fee)}${a.monthly_fee == null ? ' (ברירת מחדל)' : ''} · ${a.bookings_future} הזמנות עתידיות</span></h3>
      ${a.notes ? html`<p class="muted small">${a.notes}</p>` : ''}
      ${a.residents.length ? a.residents.map((r) => html`<div class="res-row"><div class="grow"><b>${r.full_name}</b> ${badges(r)}<br><span class="muted small"><span class="ltr">${r.phone || 'ללא טלפון'}</span>${r.email ? html` · <span class="ltr">${r.email}</span>` : ''}${r.last_login_at ? ` · כניסה אחרונה ${fmtDateTimeIL(r.last_login_at)}` : ''}${r.blocked && r.blocked_reason ? ` · ${r.blocked_reason}` : ''}${r.notes ? ` · ${r.notes}` : ''}</span></div>
        ${r.has_account && !r.verified ? html`<button class="btn btn-primary btn-sm" data-act="verifyres" data-id="${r.id}" data-on="1" data-name="${r.full_name}" data-apt="${a.number}">אישור</button>` : ''}
        ${r.has_account ? '' : html`<button class="btn btn-outline btn-sm" data-act="invite" data-id="${r.id}" data-apt-id="${a.id}">הזמנה להירשם</button>`}
        <button class="btn btn-ghost btn-sm" data-act="editres" data-id="${r.id}" data-apt-id="${a.id}">עריכה</button></div>`) : html`<p class="muted small">אין דיירים רשומים בדירה.</p>`}
      <div class="row-wrap" style="margin-top:.6rem"><button class="btn btn-outline btn-sm" data-act="addres" data-apt-id="${a.id}">+ הוספת דייר</button>
        <button class="btn btn-ghost btn-sm" data-act="editapt" data-id="${a.id}">עריכת דירה</button></div></article>`)}` : html`<div class="card empty">לא נמצאו דירות. הוסיפו דירה או ייבאו רשימה.</div>`);
  };
  $('#res-q').addEventListener('input', (e) => { resFilter = e.target.value; draw(); });
  $('#res-view').addEventListener('change', (e) => { S.resView = e.target.value; draw(); });
  draw();
}
const aptById = (id) => S.apts.find((a) => a.id === id);

function aptModal(a) {
  const m = openModal(html`<div class="modal-head"><h2>${a ? `עריכת דירה ${a.number}` : 'הוספת דירה'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="af"><div class="modal-body"><div class="grid2"><label class="field"><span>מספר דירה *</span><input name="number" required maxlength="10" value="${a ? a.number : ''}"></label>
      <label class="field"><span>קומה</span><input name="floor" maxlength="10" value="${a?.floor || ''}"></label>
      <label class="field"><span>מספר חניה</span><input name="parking" maxlength="40" value="${a?.parking || ''}" placeholder="אפשר כל מספר, למשל 12 או 12, 13"></label>
      <label class="field"><span>אכלוס</span><select name="occupancy">${Object.entries(OCC).map(([k, l]) => html`<option value="${k}" ${(a?.occupancy || 'unset') === k ? 'selected' : ''}>${l}</option>`)}</select></label>
      <label class="field"><span>דמי ועד חודשיים (₪)</span><input name="monthly_fee" type="number" min="0" step="0.01" inputmode="decimal" value="${a?.monthly_fee ?? ''}" placeholder="ריק = ברירת המחדל מההגדרות"></label></div>
      <label class="field"><span>הערות</span><input name="notes" maxlength="200" value="${a ? a.notes || '' : ''}"></label>
      ${a ? '' : html`<h3 class="form-sec">דיירי הדירה</h3>
      <div class="seg" role="radiogroup" aria-label="סוג הדיירים">${['owner', 'tenant'].map((k) => html`<label><input type="radio" name="role" value="${k}" ${k === 'owner' ? 'checked' : ''}>${ROLES[k]}</label>`)}</div>
      <div class="grid2"><label class="field"><span>שם מלא</span><input name="rname" maxlength="80" autocomplete="off"></label>
        <label class="field"><span>טלפון</span><input name="rphone" type="tel" dir="ltr" autocomplete="off"></label>
        <label class="field"><span>אימייל</span><input name="remail" type="email" dir="ltr" autocomplete="off"></label>
        <span></span>
        <label class="field"><span>שם בן/בת הזוג</span><input name="sname" maxlength="80" autocomplete="off"></label>
        <label class="field"><span>טלפון בן/בת הזוג</span><input name="sphone" type="tel" dir="ltr" autocomplete="off"></label></div>
      <p class="muted small" style="margin:0">אפשר להשאיר ריק ולהוסיף דיירים אחר כך. דייר שיירשם בעצמו עם אותו אימייל או טלפון יקושר לרשומה הזו.</p>`}
      ${a ? html`<label class="check"><input type="checkbox" name="active" ${a.active ? 'checked' : ''}><span>דירה פעילה (בדירה מושבתת הדיירים לא יכולים להתחבר)</span></label>` : ''}</div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${a ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקת דירה</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: a ? 'modal-sm' : 'modal-lg' });
  if (!a) m.el.querySelectorAll('[name=role]').forEach((x) => x.addEventListener('change', () => { m.el.querySelector('[name=occupancy]').value = x.value === 'tenant' ? 'rented' : 'owner'; }));
  m.el.querySelector('#af').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    const p = { number: f.number.value, floor: f.floor.value, parking: f.parking.value, occupancy: f.occupancy.value, monthly_fee: f.monthly_fee.value, notes: f.notes.value, active: a ? f.active.checked : true };
    const people = a ? [] : [[f.rname.value, f.rphone.value, f.remail.value], [f.sname.value, f.sphone.value, '']]
      .map(([n, ph, em]) => ({ full_name: n.trim(), phone: ph.trim(), email: em.trim(), role: f.role.value })).filter((r) => r.full_name || r.phone || r.email);
    if (people.some((r) => r.full_name.length < 2)) return toast('יש להזין שם מלא לכל דייר שמוסיפים', 'err');
    let ap;
    try { ap = await A('admin_save_apartment', { p_id: a ? a.id : null, p }); } catch (ex) { return toast(ex.message, 'err'); }
    const failed = [];
    for (const r of people) {
      try { await A('admin_save_resident', { p_id: null, p: { ...r, apartment_id: ap.id } }); } catch (ex) { failed.push(`${r.full_name}: ${ex.message}`); }
    }
    m.close(); render();
    if (failed.length) toast(`הדירה נשמרה, אבל חלק מהדיירים לא נוספו – ${failed.join(' · ')}`, 'err', 9000);
    else toast(people.length ? `הדירה נשמרה עם ${people.length === 1 ? 'דייר אחד' : `${people.length} דיירים`}` : 'נשמר');
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת דירה ${a.number}`, danger: true, ok: 'מחיקה', body: 'הדירה וכל הדיירים שלה יימחקו. לא ניתן למחוק דירה שיש לה הזמנות (אפשר להשבית אותה).' }))) return;
    try { await A('admin_delete_apartment', { p_id: a.id }); m.close(); toast('הדירה נמחקה'); render(); } catch (ex) { toast(ex.message, 'err'); }
  });
}

// כל הדירות בבניין: הקיימות במערכת ועוד 1–82 (דירה שעוד לא קיימת תיווצר בשמירה)
const BUILDING_APTS = 82;
function aptChoices(apts) {
  const have = new Set(apts.map((x) => x.number));
  const list = [...apts.map((x) => ({ v: x.id, n: x.number, parking: x.parking || '' })),
    ...Array.from({ length: BUILDING_APTS }, (_, i) => String(i + 1)).filter((n) => !have.has(n)).map((n) => ({ v: `new:${n}`, n, parking: '' }))];
  const key = (n) => (/^\d+$/.test(n) ? n.padStart(6, '0') : n);
  return list.sort((x, y) => key(x.n).localeCompare(key(y.n)));
}
function residentModal(aptId, r) {
  const a = aptId ? aptById(aptId) : null; const full = r && a.residents.find((x) => x.id === r);
  const choices = aptChoices(S.apts);
  const m = openModal(html`<div class="modal-head"><h2>${full ? `${full.full_name} · דירה ${a.number}` : a ? `הוספת דייר לדירה ${a.number}` : 'הוספת דייר'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="rf"><div class="modal-body">
      <div class="seg" role="radiogroup">${Object.entries(ROLES).map(([k, l]) => html`<label><input type="radio" name="role" value="${k}" ${(full?.role || (a?.occupancy === 'rented' ? 'tenant' : 'owner')) === k ? 'checked' : ''}>${l}</label>`)}</div>
      <div class="grid2"><label class="field"><span>שם מלא *</span><input name="name" required value="${full ? full.full_name : ''}"></label>
      <label class="field"><span>טלפון</span><input name="phone" type="tel" dir="ltr" value="${full ? full.phone || '' : ''}"></label>
      <label class="field"><span>אימייל (משמש לכניסה לאזור האישי ולקבלות)</span><input name="email" type="email" dir="ltr" value="${full ? full.email || '' : ''}"></label>
      <label class="field"><span>דירה *</span><select name="apt" required>${a ? '' : html`<option value="">בחירת דירה…</option>`}${choices.map((x) => html`<option value="${x.v}" ${a && x.v === a.id ? 'selected' : ''}>דירה ${x.n}</option>`)}</select></label>
      <label class="field"><span>מספר חניה (של הדירה)</span><input name="parking" maxlength="40" value="${a?.parking || ''}" placeholder="אפשר כל מספר"></label></div>
      <label class="field"><span>הערות פנימיות</span><input name="notes" maxlength="300" value="${full?.notes || ''}" placeholder="למשל: בעלים לא גר בבניין, תאריך תחילת שכירות"></label>
      ${full ? html`<div class="notice small">${full.has_account ? html`לדייר יש חשבון באזור האישי (${full.verified ? 'מאושר' : 'ממתין לאישור'}).` : 'הדייר עדיין לא נרשם לאזור האישי.'}${full.blocked ? html` <b>חסום${full.blocked_reason ? `: ${full.blocked_reason}` : ''}</b>` : ''}</div>
        <div class="row-wrap">
          ${full.has_account ? html`<button type="button" class="btn btn-ghost btn-sm" data-x="verify">${full.verified ? 'ביטול אישור' : 'אישור החשבון'}</button>` : html`<button type="button" class="btn btn-outline btn-sm" data-x="invite">הזמנה להירשם</button>`}
          <button type="button" class="btn btn-ghost btn-sm" data-x="pw">סיסמה זמנית</button>
          <button type="button" class="btn btn-ghost btn-sm" data-x="block">${full.blocked ? 'שחרור חסימה' : 'חסימה'}</button></div>` : html`<p class="muted small">לאחר השמירה תוכלו לשלוח לדייר הזמנה להירשם לאזור האישי.</p>`}</div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${full ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקת דייר</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg' });
  m.el.querySelector('[name=apt]').addEventListener('change', (e) => { const c = choices.find((x) => x.v === e.target.value); m.el.querySelector('[name=parking]').value = c ? c.parking : ''; });
  m.el.querySelector('#rf').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    if (!f.apt.value) return toast('יש לבחור דירה', 'err');
    const p = { apartment_id: f.apt.value, full_name: f.name.value, phone: f.phone.value, email: f.email.value, role: f.role.value, notes: f.notes.value };
    try {
      if (p.apartment_id.startsWith('new:')) p.apartment_id = (await A('admin_save_apartment', { p_id: null, p: { number: p.apartment_id.slice(4), parking: f.parking.value } })).id;
      else if ((f.parking.value.trim()) !== ((choices.find((x) => x.v === p.apartment_id) || {}).parking || '')) await A('admin_set_apartment_parking', { p_id: p.apartment_id, p_parking: f.parking.value });
      await A('admin_save_resident', { p_id: full ? full.id : null, p });
      m.close(); render();
      if (!full) inviteModal({ name: p.full_name, apt: (choices.find((x) => x.v === f.apt.value) || {}).n, phone: p.phone, email: p.email }); else toast('נשמר');
    } catch (ex) { toast(ex.message, 'err'); }
  });
  m.el.addEventListener('click', async (e) => {
    const b = e.target.closest('[data-x]'); if (!b) return;
    if (b.dataset.x === 'invite') inviteModal({ name: full.full_name, apt: a.number, phone: full.phone, email: full.email });
    if (b.dataset.x === 'verify') { m.close(); document.dispatchEvent(new CustomEvent('n12-verify', { detail: { id: full.id, on: !full.verified, name: full.full_name, apt: a.number } })); }
    if (b.dataset.x === 'block') { m.close(); blockRes(a, full); }
    if (b.dataset.x === 'pw') {
      if (!full.email && !full.phone) return toast('הזינו אימייל או טלפון לדייר ושמרו לפני הפקת סיסמה', 'err');
      if (!(await confirmDialog({ title: `סיסמה זמנית ל${full.full_name}`, ok: 'הפקת סיסמה', body: 'תופק סיסמה חדשה והדייר ינותק מכל המכשירים. הוא יוכל להחליף אותה באזור האישי.' }))) return;
      try { const r2 = await A('admin_set_resident_password', { p_id: full.id }); m.close(); render(); pwModal(full, a, r2); } catch (ex) { err(ex); }
    }
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת ${full.full_name}`, danger: true, ok: 'מחיקה', body: 'הדייר יימחק ולא יוכל להתחבר. ההזמנות והקבלות ההיסטוריות נשמרות.' }))) return;
    try { await A('admin_delete_resident', { p_id: full.id }); m.close(); toast('נמחק'); render(); } catch (ex) { toast(ex.message, 'err'); }
  });
}
function pwModal(r, a, { password, email, login }) {
  email = email || login;
  const msg = `שלום ${r.full_name}, פרטי הכניסה לאזור האישי של הדיירים:\nכתובת: ${appBase()}\nאימייל או טלפון: ${email}\nסיסמה זמנית: ${password}\nמומלץ להחליף את הסיסמה בכניסה הראשונה (פרופיל ← שינוי סיסמה).`;
  const m = openModal(html`<div class="modal-head"><h2>סיסמה זמנית</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><p><b>${r.full_name}</b> · דירה ${a.number} · <span class="ltr">${email}</span></p><div class="codebox">${password}</div>
      <div class="notice warn" style="margin-top:1rem">הסיסמה מוצגת <b>פעם אחת בלבד</b>. העבירו אותה לדייר עכשיו.</div></div>
    <div class="modal-foot"><a class="btn btn-wa" target="_blank" rel="noopener" href="https://wa.me/${r.phone ? waPhone(r.phone) : ''}?text=${encodeURIComponent(msg)}">שליחה בוואטסאפ</a><button class="btn btn-outline" data-copy>העתקה</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-sm' });
  m.el.querySelector('[data-copy]').addEventListener('click', async () => toast((await copyText(msg)) ? 'הועתק' : 'ההעתקה נכשלה'));
}
async function blockRes(a, r) {
  const block = !r.blocked;
  const reason = block ? await confirmDialog({ title: `חסימת ${r.full_name}`, danger: true, ok: 'חסימה', body: 'הדייר לא יוכל להזמין את חדר הדיירים או לפתוח פניות (הזמנות קיימות לא יבוטלו).', input: { label: 'סיבה (לא חובה)' } }) : '';
  if (reason === null) return;
  try { await A('admin_upsert_resident', { p_id: r.id, p_apartment: a.id, p_full_name: r.full_name, p_phone: r.phone, p_email: r.email, p_blocked: block, p_blocked_reason: reason || null }); toast(block ? 'הדייר נחסם' : 'החסימה הוסרה'); render(); } catch (e) { err(e); }
}

function importModal() {
  const m = openModal(html`<div class="modal-head"><h2>ייבוא דיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="imf"><div class="modal-body"><p>הדביקו שורה לכל דייר בפורמט: <b>מספר דירה, שם מלא, טלפון, אימייל</b> (טלפון ואימייל אופציונליים). אפשר להדביק ישירות מאקסל.</p>
      <textarea name="t" rows="9" dir="rtl" placeholder="1, ישראל ישראלי, 050-1234567, israel@gmail.com&#10;2, רונית כהן, 052-7654321" required></textarea>
      <p class="muted small">דירות שאינן קיימות ייווצרו אוטומטית. הדיירים יוכלו להירשם לאזור האישי עם אותו טלפון או אימייל, וסוג הדייר (בעלים/שוכר) ניתן לעדכון בעריכה.</p></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">ייבוא</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg' });
  m.el.querySelector('#imf').addEventListener('submit', async (e) => {
    e.preventDefault();
    const rows = e.target.elements.t.value.split(/\r?\n/).map((l) => l.trim()).filter(Boolean).map((l) => { const p = l.split(/\t|,|;/).map((x) => x.trim()); return { apt: p[0], name: p[1], phone: p[2] || '', email: p[3] || '' }; });
    if (!rows.length) return;
    try {
      const out = await A('admin_import_residents', { p_rows: rows }); render();
      m.set(html`<div class="modal-head"><h2>נוספו ${out.length} דיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
        <div class="modal-body"><p>שלחו לדיירים הזמנה להירשם (כפתור "הזמנה להירשם" ליד כל דייר), או פרסמו בקבוצת הבניין את הקישור: <span class="ltr">${appBase()}</span></p>
        <div class="tbl-wrap"><table><thead><tr><th>דירה</th><th>שם</th><th>טלפון</th></tr></thead><tbody>${out.map((r) => html`<tr><td>${r.apt}</td><td>${r.name}</td><td class="ltr">${r.phone || ''}</td></tr>`)}</tbody></table></div></div>
        <div class="modal-foot"><button class="btn btn-ghost" data-close>סגירה</button></div>`);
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
      <fieldset class="fieldset"><legend>חיווי ליומן גוגל ושליחת מיילים</legend>
        <p class="muted">בכל הזמנה, עדכון או ביטול – אירוע מתווסף/מתעדכן ביומן הגוגל שלכם ונשלח אליכם מייל. אותו סקריפט שולח גם קבלות לדיירים, התראות על פניות וקודים לאיפוס סיסמה. ההגדרה חד-פעמית (ראו README, פרק "חיווי ליומן גוגל").</p>
        <label class="field"><span>כתובת Web App של Google Apps Script</span><input name="notify_webhook_url" dir="ltr" maxlength="500" placeholder="https://script.google.com/macros/s/.../exec" value="${app0.notify_webhook_url || ''}"></label>
        <label class="field"><span>סוד משותף (אותו ערך שהוגדר כ-SECRET בסקריפט)</span><input name="notify_webhook_secret" dir="ltr" maxlength="100" autocomplete="off" value="${app0.notify_webhook_secret || ''}"></label></fieldset>
      <button class="btn btn-primary" type="submit">שמירת הגדרות הרשמה ויומן</button></form>
    <form id="af4" style="margin-top:2rem"><fieldset class="fieldset"><legend>ועד בית, קבלות והוצאות</legend><div class="grid2">
      <label class="field"><span>דמי ועד חודשיים – ברירת מחדל (₪)</span><input name="fee_monthly_default" type="number" min="0" step="0.01" value="${app0.fee_monthly_default || '0'}"><span class="hint">אפשר לקבוע סכום שונה לכל דירה בעריכת הדירה</span></label>
      <label class="field"><span>יתרת פתיחה בקופה (₪)</span><input name="opening_balance" type="number" step="0.01" value="${app0.opening_balance || '0'}"><span class="hint">היתרה לפני תחילת הרישום במערכת</span></label>
      <label class="field"><span>שם החותם על הקבלות</span><input name="treasurer_name" maxlength="80" value="${app0.treasurer_name || ''}" placeholder="למשל: גזבר ועד הבית"></label></div>
      <label class="field"><span>טקסט בתחתית הקבלה</span><input name="receipt_footer" maxlength="300" value="${app0.receipt_footer || ''}"></label>
      ${chk('receipt_auto_email', 'שליחת קבלה במייל אוטומטית לאחר כל תשלום (כשיש לדייר אימייל)', app0.receipt_auto_email === '1', 'השליחה נעשית מחשבון הגוגל שלכם דרך סקריפט היומן (ראו README, "קבלות ומיילים"). וואטסאפ – בלחיצה מהקבלה.')}
      <label class="field"><span>קטגוריות הוצאה (שורה לכל קטגוריה)</span><textarea name="expense_categories" rows="5">${app0.expense_categories || ''}</textarea></label></fieldset>
      <button class="btn btn-primary" type="submit">שמירת הגדרות כספים</button></form>
    <form class="card" id="chpw2" style="margin-top:2rem;max-width:560px" autocomplete="off"><h2>שינוי סיסמה למערכת הניהול</h2>
      <p class="muted small">מחליף את הסיסמה של המשתמש המחובר (${S.me.email || ''}).</p>
      <label class="field"><span>סיסמה חדשה (לפחות 8 תווים)</span><input type="password" name="p" minlength="8" autocomplete="new-password" required></label>
      <label class="field"><span>אימות הסיסמה החדשה</span><input type="password" name="p2" minlength="8" autocomplete="new-password" required></label>
      <button class="btn btn-outline">עדכון סיסמה</button></form>`);
  $('#af4').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements;
    try { await A('admin_update_app_settings', { p: { fee_monthly_default: v.fee_monthly_default.value, opening_balance: v.opening_balance.value, treasurer_name: v.treasurer_name.value, receipt_footer: v.receipt_footer.value, receipt_auto_email: v.receipt_auto_email.checked ? '1' : '0', expense_categories: v.expense_categories.value } }); resetSettingsCache(); toast('נשמר'); } catch (ex) { err(ex); }
  });
  $('#chpw2').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements;
    if (v.p.value.length < 8) return toast('הסיסמה קצרה מדי (לפחות 8 תווים)', 'err');
    if (v.p.value !== v.p2.value) return toast('הסיסמאות אינן תואמות', 'err');
    await busy(e.submitter, async () => { try { await adminAuth.changePassword(v.p.value); toast('הסיסמה עודכנה'); e.target.reset(); } catch (ex) { err(ex); } });
  });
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
    try { await A('admin_update_app_settings', { p: { registration_mode: v.registration_mode.value, building_code: v.building_code.value, notify_webhook_url: v.notify_webhook_url.value, notify_webhook_secret: v.notify_webhook_secret.value } }); resetSettingsCache(); toast('נשמר'); } catch (ex) { err(ex); }
  });
}

// ------------------------------------------------------------------ יומן פעילות
const AL = { 'booking.create': 'יצירת הזמנה', 'booking.update': 'עדכון הזמנה', 'booking.cancel': 'ביטול הזמנה (ע"י דייר)', 'booking.status.approved': 'אישור הזמנה', 'booking.status.rejected': 'דחיית הזמנה', 'booking.status.cancelled': 'ביטול הזמנה (ע"י ועד)', 'booking.status.pending': 'החזרה להמתנה',
  'block.create': 'הוספת חסימה', 'block.delete': 'הסרת חסימה', 'block.recurring.create': 'הוספת חסימה חוזרת', 'block.recurring.delete': 'הסרת חסימה חוזרת', 'apartment.create': 'הוספת דירה', 'apartment.update': 'עדכון דירה', 'apartment.delete': 'מחיקת דירה',
  'resident.create': 'הוספת דייר', 'resident.update': 'עדכון דייר', 'resident.block': 'חסימת דייר', 'resident.delete': 'מחיקת דייר', 'resident.reset_code': 'איפוס קוד אישי', 'resident.import': 'ייבוא דיירים', 'resident.register': 'הרשמה עצמית של דייר',
  'rules.publish': 'פרסום תקנון', 'facility.update': 'עדכון הגדרות מתקן', 'facility.create': 'הוספת מתקן', 'settings.update': 'עדכון הודעות', 'admin.add': 'הוספת מנהל', 'admin.enable': 'הפעלת מנהל', 'admin.disable': 'השבתת מנהל', 'backup.restore': 'שחזור מגיבוי', 'demo.remove': 'הסרת נתוני דוגמה',
  'resident.signup': 'הרשמת דייר לאזור האישי', 'resident.verify': 'אישור דייר', 'resident.unverify': 'ביטול אישור דייר', 'resident.set_password': 'סיסמה זמנית לדייר', 'resident.password': 'שינוי סיסמה (דייר)', 'resident.password_reset': 'איפוס סיסמה (דייר)',
  'supplier.create': 'הוספת ספק', 'supplier.update': 'עדכון ספק', 'supplier.delete': 'מחיקת ספק', 'supplier.deactivate': 'השבתת ספק', 'expense.create': 'רישום הוצאה', 'expense.update': 'עדכון הוצאה', 'expense.delete': 'מחיקת הוצאה',
  'income.create': 'רישום הכנסה / קבלה', 'income.update': 'עדכון קבלה', 'income.void': 'ביטול קבלה', 'receipt.email': 'שליחת קבלה במייל', 'bylaw.create': 'הוספת תקנון', 'bylaw.update': 'עדכון תקנון', 'bylaw.delete': 'מחיקת תקנון',
  'ticket.create': 'פנייה חדשה מדייר', 'ticket.update': 'עדכון פנייה' };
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
const PAGE_FN = { dashboard: pageDashboard, bookings: pageBookings, calendar: pageCalendar, blocks: pageBlocks, residents: pageResidents, votes: pageVotes, rules: pageRules, settings: pageSettings, activity: pageActivity, admins: pageAdmins, backup: pageBackup,
  incomes: pageIncomes, expenses: pageExpenses, suppliers: pageSuppliers, reports: pageReports, bylaws: pageBylaws, tickets: pageTickets };
initAdminVotes({ err, S, render: () => render() });
initBuilding({ err, S, render: () => render(), appBase });
document.addEventListener('n12-verify', (e) => { const d = e.detail; verifyRes({ id: d.id, on: d.on ? '1' : '0', name: d.name, apt: d.apt }); });
async function verifyRes(d) {
  const on = d.on === '1';
  if (!(await confirmDialog({ title: on ? `אישור ${d.name}` : `ביטול אישור ${d.name}`, ok: on ? 'אישור' : 'ביטול אישור', danger: !on,
    body: on ? `לאשר ש"${d.name}" אכן מתגורר/ת או בעלים בדירה ${d.apt}? דייר מאושר רואה את הקבלות של הדירה ויכול להצביע (קול אחד לדירה).` : 'הדייר לא יראה קבלות ולא יוכל להצביע עד לאישור מחדש.' }))) return;
  try { await A('admin_set_resident_verified', { p_id: d.id, p_verified: on }); toast(on ? 'הדייר אושר' : 'האישור בוטל'); render(); } catch (e) { err(e); }
}
const findB = (d) => { try { return JSON.parse(d.b); } catch { return null; } };

onActions(document, {
  logout: async () => { await adminAuth.signOut(); S.me = null; showLogin('התנתקתם בהצלחה'); },
  go: (d) => { $('#sidenav')?.classList.remove('open'); location.hash = `#/${d.p}`; },
  navtoggle: (d, b) => { const n = $('#sidenav'); const on = n.classList.toggle('open'); b.setAttribute('aria-expanded', on); },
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
  blockres: (d) => { const a = aptById(d.aptId); blockRes(a, a.residents.find((x) => x.id === d.id)); },
  verifyres: (d) => verifyRes(d),
  invite: (d) => { const a = aptById(d.aptId), r = a.residents.find((x) => x.id === d.id); inviteModal({ name: r.full_name, apt: a.number, phone: r.phone, email: r.email }); },
  rescsv: () => downloadFile(`residents-${todayStr()}.csv`, toCSV([['דירה', 'קומה', 'אכלוס', 'דמי ועד', 'שם', 'סוג', 'טלפון', 'אימייל', 'חשבון באתר'],
    ...S.apts.flatMap((a) => (a.residents.length ? a.residents : [null]).map((r) => [a.number, a.floor || '', OCC[a.occupancy], a.fee, r?.full_name || '', r ? ROLES[r.role] : '', r?.phone || '', r?.email || '', r ? (r.has_account ? (r.verified ? 'מאושר' : 'ממתין') : 'לא') : '']))]), 'text/csv;charset=utf-8'),
  dashpay: (d) => payFor(d.apt, d.ym),
  dashmatrix: () => showMatrix(),
  dashverify: (d) => verifyRes({ id: d.id, on: '1', name: d.name, apt: d.apt }),
  verifyall: async () => {
    if (!isOwner()) return toast('פעולה זו זמינה למנהל ראשי בלבד', 'err');
    if (!(await confirmDialog({ title: 'אישור כל הדיירים', ok: 'אישור כולם', body: 'כל הדיירים הרשומים כרגע יסומנו כמאושרים (יראו את קבלות הדירה ויוכלו להצביע). השתמשו בזה רק אם בדקתם שהרשימה נכונה (במיוחד אם קיימת הרשמה עצמית פתוחה).' }))) return;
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
