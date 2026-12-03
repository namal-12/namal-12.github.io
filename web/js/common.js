// כלים משותפים: תבניות HTML בטוחות, תאריכים/שעות, חלונות, הודעות, ייצוא קבצים.

// ------------------------------------------------------------------ HTML בטוח (מונע XSS)
class Raw { constructor(s) { this.s = s; } toString() { return this.s; } }
export const raw = (s) => new Raw(String(s ?? ''));
export const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
const part = (v) => (v instanceof Raw ? v.s : Array.isArray(v) ? v.map(part).join('') : v === false || v == null ? '' : esc(v));
export function html(strings, ...vals) {
  let out = '';
  strings.forEach((s, i) => { out += s; if (i < vals.length) out += part(vals[i]); });
  return new Raw(out);
}
export const mount = (el, r) => { el.innerHTML = r instanceof Raw ? r.s : esc(r); return el; };
export const $ = (sel, root = document) => root.querySelector(sel);
export const $$ = (sel, root = document) => [...root.querySelectorAll(sel)];

// ------------------------------------------------------------------ תאריכים ושעות
export const pad = (n) => String(n).padStart(2, '0');
export const fmtMin = (m) => `${pad(Math.floor(m / 60))}:${pad(m % 60)}`;
export const parseMin = (t) => { // "HH:MM" -> דקות ("00:00" כסיום = 1440 מטופל בנפרד)
  const m = /^(\d{1,2}):(\d{2})$/.exec(t || ''); return m ? Number(m[1]) * 60 + Number(m[2]) : null;
};
export const HE_MONTHS = ['ינואר', 'פברואר', 'מרץ', 'אפריל', 'מאי', 'יוני', 'יולי', 'אוגוסט', 'ספטמבר', 'אוקטובר', 'נובמבר', 'דצמבר'];
export const HE_DAYS = ['ראשון', 'שני', 'שלישי', 'רביעי', 'חמישי', 'שישי', 'שבת'];
export const ymd = (y, m, d) => `${y}-${pad(m)}-${pad(d)}`;
export const parseYMD = (s) => { const [y, m, d] = s.split('-').map(Number); return { y, m, d }; };
export const dow = (s) => { const { y, m, d } = parseYMD(s); return new Date(Date.UTC(y, m - 1, d)).getUTCDay(); };
export const daysInMonth = (y, m) => new Date(Date.UTC(y, m, 0)).getUTCDate();
export const addDays = (s, n) => { const { y, m, d } = parseYMD(s); const t = new Date(Date.UTC(y, m - 1, d + n)); return ymd(t.getUTCFullYear(), t.getUTCMonth() + 1, t.getUTCDate()); };
export const fmtDateLong = (s) => { const { y, m, d } = parseYMD(s); return `יום ${HE_DAYS[dow(s)]}, ${d} ב${HE_MONTHS[m - 1]} ${y}`; };
export const fmtDateShort = (s) => { const { y, m, d } = parseYMD(s); return `${pad(d)}/${pad(m)}/${y}`; };
// מקף רגיל (ולא en-dash) כדי שהטווח יוצג משמאל לימין (08:00-10:00) גם בתוך טקסט עברי
export const fmtRange = (s, e) => `${fmtMin(s)}-${fmtMin(e)}`;
export const fmtDateTimeIL = (iso) => {
  if (!iso) return '';
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Jerusalem', day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' })
    .formatToParts(new Date(iso)).map((x) => [x.type, x.value]));
  return `${p.day}/${p.month}/${p.year} ${p.hour}:${p.minute}`;
};
export const money = (n) => `₪${Number(n || 0).toLocaleString('he-IL', { maximumFractionDigits: 2 })}`;

// ------------------------------------------------------------------ חלונות זמן פנויים (מקביל ללוגיקת השרת, לצורך תצוגה בלבד)
export function freeWindows(ivs, f) {
  const buf = f.buffer_min;
  const occ = ivs.filter((i) => i.k !== 'blocked').map((i) => [i.s - buf, i.e + buf])
    .concat(ivs.filter((i) => i.k === 'blocked').map((i) => [i.s, i.e]))
    .sort((a, b) => a[0] - b[0]);
  const out = []; let cur = f.open_min;
  for (const [s, e] of occ) {
    if (s > cur) out.push([cur, Math.min(s, f.close_min)]);
    cur = Math.max(cur, e);
  }
  if (cur < f.close_min) out.push([cur, f.close_min]);
  return out.filter(([a, b]) => b - a >= f.time_step_min && a < f.close_min && b > f.open_min);
}
export const rangeFree = (wins, a, b) => wins.some(([x, y]) => a >= x && b <= y);

// ------------------------------------------------------------------ הודעות וחלונות
export function toast(msg, type = 'ok', ms = 4200) {
  let box = $('#toasts');
  if (!box) { box = document.createElement('div'); box.id = 'toasts'; box.setAttribute('aria-live', 'polite'); document.body.appendChild(box); }
  const t = document.createElement('div');
  t.className = `toast ${type}`; t.textContent = msg; box.appendChild(t);
  setTimeout(() => { t.classList.add('out'); setTimeout(() => t.remove(), 300); }, ms);
}

const stack = [];
export function openModal(content, { cls = '', onClose, dismissable = true, label = '' } = {}) {
  let root = $('#modal-root');
  if (!root) { root = document.createElement('div'); root.id = 'modal-root'; document.body.appendChild(root); }
  const back = document.createElement('div');
  back.className = 'modal-backdrop';
  back.innerHTML = `<div class="modal ${cls}" role="dialog" aria-modal="true" aria-label="${esc(label)}" tabindex="-1"></div>`;
  const el = back.firstElementChild;
  mount(el, content);
  root.appendChild(back);
  document.body.classList.add('modal-open');
  const prev = document.activeElement;
  const handle = {
    el,
    set(c) { mount(el, c); },
    close(result) {
      if (!back.isConnected) return;
      back.remove(); stack.splice(stack.indexOf(handle), 1);
      if (!stack.length) document.body.classList.remove('modal-open');
      if (prev && prev.focus) { try { prev.focus(); } catch { /* ignore */ } }
      onClose && onClose(result);
    },
  };
  stack.push(handle);
  if (dismissable) {
    back.addEventListener('mousedown', (e) => { if (e.target === back) handle.close(); });
    el.addEventListener('click', (e) => { if (e.target.closest('[data-close]')) handle.close(); });
  } else {
    el.addEventListener('click', (e) => { if (e.target.closest('[data-close]')) handle.close(); });
  }
  const first = el.querySelector('[autofocus], input:not([type=hidden]), select, textarea, button');
  setTimeout(() => (first || el).focus({ preventScroll: true }), 30);
  return handle;
}
document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && stack.length) stack[stack.length - 1].close(); });

export function confirmDialog({ title, body = '', ok = 'אישור', cancel = 'חזרה', danger = false, input = null }) {
  return new Promise((resolve) => {
    let done = false;
    const m = openModal(html`
      <div class="modal-head"><h2>${title}</h2></div>
      <div class="modal-body">
        ${body ? html`<p class="lead">${body}</p>` : ''}
        ${input ? html`<label class="field"><span>${input.label}</span>
          ${input.textarea ? html`<textarea id="cd-input" rows="2" placeholder="${input.placeholder || ''}"></textarea>`
                           : html`<input id="cd-input" type="text" placeholder="${input.placeholder || ''}" autocomplete="off">`}</label>` : ''}
      </div>
      <div class="modal-foot">
        <button class="btn ${danger ? 'btn-danger' : 'btn-primary'}" data-yes>${ok}</button>
        <button class="btn btn-ghost" data-close>${cancel}</button>
      </div>`, { cls: 'modal-sm', onClose: () => { if (!done) { done = true; resolve(null); } } });
    m.el.querySelector('[data-yes]').addEventListener('click', () => {
      const v = input ? m.el.querySelector('#cd-input').value.trim() : true;
      if (input && input.required && !v) { m.el.querySelector('#cd-input').focus(); return; }
      done = true; m.close(); resolve(input ? v : true);
    });
  });
}

// ------------------------------------------------------------------ קבצים
export function downloadFile(name, content, type = 'text/plain;charset=utf-8') {
  const blob = new Blob([content], { type });
  const a = document.createElement('a');
  a.href = URL.createObjectURL(blob); a.download = name;
  document.body.appendChild(a); a.click();
  setTimeout(() => { URL.revokeObjectURL(a.href); a.remove(); }, 500);
}
export function toCSV(rows) { // תואם לאקסל עברית: BOM + פסיקים
  // הגנה מפני הזרקת נוסחאות באקסל (CSV injection) בשדות טקסט חופשי שדיירים מזינים
  const q = (v) => {
    let s = String(v ?? '');
    if (/^[=@\t\r]/.test(s) || /^[+-](?![0-9])/.test(s)) s = "'" + s;
    return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
  };
  return '\ufeff' + rows.map((r) => r.map(q).join(',')).join('\r\n');
}
export async function copyText(text) {
  try { await navigator.clipboard.writeText(text); return true; }
  catch {
    const ta = document.createElement('textarea'); ta.value = text; ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta); ta.select();
    let ok = false; try { ok = document.execCommand('copy'); } catch { /* ignore */ }
    ta.remove(); return ok;
  }
}

// ------------------------------------------------------------------ הזמנות: טקסט, יומן, וואטסאפ
export const STATUS = {
  pending:   { label: 'ממתינה לאישור הוועד', short: 'ממתינה', cls: 'pending' },
  approved:  { label: 'מאושרת', short: 'מאושרת', cls: 'approved' },
  rejected:  { label: 'נדחתה', short: 'נדחתה', cls: 'rejected' },
  cancelled: { label: 'בוטלה', short: 'בוטלה', cls: 'cancelled' },
};
export const PAY = { not_required: 'ללא תשלום', unpaid: 'טרם שולם', paid: 'שולם', refunded: 'הוחזר' };
export const DEP = { none: 'ללא פיקדון', pending: 'ממתין לפיקדון', held: 'הפיקדון התקבל', returned: 'הפיקדון הוחזר', kept: 'הפיקדון נוכה' };

export const bookingTimeText = (b) => (b.full_day ? `יום שלם (${fmtRange(b.start_min, b.end_min)})` : fmtRange(b.start_min, b.end_min));

export function whatsappText(b, building = 'נמל 12') {
  return [
    `*הזמנת חדר דיירים – ${building}*`,
    `מספר הזמנה: ${b.booking_no}`,
    `תאריך: ${fmtDateLong(b.event_date)}`,
    `שעות: ${bookingTimeText(b)}`,
    `סוג אירוע: ${b.event_type}`,
    `דירה: ${b.apt_number}`,
    `סטטוס: ${STATUS[b.status]?.label || b.status}`,
  ].join('\n');
}
export const whatsappLink = (b, building) => `https://wa.me/?text=${encodeURIComponent(whatsappText(b, building))}`;

const icsStamp = (iso) => new Date(iso).toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '');
const icsEsc = (s) => String(s ?? '').replace(/\\/g, '\\\\').replace(/;/g, '\\;').replace(/,/g, '\\,').replace(/\r?\n/g, '\\n');
export function icsFile(b, building = 'נמל 12') {
  const lines = ['BEGIN:VCALENDAR', 'VERSION:2.0', 'PRODID:-//Nemal12//Residents Room//HE', 'CALSCALE:GREGORIAN', 'METHOD:PUBLISH',
    'BEGIN:VEVENT', `UID:${b.id}@nemal12`, `DTSTAMP:${icsStamp(new Date().toISOString())}`,
    `DTSTART:${icsStamp(b.start_ts)}`, `DTEND:${icsStamp(b.end_ts)}`,
    `SUMMARY:${icsEsc(`חדר דיירים – ${b.event_type}`)}`, `LOCATION:${icsEsc(`חדר דיירים, ${building}`)}`,
    `DESCRIPTION:${icsEsc(`הזמנה ${b.booking_no} – ${STATUS[b.status]?.label || ''}`)}`,
    'END:VEVENT', 'END:VCALENDAR'];
  return lines.join('\r\n');
}
export const googleCalLink = (b, building = 'נמל 12') =>
  'https://calendar.google.com/calendar/render?action=TEMPLATE'
  + `&text=${encodeURIComponent(`חדר דיירים – ${b.event_type}`)}`
  + `&dates=${icsStamp(b.start_ts)}/${icsStamp(b.end_ts)}`
  + `&details=${encodeURIComponent(`הזמנה ${b.booking_no}`)}`
  + `&location=${encodeURIComponent(`חדר דיירים, ${building}`)}&ctz=Asia/Jerusalem`;

// ------------------------------------------------------------------ תצוגה: תגיות
export const badge = (b) => html`<span class="badge ${STATUS[b.status]?.cls}">${STATUS[b.status]?.short || b.status}</span>`;

export function onActions(root, handlers) {
  root.addEventListener('click', (e) => {
    const t = e.target.closest('[data-act]');
    if (!t || !root.contains(t)) return;
    const h = handlers[t.dataset.act];
    if (h) { e.preventDefault(); h(t.dataset, t, e); }
  });
}
export async function busy(btn, fn) {
  if (btn) { btn.disabled = true; btn.classList.add('loading'); }
  try { return await fn(); }
  finally { if (btn && btn.isConnected) { btn.disabled = false; btn.classList.remove('loading'); } }
}
