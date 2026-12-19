// כלים משותפים לכספים: קבלות (תצוגה, הדפסה, וואטסאפ, מייל), חודשים, תרשים הכנסות/הוצאות.
import { html, raw, openModal, toast, copyText, HE_MONTHS, fmtDateShort, money, pad } from './common.js';

export const METHODS = { transfer: 'העברה בנקאית', cash: 'מזומן', check: 'צ׳ק', bit: 'ביט', paybox: 'פייבוקס', credit: 'כרטיס אשראי', standing: 'הוראת קבע', other: 'אחר' };
export const ROLES = { owner: 'בעל דירה', tenant: 'שוכר', family: 'בן/בת משפחה' };
export const OCC = { unset: 'לא נבחר', owner: 'בעלים גרים', rented: 'מושכרת', vacant: 'ריקה' };
export const TSTATUS = { open: ['פתוחה', 'pending'], in_progress: ['בטיפול', 'pending'], resolved: ['טופלה', 'approved'], closed: ['סגורה', 'cancelled'] };
export const TICKET_CATS = ['תקלה', 'ניקיון', 'מעלית', 'חשמל ותאורה', 'אינסטלציה', 'חניה', 'בטיחות', 'רעש / שכנים', 'הצעה', 'אחר'];

export const ymLabel = (ym) => { const [y, m] = ym.split('-').map(Number); return `${HE_MONTHS[m - 1]} ${y}`; };
// "ינואר–מרץ 2026, מאי 2026" – מקבץ חודשים רצופים
export function periodsText(periods) {
  const list = [...(periods || [])].sort();
  if (!list.length) return '';
  const idx = (ym) => { const [y, m] = ym.split('-').map(Number); return y * 12 + m - 1; };
  const groups = []; let start = list[0], prev = list[0];
  for (const ym of list.slice(1)) { if (idx(ym) === idx(prev) + 1) { prev = ym; continue; } groups.push([start, prev]); start = prev = ym; }
  groups.push([start, prev]);
  return groups.map(([a, b]) => {
    if (a === b) return ymLabel(a);
    const [ya, ma] = a.split('-').map(Number), [yb, mb] = b.split('-').map(Number);
    return ya === yb ? `${HE_MONTHS[ma - 1]}–${HE_MONTHS[mb - 1]} ${ya}` : `${ymLabel(a)} – ${ymLabel(b)}`;
  }).join(', ');
}
export const incomeFor = (i) => (i.kind === 'fee' ? `דמי ועד בית: ${periodsText(i.periods)}` : (i.source || 'הכנסה'));
export const waPhone = (p) => { const d = String(p || '').replace(/[^0-9]/g, ''); return d.startsWith('0') ? '972' + d.slice(1) : d; };

export function receiptText(i, link = '') {
  return [
    `*קבלה מס׳ ${i.receipt_no} – ${i.building_name || 'ועד הבית'}*`,
    `התקבל מאת: ${i.payer_name}${i.apt_number ? ` (דירה ${i.apt_number})` : ''}`,
    `סכום: ${money(i.amount)}`,
    `עבור: ${incomeFor(i)}`,
    `תאריך תשלום: ${fmtDateShort(i.income_date)}`,
    i.method ? `אמצעי תשלום: ${METHODS[i.method] || i.method}` : '',
    i.voided ? '*הקבלה בוטלה*' : '',
    link ? `\nלצפייה בכל הקבלות באזור האישי: ${link}` : '',
    'תודה!',
  ].filter(Boolean).join('\n');
}

export function receiptHtml(i) {
  const row = (l, v) => (v ? html`<tr><th>${l}</th><td>${v}</td></tr>` : '');
  return html`<div class="receipt ${i.voided ? 'voided' : ''}">
    <div class="rc-head"><div><b class="rc-org">${i.building_name || 'ועד הבית'}</b><span>ועד הבית</span></div>
      <div class="rc-no"><span>קבלה</span><b>מס׳ ${i.receipt_no}</b><span>${fmtDateShort(i.income_date)}</span></div></div>
    ${i.voided ? html`<div class="rc-void">בוטלה${i.void_reason ? ` – ${i.void_reason}` : ''}</div>` : ''}
    <table class="rc-table"><tbody>
      ${row('התקבל מאת', `${i.payer_name}${i.apt_number ? ` · דירה ${i.apt_number}` : ''}`)}
      ${row('עבור', incomeFor(i))}
      ${row('אמצעי תשלום', i.method ? METHODS[i.method] || i.method : '')}
      ${row('אסמכתא', i.reference)}
      ${row('הערות', i.notes)}
    </tbody></table>
    <div class="rc-total"><span>סה״כ התקבל</span><b>${money(i.amount)}</b></div>
    <div class="rc-foot"><p>${i.receipt_footer || ''}</p>
      <div class="rc-sign"><span>${i.treasurer_name || ''}</span><small>חתימת ועד הבית</small></div></div>
  </div>`;
}

// חלון קבלה: הדפסה/PDF, וואטסאפ, מייל, העתקה. opts.onEmail → שליחה אוטומטית דרך השרת (ניהול בלבד)
export function receiptModal(i, { link = '', onEmail = null, phone = null } = {}) {
  const text = receiptText(i, link);
  const ph = phone || i.payer_phone;
  const wa = `https://wa.me/${ph ? waPhone(ph) : ''}?text=${encodeURIComponent(text)}`;
  const mailto = `mailto:${encodeURIComponent(i.payer_email || '')}?subject=${encodeURIComponent(`קבלה מס׳ ${i.receipt_no} – ${i.building_name || 'ועד הבית'}`)}&body=${encodeURIComponent(text.replace(/\*/g, ''))}`;
  const m = openModal(html`<div class="modal-head no-print"><h2>קבלה מס׳ ${i.receipt_no}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body">${receiptHtml(i)}
      ${i.emailed_at ? html`<p class="muted small no-print" style="margin-top:.6rem">נשלחה במייל ${fmtDateShort(String(i.emailed_at).slice(0, 10))}</p>` : ''}</div>
    <div class="modal-foot"><button class="btn btn-primary" data-rc="print">הדפסה / PDF</button>
      ${i.voided ? '' : html`<a class="btn btn-wa" target="_blank" rel="noopener" href="${wa}">וואטסאפ</a>
      ${onEmail ? html`<button class="btn btn-outline" data-rc="email">שליחה במייל</button>` : html`<a class="btn btn-outline" href="${mailto}">מייל</a>`}`}
      <button class="btn btn-ghost" data-rc="copy">העתקה</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-lg', label: `קבלה ${i.receipt_no}` });
  m.el.addEventListener('click', async (e) => {
    const b = e.target.closest('[data-rc]'); if (!b) return;
    if (b.dataset.rc === 'print') printNow();
    if (b.dataset.rc === 'copy') toast((await copyText(text.replace(/\*/g, ''))) ? 'הועתק' : 'ההעתקה נכשלה');
    if (b.dataset.rc === 'email') onEmail(i, m);
  });
  return m;
}

export function printNow() {
  document.body.classList.add('printing');
  const done = () => { document.body.classList.remove('printing'); window.removeEventListener('afterprint', done); };
  window.addEventListener('afterprint', done); setTimeout(() => window.print(), 50);
}

// 12 חודשים: שולם / לא שולם
export function monthChips(year, paid = {}, curYm = '') {
  return html`<div class="mchips">${HE_MONTHS.map((n, k) => {
    const ym = `${year}-${pad(k + 1)}`; const ok = paid && paid[ym];
    return html`<span class="mchip ${ok ? 'ok' : ym <= curYm ? 'due' : ''}" title="${ok ? `שולם (קבלה ${paid[ym]})` : 'לא שולם'}">${n.slice(0, 3)}${ok ? raw(' ✓') : ''}</span>`;
  })}</div>`;
}

// תרשים עמודות: הכנסות מול הוצאות לפי חודש (צבעים נבדקו לעיוורון צבעים)
export const C_INC = '#4a7c1f', C_EXP = '#8a4fb5';
export function barsChart(months) {
  const max = Math.max(1, ...months.flatMap((m) => [Number(m.income), Number(m.expense)]));
  const W = 640, H = 200, padB = 26, padT = 8, n = months.length, slot = W / n, bw = Math.min(16, slot / 2 - 3);
  const y = (v) => H - padB - (Number(v) / max) * (H - padB - padT);
  const bar = (x, v, c, lbl) => { const top = y(v), h = H - padB - top; if (h <= 0) return ''; const r = Math.min(4, h);
    return `<path d="M${x},${H - padB} V${top + r} q0,-${r} ${r},-${r} h${bw - 2 * r} q${r},0 ${r},${r} V${H - padB} Z" fill="${c}"><title>${lbl}</title></path>`; };
  let g = '';
  [0.5, 1].forEach((f) => { g += `<line x1="0" x2="${W}" y1="${y(max * f)}" y2="${y(max * f)}" stroke="#e3e0d4" stroke-width="1"/>`; });
  months.forEach((m, k) => {
    const cx = W - (k + 0.5) * slot; // RTL: החודש הראשון מימין
    const [yy, mm] = m.ym.split('-').map(Number);
    g += `<rect x="${cx - slot / 2}" y="0" width="${slot}" height="${H}" fill="transparent"><title>${HE_MONTHS[mm - 1]} ${yy}: הכנסות ${money(m.income)} · הוצאות ${money(m.expense)}</title></rect>`;
    g += bar(cx - bw - 1, m.income, C_INC, `${HE_MONTHS[mm - 1]} ${yy} – הכנסות ${money(m.income)}`);
    g += bar(cx + 1, m.expense, C_EXP, `${HE_MONTHS[mm - 1]} ${yy} – הוצאות ${money(m.expense)}`);
    g += `<text x="${cx}" y="${H - 8}" text-anchor="middle" font-size="11" fill="#666b5a">${HE_MONTHS[mm - 1].slice(0, 3)}</text>`;
  });
  g += `<line x1="0" x2="${W}" y1="${H - padB}" y2="${H - padB}" stroke="#cfcbbb"/>`;
  return html`<div class="chart"><div class="legend"><span><i style="background:${C_INC}"></i>הכנסות</span><span><i style="background:${C_EXP}"></i>הוצאות</span>
    <span class="muted small">מקסימום ${money(max)}</span></div>
    <svg viewBox="0 0 ${W} ${H}" role="img" aria-label="הכנסות והוצאות לפי חודש">${raw(g)}</svg></div>`;
}
