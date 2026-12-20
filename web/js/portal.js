// האזור האישי של הדייר: כניסה/הרשמה באימייל וסיסמה, עמוד בית, קבלות, פניות, תקנונים, פרופיל.
import { rpc } from './api.js';
import { html, mount, $, toast, openModal, confirmDialog, busy, onActions, fmtDateShort, fmtDateLong, fmtDateTimeIL, money, HE_MONTHS } from './common.js';
import { ROLES, OCC, TSTATUS, TICKET_CATS, receiptModal, incomeFor, periodsText, monthChips, ymLabel } from './finance.js?v=20261220b';
import { bookingTimeText, badge } from './common.js';

// תשלומים/קבלות ופניות לוועד – עדיין לא פתוחים לדיירים (מוצג "בקרוב")
const SOON = true;
let C = null; // { S, view, authed, fail, renderChrome, route, loggedIn }
export function initPortal(ctx) { C = ctx; }
const S = () => C.S;
const spin = () => mount(C.view, html`<div class="loading-screen"><div class="spinner"></div></div>`);
const errBox = (el, m) => { el.textContent = m; el.classList.remove('hidden'); };

// ============================================================ כניסה / הרשמה / שכחתי סיסמה
let AUTH_TAB = 'login';
export function showAuth(note = '') {
  const cfg = S().cfg || {};
  const regOpen = ['open', 'code'].includes(cfg.registration_mode);
  const tab = (k, l) => html`<button type="button" class="${AUTH_TAB === k ? 'on' : ''}" data-act="atab" data-t="${k}">${l}</button>`;
  mount(C.view, html`<div class="auth-wrap">
    <div class="auth-hero"><h1>האזור האישי של דיירי ${cfg.building_name || 'נמל 12'}</h1>
      <p>קבלות על תשלומי ועד הבית, פניות לוועד, תקנוני הבניין, הצבעות והזמנת חדר הדיירים – הכול במקום אחד.</p></div>
    <div class="card auth-card">
      <div class="vtabs">${tab('login', 'כניסה')}${regOpen ? tab('register', 'הרשמה') : ''}${tab('forgot', 'שכחתי סיסמה')}</div>
      ${note ? html`<div class="notice">${note}</div>` : ''}
      <div class="form-error hidden" id="au-err" role="alert"></div>
      <div id="au-body"></div>
    </div></div>`);
  const body = $('#au-body'), eb = $('#au-err');
  if (AUTH_TAB === 'register' && regOpen) {
    const needBC = cfg.registration_mode === 'code';
    mount(body, html`<form id="reg-form" novalidate>
      <p class="muted small">ממלאים פעם אחת. שדות עם <b>*</b> הם חובה. אם הוועד כבר רשם אתכם, החשבון ישויך לרשומה שלכם בדירה.</p>
      <div class="seg" role="radiogroup">${Object.entries(ROLES).filter(([k]) => k !== 'family').map(([k, l], i) => html`<label><input type="radio" name="role" value="${k}" ${i === 0 ? 'checked' : ''}>${l}</label>`)}</div>
      <div class="grid2">
        <label class="field"><span>שם מלא *</span><input name="name" required maxlength="60" autocomplete="name"></label>
        <label class="field"><span>מספר דירה *</span><input name="apt" required maxlength="10" autocomplete="off"></label>
        <label class="field"><span>אימייל (לא חובה)</span><input name="email" type="email" dir="ltr" maxlength="120" autocomplete="email"><span class="hint">הכניסה לאתר היא עם הטלפון והסיסמה. האימייל משמש לקבלות ולשחזור סיסמה.</span></label>
        <label class="field"><span>טלפון נייד *</span><input name="phone" type="tel" dir="ltr" inputmode="tel" required maxlength="20" autocomplete="tel"></label>
        <label class="field"><span>סיסמה * (לפחות 8 תווים)</span><input name="pw" type="password" required minlength="8" maxlength="72" autocomplete="new-password"></label>
        <label class="field"><span>אימות סיסמה *</span><input name="pw2" type="password" required minlength="8" maxlength="72" autocomplete="new-password"></label>
        ${needBC ? html`<label class="field"><span>קוד הבניין *</span><input name="bc" required maxlength="32" autocomplete="off"><span class="hint">פורסם ע"י הוועד בקבוצת הבניין.</span></label>` : ''}
      </div>
      <button class="btn btn-primary btn-block" type="submit">הרשמה וכניסה</button></form>`);
    $('#reg-form').addEventListener('submit', async (e) => {
      e.preventDefault(); eb.classList.add('hidden'); const v = e.target.elements;
      if (!v.name.value.trim() || !v.apt.value.trim() || !v.phone.value.trim() || !v.pw.value) return errBox(eb, 'יש למלא את כל שדות החובה (מסומנים ב-*)');
      if (v.pw.value !== v.pw2.value) return errBox(eb, 'הסיסמאות אינן תואמות');
      await busy(e.submitter, async () => {
        try {
          const r = await rpc('resident_signup', { p_apartment: v.apt.value.trim(), p_name: v.name.value.trim(), p_email: v.email.value.trim(), p_phone: v.phone.value.trim(),
            p_password: v.pw.value, p_role: e.target.querySelector('[name=role]:checked').value, p_building_code: v.bc ? v.bc.value.trim() : null });
          if (!r.ok) return errBox(eb, r.message);
          AUTH_TAB = 'login'; await C.loggedIn(r.token, true);
        } catch (ex) { errBox(eb, ex.message); }
      });
    });
  } else if (AUTH_TAB === 'forgot') {
    mount(body, html`<form id="fg-form" novalidate><p class="muted small">נשלח אליכם למייל קוד בן 6 ספרות לאיפוס הסיסמה.</p>
      <label class="field"><span>אימייל</span><input name="email" type="email" dir="ltr" required autocomplete="email"></label>
      <button class="btn btn-primary btn-block" type="submit">שליחת קוד</button></form>
      <form id="rs-form" class="hidden" novalidate style="margin-top:1rem">
      <label class="field"><span>הקוד שקיבלתם במייל</span><input name="code" inputmode="numeric" maxlength="6" required autocomplete="one-time-code"></label>
      <label class="field"><span>סיסמה חדשה (לפחות 8 תווים)</span><input name="pw" type="password" minlength="8" required autocomplete="new-password"></label>
      <button class="btn btn-primary btn-block" type="submit">קביעת סיסמה וכניסה</button></form>
      <p class="muted small" style="margin-top:1rem">לא מקבלים מייל? פנו לוועד הבית לקבלת סיסמה זמנית.</p>`);
    let email = '';
    $('#fg-form').addEventListener('submit', async (e) => {
      e.preventDefault(); eb.classList.add('hidden'); email = e.target.elements.email.value.trim();
      await busy(e.submitter, async () => {
        try { const r = await rpc('resident_forgot_password', { p_email: email }); if (!r.ok) return errBox(eb, r.message); toast(r.message, 'ok', 7000); $('#rs-form').classList.remove('hidden'); $('#rs-form [name=code]').focus(); }
        catch (ex) { errBox(eb, ex.message); }
      });
    });
    $('#rs-form').addEventListener('submit', async (e) => {
      e.preventDefault(); eb.classList.add('hidden'); const v = e.target.elements;
      await busy(e.submitter, async () => {
        try { const r = await rpc('resident_reset_password', { p_email: email, p_code: v.code.value.trim(), p_new: v.pw.value }); if (!r.ok) return errBox(eb, r.message); AUTH_TAB = 'login'; toast('הסיסמה עודכנה'); await C.loggedIn(r.token); }
        catch (ex) { errBox(eb, ex.message); }
      });
    });
  } else {
    AUTH_TAB = 'login';
    mount(body, html`<form id="login-form" novalidate>
      <label class="field"><span>טלפון נייד</span><input name="email" type="tel" inputmode="tel" dir="ltr" required autocomplete="username" autofocus placeholder="05X-XXXXXXX" value="${localStorage.getItem('n12_phone') || ''}"></label>
      <label class="field"><span>סיסמה</span><input name="pw" type="password" required autocomplete="current-password"></label>
      <button class="btn btn-primary btn-block" type="submit">כניסה</button>
      ${regOpen ? html`<p class="center muted small" style="margin:1rem 0 0">פעם ראשונה? <a href="#" data-act="atab" data-t="register">להרשמה</a></p>` : html`<p class="center muted small" style="margin:1rem 0 0">אין לכם חשבון? פנו לוועד הבית.</p>`}</form>`);
    $('#login-form').addEventListener('submit', async (e) => {
      e.preventDefault(); eb.classList.add('hidden'); const v = e.target.elements;
      await busy(e.submitter, async () => {
        try {
          const r = await rpc('resident_login_email', { p_email: v.email.value.trim(), p_password: v.pw.value });
          if (!r.ok) return errBox(eb, r.message);
          try { localStorage.setItem('n12_phone', v.email.value.trim()); } catch { /* ignore */ }
          await C.loggedIn(r.token);
        } catch (ex) { errBox(eb, ex.message); }
      });
    });
  }
}

// ============================================================ עמוד הבית
export async function showHome() {
  spin();
  let h; try { h = await C.authed('resident_home'); } catch (e) { return C.fail(e); }
  const me = h.me; S().me = me;
  mount(C.view, html`<div class="home-hello"><h1>שלום ${me.full_name.split(' ')[0]} 👋</h1><p class="muted">דירה ${me.apartment}${me.floor ? ` · קומה ${me.floor}` : ''} · ${ROLES[me.role] || ''}</p></div>
    ${!me.verified ? html`<div class="notice warn">החשבון שלכם ממתין לאישור ועד הבית. אחרי האישור תוכלו לראות את רשימת הדיירים ולהצביע. כל שאר האפשרויות זמינות כבר עכשיו.</div>` : ''}
    <div class="tiles">
      <a class="tile" href="#/calendar"><span class="t-ic">📅</span><b>מועדון דיירים</b><span>${h.upcoming.length ? `${h.upcoming.length} הזמנות קרובות` : 'לוח שנה והזמנה'}</span></a>
      <a class="tile" href="#/directory"><span class="t-ic">👥</span><b>רשימת דיירים</b><span>הדיירים לפי דירה</span></a>
      <a class="tile" href="#/bylaws"><span class="t-ic">📘</span><b>תקנוני הבניין</b><span>${h.bylaws_count ? `${h.bylaws_count + 1} תקנונים` : 'תקנון חדר הדיירים'}</span></a>
      ${S().cfg?.voting_enabled ? html`<a class="tile" href="#/votes"><span class="t-ic">🗳️</span><b>הצבעות</b><span>${S().votePending ? `${S().votePending} ממתינות להצבעה` : 'הצבעות הבניין'}</span></a>` : ''}
      ${me.is_committee ? html`<a class="tile" href="admin.html"><span class="t-ic">🛡️</span><b>ניהול הבניין</b><span>פניות, כספים, דיירים והגדרות</span></a>` : ''}
      <a class="tile" href="#/profile"><span class="t-ic">👤</span><b>הפרופיל שלי</b><span>פרטים ושינוי סיסמה</span></a>
      <div class="tile soon" aria-disabled="true"><span class="t-ic">🧾</span><b>תשלומים וקבלות</b><span>בקרוב</span></div>
      <div class="tile soon" aria-disabled="true"><span class="t-ic">🛠️</span><b>פניות לוועד</b><span>בקרוב</span></div>
    </div>
    ${h.upcoming.length ? html`<div class="card"><h2>ההזמנות הקרובות שלי</h2>${h.upcoming.map((b) => html`<div class="res-row"><div class="grow"><b>${fmtDateLong(b.event_date)}</b><br><span class="muted small">${bookingTimeText(b)} · ${b.event_type}</span></div>${badge(b)}</div>`)}
      <a class="btn btn-ghost btn-sm" href="#/mine">לכל ההזמנות</a></div>` : ''}`);
}

// ============================================================ קבלות
const soonPage = (title) => mount(C.view, html`<div class="page-head"><h1>${title}</h1></div><div class="card empty"><p style="margin:0">בקרוב</p></div>`);
export async function showReceipts() {
  if (SOON) return soonPage('תשלומים וקבלות');
  spin();
  let r; try { r = await C.authed('resident_receipts'); } catch (e) { return C.fail(e); }
  if (!r.verified) {
    mount(C.view, html`<div class="page-head"><h1>תשלומים וקבלות</h1></div><div class="card"><p>הקבלות של הדירה יוצגו לאחר שוועד הבית יאשר את החשבון שלכם (דירה ${S().me.apartment}).</p><p class="muted">אפשר לפנות לוועד דרך <a href="#/tickets">פניות</a>.</p></div>`);
    return;
  }
  S().receipts = r.receipts;
  const cym = S().cfg.today.slice(0, 7);
  mount(C.view, html`<div class="page-head"><h1>תשלומים וקבלות</h1></div>
    <div class="card"><div class="row-wrap"><h2 class="grow" style="margin:0">ועד בית ${r.year}</h2>${Number(r.fee) ? html`<span class="muted">${money(r.fee)} לחודש</span>` : ''}</div>${monthChips(r.year, r.paid, cym)}
      ${Object.keys(r.paid_prev || {}).length ? html`<h3 style="margin:1rem 0 .4rem">${r.year - 1}</h3>${monthChips(r.year - 1, r.paid_prev, cym)}` : ''}</div>
    <h2 class="sec">הקבלות שלי (${r.receipts.length})</h2>
    ${r.receipts.length ? html`<div class="blist">${r.receipts.map((i) => html`<button class="card rc-row" data-act="myrc" data-id="${i.id}">
      <span class="grow"><b>קבלה #${i.receipt_no}</b> · ${fmtDateShort(i.income_date)}<br><span class="muted small">${incomeFor(i)}</span></span><b class="amt">${money(i.amount)}</b></button>`)}</div>`
      : html`<div class="card empty">עדיין אין קבלות לדירה.</div>`}`);
}

// ============================================================ פניות
export async function showTickets() {
  if (SOON) return soonPage('פניות לוועד');
  spin();
  let list; try { list = await C.authed('resident_tickets'); } catch (e) { return C.fail(e); }
  S().tickets = list;
  mount(C.view, html`<div class="page-head"><h1>פניות לוועד הבית</h1><button class="btn btn-primary" data-act="tnew">+ פנייה חדשה</button></div>
    <p class="muted">דיווח על תקלה בבניין, בקשה או הצעה. הוועד יקבל התראה ויענה כאן.</p>
    ${list.length ? html`<div class="blist">${list.map((t) => html`<button class="card rc-row" data-act="tview" data-id="${t.id}">
      <span class="grow"><b>#${t.ticket_no} ${t.subject}</b><br><span class="muted small">${t.category} · ${fmtDateTimeIL(t.last_at || t.created_at)}${t.last_by === 'admin' && ['open', 'in_progress'].includes(t.status) ? ' · תגובה חדשה מהוועד' : ''}</span></span>
      <span class="badge ${TSTATUS[t.status][1]}">${TSTATUS[t.status][0]}</span></button>`)}</div>`
      : html`<div class="card empty">אין פניות. לחצו "+ פנייה חדשה" כדי לדווח על תקלה.</div>`}`);
}
function newTicket() {
  const m = openModal(html`<div class="modal-head"><h2>פנייה חדשה לוועד</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="tk"><div class="modal-body"><label class="field"><span>נושא</span><select name="cat">${TICKET_CATS.map((c) => html`<option>${c}</option>`)}</select></label>
      <label class="field"><span>כותרת</span><input name="subject" required maxlength="120" placeholder="למשל: נורה שרופה בלובי קומה 3"></label>
      <label class="field"><span>תיאור</span><textarea name="body" rows="5" required maxlength="4000" placeholder="מה קרה, איפה, ומאז מתי"></textarea></label></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שליחה</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-sm', label: 'פנייה חדשה' });
  m.el.querySelector('#tk').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements;
    await busy(e.submitter, async () => {
      try { const t = await C.authed('resident_ticket_create', { p_category: v.cat.value, p_subject: v.subject.value, p_body: v.body.value }); m.close(); toast(`פנייה #${t.ticket_no} נשלחה לוועד`); showTickets(); }
      catch (ex) { C.fail(ex); }
    });
  });
}
function viewTicket(t) {
  const m = openModal(html`<div class="modal-head"><h2>#${t.ticket_no} ${t.subject}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><p><span class="badge ${TSTATUS[t.status][1]}">${TSTATUS[t.status][0]}</span> <span class="muted small">${t.category} · נפתחה ${fmtDateTimeIL(t.created_at)}</span></p>
      <div class="thread">${t.messages.map((x) => html`<div class="msg ${x.author_type}"><div class="mh"><b>${x.author_type === 'admin' ? 'ועד הבית' : x.author}</b><span>${fmtDateTimeIL(x.at)}</span></div><div class="mb">${x.body}</div></div>`)}</div>
      <label class="field"><span>הוספת תגובה</span><textarea id="tr" rows="3" maxlength="4000"></textarea></label></div>
    <div class="modal-foot"><button class="btn btn-primary" data-send>שליחה</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-lg' });
  m.el.querySelector('[data-send]').addEventListener('click', async (e) => {
    const body = m.el.querySelector('#tr').value.trim(); if (!body) return;
    await busy(e.target, async () => { try { await C.authed('resident_ticket_reply', { p_id: t.id, p_body: body }); m.close(); toast('התגובה נשלחה'); showTickets(); } catch (ex) { C.fail(ex); } });
  });
}

// ============================================================ תקנונים
export async function showBylaws() {
  spin();
  let list, rules; try { [list, rules] = await Promise.all([C.authed('resident_bylaws'), rpc('get_rules')]); } catch (e) { return C.fail(e); }
  const items = (b) => html`<ol>${b.body.split(/\r?\n/).map((x) => x.trim()).filter(Boolean).map((x) => html`<li>${x}</li>`)}</ol>`;
  mount(C.view, html`<div class="page-head"><h1>תקנוני הבניין</h1><button class="btn btn-outline" data-act="print-page">הדפסה</button></div>
    ${list.map((b) => html`<details class="card bylaw"><summary><h2>${b.title}</h2>${b.category ? html`<span class="chip">${b.category}</span>` : ''}</summary>
      <div class="rules">${items(b)}<p class="muted small">עודכן ${fmtDateTimeIL(b.updated_at)}</p></div></details>`)}
    <details class="card bylaw"><summary><h2>תקנון חדר הדיירים</h2><span class="chip">מועדון דיירים</span></summary>
      <div class="rules"><ol>${rules.items.map((x) => html`<li>${x}</li>`)}</ol><p class="muted small">גרסה ${rules.version} · עודכן ${fmtDateTimeIL(rules.created_at)}</p></div></details>`);
}

// ============================================================ פרופיל
export async function showProfile() {
  spin();
  let me; try { me = await C.authed('resident_me'); S().me = me; } catch (e) { return C.fail(e); }
  mount(C.view, html`<div class="page-head"><h1>הפרופיל שלי</h1><button class="btn btn-ghost" data-act="logout">יציאה</button></div>
    <form class="card" id="pf" style="max-width:620px"><h2>פרטים אישיים</h2>
      <p class="muted small">דירה ${me.apartment} · ${ROLES[me.role] || ''} · ${me.verified ? '✔ חשבון מאושר' : 'ממתין לאישור הוועד'}. לשינוי דירה או סוג דייר פנו לוועד.</p>
      <div class="grid2"><label class="field"><span>שם מלא</span><input name="full_name" required maxlength="60" value="${me.full_name}"></label>
        <label class="field"><span>טלפון</span><input name="phone" type="tel" dir="ltr" required value="${me.phone || ''}"></label>
        <label class="field"><span>אימייל (לא חובה, לכניסה ולקבלות)</span><input name="email" type="email" dir="ltr" value="${me.email || ''}"></label></div>
      <button class="btn btn-primary" type="submit">שמירה</button></form>
    <form class="card" id="cpf" style="max-width:620px;margin-top:1rem"><h2>שינוי סיסמה</h2>
      ${me.has_password ? html`<label class="field"><span>סיסמה נוכחית</span><input name="old" type="password" required autocomplete="current-password"></label>` : ''}
      <div class="grid2"><label class="field"><span>סיסמה חדשה (לפחות 8 תווים)</span><input name="pw" type="password" minlength="8" required autocomplete="new-password"></label>
        <label class="field"><span>אימות סיסמה חדשה</span><input name="pw2" type="password" minlength="8" required autocomplete="new-password"></label></div>
      <button class="btn btn-outline" type="submit">עדכון סיסמה</button></form>`);
  $('#pf').addEventListener('submit', async (e) => {
    e.preventDefault(); const p = Object.fromEntries(new FormData(e.target));
    await busy(e.submitter, async () => { try { S().me = await C.authed('resident_update_profile', { p }); C.renderChrome(); toast('הפרטים נשמרו'); } catch (ex) { C.fail(ex); } });
  });
  $('#cpf').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = e.target.elements;
    if (v.pw.value !== v.pw2.value) return toast('הסיסמאות אינן תואמות', 'err');
    await busy(e.submitter, async () => { try { await C.authed('resident_change_password', { p_old: v.old ? v.old.value : null, p_new: v.pw.value }); toast('הסיסמה עודכנה'); e.target.reset(); } catch (ex) { C.fail(ex); } });
  });
}

// ============================================================ אלפון דיירים
let DIR = null, DIR_Q = '';
export async function showDirectory() {
  spin();
  try { DIR = await C.authed('resident_directory'); } catch (e) { return C.fail(e); }
  if (!DIR.verified) {
    mount(C.view, html`<div class="page-head"><h1>רשימת דיירים</h1></div><div class="card"><p>רשימת הדיירים תוצג לאחר שוועד הבית יאשר את החשבון שלכם.</p></div>`);
    return;
  }
  mount(C.view, html`<div class="page-head"><h1>רשימת דיירים</h1>${DIR.can_edit_all ? html`<button class="btn btn-primary" data-act="dirnew">+ הוספת דייר</button>` : ''}</div>
    <p class="muted small">${DIR.can_edit_all ? 'כחבר ועד אפשר לערוך, להוסיף ולמחוק דיירים. טלפונים ואימיילים מוצגים רק במסך הניהול.' : 'אפשר לערוך את הפרטים שלכם ושל מי שגר איתכם בדירה: שם, מספר חניה ותמונה.'}</p>
    <div class="dir-search"><input type="search" id="dir-q" placeholder="חיפוש לפי שם או מספר דירה" value="${DIR_Q}" aria-label="חיפוש"></div>
    <div id="dir-list"></div>`);
  const draw = () => {
    const q = DIR_Q.trim().toLowerCase();
    const apts = DIR.apartments.map((a) => ({ ...a, residents: a.residents.filter((r) => !q || a.number.toLowerCase() === q || r.full_name.toLowerCase().includes(q)) }))
      .filter((a) => a.residents.length || (!q && DIR.can_edit_all) || (q && a.number.toLowerCase() === q));
    const n = apts.reduce((x, a) => x + a.residents.length, 0);
    mount($('#dir-list'), apts.length ? html`<p class="muted small">${n} דיירים · ${apts.length} דירות</p><div class="dir-grid">${apts.map((a) => html`<article class="card dir-apt">
      <h3><span class="dir-no">${a.number}</span>דירה ${a.number}${a.floor ? html`<span class="muted small"> · קומה ${a.floor}</span>` : ''}
        ${DIR.can_edit_all ? html`<button class="btn btn-ghost btn-sm" data-act="dirnew" data-apt="${a.id}" title="הוספת דייר לדירה ${a.number}">+ דייר</button>` : ''}</h3>
      ${DIR.can_edit_all ? html`<div class="seg seg-sm dir-occ" role="radiogroup" aria-label="אכלוס דירה ${a.number}">${['owner', 'rented', 'unset'].map((k) => html`<label><input type="radio" name="occ-${a.id}" value="${k}" data-apt="${a.id}" ${a.occupancy === k ? 'checked' : ''}>${OCC[k]}</label>`)}</div>` : ''}
      ${a.residents.length ? a.residents.map((r) => html`<div class="dir-row ${r.mine ? 'mine' : ''}">${avatar(r)}<div class="grow"><b>${r.full_name}</b>${r.mine ? html` <span class="chip">אני</span>` : ''} <span class="muted small">${ROLES[r.role] || ''}</span>
          ${r.parking ? html`<br><span class="muted small">🅿️ חניה ${r.parking}</span>` : ''}</div>
        ${r.can_edit ? html`<button class="btn btn-ghost btn-sm" data-act="diredit" data-id="${r.id}">עריכה</button>` : ''}</div>`) : html`<p class="muted small" style="margin:0">אין דיירים רשומים.</p>`}
    </article>`)}</div>` : html`<div class="card empty">לא נמצאו דיירים.</div>`);
  };
  $('#dir-q').addEventListener('input', (e) => { DIR_Q = e.target.value; draw(); });
  $('#dir-list').addEventListener('change', async (e) => {
    const x = e.target.closest('.dir-occ input'); if (!x) return;
    const a = DIR.apartments.find((y) => y.id === x.dataset.apt); const prev = a.occupancy;
    a.occupancy = x.value;
    try { await C.authed('resident_directory_set_occupancy', { p_apartment_id: a.id, p_occupancy: x.value }); toast(`דירה ${a.number}: ${OCC[x.value]}`); }
    catch (ex) { a.occupancy = prev; draw(); C.fail(ex); }
  });
  draw();
}

const initials = (n) => (n || '').trim().split(/\s+/).slice(0, 2).map((w) => w[0]).join('');
const avatar = (r, size = '') => html`<span class="avatar ${size}" style="${r.photo ? `background-image:url('${r.photo}')` : ''}">${r.photo ? '' : initials(r.full_name)}</span>`;
// מקטין תמונה לריבוע 192px בפורמט JPEG (בערך 10–20KB)
function shrinkPhoto(file) {
  return new Promise((ok, bad) => {
    const img = new Image(); const fr = new FileReader();
    img.onload = () => {
      const n = 192, c = document.createElement('canvas'); c.width = n; c.height = n;
      const k = Math.min(img.width, img.height), x = (img.width - k) / 2, y = (img.height - k) / 2;
      c.getContext('2d').drawImage(img, x, y, k, k, 0, 0, n, n);
      ok(c.toDataURL('image/jpeg', 0.8));
    };
    img.onerror = () => bad(new Error('img'));
    fr.onload = () => { img.src = fr.result; }; fr.onerror = () => bad(new Error('read'));
    fr.readAsDataURL(file);
  });
}

function dirFind(id) { for (const a of DIR.apartments) { const r = a.residents.find((x) => x.id === id); if (r) return [a, r]; } return [null, null]; }

function dirModal(aptId, id) {
  const [a0, r] = id ? dirFind(id) : [DIR.apartments.find((x) => x.id === aptId) || null, null];
  const ed = DIR.can_edit_all, self = r && r.mine;
  const have = new Set(DIR.apartments.map((x) => x.number)), key = (n) => (/^\d+$/.test(n) ? n.padStart(6, '0') : n);
  const choices = [...DIR.apartments.map((x) => ({ v: x.id, n: x.number, parking: x.parking || '' })),
    ...Array.from({ length: 82 }, (_, i) => String(i + 1)).filter((n) => !have.has(n)).map((n) => ({ v: `new:${n}`, n, parking: '' }))]
    .sort((x, y) => key(x.n).localeCompare(key(y.n)));
  const aptOf = r ? DIR.apartments.find((x) => x.residents.some((y) => y.id === r.id)) : a0;
  const m = openModal(html`<div class="modal-head"><h2>${r ? `עריכת ${r.full_name}` : 'הוספת דייר'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="dirf"><div class="modal-body">
      ${ed ? html`<div class="seg" role="radiogroup" aria-label="סוג דייר">${Object.entries(ROLES).map(([k, l]) => html`<label><input type="radio" name="role" value="${k}" ${(r?.role || 'owner') === k ? 'checked' : ''}>${l}</label>`)}</div>` : ''}
      <div class="grid2">
        ${r ? '' : html`<label class="field"><span>דירה *</span><select name="apt">${a0 ? '' : html`<option value="-">בחירת דירה…</option>`}${choices.map((x) => html`<option value="${x.v}" ${a0 && a0.id === x.v ? 'selected' : ''}>דירה ${x.n}</option>`)}<option value="">דירה אחרת…</option></select></label>
          <label class="field hidden" id="dir-newapt"><span>מספר דירה חדשה</span><input name="aptno" maxlength="10"></label>`}
        <label class="field"><span>שם מלא *</span><input name="name" required maxlength="80" value="${r?.full_name || ''}"></label>
        ${!r || self ? html`<label class="field"><span>טלפון</span><input name="phone" type="tel" dir="ltr" value="${r?.phone || ''}"></label>` : ''}
        <label class="field"><span>מספר חניה</span><input name="parking" maxlength="40" value="${r?.parking || ''}" placeholder="אפשר כל מספר"></label>
        ${ed && !r ? html`<label class="field"><span>אימייל</span><input name="email" type="email" dir="ltr"></label>` : ''}
      </div>
      <div class="field"><span>תמונה</span><div class="photo-edit">${avatar(r || {}, 'lg')}<label class="btn btn-outline btn-sm">בחירת תמונה<input type="file" accept="image/*" name="photo" hidden></label>${r?.photo ? html`<button type="button" class="btn btn-ghost btn-sm" data-nophoto>הסרה</button>` : ''}</div></div>
      ${self ? html`<p class="muted small">את האימייל ואת הסיסמה משנים בעמוד <a href="#/profile">הפרופיל</a>.</p>` : r ? html`<p class="muted small">טלפון ואימייל של דיירים מעדכנים במסך הניהול.</p>` : ''}
    </div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${ed && r && !self && !r.has_account ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקה</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-sm' });
  const sel = m.el.querySelector('[name=apt]');
  if (sel) sel.addEventListener('change', () => m.el.querySelector('#dir-newapt').classList.toggle('hidden', sel.value !== ''));
  let photo; // undefined = ללא שינוי, '' = הסרה
  const pv = m.el.querySelector('.photo-edit .avatar');
  m.el.querySelector('[name=photo]').addEventListener('change', async (e) => {
    const file = e.target.files[0]; if (!file) return;
    try { photo = await shrinkPhoto(file); pv.innerHTML = ''; pv.style.backgroundImage = `url("${photo}")`; } catch { toast('לא ניתן לקרוא את התמונה', 'err'); }
  });
  const np = m.el.querySelector('[data-nophoto]');
  if (np) np.addEventListener('click', () => { photo = ''; pv.style.backgroundImage = ''; pv.textContent = initials(r.full_name); np.remove(); });
  m.el.querySelector('#dirf').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    const p = { full_name: f.name.value, role: f.role ? f.role.value : (r?.role || 'owner') };
    if (f.phone) p.phone = f.phone.value;
    p.parking = f.parking.value;
    if (photo !== undefined) p.photo = photo;
    if (f.email) p.email = f.email.value;
    if (!r) {
      if (f.apt.value === '-') return toast('יש לבחור דירה', 'err');
      if (f.apt.value.startsWith('new:')) { p.apartment = f.apt.value.slice(4); } else { p.apartment_id = f.apt.value; p.apartment = f.aptno.value; }
    }
    await busy(e.submitter, async () => {
      try {
        await C.authed('resident_directory_save', { p_id: r ? r.id : null, p }); m.close(); toast('נשמר'); showDirectory(); } catch (ex) { C.fail(ex); }
    });
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת ${r.full_name}`, danger: true, ok: 'מחיקה', body: 'הדייר יימחק מרשימת הדיירים.' }))) return;
    try { await C.authed('resident_directory_delete', { p_id: r.id }); m.close(); toast('נמחק'); showDirectory(); } catch (ex) { C.fail(ex); }
  });
}

onActions(document, {
  atab: (d) => { AUTH_TAB = d.t; showAuth(); },
  myrc: (d) => { const i = (S().receipts || []).find((x) => x.id === d.id); if (i) receiptModal(i); },
  tnew: () => newTicket(),
  dirnew: (d) => dirModal(d.apt || null, null),
  diredit: (d) => dirModal(null, d.id),
  tview: (d) => { const t = (S().tickets || []).find((x) => x.id === d.id); if (t) viewTicket(t); },
});
export { periodsText, ymLabel };
