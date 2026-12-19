// ממשק הניהול: ניהול בניין – ספקים, הוצאות, הכנסות וקבלות, ועד בית, דוחות, תקנונים, פניות.
import { adminRpc as A } from './api.js';
import {
  html, raw, mount, $, $$, toast, openModal, confirmDialog, downloadFile, toCSV, busy, onActions,
  HE_MONTHS, fmtDateShort, fmtDateTimeIL, money, pad,
} from './common.js';
import {
  METHODS, TSTATUS, receiptModal, incomeFor, periodsText, barsChart, waPhone, ymLabel,
} from './finance.js?v=20261219h';

let X = null; // { S, err, render, appBase }
export function initBuilding(ctx) { X = ctx; }
const err = (e) => X.err(e);
const render = () => X.render();
const today = () => X.S.today;
const curYear = () => Number(today().slice(0, 4));
const curYm = () => today().slice(0, 7);
const lastDay = (y, m) => new Date(Date.UTC(y, m, 0)).getUTCDate();
const portalLink = () => `${X.appBase()}#/receipts`;
const methodOpts = (v) => html`<option value="">—</option>${Object.entries(METHODS).map(([k, l]) => html`<option value="${k}" ${v === k ? 'selected' : ''}>${l}</option>`)}`;
let settingsCache = null;
async function settings(force = false) { if (!settingsCache || force) settingsCache = await A('admin_get_app_settings'); return settingsCache; }
export const resetSettingsCache = () => { settingsCache = null; };
const categories = async () => String((await settings()).expense_categories || '').split(/\r?\n|,/).map((x) => x.trim()).filter(Boolean);
async function apts(force = false) { if (!X.S.apts || force) X.S.apts = await A('admin_list_apartments'); return X.S.apts; }

// תקופה: שנה + חודש (0 = כל השנה)
const P = { y: 0, m: 0 };
const ensureP = () => { if (!P.y) { P.y = curYear(); P.m = Number(today().slice(5, 7)); } };
const range = () => (P.m ? [`${P.y}-${pad(P.m)}-01`, `${P.y}-${pad(P.m)}-${lastDay(P.y, P.m)}`] : [`${P.y}-01-01`, `${P.y}-12-31`]);
const periodLabel = () => (P.m ? `${HE_MONTHS[P.m - 1]} ${P.y}` : `שנת ${P.y}`);
const periodPicker = () => html`<div class="period"><button class="btn btn-ghost btn-sm" data-act="pprev" aria-label="הקודם">›</button>
  <select data-change="py" aria-label="שנה">${Array.from({ length: 7 }, (_, k) => curYear() + 1 - k).map((y) => html`<option value="${y}" ${y === P.y ? 'selected' : ''}>${y}</option>`)}</select>
  <select data-change="pm" aria-label="חודש"><option value="0">כל השנה</option>${HE_MONTHS.map((n, k) => html`<option value="${k + 1}" ${k + 1 === P.m ? 'selected' : ''}>${n}</option>`)}</select>
  <button class="btn btn-ghost btn-sm" data-act="pnext" aria-label="הבא">‹</button></div>`;

// ============================================================ ספקים
export async function pageSuppliers(el) {
  const list = await A('admin_suppliers_list');
  mount(el, html`<div class="page-head"><h1>ספקים</h1><button class="btn btn-primary" data-act="supnew">+ ספק חדש</button></div>
    ${list.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>ספק</th><th>תחום</th><th>איש קשר</th><th>סה״כ הוצאות</th><th>תשלום אחרון</th><th></th></tr></thead><tbody>
      ${list.map((s) => html`<tr class="${s.active ? '' : 'dim'}"><td data-l="ספק"><b>${s.name}</b> ${s.active ? '' : html`<span class="badge cancelled">לא פעיל</span>`}${s.notes ? html`<br><span class="muted small">${s.notes}</span>` : ''}</td>
        <td data-l="תחום">${s.category || ''}</td>
        <td data-l="איש קשר">${s.contact_name || ''} ${s.phone ? html`<a class="ltr" href="tel:${s.phone}">${s.phone}</a>` : ''} ${s.email ? html`<br><a class="ltr small" href="mailto:${s.email}">${s.email}</a>` : ''}</td>
        <td data-l="סה״כ הוצאות"><b>${money(s.total)}</b> <span class="muted small">(${s.count})</span></td>
        <td data-l="תשלום אחרון">${s.last_date ? fmtDateShort(s.last_date) : '—'}</td>
        <td style="white-space:nowrap"><button class="btn btn-outline btn-sm" data-act="expnew" data-sup="${s.id}">+ הוצאה</button>
          <button class="btn btn-ghost btn-sm" data-act="supedit" data-id="${s.id}">עריכה</button></td></tr>`)}</tbody></table></div>`
    : html`<div class="card empty">עדיין אין ספקים. הוסיפו ספקים קבועים (ניקיון, מעלית, גינון, חשמלאי…) כדי לשייך אליהם הוצאות.</div>`}`);
  X.S.suppliers = list;
}
function supplierModal(s) {
  const m = openModal(html`<div class="modal-head"><h2>${s ? `עריכת ספק – ${s.name}` : 'ספק חדש'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="supf"><div class="modal-body"><div class="grid2">
      <label class="field"><span>שם הספק *</span><input name="name" required maxlength="80" value="${s?.name || ''}"></label>
      <label class="field"><span>תחום</span><input name="category" maxlength="60" list="cat-list" value="${s?.category || ''}" placeholder="ניקיון, מעלית, גינון…"></label>
      <label class="field"><span>איש קשר</span><input name="contact_name" maxlength="80" value="${s?.contact_name || ''}"></label>
      <label class="field"><span>טלפון</span><input name="phone" type="tel" dir="ltr" value="${s?.phone || ''}"></label>
      <label class="field"><span>אימייל</span><input name="email" type="email" dir="ltr" value="${s?.email || ''}"></label></div>
      <label class="field"><span>הערות (חוזה, ימי עבודה, מחיר קבוע…)</span><textarea name="notes" rows="2" maxlength="500">${s?.notes || ''}</textarea></label>
      ${s ? html`<label class="check"><input type="checkbox" name="active" ${s.active ? 'checked' : ''}><span>ספק פעיל</span></label>` : ''}
      <datalist id="cat-list"></datalist></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${s ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקה</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-sm' });
  categories().then((c) => mount(m.el.querySelector('#cat-list'), html`${c.map((x) => html`<option value="${x}">`)}`)).catch(() => {});
  m.el.querySelector('#supf').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = Object.fromEntries(new FormData(e.target)); v.active = s ? !!e.target.elements.active.checked : true;
    await busy(e.submitter, async () => { try { await A('admin_supplier_save', { p_id: s?.id || null, p: v }); m.close(); toast('נשמר'); render(); } catch (ex) { err(ex); } });
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת ${s.name}`, danger: true, ok: 'מחיקה', body: 'ספק שיש לו הוצאות לא יימחק אלא יסומן כלא פעיל (ההוצאות נשמרות).' }))) return;
    try { const r = await A('admin_supplier_delete', { p_id: s.id }); m.close(); toast(r === 'deleted' ? 'הספק נמחק' : 'לספק יש הוצאות – הוא סומן כלא פעיל'); render(); } catch (ex) { err(ex); }
  });
}

// ============================================================ הוצאות
const EF = { cat: '', sup: '', q: '' };
export async function pageExpenses(el) {
  ensureP();
  const [from, to] = range();
  const [list, sups] = await Promise.all([A('admin_expenses_list', { p_from: from, p_to: to }), A('admin_suppliers_list')]);
  X.S.suppliers = sups; X.S.expenses = list;
  const cats = [...new Set(list.map((e) => e.category))].sort();
  mount(el, html`<div class="page-head"><h1>הוצאות</h1>${periodPicker()}<button class="btn btn-outline" data-act="expcsv">ייצוא לאקסל</button><button class="btn btn-primary" data-act="expnew">+ הוצאה חדשה</button></div>
    <div class="card filters"><label class="field"><span>חיפוש</span><input type="search" id="ef-q" value="${EF.q}" placeholder="תיאור, ספק, אסמכתא…"></label>
      <label class="field"><span>קטגוריה</span><select id="ef-cat"><option value="">הכול</option>${cats.map((c) => html`<option ${c === EF.cat ? 'selected' : ''}>${c}</option>`)}</select></label>
      <label class="field"><span>ספק</span><select id="ef-sup"><option value="">הכול</option>${sups.map((s) => html`<option value="${s.id}" ${s.id === EF.sup ? 'selected' : ''}>${s.name}</option>`)}</select></label></div>
    <div id="exp-list"></div>`);
  const draw = () => {
    const q = EF.q.trim().toLowerCase();
    const rows = list.filter((e) => (!EF.cat || e.category === EF.cat) && (!EF.sup || e.supplier_id === EF.sup)
      && (!q || [e.description, e.payee_label, e.reference, e.notes, e.category].some((x) => (x || '').toLowerCase().includes(q))));
    const total = rows.reduce((s, e) => s + Number(e.amount), 0);
    mount($('#exp-list'), html`<div class="stats"><div class="stat"><b>${money(total)}</b><span>סה״כ הוצאות · ${periodLabel()}</span></div><div class="stat"><b>${rows.length}</b><span>תנועות</span></div></div>
      ${rows.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>תאריך</th><th>תיאור</th><th>ספק / מוטב</th><th>קטגוריה</th><th>סכום</th><th></th></tr></thead><tbody>
        ${rows.map((e) => html`<tr><td data-l="תאריך">${fmtDateShort(e.expense_date)}</td><td data-l="תיאור"><b>${e.description}</b>${e.reference ? html`<br><span class="muted small">אסמכתא ${e.reference}</span>` : ''}</td>
          <td data-l="ספק">${e.payee_label || '—'}</td><td data-l="קטגוריה"><span class="chip">${e.category}</span></td>
          <td data-l="סכום"><b>${money(e.amount)}</b>${e.method ? html`<br><span class="muted small">${METHODS[e.method] || e.method}</span>` : ''}</td>
          <td><button class="btn btn-ghost btn-sm" data-act="expedit" data-id="${e.id}">עריכה</button></td></tr>`)}</tbody></table></div>`
      : html`<div class="card empty">אין הוצאות ב${periodLabel()}.</div>`}`);
  };
  $('#ef-q').addEventListener('input', (e) => { EF.q = e.target.value; draw(); });
  $('#ef-cat').addEventListener('change', (e) => { EF.cat = e.target.value; draw(); });
  $('#ef-sup').addEventListener('change', (e) => { EF.sup = e.target.value; draw(); });
  draw();
}
async function expenseModal(e, supId = '') {
  const [sups, cats] = await Promise.all([X.S.suppliers ? Promise.resolve(X.S.suppliers) : A('admin_suppliers_list'), categories()]);
  X.S.suppliers = sups;
  const sel = e?.supplier_id || supId;
  const supCat = (id) => (sups.find((s) => s.id === id) || {}).category || '';
  const m = openModal(html`<div class="modal-head"><h2>${e ? 'עריכת הוצאה' : 'הוצאה חדשה'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="expf"><div class="modal-body"><div class="grid2">
      <label class="field"><span>תאריך *</span><input type="date" name="expense_date" required value="${e?.expense_date || today()}"></label>
      <label class="field"><span>סכום (₪) *</span><input type="number" name="amount" min="0.01" step="0.01" required inputmode="decimal" value="${e?.amount || ''}"></label>
      <label class="field"><span>ספק מהרשימה</span><select name="supplier_id"><option value="">— ללא ספק (הזנה ידנית) —</option>
        ${sups.filter((s) => s.active || s.id === sel).map((s) => html`<option value="${s.id}" ${s.id === sel ? 'selected' : ''}>${s.name}${s.category ? ` · ${s.category}` : ''}</option>`)}</select></label>
      <label class="field" id="payee-f"><span>שם המוטב (כשאין ספק ברשימה)</span><input name="payee" maxlength="80" value="${e?.payee || ''}"></label>
      <label class="field"><span>קטגוריה *</span><input name="category" list="exp-cats" required maxlength="60" value="${e?.category || supCat(sel) || ''}" placeholder="בחרו או הקלידו"></label>
      <label class="field"><span>אמצעי תשלום</span><select name="method">${methodOpts(e?.method)}</select></label></div>
      <label class="field"><span>תיאור *</span><input name="description" required maxlength="300" value="${e?.description || ''}" placeholder="למשל: ניקיון חודשי, תיקון מעלית"></label>
      <div class="grid2"><label class="field"><span>מספר חשבונית / אסמכתא</span><input name="reference" maxlength="60" value="${e?.reference || ''}"></label></div>
      <label class="field"><span>הערות</span><textarea name="notes" rows="2" maxlength="500">${e?.notes || ''}</textarea></label>
      <datalist id="exp-cats">${cats.map((c) => html`<option value="${c}">`)}</datalist></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${e ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקה</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg' });
  const f = m.el.querySelector('#expf');
  const syncPayee = () => { m.el.querySelector('#payee-f').classList.toggle('hidden', !!f.elements.supplier_id.value); };
  f.elements.supplier_id.addEventListener('change', () => { syncPayee(); const c = supCat(f.elements.supplier_id.value); if (c && !f.elements.category.value) f.elements.category.value = c; });
  syncPayee();
  f.addEventListener('submit', async (ev) => {
    ev.preventDefault(); const v = Object.fromEntries(new FormData(f)); if (v.supplier_id) v.payee = '';
    await busy(ev.submitter, async () => { try { await A('admin_expense_save', { p_id: e?.id || null, p: v }); m.close(); toast('ההוצאה נשמרה'); render(); } catch (ex) { err(ex); } });
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: 'מחיקת הוצאה', danger: true, ok: 'מחיקה', body: `${e.description} – ${money(e.amount)}` }))) return;
    try { await A('admin_expense_delete', { p_id: e.id }); m.close(); toast('נמחק'); render(); } catch (ex) { err(ex); }
  });
}

// ============================================================ הכנסות וקבלות
const IF = { tab: 'list', kind: '', q: '' };
export async function pageIncomes(el) {
  ensureP();
  const head = html`<div class="page-head"><h1>הכנסות וקבלות</h1>${IF.tab === 'list' ? periodPicker() : ''}<button class="btn btn-outline" data-act="inccsv" ${IF.tab === 'list' ? '' : 'hidden'}>ייצוא לאקסל</button><button class="btn btn-primary" data-act="incnew">+ תשלום / הכנסה</button></div>
    <div class="vtabs" role="tablist"><button class="${IF.tab === 'list' ? 'on' : ''}" data-act="inctab" data-t="list">רשימת הכנסות</button><button class="${IF.tab === 'matrix' ? 'on' : ''}" data-act="inctab" data-t="matrix">מעקב ועד בית שנתי</button></div>`;
  if (IF.tab === 'matrix') return feeMatrix(el, head);
  const [from, to] = range();
  const list = await A('admin_incomes_list', { p_from: from, p_to: to });
  X.S.incomes = list;
  mount(el, html`${head}
    <div class="card filters"><label class="field"><span>חיפוש</span><input type="search" id="if-q" value="${IF.q}" placeholder="שם, דירה, מספר קבלה…"></label>
      <label class="field"><span>סוג</span><select id="if-kind"><option value="">הכול</option><option value="fee" ${IF.kind === 'fee' ? 'selected' : ''}>ועד בית</option><option value="other" ${IF.kind === 'other' ? 'selected' : ''}>מקורות אחרים</option><option value="void" ${IF.kind === 'void' ? 'selected' : ''}>קבלות שבוטלו</option></select></label></div>
    <div id="inc-list"></div>`);
  const draw = () => {
    const q = IF.q.trim().toLowerCase();
    const rows = list.filter((i) => (IF.kind === 'void' ? i.voided : (!IF.kind || i.kind === IF.kind))
      && (!q || [i.payer_name, i.apt_number, String(i.receipt_no), i.source, i.reference].some((x) => (x || '').toLowerCase().includes(q))));
    const live = rows.filter((i) => !i.voided);
    const sum = (k) => live.filter((i) => !k || i.kind === k).reduce((s, i) => s + Number(i.amount), 0);
    mount($('#inc-list'), html`<div class="stats"><div class="stat"><b>${money(sum())}</b><span>סה״כ הכנסות · ${periodLabel()}</span></div>
      <div class="stat"><b>${money(sum('fee'))}</b><span>ועד בית</span></div><div class="stat"><b>${money(sum('other'))}</b><span>מקורות אחרים</span></div></div>
      ${rows.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>קבלה</th><th>תאריך</th><th>משלם</th><th>עבור</th><th>סכום</th><th></th></tr></thead><tbody>
        ${rows.map((i) => html`<tr class="${i.voided ? 'dim' : ''}"><td data-l="קבלה"><b>#${i.receipt_no}</b> ${i.voided ? html`<span class="badge rejected">בוטלה</span>` : i.emailed_at ? html`<span class="badge approved" title="נשלחה במייל">✉</span>` : ''}</td>
          <td data-l="תאריך">${fmtDateShort(i.income_date)}</td>
          <td data-l="משלם">${i.payer_name}${i.apt_number ? html`<br><span class="muted small">דירה ${i.apt_number}</span>` : ''}</td>
          <td data-l="עבור">${i.kind === 'fee' ? html`<span class="chip free">ועד בית</span> ${periodsText(i.periods)}` : html`<span class="chip">${i.source}</span>`}</td>
          <td data-l="סכום"><b>${money(i.amount)}</b>${i.method ? html`<br><span class="muted small">${METHODS[i.method] || i.method}</span>` : ''}</td>
          <td style="white-space:nowrap"><button class="btn btn-outline btn-sm" data-act="rcopen" data-id="${i.id}">קבלה</button>
            ${i.voided ? '' : html`<button class="btn btn-ghost btn-sm" data-act="incedit" data-id="${i.id}">עריכה</button><button class="btn btn-ghost btn-sm" data-act="incvoid" data-id="${i.id}">ביטול</button>`}</td></tr>`)}</tbody></table></div>`
      : html`<div class="card empty">אין הכנסות ב${periodLabel()}.</div>`}`);
  };
  $('#if-q').addEventListener('input', (e) => { IF.q = e.target.value; draw(); });
  $('#if-kind').addEventListener('change', (e) => { IF.kind = e.target.value; draw(); });
  draw();
}

let MX_Y = 0;
async function feeMatrix(el, head) {
  if (!MX_Y) MX_Y = curYear();
  const d = await A('admin_fee_matrix', { p_year: MX_Y });
  const cym = curYm();
  const rows = d.apartments;
  const expected = rows.filter((a) => a.active && a.occupancy !== 'vacant').reduce((s, a) => s + Number(a.fee) * 12, 0);
  const collected = rows.reduce((s, a) => s + Number(a.collected), 0);
  mount(el, html`${head}
    <div class="row-wrap" style="margin-bottom:1rem"><button class="btn btn-ghost btn-sm" data-act="mxy" data-d="-1">› ${MX_Y - 1}</button><b style="font-size:1.2rem">שנת ${MX_Y}</b><button class="btn btn-ghost btn-sm" data-act="mxy" data-d="1">${MX_Y + 1} ‹</button>
      <span class="grow"></span><button class="btn btn-outline btn-sm" data-act="mxprint">הדפסה</button></div>
    <div class="stats"><div class="stat"><b>${money(collected)}</b><span>נגבה בשנת ${MX_Y} (לפי תאריך תשלום)</span></div><div class="stat"><b>${money(expected)}</b><span>צפי שנתי (דירות מאוכלסות)</span></div>
      <div class="stat"><b>${rows.filter((a) => a.paid[cym]).length}/${rows.filter((a) => a.active && a.occupancy !== 'vacant').length}</b><span>שילמו עבור ${ymLabel(cym)}</span></div></div>
    <p class="muted small">✓ = שולם (לחיצה פותחת את הקבלה). לחיצה על תא ריק פותחת תשלום חדש לדירה ולחודש.</p>
    <div class="tbl-wrap matrix-wrap"><table class="matrix"><thead><tr><th>דירה</th><th>משלם</th><th>דמי ועד</th>${HE_MONTHS.map((n) => html`<th>${n.slice(0, 3)}</th>`)}<th>חודשים</th></tr></thead><tbody>
      ${rows.map((a) => { const cnt = Object.keys(a.paid).length; return html`<tr class="${a.active ? '' : 'dim'}"><th>${a.number}${a.occupancy === 'vacant' ? html` <span class="muted small">(ריקה)</span>` : ''}</th><td class="small">${a.payer || '—'}</td><td>${money(a.fee)}</td>
        ${HE_MONTHS.map((_, k) => { const ym = `${MX_Y}-${pad(k + 1)}`; const no = a.paid[ym];
          return no ? html`<td class="mx ok"><button data-act="rcbyno" data-no="${no}" title="קבלה ${no}">✓</button></td>`
            : html`<td class="mx ${ym <= cym && a.active && a.occupancy !== 'vacant' ? 'due' : ''}"><button data-act="incfor" data-apt="${a.id}" data-ym="${ym}" title="רישום תשלום">+</button></td>`; })}
        <td><b>${cnt}</b>/12</td></tr>`; })}</tbody></table></div>`);
}

async function incomeModal(inc = null, preset = {}) {
  const [aptList, st] = await Promise.all([apts(), settings()]);
  const hook = /^https:\/\//.test(st.notify_webhook_url || '');
  let kind = inc?.kind || preset.kind || 'fee';
  let year = inc?.periods?.[0] ? Number(inc.periods[0].slice(0, 4)) : preset.ym ? Number(preset.ym.slice(0, 4)) : curYear();
  const sel = new Set(inc?.periods || (preset.ym ? [preset.ym] : []));
  let paid = {};
  const m = openModal(html`<div class="modal-head"><h2>${inc ? `עריכת קבלה #${inc.receipt_no}` : 'רישום תשלום / הכנסה'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="incf"><div class="modal-body">
      <div class="seg" role="radiogroup"><label><input type="radio" name="kind" value="fee" ${kind === 'fee' ? 'checked' : ''}>ועד בית</label><label><input type="radio" name="kind" value="other" ${kind === 'other' ? 'checked' : ''}>הכנסה ממקור אחר</label></div>
      <div id="k-fee"><div class="grid2">
        <label class="field"><span>דירה *</span><select name="apartment_id"><option value="">בחרו דירה</option>${aptList.map((a) => html`<option value="${a.id}" ${(inc?.apartment_id || preset.apt) === a.id ? 'selected' : ''}>דירה ${a.number}${a.residents[0] ? ` · ${a.residents[0].full_name}` : ''}</option>`)}</select></label>
        <label class="field"><span>שם המשלם</span><select name="resident_id"></select></label></div>
        <div class="field"><span class="lbl-row"><b>עבור אילו חודשים *</b><span class="yrnav"><button type="button" class="btn btn-ghost btn-sm" data-y="-1">›</button><b id="yr">${year}</b><button type="button" class="btn btn-ghost btn-sm" data-y="1">‹</button>
          <button type="button" class="btn btn-ghost btn-sm" data-all>כל השנה</button></span></span>
          <div class="mpick" id="mpick"></div><span class="hint" id="msel"></span></div></div>
      <div id="k-other" class="hidden"><div class="grid2">
        <label class="field"><span>מקור ההכנסה *</span><input name="source" maxlength="120" list="src-list" value="${inc?.source || ''}" placeholder="למשל: השכרת גג, החזר ביטוח, תרומה, ריבית"></label>
        <label class="field"><span>שם המשלם *</span><input name="payer_name_o" maxlength="80" value="${inc && inc.kind === 'other' ? inc.payer_name : ''}"></label></div>
        <datalist id="src-list">${[...new Set((X.S.incomes || []).filter((i) => i.kind === 'other').map((i) => i.source))].map((s) => html`<option value="${s}">`)}</datalist></div>
      <div class="grid2">
        <label class="field"><span>תאריך התשלום *</span><input type="date" name="income_date" required value="${inc?.income_date || today()}"></label>
        <label class="field"><span>סכום ששולם (₪) *</span><input type="number" name="amount" min="0.01" step="0.01" inputmode="decimal" required value="${inc?.amount || ''}"><span class="hint" id="amt-hint"></span></label>
        <label class="field"><span>אמצעי תשלום</span><select name="method">${methodOpts(inc?.method || 'transfer')}</select></label>
        <label class="field"><span>אסמכתא (מס׳ העברה / צ׳ק)</span><input name="reference" maxlength="60" value="${inc?.reference || ''}"></label>
        <label class="field"><span>אימייל לקבלה</span><input name="payer_email" type="email" dir="ltr" maxlength="120" value="${inc?.payer_email || ''}"></label>
        <label class="field"><span>טלפון (לוואטסאפ)</span><input name="payer_phone" type="tel" dir="ltr" value="${inc?.payer_phone || ''}"></label></div>
      <label class="field"><span>הערות (יופיעו בקבלה)</span><input name="notes" maxlength="500" value="${inc?.notes || ''}"></label>
      ${hook ? html`<label class="check"><input type="checkbox" name="send_email" ${!inc && st.receipt_auto_email === '1' ? 'checked' : ''}><span>לשלוח את הקבלה במייל אוטומטית לאחר השמירה</span></label>`
        : html`<p class="muted small">שליחה אוטומטית במייל תהיה זמינה אחרי הגדרת ה-Webhook (הגדרות). בינתיים אפשר לשלוח את הקבלה בוואטסאפ או במייל ידנית.</p>`}
    </div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">הפקת קבלה</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg' });
  const f = m.el.querySelector('#incf'), E = f.elements;
  const apt = () => aptList.find((a) => a.id === E.apartment_id.value);
  const fillResidents = () => {
    const a = apt();
    mount(E.resident_id, html`<option value="">${a ? `דירה ${a.number} (ללא שם)` : '—'}</option>${(a?.residents || []).map((r) => html`<option value="${r.id}" data-email="${r.email || ''}" data-phone="${r.phone || ''}">${r.full_name} (${({ owner: 'בעלים', tenant: 'שוכר', family: 'משפחה' })[r.role] || ''})</option>`)}`);
    if (inc?.resident_id && a?.residents.some((r) => r.id === inc.resident_id)) E.resident_id.value = inc.resident_id;
    else if (a?.residents.length) E.resident_id.value = a.residents[0].id;
    syncContact();
  };
  const syncContact = () => { const o = E.resident_id.selectedOptions[0]; if (!o || !o.value) return; if (!inc) { E.payer_email.value = o.dataset.email || ''; E.payer_phone.value = o.dataset.phone || ''; } };
  const loadPaid = async () => { paid = {}; if (!E.apartment_id.value) return drawMonths(); try { const mx = await A('admin_fee_matrix', { p_year: year }); paid = (mx.apartments.find((a) => a.id === E.apartment_id.value) || {}).paid || {}; } catch { /* ignore */ } drawMonths(); };
  const drawMonths = () => {
    m.el.querySelector('#yr').textContent = year;
    mount(m.el.querySelector('#mpick'), html`${HE_MONTHS.map((n, k) => { const ym = `${year}-${pad(k + 1)}`; const p = paid[ym] && !(inc && inc.periods.includes(ym));
      return html`<label class="${p ? 'paid' : ''}" title="${p ? `שולם בקבלה ${paid[ym]}` : ''}"><input type="checkbox" value="${ym}" ${sel.has(ym) ? 'checked' : ''} ${p ? 'disabled' : ''}>${n}${p ? ' ✓' : ''}</label>`; })}`);
    const a = apt(); const n = sel.size;
    m.el.querySelector('#msel').textContent = n ? `נבחרו ${n} חודשים: ${periodsText([...sel])}` : 'סמנו את החודשים שהתשלום מכסה';
    m.el.querySelector('#amt-hint').textContent = a && kind === 'fee' && n ? `לפי דמי ועד ${money(a.fee)} לחודש: ${money(a.fee * n)}` : '';
  };
  const setKind = (k) => { kind = k; m.el.querySelector('#k-fee').classList.toggle('hidden', k !== 'fee'); m.el.querySelector('#k-other').classList.toggle('hidden', k !== 'other'); drawMonths(); };
  m.el.querySelectorAll('[name=kind]').forEach((r) => r.addEventListener('change', () => setKind(r.value)));
  E.apartment_id.addEventListener('change', () => { fillResidents(); loadPaid(); autoAmount(); });
  E.resident_id.addEventListener('change', syncContact);
  let amountTouched = !!inc;
  E.amount.addEventListener('input', () => { amountTouched = true; });
  const autoAmount = () => { const a = apt(); if (!amountTouched && a && kind === 'fee' && sel.size && Number(a.fee) > 0) E.amount.value = (a.fee * sel.size).toFixed(2).replace(/\.00$/, ''); };
  m.el.querySelector('#mpick').addEventListener('change', (e) => { const c = e.target; if (c.checked) sel.add(c.value); else sel.delete(c.value); drawMonths(); autoAmount(); });
  m.el.querySelectorAll('[data-y]').forEach((b) => b.addEventListener('click', () => { year += Number(b.dataset.y); loadPaid(); }));
  m.el.querySelector('[data-all]').addEventListener('click', () => { HE_MONTHS.forEach((_, k) => { const ym = `${year}-${pad(k + 1)}`; if (!paid[ym] || inc?.periods.includes(ym)) sel.add(ym); }); drawMonths(); autoAmount(); });
  fillResidents(); setKind(kind); loadPaid(); autoAmount();
  f.addEventListener('submit', async (ev) => {
    ev.preventDefault();
    const p = { kind, income_date: E.income_date.value, amount: E.amount.value, method: E.method.value, reference: E.reference.value, notes: E.notes.value,
      payer_email: E.payer_email.value, payer_phone: E.payer_phone.value, send_email: E.send_email ? E.send_email.checked : false };
    if (kind === 'fee') { Object.assign(p, { apartment_id: E.apartment_id.value, resident_id: E.resident_id.value, periods: [...sel] }); if (!E.resident_id.value) p.payer_name = ''; }
    else Object.assign(p, { source: E.source.value, payer_name: E.payer_name_o.value });
    await busy(ev.submitter, async () => {
      try {
        const r = await A('admin_income_save', { p_id: inc?.id || null, p });
        m.close(); render();
        toast(p.send_email && r.emailed_at ? `קבלה #${r.receipt_no} נשמרה ונשלחה במייל` : `קבלה #${r.receipt_no} נשמרה`);
        openReceipt(r);
      } catch (ex) { err(ex); }
    });
  });
}

export function openReceipt(i) {
  const apt = (X.S.apts || []).find((a) => a.id === i.apartment_id);
  const res = apt && apt.residents.find((r) => r.id === i.resident_id);
  receiptModal(i, {
    link: i.kind === 'fee' ? portalLink() : '',
    phone: i.payer_phone || res?.phone,
    onEmail: async (rc, m) => {
      const em = await confirmDialog({ title: `שליחת קבלה #${rc.receipt_no} במייל`, ok: 'שליחה', body: 'הקבלה תישלח מהחשבון שלכם דרך סקריפט הגוגל המחובר.', input: { label: 'כתובת אימייל', placeholder: rc.payer_email || 'name@example.com' } });
      if (em === null) return;
      try { const r = await A('admin_receipt_email', { p_id: rc.id, p_email: em || rc.payer_email || null }); toast(`הקבלה נשלחה ל-${em || r.payer_email}`); m.close(); openReceipt(r); render(); }
      catch (ex) {
        err(ex);
        if (/Webhook/.test(ex.message || '')) location.href = `mailto:${encodeURIComponent(em || rc.payer_email || '')}?subject=${encodeURIComponent(`קבלה מס׳ ${rc.receipt_no}`)}`;
      }
    },
  });
}

// ============================================================ דוחות
export async function pageReports(el) {
  ensureP();
  const [from, to] = range();
  const r = await A('admin_report', { p_from: from, p_to: to });
  X.S.report = r;
  const stat = (v, l, cls = '') => html`<div class="stat ${cls}"><b>${money(v)}</b><span>${l}</span></div>`;
  mount(el, html`<div class="page-head no-print"><h1>דוחות</h1>${periodPicker()}<button class="btn btn-outline" data-act="repcsv">ייצוא לאקסל</button><button class="btn btn-primary" data-act="repprint">הדפסה / PDF</button></div>
    <div class="report" id="report">
      <div class="rep-title"><h2>דוח הכנסות והוצאות – ${periodLabel()}</h2><span class="muted">${fmtDateShort(from)} – ${fmtDateShort(to)} · הופק ${fmtDateTimeIL(new Date().toISOString())}</span></div>
      <div class="stats">${stat(r.balance_start, 'יתרת פתיחה')}${stat(r.income, 'הכנסות')}${stat(r.expense, 'הוצאות')}${stat(r.net, r.net >= 0 ? 'עודף בתקופה' : 'גירעון בתקופה', r.net < 0 ? 'alert' : '')}${stat(r.balance_end, 'יתרת סגירה')}</div>
      ${!P.m && r.by_month.length > 1 ? html`<div class="card no-break">${barsChart(r.by_month)}
        <div class="tbl-wrap" style="margin-top:.8rem;box-shadow:none"><table class="num"><thead><tr><th>חודש</th><th>הכנסות</th><th>הוצאות</th><th>נטו</th></tr></thead><tbody>
          ${r.by_month.map((x) => html`<tr><td>${ymLabel(x.ym)}</td><td>${money(x.income)}</td><td>${money(x.expense)}</td><td class="${x.income - x.expense < 0 ? 'neg' : ''}">${money(x.income - x.expense)}</td></tr>`)}</tbody></table></div></div>` : ''}
      <div class="grid-2col">
        <div class="card no-break"><h3>הכנסות לפי מקור</h3>${r.income_by_source.length ? html`<table class="mini"><tbody>${r.income_by_source.map((x) => html`<tr><td>${x.source} <span class="muted small">(${x.count})</span></td><td>${money(x.total)}</td></tr>`)}<tr class="tot"><td>סה״כ</td><td>${money(r.income)}</td></tr></tbody></table>` : html`<p class="muted">אין הכנסות.</p>`}</div>
        <div class="card no-break"><h3>הוצאות לפי קטגוריה</h3>${r.expense_by_category.length ? html`<table class="mini"><tbody>${r.expense_by_category.map((x) => html`<tr><td>${x.category} <span class="muted small">(${x.count})</span></td><td>${money(x.total)}</td></tr>`)}<tr class="tot"><td>סה״כ</td><td>${money(r.expense)}</td></tr></tbody></table>` : html`<p class="muted">אין הוצאות.</p>`}</div>
      </div>
      <div class="card"><h3>פירוט הכנסות (${r.incomes.length})</h3>${r.incomes.length ? html`<div class="tbl-wrap" style="box-shadow:none"><table><thead><tr><th>תאריך</th><th>קבלה</th><th>משלם</th><th>עבור</th><th>אמצעי</th><th>סכום</th></tr></thead><tbody>
        ${r.incomes.map((i) => html`<tr><td>${fmtDateShort(i.income_date)}</td><td>#${i.receipt_no}</td><td>${i.payer_name}${i.apt_number ? ` (דירה ${i.apt_number})` : ''}</td><td>${incomeFor(i)}</td><td>${METHODS[i.method] || i.method || ''}</td><td><b>${money(i.amount)}</b></td></tr>`)}
        <tr class="tot"><td colspan="5">סה״כ הכנסות</td><td>${money(r.income)}</td></tr></tbody></table></div>` : html`<p class="muted">אין הכנסות בתקופה.</p>`}</div>
      <div class="card"><h3>פירוט הוצאות (${r.expenses.length})</h3>${r.expenses.length ? html`<div class="tbl-wrap" style="box-shadow:none"><table><thead><tr><th>תאריך</th><th>תיאור</th><th>ספק / מוטב</th><th>קטגוריה</th><th>אסמכתא</th><th>סכום</th></tr></thead><tbody>
        ${r.expenses.map((e) => html`<tr><td>${fmtDateShort(e.expense_date)}</td><td>${e.description}</td><td>${e.payee_label || ''}</td><td>${e.category}</td><td>${e.reference || ''}</td><td><b>${money(e.amount)}</b></td></tr>`)}
        <tr class="tot"><td colspan="5">סה״כ הוצאות</td><td>${money(r.expense)}</td></tr></tbody></table></div>` : html`<p class="muted">אין הוצאות בתקופה.</p>`}</div>
    </div>`);
}

// ============================================================ תקנונים
export async function pageBylaws(el) {
  const list = await A('admin_bylaws_list');
  X.S.bylaws = list;
  mount(el, html`<div class="page-head"><h1>תקנוני הבניין</h1><button class="btn btn-primary" data-act="bynew">+ תקנון חדש</button></div>
    <p class="muted">תקנונים ונהלים לפעולות בבניין (חניה, פינוי אשפה, שיפוצים, בעלי חיים, שימוש בגג…). תקנון שמסומן "מפורסם" מוצג לכל הדיירים באזור האישי. את תקנון חדר הדיירים (שמאושר בכל הזמנה) עורכים בלשונית "תקנון חדר דיירים".</p>
    ${list.length ? html`<div class="blist">${list.map((b) => html`<article class="card"><div class="row-wrap"><h3 class="grow" style="margin:0">${b.title} ${b.published ? html`<span class="badge approved">מפורסם</span>` : html`<span class="badge cancelled">טיוטה</span>`}</h3>
      ${b.category ? html`<span class="chip">${b.category}</span>` : ''}<button class="btn btn-ghost btn-sm" data-act="byedit" data-id="${b.id}">עריכה</button></div>
      <p class="muted small" style="margin:.3rem 0 0">עודכן ${fmtDateTimeIL(b.updated_at)}${b.updated_by ? ` ע"י ${b.updated_by}` : ''} · ${b.body.split(/\n/).filter((x) => x.trim()).length} סעיפים</p></article>`)}</div>`
    : html`<div class="card empty">עדיין אין תקנונים. לחצו "+ תקנון חדש".</div>`}`);
}
function bylawModal(b) {
  const m = openModal(html`<div class="modal-head"><h2>${b ? 'עריכת תקנון' : 'תקנון חדש'}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="byf"><div class="modal-body"><div class="grid2">
      <label class="field"><span>כותרת *</span><input name="title" required maxlength="120" value="${b?.title || ''}" placeholder="למשל: תקנון חניה"></label>
      <label class="field"><span>נושא</span><input name="category" maxlength="60" value="${b?.category || ''}" placeholder="חניה, שיפוצים, ניקיון…"></label></div>
      <label class="field"><span>תוכן התקנון – כל שורה היא סעיף</span><textarea name="body" rows="14">${b?.body || ''}</textarea></label>
      <label class="check"><input type="checkbox" name="published" ${!b || b.published ? 'checked' : ''}><span>מפורסם לדיירים</span></label></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button>${b ? html`<button type="button" class="btn btn-danger-outline" data-del>מחיקה</button>` : ''}<button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg' });
  m.el.querySelector('#byf').addEventListener('submit', async (e) => {
    e.preventDefault(); const v = Object.fromEntries(new FormData(e.target)); v.published = e.target.elements.published.checked;
    await busy(e.submitter, async () => { try { await A('admin_bylaw_save', { p_id: b?.id || null, p: v }); m.close(); toast('התקנון נשמר'); render(); } catch (ex) { err(ex); } });
  });
  const del = m.el.querySelector('[data-del]');
  if (del) del.addEventListener('click', async () => {
    if (!(await confirmDialog({ title: `מחיקת ${b.title}`, danger: true, ok: 'מחיקה' }))) return;
    try { await A('admin_bylaw_delete', { p_id: b.id }); m.close(); toast('נמחק'); render(); } catch (ex) { err(ex); }
  });
}

// ============================================================ פניות דיירים
let TF = 'active';
export async function pageTickets(el) {
  const list = await A('admin_tickets_list', { p_status: TF });
  mount(el, html`<div class="page-head"><h1>פניות דיירים</h1></div>
    <div class="vtabs">${[['active', 'פתוחות ובטיפול'], ['resolved', 'טופלו'], ['closed', 'סגורות'], ['all', 'הכול']].map(([k, l]) => html`<button class="${TF === k ? 'on' : ''}" data-act="tf" data-t="${k}">${l}</button>`)}</div>
    ${list.length ? html`<div class="tbl-wrap cards"><table><thead><tr><th>#</th><th>נושא</th><th>דירה</th><th>סטטוס</th><th>עדכון אחרון</th><th></th></tr></thead><tbody>
      ${list.map((t) => html`<tr><td data-l="מספר">${t.ticket_no}</td><td data-l="נושא"><b>${t.subject}</b><br><span class="chip small">${t.category}</span>${t.last_by === 'resident' && ['open', 'in_progress'].includes(t.status) ? html` <span class="badge pending">ממתין לתגובה</span>` : ''}</td>
        <td data-l="דירה">דירה ${t.apt_number || '?'} · ${t.full_name || ''}</td><td data-l="סטטוס"><span class="badge ${TSTATUS[t.status][1]}">${TSTATUS[t.status][0]}</span></td>
        <td data-l="עדכון">${fmtDateTimeIL(t.last_at || t.updated_at)}</td><td><button class="btn btn-outline btn-sm" data-act="topen" data-id="${t.id}">פתיחה</button></td></tr>`)}</tbody></table></div>`
    : html`<div class="card empty">אין פניות ${TF === 'active' ? 'פתוחות' : ''}. 🎉</div>`}`);
}
async function ticketModal(id) {
  let t; try { t = await A('admin_ticket_get', { p_id: id }); } catch (e) { return err(e); }
  const wa = t.phone ? `https://wa.me/${waPhone(t.phone)}?text=${encodeURIComponent(`שלום ${t.full_name || ''}, לגבי פנייה #${t.ticket_no} (${t.subject}):\n`)}` : '';
  const m = openModal(html`<div class="modal-head"><h2>פנייה #${t.ticket_no}: ${t.subject}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><p class="muted">דירה ${t.apt_number} · ${t.full_name} · ${t.category} · נפתחה ${fmtDateTimeIL(t.created_at)}
      ${t.phone ? html` · <a class="ltr" href="tel:${t.phone}">${t.phone}</a>` : ''}${wa ? html` · <a href="${wa}" target="_blank" rel="noopener">וואטסאפ</a>` : ''}</p>
      <div class="thread">${t.messages.map((x) => html`<div class="msg ${x.author_type}"><div class="mh"><b>${x.author_type === 'admin' ? `ועד הבית (${x.author})` : x.author}</b><span>${fmtDateTimeIL(x.at)}</span></div><div class="mb">${x.body}</div></div>`)}</div>
      <form id="tf"><label class="field"><span>תגובה לדייר</span><textarea name="reply" rows="3" maxlength="4000" placeholder="הדייר יראה את התגובה באזור האישי${t.email ? ' ויקבל עדכון במייל' : ''}"></textarea></label>
        <label class="field"><span>סטטוס</span><select name="status">${Object.entries(TSTATUS).map(([k, [l]]) => html`<option value="${k}" ${t.status === k ? 'selected' : ''}>${l}</option>`)}</select></label></form></div>
    <div class="modal-foot"><button class="btn btn-primary" data-send>שמירה ושליחה</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-lg' });
  m.el.querySelector('[data-send]').addEventListener('click', async (e) => {
    const f = m.el.querySelector('#tf').elements;
    await busy(e.target, async () => {
      try { await A('admin_ticket_update', { p_id: t.id, p_reply: f.reply.value || null, p_status: f.status.value !== t.status ? f.status.value : null }); m.close(); toast('הפנייה עודכנה'); render(); } catch (ex) { err(ex); }
    });
  });
}

// ============================================================ אירועים
onActions(document, {
  pprev: () => { if (P.m) { P.m--; if (!P.m) { P.m = 12; P.y--; } } else P.y--; render(); },
  pnext: () => { if (P.m) { P.m++; if (P.m > 12) { P.m = 1; P.y++; } } else P.y++; render(); },
  supnew: () => supplierModal(null),
  supedit: (d) => supplierModal((X.S.suppliers || []).find((s) => s.id === d.id)),
  expnew: (d) => expenseModal(null, d.sup || ''),
  expedit: (d) => expenseModal((X.S.expenses || []).find((e) => e.id === d.id)),
  expcsv: () => { const [from, to] = range(); downloadFile(`expenses-${from}-${to}.csv`, toCSV([['תאריך', 'תיאור', 'ספק/מוטב', 'קטגוריה', 'אמצעי תשלום', 'אסמכתא', 'סכום', 'הערות'],
    ...(X.S.expenses || []).map((e) => [fmtDateShort(e.expense_date), e.description, e.payee_label, e.category, METHODS[e.method] || e.method || '', e.reference || '', e.amount, e.notes || ''])]), 'text/csv;charset=utf-8'); },
  inctab: (d) => { IF.tab = d.t; render(); },
  incnew: () => incomeModal(null),
  incfor: (d) => incomeModal(null, { kind: 'fee', apt: d.apt, ym: d.ym }),
  incedit: (d) => incomeModal((X.S.incomes || []).find((i) => i.id === d.id)),
  incvoid: async (d) => {
    const i = (X.S.incomes || []).find((x) => x.id === d.id);
    const why = await confirmDialog({ title: `ביטול קבלה #${i.receipt_no}`, danger: true, ok: 'ביטול הקבלה', body: 'הקבלה תסומן כמבוטלת (המספר נשמר), והסכום לא ייספר בדוחות ובמעקב ועד הבית.', input: { label: 'סיבת הביטול', required: true } });
    if (!why) return;
    try { await A('admin_income_void', { p_id: i.id, p_reason: why }); toast('הקבלה בוטלה'); render(); } catch (e) { err(e); }
  },
  rcopen: async (d) => { try { await apts(); openReceipt(await A('admin_income_get', { p_id: d.id })); } catch (e) { err(e); } },
  rcbyno: async (d) => { try { await apts(); const l = await A('admin_incomes_list', {}); const i = l.find((x) => String(x.receipt_no) === d.no); if (i) openReceipt(await A('admin_income_get', { p_id: i.id })); } catch (e) { err(e); } },
  inccsv: () => { const [from, to] = range(); downloadFile(`incomes-${from}-${to}.csv`, toCSV([['קבלה', 'תאריך', 'סוג', 'משלם', 'דירה', 'עבור', 'אמצעי תשלום', 'אסמכתא', 'סכום', 'סטטוס'],
    ...(X.S.incomes || []).map((i) => [i.receipt_no, fmtDateShort(i.income_date), i.kind === 'fee' ? 'ועד בית' : 'מקור אחר', i.payer_name, i.apt_number || '', incomeFor(i), METHODS[i.method] || i.method || '', i.reference || '', i.amount, i.voided ? 'בוטלה' : ''])]), 'text/csv;charset=utf-8'); },
  mxy: (d) => { MX_Y += Number(d.d); render(); },
  mxprint: () => window.print(),
  repprint: () => window.print(),
  repcsv: () => { const r = X.S.report; if (!r) return; downloadFile(`report-${r.from}-${r.to}.csv`, toCSV([
    ['דוח הכנסות והוצאות', periodLabel()], [], ['יתרת פתיחה', r.balance_start], ['הכנסות', r.income], ['הוצאות', r.expense], ['יתרת סגירה', r.balance_end], [],
    ['סוג', 'תאריך', 'אסמכתא/קבלה', 'שם', 'פירוט', 'קטגוריה/מקור', 'סכום'],
    ...r.incomes.map((i) => ['הכנסה', fmtDateShort(i.income_date), i.receipt_no, i.payer_name, incomeFor(i), i.kind === 'fee' ? 'ועד בית' : i.source, i.amount]),
    ...r.expenses.map((e) => ['הוצאה', fmtDateShort(e.expense_date), e.reference || '', e.payee_label || '', e.description, e.category, -Number(e.amount)])]), 'text/csv;charset=utf-8'); },
  bynew: () => bylawModal(null),
  byedit: (d) => bylawModal((X.S.bylaws || []).find((b) => b.id === d.id)),
  tf: (d) => { TF = d.t; render(); },
  topen: (d) => ticketModal(d.id),
});
document.addEventListener('change', (e) => {
  const k = e.target.dataset.change;
  if (k === 'py') { P.y = Number(e.target.value); render(); }
  if (k === 'pm') { P.m = Number(e.target.value); render(); }
});
export const payFor = (apt, ym) => incomeModal(null, { kind: 'fee', apt, ym });
export const showMatrix = () => { IF.tab = 'matrix'; if (location.hash === '#/incomes') render(); else location.hash = '#/incomes'; };
