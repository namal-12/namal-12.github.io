// ממשק הדיירים: לוח שנה, הזמנה, אזור אישי, תקנון.
import { rpc, isConfigured } from './api.js';
import {
  html, raw, esc, mount, $, $$, toast, openModal, confirmDialog, downloadFile, onActions, busy,
  fmtMin, fmtRange, HE_MONTHS, HE_DAYS, ymd, parseYMD, dow, daysInMonth, addDays, fmtDateLong, fmtDateShort,
  freeWindows, rangeFree, STATUS, PAY, DEP, badge, bookingTimeText, whatsappLink, icsFile, googleCalLink, money, fmtDateTimeIL, copyText,
} from './common.js';

const EVENT_TYPES = ['יום הולדת', 'אירוע משפחתי', 'מפגש שכנים', 'חגיגה / מסיבה', 'ישיבה / אסיפה', 'אחר'];
const TOKEN_KEY = 'n12_token', APT_KEY = 'n12_apt';
const ls = {
  get: (k) => { try { return localStorage.getItem(k); } catch { return null; } },
  set: (k, v) => { try { v == null ? localStorage.removeItem(k) : localStorage.setItem(k, v); } catch { /* ignore */ } },
};

const S = {
  cfg: null, f: null, view: 'calendar', y: 0, m: 0, cal: {}, calLoading: false,
  token: ls.get(TOKEN_KEY), me: null, my: null, rules: null, afterLogin: null, votePending: 0,
};
const view = $('#view');

// מודול ההצבעות (BETA) נטען רק כשהוא פעיל
let VM = null;
async function votes() {
  if (!VM) {
    VM = await import('./votes.js?v=20261208a');
    VM.initVotes({ S, view, authed: (fn, a) => authed(fn, a), fail: (e) => fail(e), openLogin: () => openLogin(), renderChrome: () => renderChrome(), route: () => route() });
  }
  return VM;
}
const votingOn = () => !!(S.cfg && S.cfg.voting_enabled);
async function refreshVoteBadge() {
  if (!votingOn()) { S.votePending = 0; return; }
  try { const m = await votes(); const before = S.votePending; await m.refreshPending(); if (before !== S.votePending) renderChrome(); } catch { /* ignore */ }
}

// ------------------------------------------------------------------ גישה לשרת
async function api(fn, args) {
  try { return await rpc(fn, args); }
  catch (e) {
    if (e.sessionExpired) { S.token = null; S.me = null; S.my = null; ls.set(TOKEN_KEY, null); renderChrome(); }
    throw e;
  }
}
const authed = (fn, args = {}) => {
  if (!S.token) { const e = new Error('יש להתחבר'); e.sessionExpired = true; throw e; }
  return api(fn, { p_token: S.token, ...args });
};
function fail(e) {
  if (e && e.sessionExpired) { toast('פג תוקף ההתחברות. יש להתחבר שוב.', 'err'); openLogin(); }
  else toast(e.message || 'אירעה שגיאה', 'err', 6000);
}

// ------------------------------------------------------------------ אתחול
async function init() {
  if (!isConfigured) {
    mount(view, html`<div class="card login-box"><h1>האתר טרם הוגדר</h1>
      <p>יש להזין את כתובת הפרויקט ומפתח ה-anon של Supabase בקובץ <code>web/config.js</code>. ראו הוראות בקובץ README.</p></div>`);
    return;
  }
  try {
    S.cfg = await rpc('get_public_config');
  } catch (e) {
    mount(view, html`<div class="card login-box"><h1>לא ניתן להתחבר לשרת</h1><p>${e.message}</p>
      <button class="btn btn-primary" data-act="reload">נסו שוב</button></div>`);
    return;
  }
  const slug = new URLSearchParams(location.search).get('f');
  S.f = S.cfg.facilities.find((x) => x.slug === slug) || S.cfg.facilities[0];
  if (!S.f) { mount(view, html`<div class="card"><p>אין כרגע מתקנים פעילים להזמנה.</p></div>`); return; }
  const t = parseYMD(S.cfg.today); S.y = t.y; S.m = t.m;
  if (S.token) { try { S.me = await authed('resident_me'); } catch { /* נוקה ב-api() */ } }
  route();
  setInterval(async () => { if (!document.hidden && S.view === 'calendar' && !$('#modal-root .modal')) { await refreshConfig(); renderChrome(); loadCalendar(false); } }, 60_000);
  document.addEventListener('visibilitychange', () => { if (!document.hidden && S.view === 'calendar' && !$('#modal-root .modal')) loadCalendar(false); });
}

function route() {
  const h = location.hash.replace(/^#\/?/, '');
  const vm = /^vote\/([0-9a-fA-F-]{36})$/.exec(h);
  S.view = vm ? 'vote' : ['mine', 'rules', 'votes'].includes(h) ? h : 'calendar';
  if (S.view !== 'vote' && S.view !== 'votes' && VM) VM.stopTimers();
  renderChrome();
  if (S.view === 'calendar') showCalendar();
  else if (S.view === 'mine') showMine();
  else if (S.view === 'votes') votes().then((m) => m.showVotesHome()).catch(fail);
  else if (S.view === 'vote') votes().then((m) => m.showVote(vm[1])).catch(fail);
  else showRules();
  if (S.view !== 'votes' && S.view !== 'vote') refreshVoteBadge();
}
window.addEventListener('hashchange', route);

// ------------------------------------------------------------------ מסגרת: כותרת, ניווט, הודעה
const ICONS = {
  cal: '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="5" width="18" height="16" rx="3"/><path d="M8 3v4M16 3v4M3 10h18"/></svg>',
  list: '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M9 6h11M9 12h11M9 18h11M4.5 6h.01M4.5 12h.01M4.5 18h.01"/></svg>',
  book: '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><path d="M4 5.5A2.5 2.5 0 0 1 6.5 3H20v16H6.5A2.5 2.5 0 0 0 4 21.5zM4 5.5v16M9 8h7"/></svg>',
};
ICONS.ballot = '<svg width="24" height="24" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.9" stroke-linecap="round" stroke-linejoin="round"><rect x="3" y="12" width="18" height="9" rx="2"/><path d="M7 12V8.5L12 4l5 4.5V12M9.5 16.5l1.5 1.5 3.5-3.5"/></svg>';
const NAV_BASE = [['calendar', 'לוח שנה', ICONS.cal, '#/'], ['mine', 'ההזמנות שלי', ICONS.list, '#/mine'], ['rules', 'תקנון', ICONS.book, '#/rules']];
const navItems = () => (votingOn() ? [...NAV_BASE.slice(0, 2), ['votes', 'הצבעות', ICONS.ballot, '#/votes'], NAV_BASE[2]] : NAV_BASE);
const navLabel = (k, l) => (k === 'votes'
  ? html`${l}<span class="beta">BETA</span>${S.votePending ? html`<span class="vcount" title="הצבעות שממתינות לדירה שלכם">${S.votePending}</span>` : ''}` : l);

function renderChrome() {
  const cfg = S.cfg || {};
  const nav = navItems(), cur = S.view === 'vote' ? 'votes' : S.view;
  mount($('#desknav'), html`${nav.map(([k, l, , h]) => html`<a href="${h}" ${cur === k ? raw('aria-current="page"') : ''}>${navLabel(k, l)}</a>`)}`);
  $('#bottomnav').style.setProperty('--cols', nav.length);
  mount($('#bottomnav'), html`${nav.map(([k, l, ic, h]) => html`<button data-act="nav" data-h="${h}" ${cur === k ? raw('aria-current="page"') : ''}>${raw(ic)}<span>${navLabel(k, l)}</span></button>`)}`);
  mount($('#userchip'), S.me
    ? html`<span class="pill">דירה ${S.me.apartment}</span><button class="btn btn-ghost btn-sm" data-act="logout">יציאה</button>`
    : html`<button class="btn btn-primary btn-sm" data-act="login">כניסת דיירים</button>`);
  mount($('#announce'), cfg.announcement ? html`<div class="announce"><div class="wrap"><span aria-hidden="true">📢</span><span>${cfg.announcement}</span></div></div>` : '');
  mount($('#footer'), html`${cfg.contact_info ? html`<p>${cfg.contact_info}</p>` : ''}<p>${cfg.building_name || 'נמל 12'} · מערכת הזמנת חדר דיירים</p>`);
  document.title = S.view === 'votes' || S.view === 'vote' ? 'הצבעות | נמל 12' : S.view === 'mine' ? 'ההזמנות שלי | נמל 12' : S.view === 'rules' ? 'תקנון | נמל 12' : 'נמל 12 | חדר דיירים';
}

// ------------------------------------------------------------------ לוח שנה
const monthRange = () => [ymd(S.y, S.m, 1), ymd(S.y, S.m, daysInMonth(S.y, S.m))];

async function loadCalendar(showSpinner = true) {
  const [from, to] = monthRange(); const key = `${S.y}-${S.m}`;
  if (showSpinner) { S.calLoading = true; renderCalendar(); }
  try {
    const r = await api('get_calendar', { p_facility: S.f.id, p_from: from, p_to: to, p_token: S.token });
    if (key !== `${S.y}-${S.m}`) return;
    S.cal = Object.fromEntries(r.days.map((d) => [d.d, d]));
  } catch (e) { if (showSpinner) toast(e.message, 'err'); }
  S.calLoading = false; renderCalendar();
}

function showCalendar() {
  const f = S.f;
  mount(view, html`
    <section aria-labelledby="h-cal">
      <h1 id="h-cal" class="sr-only">לוח הזמנות חדר הדיירים</h1>
      ${S.cfg.facilities.length > 1 ? html`<label class="field"><span>מתקן</span>
        <select id="fac-sel">${S.cfg.facilities.map((x) => html`<option value="${x.id}" ${x.id === f.id ? 'selected' : ''}>${x.name}</option>`)}</select></label>` : ''}
      <div class="cal-head"><div class="title" id="cal-title"></div><button class="btn btn-outline btn-sm" data-act="mtoday">חזרה להיום</button></div>
      <div class="cal-toolbar">
        <button class="btn btn-ghost icon-btn" data-act="mprev" aria-label="חודש קודם"><span dir="ltr">›</span></button>
        <select id="sel-m" aria-label="בחירת חודש">${HE_MONTHS.map((n, i) => html`<option value="${i + 1}">${n}</option>`)}</select>
        <select id="sel-y" aria-label="בחירת שנה"></select>
        <button class="btn btn-ghost icon-btn" data-act="mnext" aria-label="חודש הבא"><span dir="ltr">‹</span></button>
      </div>
      <div class="legend" aria-hidden="true">
        <span><i style="background:var(--free-bg);border:1px solid #bfdcb1"></i>פנוי</span>
        <span><i style="background:var(--busy-bg);border:1px solid #eab0a8"></i>תפוס</span>
        <span><i style="background:var(--pend-bg);border:1px solid #efc58a"></i>ממתין לאישור</span>
        <span><i style="background:var(--gray-bg);border:1px solid #dad9d1"></i>עבר / חסום</span>
      </div>
      <div id="cal-area"></div>
      <p class="muted small center" style="margin-top:1rem">לחצו על תאריך פנוי כדי להזמין. ${f.booking_mode === 'full_day' ? 'ההזמנה היא ליום שלם.' : `שעות הפעילות: ${fmtRange(f.open_min, f.close_min)}.`}</p>
    </section>`);
  const t = parseYMD(S.cfg.today);
  const ys = []; for (let y = t.y - 1; y <= t.y + 3; y++) ys.push(y);
  mount($('#sel-y'), html`${ys.map((y) => html`<option value="${y}">${y}</option>`)}`);
  const fs = $('#fac-sel'); if (fs) fs.addEventListener('change', () => { S.f = S.cfg.facilities.find((x) => x.id === fs.value); S.cal = {}; showCalendar(); });
  $('#sel-m').addEventListener('change', (e) => { S.m = Number(e.target.value); loadCalendar(); });
  $('#sel-y').addEventListener('change', (e) => { S.y = Number(e.target.value); loadCalendar(); });
  renderCalendar(); loadCalendar();
}

function dayInfo(date) {
  const f = S.f, d = S.cal[date];
  if (!d) return { state: 'loading', label: '' };
  let { state } = d, label = '', full = false;
  if (state === 'booked' || state === 'pending') {
    const wins = freeWindows(d.iv, f);
    full = f.booking_mode === 'full_day' || wins.length === 0;
    label = state === 'booked' ? (full ? 'תפוס' : 'חלקי') : (full ? 'ממתין' : 'ממתין');
  } else if (state === 'free') label = 'פנוי';
  else if (state === 'blocked') label = 'חסום';
  const mine = d.iv.some((i) => i.m);
  return { state, label, full, mine, iv: d.iv };
}

function renderCalendar() {
  const area = $('#cal-area'); if (!area) return;
  $('#cal-title').textContent = `${HE_MONTHS[S.m - 1]} ${S.y}`;
  $('#sel-m').value = S.m; $('#sel-y').value = S.y;
  const first = dow(ymd(S.y, S.m, 1)), n = daysInMonth(S.y, S.m);
  const cells = [];
  HE_DAYS.forEach((d) => cells.push(html`<div class="dh">${d}</div>`));
  for (let i = 0; i < first; i++) cells.push(html`<div class="day empty"></div>`);
  for (let d = 1; d <= n; d++) {
    const date = ymd(S.y, S.m, d), info = dayInfo(date);
    const cls = ['day', info.state, info.state === 'booked' && !info.full ? 'partial' : '', info.mine ? 'mine' : '', date === S.cfg.today ? 'today' : ''].join(' ');
    const aria = `${fmtDateLong(date)}: ${info.label || 'טוען'}${info.mine ? ', יש לכם הזמנה' : ''}`;
    cells.push(html`<button class="${cls}" data-act="day" data-date="${date}" aria-label="${aria}" ${info.state === 'past' || info.state === 'loading' ? raw('aria-disabled="true"') : ''}><span class="n">${d}</span><span class="t">${info.label}</span></button>`);
  }
  mount(area, html`<div class="cal ${S.calLoading ? 'loading-cal' : ''}" style="${S.calLoading ? 'opacity:.55' : ''}">${cells}</div>`);
}

async function ensureCalendarFor(date) {
  const { y, m } = parseYMD(date);
  if (S.cal[date]) return S.cal[date];
  const r = await api('get_calendar', { p_facility: S.f.id, p_from: date, p_to: date, p_token: S.token });
  return r.days[0];
}

function onDay(date) {
  const info = dayInfo(date);
  if (info.state === 'past' || info.state === 'loading') return;
  if (info.state === 'free') return startBooking(date);
  daySheet(date);
}

function daySheet(date) {
  const f = S.f, info = dayInfo(date), wins = freeWindows(info.iv || [], f);
  const msg = {
    closed: `ניתן להזמין עד ${f.max_advance_days} ימים מראש.`,
    blocked: 'התאריך חסום להזמנות על ידי ועד הבית.',
  }[info.state];
  const canBook = ['booked', 'pending'].includes(info.state) && f.booking_mode !== 'full_day' && wins.length > 0;
  const kindLabel = { booked: 'תפוס', pending: 'ממתין לאישור', blocked: 'חסום' };
  const m = openModal(html`
    <div class="modal-head"><h2>${fmtDateLong(date)}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body">
      ${msg ? html`<div class="notice warn">${msg}</div>` : ''}
      ${(info.iv || []).length ? html`<h3>שעות תפוסות</h3>
        <div class="slots">${info.iv.map((i) => html`<span class="chip ${i.k}"><span class="ltr">${fmtRange(i.s, i.e)}</span> ${kindLabel[i.k]}${i.m ? ' · ההזמנה שלכם' : ''}</span>`)}</div>` : ''}
      ${f.booking_mode === 'full_day' && ['booked', 'pending'].includes(info.state) ? html`<p>החדר מוזמן ליום שלם בתאריך זה.</p>` : ''}
      ${canBook ? html`<h3>שעות פנויות</h3><div class="slots">${wins.map(([a, b]) => html`<span class="chip free"><span class="ltr">${fmtRange(a, b)}</span></span>`)}</div>
        <p class="muted small">בין הזמנות נדרש זמן ניקיון של ${f.buffer_min} דקות, ולכן השעות הפנויות מתחילות מעט אחרי סיום הזמנה קודמת.</p>` : ''}
    </div>
    <div class="modal-foot">
      ${canBook ? html`<button class="btn btn-primary" data-act="book-from-sheet" data-date="${date}">הזמנת שעות פנויות</button>` : ''}
      <button class="btn btn-ghost" data-close>סגירה</button>
    </div>`, { label: fmtDateLong(date) });
  m.el.addEventListener('click', (e) => { const b = e.target.closest('[data-act=book-from-sheet]'); if (b) { m.close(); startBooking(b.dataset.date); } });
}

// ------------------------------------------------------------------ כניסת דיירים
function openLogin(note = '') {
  if ($('#login-form')) return;
  const m = openModal(html`
    <div class="modal-head"><h2>כניסת דיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="login-form" autocomplete="off" novalidate>
      <div class="modal-body">
        ${note ? html`<div class="notice">${note}</div>` : ''}
        <p class="muted">הזינו את מספר הדירה ואת הקוד האישי שקיבלתם מוועד הבית.</p>
        <div class="form-error hidden" id="login-err" role="alert"></div>
        <label class="field"><span>מספר דירה</span><input id="lg-apt" type="text" inputmode="text" autocomplete="off" required autofocus value="${ls.get(APT_KEY) || ''}"></label>
        <label class="field"><span>קוד אישי</span>
          <div class="row keep" style="align-items:stretch"><input id="lg-code" type="password" inputmode="numeric" autocomplete="off" required style="flex:1">
          <button type="button" class="btn btn-ghost" id="lg-show" aria-label="הצגת הקוד">הצג</button></div>
          ${regOpen() ? html`<span class="hint">פעם ראשונה, או שכחתם את הקוד? לחצו "הרשמה / שחזור קוד" למטה.</span>` : html`<span class="hint">אין לכם קוד או שאיבדתם אותו? פנו לוועד הבית.</span>`}</label>
      </div>
      <div class="modal-foot"><button class="btn btn-primary" type="submit">כניסה</button>${regOpen() ? html`<button type="button" class="btn btn-ghost" id="lg-reg">הרשמה / שחזור קוד</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div>
    </form>`, { cls: 'modal-sm', label: 'כניסת דיירים', onClose: () => { S.afterLogin = null; } });
  const f = m.el.querySelector('#login-form'), err = m.el.querySelector('#login-err');
  const regBtn = m.el.querySelector('#lg-reg');
  if (regBtn) regBtn.addEventListener('click', () => { const next = S.afterLogin; m.close(); S.afterLogin = next; openRegister(); });
  m.el.querySelector('#lg-show').addEventListener('click', (e) => {
    const i = m.el.querySelector('#lg-code'); const show = i.type === 'password'; i.type = show ? 'text' : 'password'; e.target.textContent = show ? 'הסתר' : 'הצג';
  });
  f.addEventListener('submit', async (e) => {
    e.preventDefault(); err.classList.add('hidden');
    const apt = m.el.querySelector('#lg-apt').value.trim(), code = m.el.querySelector('#lg-code').value.trim();
    await busy(f.querySelector('[type=submit]'), async () => {
      try {
        const r = await rpc('resident_login', { p_apartment: apt, p_code: code });
        if (!r.ok) { err.textContent = r.message; err.classList.remove('hidden'); return; }
        S.token = r.token; ls.set(TOKEN_KEY, r.token); ls.set(APT_KEY, apt);
        S.me = await authed('resident_me');
        const next = S.afterLogin; S.afterLogin = null;
        m.close(); toast(`שלום ${S.me.full_name}, ברוכים הבאים!`);
        renderChrome(); route();
        if (next) next();
      } catch (ex) { err.textContent = ex.message; err.classList.remove('hidden'); }
    });
  });
}

// ------------------------------------------------------------------ הרשמה עצמית / שחזור קוד
const regOpen = () => !!S.cfg && ['open', 'code'].includes(S.cfg.registration_mode);

function openRegister() {
  if ($('#reg-form')) return;
  const needBC = S.cfg.registration_mode === 'code';
  const m = openModal(html`
    <div class="modal-head"><h2>הרשמה / שחזור קוד</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="reg-form" autocomplete="off" novalidate>
      <div class="modal-body">
        <p class="muted">ממלאים פעם אחת ומקבלים קוד אישי לכניסה. שכחתם את הקוד? הירשמו שוב עם אותה דירה ואותו טלפון – הקוד יוחלף.</p>
        <div class="form-error hidden" id="reg-err" role="alert"></div>
        <label class="field"><span>מספר דירה</span><input id="rg-apt" required maxlength="10" autocomplete="off" value="${ls.get(APT_KEY) || ''}"></label>
        <label class="field"><span>שם מלא</span><input id="rg-name" required maxlength="60" autocomplete="name"></label>
        <label class="field"><span>טלפון נייד</span><input id="rg-phone" type="tel" inputmode="tel" required maxlength="20" autocomplete="tel"></label>
        ${needBC ? html`<label class="field"><span>קוד הבניין</span><input id="rg-bc" required maxlength="32" autocomplete="off"><span class="hint">את קוד הבניין פרסם הוועד בקבוצת הוואטסאפ.</span></label>` : ''}
        <label class="field"><span>קוד אישי (לא חובה)</span><input id="rg-code" type="text" inputmode="numeric" maxlength="6" autocomplete="off" placeholder="6 ספרות, או השאירו ריק">
          <span class="hint">השאירו ריק והמערכת תפיק לכם קוד אקראי.</span></label>
      </div>
      <div class="modal-foot"><button class="btn btn-primary" type="submit">הרשמה וכניסה</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div>
    </form>`, { cls: 'modal-sm', label: 'הרשמת דיירים', onClose: () => { S.afterLogin = null; } });
  const f = m.el.querySelector('#reg-form'), err = m.el.querySelector('#reg-err');
  f.addEventListener('submit', async (e) => {
    e.preventDefault(); err.classList.add('hidden');
    const g = (id) => { const i = m.el.querySelector(id); return i ? i.value.trim() : ''; };
    await busy(f.querySelector('[type=submit]'), async () => {
      try {
        const r = await rpc('resident_register', { p_apartment: g('#rg-apt'), p_name: g('#rg-name'), p_phone: g('#rg-phone'), p_code: g('#rg-code') || null, p_building_code: g('#rg-bc') || null });
        if (!r.ok) { err.textContent = r.message; err.classList.remove('hidden'); return; }
        S.token = r.token; ls.set(TOKEN_KEY, r.token); ls.set(APT_KEY, g('#rg-apt'));
        S.me = await authed('resident_me');
        const next = S.afterLogin; S.afterLogin = null;
        m.close(); renderChrome(); route();
        const done = () => { toast(`שלום ${S.me.full_name}, ברוכים הבאים!`); if (next) next(); };
        if (r.generated_code) showNewCode(r.generated_code, S.me.apartment, done); else done();
      } catch (ex) { err.textContent = ex.message; err.classList.remove('hidden'); }
    });
  });
}

function showNewCode(code, apt, done) {
  const m = openModal(html`
    <div class="modal-head"><h2>הקוד האישי שלכם</h2></div>
    <div class="modal-body" style="text-align:center">
      <p>שמרו את הקוד – תצטרכו אותו בכניסה הבאה:</p>
      <p style="font-size:2.4rem;font-weight:700;letter-spacing:.3em;direction:ltr;margin:.6rem 0">${code}</p>
      <p class="muted">דירה ${apt}. אם תשכחו, אפשר להירשם שוב עם אותו טלפון ולקבל קוד חדש.</p>
    </div>
    <div class="modal-foot"><button class="btn btn-ghost" id="nc-copy" type="button">העתקת הקוד</button><button class="btn btn-primary" id="nc-ok" type="button">שמרתי, המשך</button></div>`,
    { cls: 'modal-sm', label: 'קוד אישי חדש', dismissable: false, onClose: () => done() });
  m.el.querySelector('#nc-copy').addEventListener('click', async () => { await copyText(code); toast('הקוד הועתק'); });
  m.el.querySelector('#nc-ok').addEventListener('click', () => m.close());
}

async function logout() {
  const t = S.token; S.token = null; S.me = null; S.my = null; ls.set(TOKEN_KEY, null);
  try { await rpc('resident_logout', { p_token: t }); } catch { /* ignore */ }
  toast('התנתקתם בהצלחה'); route();
}

function requireLogin(next, note) {
  if (S.me) return next();
  S.afterLogin = next; openLogin(note);
}

// ------------------------------------------------------------------ הזמנה / עריכה
function startBooking(date, booking = null) {
  requireLogin(() => openBookingForm(date, booking), 'כדי להזמין את החדר יש להיכנס (או להירשם בפעם הראשונה).');
}

async function getRules() {
  if (!S.rules) S.rules = await rpc('get_rules');
  return S.rules;
}

async function refreshConfig() {
  try {
    const c = await rpc('get_public_config'); S.cfg = c;
    S.f = c.facilities.find((x) => x.id === S.f.id) || S.f; S.rules = null;
  } catch { /* נשארים עם ההגדרות הקיימות */ }
}

async function openBookingForm(date, booking = null) {
  await refreshConfig();
  const f = S.f, edit = !!booking;
  if (S.me.blocked) { toast('החשבון שלכם נחסם לביצוע הזמנות. לבירורים פנו לוועד הבית.', 'err', 7000); return; }
  let rules; try { rules = await getRules(); } catch (e) { return fail(e); }
  const st = {
    date, mode: edit ? (booking.full_day ? 'full' : 'hours') : (f.booking_mode === 'full_day' ? 'full' : 'hours'),
    s: edit ? booking.start_min : null, e: edit ? booking.end_min : null, ivs: [], wins: [],
  };
  const typeVal = edit ? booking.event_type : 'יום הולדת';
  const known = EVENT_TYPES.includes(typeVal) && typeVal !== 'אחר';
  const minDate = S.cfg.today, maxDate = addDays(S.cfg.today, f.max_advance_days);

  const m = openModal(html`
    <div class="modal-head"><h2>${edit ? 'עריכת הזמנה' : 'הזמנת חדר דיירים'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="bk-form" novalidate>
      <div class="modal-body">
        <div class="form-error hidden" id="bk-err" role="alert"></div>
        <div class="row"><label class="field"><span>שם מלא</span><input id="bk-name" type="text" autocomplete="name" required value="${edit ? booking.full_name : S.me.full_name}"></label>
          <label class="field"><span>מספר דירה</span><input type="text" value="${S.me.apartment}" readonly aria-readonly="true"></label></div>
        <label class="field"><span>מספר טלפון</span><input id="bk-phone" type="tel" inputmode="tel" autocomplete="tel" required value="${edit ? booking.phone : S.me.phone || ''}"></label>
        <label class="field"><span>תאריך האירוע</span><input id="bk-date" type="date" required min="${minDate}" max="${maxDate}" value="${date}"></label>
        <div id="bk-short" class="notice warn hidden"><b>הזמנה בהתראה קצרה:</b> המועד קרוב מ-${f.min_advance_hours} שעות. הבקשה תישלח לוועד הבית ו<b>תאושר רק לאחר אישור ידני</b> (כדאי גם ליצור קשר עם הוועד).</div>
        ${f.booking_mode === 'both' ? html`<div class="seg" role="radiogroup" aria-label="סוג הזמנה">
          <label><input type="radio" name="mode" value="hours" ${st.mode === 'hours' ? 'checked' : ''}>טווח שעות</label>
          <label><input type="radio" name="mode" value="full" ${st.mode === 'full' ? 'checked' : ''}>יום שלם</label></div>` : ''}
        <div id="bk-dyn"></div>
        <label class="field"><span>סוג האירוע</span>
          <select id="bk-type">${EVENT_TYPES.map((t) => html`<option ${(known ? typeVal : 'אחר') === t ? 'selected' : ''}>${t}</option>`)}</select></label>
        <label class="field ${known ? 'hidden' : ''}" id="bk-type-other-w"><span>פרטו את סוג האירוע</span><input id="bk-type-other" type="text" maxlength="60" value="${known ? '' : typeVal === 'אחר' ? '' : typeVal}"></label>
        <label class="field"><span>מספר משתתפים משוער</span><input id="bk-guests" type="number" inputmode="numeric" min="1" max="${f.max_guests}" required value="${edit ? booking.guests : ''}">
          <span class="hint">עד ${f.max_guests} משתתפים</span></label>
        <label class="field"><span>הערות נוספות (לא חובה)</span><textarea id="bk-notes" maxlength="500">${edit ? booking.notes || '' : ''}</textarea></label>
        ${edit ? '' : html`<label class="check"><input type="checkbox" id="bk-pay50"><span>מאשר/ת תשלום של 50 ₪ באמצע שבוע ו-150 ₪ בסופ"ש בעת לקיחת המפתח מוועד הבית</span></label>`}
        ${edit ? '' : html`<label class="check" id="bk-rules-w"><input type="checkbox" id="bk-rules" disabled><span>קראתי והסכמתי ל<a href="#" data-act="show-rules">תקנון חדר הדיירים</a><br><small class="muted" id="bk-rules-hint">יש ללחוץ על "תקנון חדר הדיירים" ולקרוא אותו לפני סימון האישור.</small></span></label>`}
        <div class="notice" style="margin-top:1rem">
          ${f.require_approval ? 'ההזמנה תישלח לאישור ועד הבית, והסטטוס יופיע באזור האישי.' : 'ההזמנה תאושר מיידית.'}
          ${f.cancel_deadline_hours ? ` ניתן לבטל${f.allow_resident_edit ? ' או לערוך' : ''} עד ${f.cancel_deadline_hours} שעות לפני האירוע.` : ''}
          ${f.payment_required ? html`<br><b>תשלום:</b> דמי שימוש ${money(f.fee_amount)}${f.deposit_amount > 0 ? html`, פיקדון ${money(f.deposit_amount)}` : ''}.${f.payment_instructions ? html` ${f.payment_instructions}` : ''}` : ''}
        </div>
      </div>
      <div class="modal-foot"><button class="btn btn-primary" type="submit" id="bk-submit">${edit ? 'שמירת שינויים' : 'שליחת הזמנה'}</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div>
    </form>`, { label: 'טופס הזמנה' });

  const q = (s) => m.el.querySelector(s);
  const dyn = q('#bk-dyn'), errBox = q('#bk-err');

  const timeOpts = (from, to, step, sel, dis) => { const o = []; for (let t = from; t <= to; t += step) o.push(html`<option value="${t}" ${t === sel ? 'selected' : ''} ${dis(t) ? 'disabled' : ''}>${fmtMin(t)}${dis(t) ? ' (לא זמין)' : ''}</option>`); return o; };

  function drawDyn() {
    const wins = st.wins;
    if (st.mode === 'full') {
      st.s = f.open_min; st.e = f.close_min;
      const ok = rangeFree(wins, f.open_min, f.close_min);
      mount(dyn, html`<div class="notice ${ok ? '' : 'bad'}">יום שלם: <b class="ltr">${fmtRange(f.open_min, f.close_min)}</b>. ${ok ? 'התאריך פנוי ליום שלם.' : 'התאריך אינו פנוי ליום שלם – בחרו תאריך אחר.'}</div>`);
      return;
    }
    if (!wins.length) { mount(dyn, html`<div class="notice bad">אין שעות פנויות בתאריך זה. בחרו תאריך אחר.</div>`); st.s = st.e = null; return; }
    const startOk = (t) => wins.some(([a, b]) => t >= a && t + f.time_step_min <= b);
    if (st.s == null || !startOk(st.s)) { const w = wins[0]; st.s = w[0]; st.e = null; }
    const maxE = Math.min(f.close_min, st.s + f.max_duration_min);
    if (st.e == null || st.e <= st.s || st.e > maxE || !rangeFree(wins, st.s, st.e)) {
      let e = Math.min(st.s + 120, maxE); while (e > st.s && !rangeFree(wins, st.s, e)) e -= f.time_step_min;
      st.e = e > st.s ? e : st.s + f.time_step_min;
    }
    mount(dyn, html`
      <div class="row keep">
        <label class="field"><span>שעת התחלה</span><select id="bk-s">${timeOpts(f.open_min, f.close_min - f.time_step_min, f.time_step_min, st.s, (t) => !startOk(t))}</select></label>
        <label class="field"><span>שעת סיום</span><select id="bk-e">${timeOpts(st.s + f.time_step_min, maxE, f.time_step_min, st.e, (t) => !rangeFree(wins, st.s, t))}</select></label>
      </div>
      <p class="muted small" style="margin-top:-.4rem">משך מקסימלי: ${f.max_duration_min / 60} שעות. שעות פנויות: ${wins.map(([a, b]) => `${fmtRange(a, b)}`).join(' · ')}</p>`);
  }

  const updShort = () => q('#bk-short').classList.toggle('hidden', !(f.allow_short_notice && st.date && st.date <= addDays(S.cfg.today, Math.ceil(f.min_advance_hours / 24))));
  async function loadDay() {
    updShort();
    mount(dyn, html`<div class="muted small">בודק זמינות…</div>`);
    try {
      const d = await ensureCalendarFor(st.date);
      if (d.state === 'past') throw new Error('לא ניתן להזמין תאריך שעבר');
      if (d.state === 'closed') throw new Error(`ניתן להזמין עד ${f.max_advance_days} ימים מראש`);
      if (d.state === 'blocked') throw new Error('התאריך חסום להזמנות על ידי ועד הבית');
      st.ivs = d.iv.filter((i) => !(edit && st.date === booking.event_date && i.m && i.s === booking.start_min && i.e === booking.end_min));
      st.wins = freeWindows(st.ivs, f);
      if (edit && st.date === booking.event_date && st.s == null) { st.s = booking.start_min; st.e = booking.end_min; }
      // ברירת מחדל להזמנה חדשה: 17:00–19:00 (אם פנוי ובמסגרת הכללים)
      if (!edit && st.s == null && st.mode === 'hours' && 1020 >= f.open_min && 1140 <= f.close_min && 1140 - 1020 <= f.max_duration_min && rangeFree(st.wins, 1020, 1140)) { st.s = 1020; st.e = 1140; }
      drawDyn();
    } catch (e) { st.wins = []; st.s = st.e = null; mount(dyn, html`<div class="notice bad">${e.message}</div>`); }
  }

  q('#bk-date').addEventListener('change', (e) => { st.date = e.target.value; st.s = st.e = null; loadDay(); });
  m.el.addEventListener('change', (e) => {
    if (e.target.name === 'mode') { st.mode = e.target.value; drawDyn(); }
    else if (e.target.id === 'bk-s') { st.s = Number(e.target.value); st.e = null; drawDyn(); }
    else if (e.target.id === 'bk-e') { st.e = Number(e.target.value); }
    else if (e.target.id === 'bk-type') { q('#bk-type-other-w').classList.toggle('hidden', e.target.value !== 'אחר'); }
  });
  const unlockRules = () => { const c = q('#bk-rules'); if (c && c.disabled) { c.disabled = false; const h = q('#bk-rules-hint'); if (h) h.classList.add('hidden'); } };
  m.el.addEventListener('click', (e) => {
    if (e.target.closest('[data-act=show-rules]')) { e.preventDefault(); showRulesModal().then(unlockRules); }
    else if (e.target.closest('#bk-rules-w') && q('#bk-rules') && q('#bk-rules').disabled) { e.preventDefault(); showRulesModal().then(unlockRules); }
  });
  // טעינה ראשונית: אם התאריך שנבחר כבר נטען ב-S.cal
  loadDay();

  q('#bk-form').addEventListener('submit', async (ev) => {
    ev.preventDefault(); errBox.classList.add('hidden');
    const show = (msg) => { errBox.textContent = msg; errBox.classList.remove('hidden'); errBox.scrollIntoView({ block: 'nearest', behavior: 'smooth' }); };
    if (!st.date) return show('יש לבחור תאריך');
    if (st.s == null || st.e == null) return show('יש לבחור שעות פנויות');
    if (st.mode === 'full' && !rangeFree(st.wins, f.open_min, f.close_min)) return show('התאריך אינו פנוי ליום שלם');
    const guests = parseInt(q('#bk-guests').value, 10);
    if (!guests || guests < 1) return show('יש להזין מספר משתתפים משוער');
    let type = q('#bk-type').value; if (type === 'אחר') type = q('#bk-type-other').value.trim() || 'אחר';
    if (!edit && q('#bk-rules').disabled) return show('יש לפתוח ולקרוא את התקנון לפני האישור');
    if (!edit && !q('#bk-rules').checked) return show('יש לאשר שקראתם והסכמתם לתקנון חדר הדיירים');
    const common = { p_date: st.date, p_start: st.s, p_end: st.e, p_event_type: type, p_guests: guests, p_notes: ([q('#bk-notes').value.trim(), (!edit && q('#bk-pay50') && q('#bk-pay50').checked) ? '✔ מאשר/ת תשלום 50 ₪ באמצע שבוע / 150 ₪ בסופ"ש בלקיחת מפתח מהוועד' : ''].filter(Boolean).join('\n').slice(0, 500)) || null,
                     p_full_name: q('#bk-name').value.trim(), p_phone: q('#bk-phone').value.trim() };
    await busy(q('#bk-submit'), async () => {
      try {
        const r = edit
          ? await authed('resident_update_booking', { p_id: booking.id, ...common })
          : await authed('resident_create_booking', { p_facility: f.id, p_rules_version: rules.version, ...common });
        m.close(); S.my = null;
        const { y, m: mo } = parseYMD(r.booking.event_date); S.y = y; S.m = mo; S.cal = {};
        showBookingDetails(r.booking, { fresh: true, edited: edit });
        if (S.view === 'calendar') { renderCalendar(); loadCalendar(false); } else if (S.view === 'mine') showMine();
      } catch (ex) {
        if (ex.sessionExpired) { m.close(); return fail(ex); }
        show(ex.message); loadDay();
      }
    });
  });
}

// ------------------------------------------------------------------ פרטי הזמנה / אישור
function showBookingDetails(b, { fresh = false, edited = false } = {}) {
  const f = S.cfg.facilities.find((x) => x.id === b.facility_id) || S.f;
  const bn = S.cfg.building_name || 'נמל 12';
  const pending = b.status === 'pending';
  const m = openModal(html`
    <div class="modal-head no-print"><h2>${fresh ? (edited ? 'ההזמנה עודכנה' : 'ההזמנה התקבלה') : 'פרטי הזמנה'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body">
      <div class="print-only"><h2>אישור הזמנה – חדר דיירים, ${bn}</h2></div>
      ${fresh ? html`<div class="center">
        <div class="success-mark" aria-hidden="true"><svg width="40" height="40" viewBox="0 0 24 24" fill="none" stroke="#3f7d3a" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"><path d="M5 12.5l4.5 4.5L19 7.5"/></svg></div>
        <p class="lead" style="font-size:1.15rem;font-weight:700">${pending ? 'ההזמנה נשלחה לאישור ועד הבית' : 'ההזמנה אושרה!'}</p>
        <div class="muted small">מספר הזמנה</div><div class="bigno">${b.booking_no}</div></div>` : html`<div class="center"><div class="muted small">מספר הזמנה</div><div class="bigno">${b.booking_no}</div><div>${badge(b)}</div></div>`}
      <dl class="kv" style="margin-top:1rem">
        <dt>סטטוס</dt><dd>${STATUS[b.status]?.label}</dd>
        <dt>תאריך</dt><dd>${fmtDateLong(b.event_date)}</dd>
        <dt>שעות</dt><dd class="ltr" style="direction:rtl">${bookingTimeText(b)}</dd>
        <dt>סוג אירוע</dt><dd>${b.event_type}</dd>
        <dt>משתתפים</dt><dd>${b.guests}</dd>
        <dt>מזמין/ה</dt><dd>${b.full_name} · דירה ${b.apt_number}</dd>
        <dt>טלפון</dt><dd class="ltr">${b.phone}</dd>
        ${b.notes ? html`<dt>הערות</dt><dd>${b.notes}</dd>` : ''}
        ${b.rules_version ? html`<dt>תקנון שאושר</dt><dd>גרסה ${b.rules_version} · ${fmtDateTimeIL(b.rules_accepted_at)}</dd>` : ''}
        ${Number(b.payment_amount) > 0 ? html`<dt>דמי שימוש</dt><dd>${money(b.payment_amount)} · ${PAY[b.payment_status]}</dd>` : ''}
        ${Number(b.deposit_amount) > 0 ? html`<dt>פיקדון</dt><dd>${money(b.deposit_amount)} · ${DEP[b.deposit_status]}</dd>` : ''}
        ${b.cancel_reason && ['cancelled', 'rejected'].includes(b.status) ? html`<dt>סיבה</dt><dd>${b.cancel_reason}</dd>` : ''}
      </dl>
      ${(Number(b.payment_amount) > 0 || Number(b.deposit_amount) > 0) && f.payment_instructions && b.payment_status === 'unpaid' ? html`<div class="notice warn" style="margin-top:1rem"><b>הוראות תשלום:</b> ${f.payment_instructions}</div>` : ''}
      ${pending ? html`<div class="notice" style="margin-top:1rem">תקבלו עדכון בסטטוס ההזמנה באזור האישי ("ההזמנות שלי"). עד לאישור המועד שמור עבורכם.</div>` : ''}
    </div>
    <div class="modal-foot no-print">
      ${['pending', 'approved'].includes(b.status) ? html`
        <a class="btn btn-wa" href="${whatsappLink(b, bn)}" target="_blank" rel="noopener">שיתוף בוואטסאפ</a>
        <button class="btn btn-outline" data-act="ics">הוספה ליומן (ICS)</button>
        <a class="btn btn-outline" href="${googleCalLink(b, bn)}" target="_blank" rel="noopener">יומן גוגל</a>` : ''}
      <button class="btn btn-outline" data-act="print">הדפסה / שמירה כ-PDF</button>
      ${fresh ? html`<button class="btn btn-primary" data-act="to-mine">להזמנות שלי</button>` : html`<button class="btn btn-ghost" data-close>סגירה</button>`}
    </div>`, { label: 'פרטי הזמנה' });
  onActions(m.el, {
    ics: () => downloadFile(`${b.booking_no}.ics`, icsFile(b, bn), 'text/calendar;charset=utf-8'),
    print: () => { document.body.classList.add('printing'); const done = () => { document.body.classList.remove('printing'); window.removeEventListener('afterprint', done); }; window.addEventListener('afterprint', done); setTimeout(() => window.print(), 50); },
    'to-mine': () => { m.close(); location.hash = '#/mine'; },
  });
}

// ------------------------------------------------------------------ ההזמנות שלי
async function showMine() {
  if (!S.me) {
    mount(view, html`<div class="card center" style="max-width:480px;margin:2rem auto"><h1>ההזמנות שלי</h1>
      <p>כדי לראות ולנהל את ההזמנות שלכם יש להזדהות עם מספר דירה וקוד אישי.</p><button class="btn btn-primary" data-act="login">כניסת דיירים</button></div>`);
    return;
  }
  mount(view, html`<div class="loading-screen"><div><div class="spinner"></div>טוען הזמנות…</div></div>`);
  try { S.my = await authed('resident_my_bookings'); } catch (e) { return fail(e); }
  const card = (b) => {
    const f = S.cfg.facilities.find((x) => x.id === b.facility_id) || S.f;
    return html`<article class="card bcard">
      <div class="top"><div><div class="when">${fmtDateLong(b.event_date)}</div><div class="ltr" style="direction:rtl">${bookingTimeText(b)} · ${b.event_type}</div></div>${badge(b)}</div>
      <div class="muted small">הזמנה <span class="ltr">${b.booking_no}</span> · ${b.guests} משתתפים · ${b.full_name}${Number(b.payment_amount) > 0 && b.payment_status === 'unpaid' && ['pending', 'approved'].includes(b.status) ? ' · ממתין לתשלום' : ''}</div>
      ${b.status === 'rejected' && b.cancel_reason ? html`<div class="notice bad">סיבת הדחייה: ${b.cancel_reason}</div>` : ''}
      <div class="acts">
        <button class="btn btn-outline btn-sm" data-act="details" data-id="${b.id}">פרטים</button>
        ${['pending', 'approved'].includes(b.status) && new Date(b.end_ts) > new Date() ? html`<a class="btn btn-wa btn-sm" target="_blank" rel="noopener" href="${whatsappLink(b, S.cfg.building_name)}">שיתוף</a>` : ''}
        ${b.can_edit ? html`<button class="btn btn-outline btn-sm" data-act="edit" data-id="${b.id}">עריכה</button>` : ''}
        ${b.can_cancel ? html`<button class="btn btn-danger-outline btn-sm" data-act="cancel" data-id="${b.id}">ביטול הזמנה</button>` : ''}
      </div>
      ${['pending', 'approved'].includes(b.status) && !b.can_cancel && new Date(b.start_ts) > new Date() ? html`<div class="muted small">חלף המועד לביטול/עריכה עצמית (${f.cancel_deadline_hours} שעות לפני האירוע). לשינויים פנו לוועד הבית.</div>` : ''}
    </article>`;
  };
  mount(view, html`
    <div class="page-head"><h1>ההזמנות שלי</h1><button class="btn btn-primary" data-act="new">+ הזמנה חדשה</button></div>
    <h2>הזמנות עתידיות</h2>
    ${S.my.upcoming.length ? html`<div class="blist">${S.my.upcoming.map(card)}</div>` : html`<div class="card empty">אין הזמנות עתידיות.</div>`}
    <h2 style="margin-top:1.6rem">היסטוריה</h2>
    ${S.my.history.length ? html`<div class="blist">${S.my.history.map(card)}</div>` : html`<div class="card empty">אין היסטוריית הזמנות.</div>`}`);
}
const findBooking = (id) => [...(S.my?.upcoming || []), ...(S.my?.history || [])].find((b) => b.id === id);

async function cancelBooking(id) {
  const b = findBooking(id); if (!b) return;
  const reason = await confirmDialog({ title: 'ביטול הזמנה', danger: true, ok: 'כן, לבטל את ההזמנה', cancel: 'לא, לחזור',
    body: `לבטל את ההזמנה ל${fmtDateLong(b.event_date)}, ${fmtRange(b.start_min, b.end_min)}? הפעולה אינה הפיכה והמועד ישוחרר לדיירים אחרים.`,
    input: { label: 'סיבת הביטול (לא חובה)', placeholder: '' } });
  if (reason === null) return;
  try { await authed('resident_cancel_booking', { p_id: id, p_reason: reason || null }); toast('ההזמנה בוטלה'); S.cal = {}; showMine(); }
  catch (e) { fail(e); }
}

// ------------------------------------------------------------------ תקנון
function rulesHtml(r) {
  return html`<div class="rules"><ol>${r.items.map((t) => html`<li>${t}</li>`)}</ol>
    <p class="muted small">גרסה ${r.version} · עודכן ב-${fmtDateTimeIL(r.created_at)}</p></div>`;
}
async function showRules() {
  mount(view, html`<div class="loading-screen"><div class="spinner"></div></div>`);
  try { S.rules = await rpc('get_rules'); } catch (e) { return mount(view, html`<div class="card">${e.message}</div>`); }
  mount(view, html`<div class="page-head"><h1>תקנון חדר הדיירים</h1><button class="btn btn-outline" data-act="print-page">הדפסה</button></div><div class="card">${rulesHtml(S.rules)}</div>`);
}
async function showRulesModal() {
  try { const r = await getRules(); const mm = openModal(html`<div class="modal-head"><h2>תקנון חדר הדיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body">${rulesHtml(r)}</div><div class="modal-foot"><button class="btn btn-primary" data-close data-agree="1">מאשר את התקנון</button></div>`, { cls: 'modal-lg', label: 'תקנון' }); mm.el.addEventListener('click', (e) => { if (e.target.closest('[data-agree]')) { const c = document.getElementById('bk-rules'); if (c) { c.disabled = false; c.checked = true; const h = document.getElementById('bk-rules-hint'); if (h) h.classList.add('hidden'); } } }); return mm; }
  catch (e) { fail(e); }
}

// ------------------------------------------------------------------ אירועי לחיצה
onActions(document, {
  reload: () => location.reload(),
  nav: (d) => { location.hash = d.h; },
  login: () => openLogin(),
  logout: () => logout(),
  mprev: () => { S.m--; if (S.m < 1) { S.m = 12; S.y--; } loadCalendar(); },
  mnext: () => { S.m++; if (S.m > 12) { S.m = 1; S.y++; } loadCalendar(); },
  mtoday: () => { const t = parseYMD(S.cfg.today); S.y = t.y; S.m = t.m; loadCalendar(); },
  day: (d) => onDay(d.date),
  new: () => startBooking(S.cfg.today && addDays(S.cfg.today, S.f.allow_short_notice ? 1 : Math.max(1, Math.ceil(S.f.min_advance_hours / 24)))),
  details: (d) => { const b = findBooking(d.id); if (b) showBookingDetails(b); },
  edit: (d) => { const b = findBooking(d.id); if (b) startBooking(b.event_date, b); },
  cancel: (d) => cancelBooking(d.id),
  'print-page': () => window.print(),
});

// קישורי התחברות/איפוס סיסמה של מנהלים מ-Supabase שנחתו בדף הדיירים (Site URL = שורש האתר) – מעבירים לממשק הניהול.
if (/(^#|&)(access_token|error)=/.test(location.hash)) location.replace('admin.html' + location.hash);
else init();
