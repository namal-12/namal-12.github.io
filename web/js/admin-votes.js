// ניהול הצבעות דיירים (BETA) – מסכי ועד הבית.
import { adminRpc as A } from './api.js';
import { html, raw, mount, $, $$, toast, openModal, confirmDialog, downloadFile, toCSV, copyText, onActions, busy } from './common.js';
import {
  CAT, TYPE, EXEC, OUT, pollCard, pollDetail, pollBadge, fmtDT, stamp, waNew, waRemind, waResult, waLink, voteLink, badgeOf, LEGAL_NOTE,
} from './votes.js?v=20261208a';

let X = null;                 // { err, S, render }
const st = { view: 'list', tab: 'active', id: null, poll: null, list: null, dash: null };
export function initAdminVotes(ctx) { X = ctx; }

const MAJ = { simple: 'רוב רגיל (יותר מ-50%)', all_eligible: 'רוב מכלל הדירות הזכאיות', two_thirds: 'שני שלישים', three_quarters: '75%', unanimous: 'פה אחד', custom: 'אחוז מותאם אישית' };
const BASIS = { valid: 'הצבעות תקפות בלבד – נמנעים אינם נספרים', cast: 'כלל הדירות שהצביעו – נמנעים נספרים בבסיס', eligible: 'כלל הדירות הזכאיות' };
const localInput = (iso) => { // ISO -> ערך datetime-local לפי שעון ישראל
  if (!iso) return '';
  const p = Object.fromEntries(new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Jerusalem', year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', hourCycle: 'h23' }).formatToParts(new Date(iso)).map((x) => [x.type, x.value]));
  return `${p.year}-${p.month}-${p.day}T${p.hour}:${p.minute}`;
};
const nowPlus = (h) => localInput(new Date(Date.now() + h * 3600e3).toISOString());

export async function pageVotes(el) {
  if (st.view === 'detail' && st.id) return showDetail(el, st.id);
  if (st.view === 'form') return showForm(el, st.poll);
  return showList(el);
}
const rerender = () => X.render();
const go = (view, extra = {}) => { Object.assign(st, { view }, extra); rerender(); };

// ------------------------------------------------------------------ רשימה ולוח בקרה
async function showList(el) {
  const [dash, list] = await Promise.all([A('admin_poll_dashboard'), A('admin_poll_list')]);
  list.forEach(stamp); st.list = list; st.dash = dash;
  const tabs = [['active', 'פעילות', (p) => p.phase === 'active' || p.phase === 'ended'], ['scheduled', 'מתוזמנות', (p) => p.phase === 'scheduled'],
                ['draft', 'טיוטות', (p) => p.phase === 'draft'], ['done', 'הסתיימו', (p) => ['closed', 'cancelled'].includes(p.phase)],
                ['decisions', 'החלטות וביצוע', (p) => p.outcome === 'approved' && p.is_decision], ['all', 'הכל', () => true]];
  const cur = tabs.find((t) => t[0] === st.tab) || tabs[0];
  const shown = list.filter(cur[2]);
  const stat = (n, l, alert) => html`<div class="stat ${alert ? 'alert' : ''}"><b>${n}</b><span>${l}</span></div>`;
  mount(el, html`
    <div class="page-head"><h1>הצבעות <span class="beta">BETA</span></h1>
      <button class="btn ${dash.enabled ? 'btn-outline' : 'btn-primary'}" data-act="a-toggle" data-on="${dash.enabled ? '0' : '1'}">${dash.enabled ? 'כיבוי המודול' : 'הפעלת המודול'}</button>
      <button class="btn btn-primary" data-act="a-new">+ הצבעה חדשה</button></div>
    ${dash.enabled ? '' : html`<div class="notice warn"><b>מודול ההצבעות כבוי</b> – הדיירים אינם רואים אותו. אפשר ליצור ולערוך הצבעות מראש ולהפעיל כשמוכנים.</div>`}
    ${dash.unverified_residents ? html`<div class="notice warn">${dash.unverified_residents} דיירים טרם אומתו לדירתם ולכן אינם יכולים להצביע. אימות נעשה במסך <a href="#/residents">דירות ודיירים</a>.</div>` : ''}
    <div class="stats">${stat(dash.active, 'הצבעות פעילות')}${stat(dash.scheduled, 'מתוזמנות')}${stat(dash.drafts, 'טיוטות')}${stat(dash.finished, 'הסתיימו')}
      ${stat(dash.avg_participation == null ? '–' : dash.avg_participation + '%', 'השתתפות ממוצעת')}${stat(dash.no_majority, 'ללא רוב / ללא מניין / תיקו', dash.no_majority > 0)}
      ${stat(dash.approved_open, 'אושרו וטרם בוצעו', dash.approved_open > 0)}${dash.pending_final ? stat(dash.pending_final, 'ממתינות לאישור סופי', true) : ''}</div>
    <div class="vtabs">${tabs.map(([k, l, f]) => html`<button class="${st.tab === k ? 'on' : ''}" data-act="a-tab" data-tab="${k}">${l} <span class="n">${list.filter(f).length}</span></button>`)}</div>
    <div class="blist">${shown.length ? shown.map((p) => pollCard(p, { admin: true, action: 'a-open' })) : html`<div class="card empty">אין הצבעות בקטגוריה זו.</div>`}</div>
    <p class="muted small vlegal">${LEGAL_NOTE}</p>`);
}

// ------------------------------------------------------------------ מסך הצבעה למנהל
async function showDetail(el, id) {
  const p = stamp(await A('admin_poll_get', { p_id: id })); st.poll = p;
  const ph = p.phase;
  const pend = p.apartments.filter((a) => !a.voted);
  const btn = (act, label, cls = 'btn-outline') => html`<button class="btn ${cls} btn-sm" data-act="${act}" data-id="${p.id}">${label}</button>`;
  const acts = [];
  if (ph === 'draft') acts.push(btn('a-edit', 'עריכה', 'btn-primary'), btn('a-preview', 'תצוגה מקדימה'), btn('a-publish', 'פרסום', 'btn-primary'), btn('a-dup', 'שכפול'), btn('a-deldraft', 'מחיקת טיוטה', 'btn-danger-outline'));
  if (ph === 'scheduled') acts.push(btn('a-edit', 'עריכה'), btn('a-preview', 'תצוגה מקדימה'), btn('a-wa', 'שיתוף בוואטסאפ', 'btn-wa'), btn('a-cancel', 'ביטול', 'btn-danger-outline'), btn('a-dup', 'שכפול'));
  if (ph === 'active') acts.push(btn('a-wa', 'שיתוף הצבעה בוואטסאפ', 'btn-wa'), btn('a-remind', 'תזכורת בוואטסאפ', 'btn-wa'), btn('a-extend', 'הארכה'), btn('a-close', 'סגירה מוקדמת'), btn('a-cancel', 'ביטול', 'btn-danger-outline'), btn('a-dup', 'שכפול'));
  if (ph === 'ended') acts.push(btn('a-finalize', 'אישור סופי של הוועד', 'btn-primary'), btn('a-cancel', 'ביטול', 'btn-danger-outline'));
  if (ph === 'closed') acts.push(btn('a-wa-res', 'שיתוף תוצאות בוואטסאפ', 'btn-wa'), btn('a-dup', 'שכפול להצבעה חדשה'));
  if (ph === 'cancelled') acts.push(btn('a-dup', 'שכפול להצבעה חדשה'));
  if (ph !== 'draft') acts.push(btn('a-csv', 'ייצוא CSV/Excel'), btn('a-print', 'דוח להדפסה / PDF'));
  if (p.outcome === 'approved' && p.is_decision) acts.unshift(btn('a-exec', 'עדכון ביצוע', 'btn-primary'));
  const noVerified = p.apartments.filter((a) => !a.verified_residents).length;
  mount(el, html`
    <p><button class="btn btn-ghost btn-sm" data-act="a-back">← כל ההצבעות</button></p>
    ${ph === 'ended' ? html`<div class="notice warn"><b>ההצבעה הסתיימה וממתינה לאימות סופי של הוועד.</b> תוצאה זמנית לפי הכללים שהוגדרו: <b>${(OUT[p.provisional_outcome] || [''])[0]}</b>.</div>` : ''}
    <div class="card no-print" style="margin-bottom:1rem"><div class="row-wrap" style="flex-wrap:wrap;gap:.5rem">${acts}</div></div>
    ${pollDetail(p, 'admin')}
    <section class="card"><h2>דירות (${p.eligible_n} זכאיות)</h2>
      ${noVerified ? html`<div class="notice warn small">ב-${noVerified} דירות אין אף דייר מאומת, ולכן הן לא יוכלו להצביע עד שיאומת דייר מהדירה.</div>` : ''}
      ${pend.length && ['active', 'ended'].includes(ph) ? html`<p><b>טרם הצביעו (${pend.length}):</b> ${pend.map((a) => a.number).join(', ')}
        <button class="btn btn-ghost btn-sm" data-act="a-copy-pend">העתקת הרשימה</button></p>` : ''}
      <div class="tbl-wrap"><table><thead><tr><th>דירה</th><th>הצביעה?</th><th>דיירים מאומתים</th>${p.apartments.some((a) => a.choice) ? html`<th>הבחירה</th>` : ''}</tr></thead>
        <tbody>${p.apartments.map((a) => html`<tr><td><b>${a.number}</b></td><td>${a.voted ? html`<span class="vchip ok">✔ הצביעה</span>` : html`<span class="vchip gray">לא הצביעה</span>`}</td>
          <td>${a.verified_residents || html`<span class="muted">0</span>`}</td>${p.apartments.some((x) => x.choice) ? html`<td>${a.choice || ''}</td>` : ''}</tr>`)}</tbody></table></div>
      ${p.secret ? html`<p class="muted small">הצבעה חשאית: המערכת אינה שומרת קשר בין דירה לבחירה, ולכן לא ניתן לראות איך כל דירה הצביעה.</p>`
                 : html`<p class="muted small">בחירות לפי דירה מוצגות לוועד רק לאחר סיום ההצבעה, ואינן מפורסמות לדיירים.</p>`}</section>
    <section class="card"><h2>יומן פעולות על ההצבעה</h2>${p.log.length ? html`<ul class="timeline">${p.log.map((l) => html`<li><b>${LOG[l.action] || l.action}</b> · <span class="muted small">${fmtDT(l.at)} · ${l.actor || ''}</span>${l.details && l.details.reason ? html`<br>סיבה: ${l.details.reason}` : ''}</li>`)}</ul>` : html`<p class="muted">אין פעולות.</p>`}</section>`);
}
const LOG = { 'poll.create': 'נוצרה', 'poll.update': 'עודכנה', 'poll.publish': 'פורסמה', 'poll.duplicate': 'נוצרה משכפול', 'poll.extend': 'הוארכה', 'poll.close_early': 'נסגרה מוקדם',
  'poll.auto_close': 'נסגרה אוטומטית בתום הזמן', 'poll.finalize': 'אושרה סופית', 'poll.cancel': 'בוטלה', 'poll.exec': 'עודכן ביצוע', 'poll.delete_draft': 'טיוטה נמחקה' };

// ------------------------------------------------------------------ טופס יצירה / עריכה
async function showForm(el, p) {
  const apts = (await A('admin_list_apartments')).filter((a) => a.active && !a.is_demo);
  const v = p || { title: '', description: '', background: '', category: 'general', type: 'yes_no', options: [], attachments: [], secret: false, min_pct: 0,
    majority_rule: 'simple', majority_basis: 'valid', majority_custom_pct: '', allow_abstain: true, allow_change: false, results_reveal: 'after_end', require_final: false,
    total_expense: '', cost_per_apt: '', eligible_all: true, eligible_ids: [], opens_at: null, closes_at: null };
  const opts = (v.options || []).filter((o) => o.role !== 'abstain');
  const eligSet = new Set(v.eligible_ids || []);
  const scheduled = v.opens_at && Date.parse(v.opens_at) > Date.now() + 60_000;
  const optRow = (o = {}) => html`<div class="opt-row"><label class="field"><span class="sr-only">שם האפשרות</span><input data-f="label" placeholder="שם האפשרות / הספק / המועד" value="${o.label || ''}" maxlength="150"></label>
    <label class="field"><span class="sr-only">מחיר</span><input data-f="price" inputmode="decimal" placeholder="מחיר ₪ (אם רלוונטי)" value="${o.price ?? ''}"></label>
    <label class="field"><span class="sr-only">קישור</span><input data-f="url" dir="ltr" placeholder="קישור להצעה (https://…)" value="${o.url || ''}"></label>
    <button type="button" class="btn btn-ghost btn-sm" data-act="a-rm-row" aria-label="הסרה">✕</button>
    <label class="field" style="grid-column:1/-1"><span class="sr-only">פירוט</span><input data-f="details" placeholder="פירוט קצר (לא חובה)" value="${o.details || ''}" maxlength="600"></label></div>`;
  const attRow = (a = {}) => html`<div class="opt-row" style="grid-template-columns:1fr 2fr auto"><label class="field"><span class="sr-only">שם</span><input data-f="title" placeholder="שם הקובץ / הצעת מחיר" value="${a.title || ''}"></label>
    <label class="field"><span class="sr-only">קישור</span><input data-f="url" dir="ltr" placeholder="קישור (Google Drive / PDF / תמונה) https://…" value="${a.url || ''}"></label>
    <button type="button" class="btn btn-ghost btn-sm" data-act="a-rm-row" aria-label="הסרה">✕</button></div>`;
  mount(el, html`
    <p><button class="btn btn-ghost btn-sm" data-act="a-back">← חזרה</button></p>
    <div class="page-head"><h1>${p ? 'עריכת הצבעה' : 'הצבעה חדשה'}</h1></div>
    <form id="pf" novalidate>
      <div class="form-error hidden" id="pf-err" role="alert"></div>
      <section class="card" style="margin-bottom:1rem"><h2>נושא</h2>
        <label class="field"><span>כותרת ההצבעה</span><input name="title" required maxlength="140" value="${v.title}" placeholder="למשל: התקנת מצלמות אבטחה בלובי"></label>
        <label class="field"><span>תיאור קצר (מוצג ברשימה)</span><textarea name="description" rows="2" maxlength="2000">${v.description}</textarea></label>
        <label class="field"><span>רקע ופירוט מלא</span><textarea name="background" rows="6" maxlength="10000" placeholder="הסבר מפורט, נימוקים, עלויות, חלופות…">${v.background}</textarea></label>
        <div class="vform-grid"><label class="field"><span>קטגוריה</span><select name="category">${Object.entries(CAT).map(([k, l]) => html`<option value="${k}" ${v.category === k ? 'selected' : ''}>${l}</option>`)}</select></label>
          <label class="field"><span>סוג הצבעה</span><select name="poll_type" id="pf-type">${Object.entries(TYPE).map(([k, l]) => html`<option value="${k}" ${v.type === k ? 'selected' : ''}>${l}</option>`)}</select></label>
          <label class="field"><span>סך ההוצאה (₪, אם רלוונטי)</span><input name="total_expense" inputmode="decimal" value="${v.total_expense ?? ''}"></label>
          <label class="field"><span>עלות משוערת לדירה (₪)</span><input name="cost_per_apt" inputmode="decimal" value="${v.cost_per_apt ?? ''}"></label></div></section>
      <section class="card" style="margin-bottom:1rem" id="pf-opts-card"><h2>אפשרויות</h2>
        <p class="muted small" id="pf-yn-note">בהצבעת "בעד / נגד" האפשרויות קבועות. אפשר להוסיף "נמנע" למטה.</p>
        <div id="pf-opts">${(opts.length ? opts : [{}, {}]).map(optRow)}</div>
        <button type="button" class="btn btn-outline btn-sm" data-act="a-add-opt">+ הוספת אפשרות</button>
        <label class="check" style="margin-top:1rem"><input type="checkbox" name="allow_abstain" ${v.allow_abstain ? 'checked' : ''}><span>לאפשר "נמנע" (נספר כהשתתפות, לא כקול בעד/נגד)</span></label></section>
      <section class="card" style="margin-bottom:1rem"><h2>קבצים וקישורים</h2><p class="muted small">הצעות מחיר, תמונות, מסמכי PDF – מקשרים לקובץ שמאוחסן (למשל ב-Google Drive עם שיתוף לצפייה).</p>
        <div id="pf-atts">${(v.attachments || []).map(attRow)}</div><button type="button" class="btn btn-outline btn-sm" data-act="a-add-att">+ הוספת קישור</button></section>
      <section class="card" style="margin-bottom:1rem"><h2>זמנים</h2>
        <div class="seg" role="radiogroup" style="max-width:420px"><label><input type="radio" name="when" value="now" ${scheduled ? '' : 'checked'}> פרסום מיידי</label><label><input type="radio" name="when" value="later" ${scheduled ? 'checked' : ''}> פתיחה מתוזמנת</label></div>
        <div class="vform-grid"><label class="field" id="pf-open-w" style="${scheduled ? '' : 'display:none'}"><span>מועד פתיחה (שעון ישראל)</span><input type="datetime-local" name="opens_at" value="${scheduled ? localInput(v.opens_at) : ''}"></label>
          <label class="field"><span>מועד סיום (שעון ישראל)</span><input type="datetime-local" name="closes_at" value="${localInput(v.closes_at) || nowPlus(24 * 7)}" required></label></div></section>
      <section class="card" style="margin-bottom:1rem"><h2>כללי הכרעה</h2>
        <div class="vform-grid"><label class="field"><span>הרוב הנדרש</span><select name="majority_rule" id="pf-rule">${Object.entries(MAJ).map(([k, l]) => html`<option value="${k}" ${v.majority_rule === k ? 'selected' : ''}>${l}</option>`)}</select></label>
          <label class="field" id="pf-custom-w" style="${v.majority_rule === 'custom' ? '' : 'display:none'}"><span>אחוז מותאם אישית</span><input name="majority_custom_pct" inputmode="decimal" value="${v.majority_custom_pct ?? ''}" placeholder="למשל 60"></label>
          <label class="field full" id="pf-basis-w"><span>בסיס חישוב הרוב (מוצג לדיירים)</span><select name="majority_basis">${Object.entries(BASIS).map(([k, l]) => html`<option value="${k}" ${v.majority_basis === k ? 'selected' : ''}>${l}</option>`)}</select>
            <span class="hint">קובע אם נמנעים ודירות שלא הצביעו נספרים במכנה. "רוב מכלל הדירות הזכאיות" תמיד מחושב מכלל הדירות.</span></label>
          <label class="field"><span>אחוז השתתפות מינימלי (0 = ללא)</span><input name="min_participation_pct" inputmode="numeric" value="${v.min_pct || 0}"></label></div>
        <div class="notice small" id="pf-rule-preview"></div></section>
      <section class="card" style="margin-bottom:1rem"><h2>פרטיות והגדרות</h2>
        <label class="check"><input type="checkbox" name="secret" ${v.secret ? 'checked' : ''}><span><b>הצבעה חשאית</b> – המערכת אינה שומרת איזו דירה בחרה מה. גם הוועד לא יוכל לדעת.</span></label>
        <label class="check" style="margin-top:.6rem"><input type="checkbox" name="allow_change" ${v.allow_change ? 'checked' : ''}><span>לאפשר לשנות הצבעה עד לסגירה (הבחירה החדשה מחליפה את הקודמת)</span></label>
        <label class="check" style="margin-top:.6rem"><input type="checkbox" name="require_final" ${v.require_final ? 'checked' : ''}><span>דרוש אישור סופי של הוועד לפני פרסום התוצאה ("ממתין לאימות סופי")</span></label>
        <label class="field" style="margin-top:1rem"><span>חשיפת התפלגות הקולות</span><select name="results_reveal"><option value="after_end" ${v.results_reveal === 'after_end' ? 'selected' : ''}>רק בתום ההצבעה (מומלץ) – אחוז ההשתתפות גלוי כל העת</option>
          <option value="live" ${v.results_reveal === 'live' ? 'selected' : ''}>בזמן אמת</option></select></label></section>
      <section class="card" style="margin-bottom:1rem"><h2>מי זכאי להצביע</h2>
        <label class="check"><input type="checkbox" name="elig_all" id="pf-elig-all" ${v.eligible_all !== false ? 'checked' : ''}><span>כל הדירות הפעילות בבניין (${apts.length})</span></label>
        <div id="pf-elig-list" style="margin-top:.6rem;${v.eligible_all !== false ? 'display:none' : ''}"><div class="apt-pick">${apts.map((a) => html`<label><input type="checkbox" value="${a.id}" ${eligSet.has(a.id) ? 'checked' : ''}> ${a.number}</label>`)}</div>
          <p class="muted small">קול אחד לכל דירה, בלי קשר למספר הדיירים. אחרי פתיחת ההצבעה לא ניתן לשנות את רשימת הזכאים.</p></div></section>
      <div class="row-wrap" style="gap:.6rem;flex-wrap:wrap"><button class="btn btn-outline" type="submit" data-after="save">שמירה כטיוטה</button>
        <button class="btn btn-outline" type="submit" data-after="preview">שמירה ותצוגה מקדימה</button><button class="btn btn-primary" type="submit" data-after="publish">שמירה ופרסום</button></div>
    </form>`);
  wireForm(p);
}

function wireForm(p) {
  const f = $('#pf'); const F = f.elements;
  const sync = () => {
    const t = F.poll_type.value, yn = t === 'yes_no', multi = t === 'multi' || t === 'survey';
    $('#pf-opts').style.display = yn ? 'none' : ''; $('[data-act=a-add-opt]').style.display = yn ? 'none' : ''; $('#pf-yn-note').style.display = yn ? '' : 'none';
    $('#pf-custom-w').style.display = F.majority_rule.value === 'custom' ? '' : 'none';
    const noDecision = multi && t !== 'single'; $('#pf-basis-w').style.display = noDecision ? 'none' : '';
    F.majority_rule.disabled = noDecision; F.majority_basis.disabled = noDecision;
    const rule = F.majority_rule.value;
    $('#pf-rule-preview').textContent = noDecision ? 'סקר לא מחייב – אין החלטה ואין דרישת רוב. תוצאה: "סקר הסתיים".'
      : `כך יוצג לדיירים: ${MAJ[rule]}${rule === 'custom' ? ' (' + (F.majority_custom_pct.value || '?') + '%)' : ''}${rule === 'all_eligible' ? '' : ' · בסיס: ' + BASIS[F.majority_basis.value]}.`;
    $('#pf-open-w').style.display = F.when.value === 'later' ? '' : 'none';
    $('#pf-elig-list').style.display = F.elig_all.checked ? 'none' : '';
  };
  f.addEventListener('change', sync); f.addEventListener('input', (e) => { if (e.target.name === 'majority_custom_pct') sync(); });
  sync();
  f.addEventListener('submit', async (e) => {
    e.preventDefault();
    const after = (e.submitter && e.submitter.dataset.after) || 'save';
    const err = $('#pf-err'); err.classList.add('hidden');
    const rows = (sel, keys) => $$(sel + ' .opt-row').map((r) => Object.fromEntries(keys.map((k) => [k, (r.querySelector(`[data-f=${k}]`).value || '').trim()]))).filter((o) => Object.values(o).some(Boolean));
    const payload = {
      title: F.title.value, description: F.description.value, background: F.background.value, category: F.category.value, poll_type: F.poll_type.value,
      total_expense: F.total_expense.value.trim(), cost_per_apt: F.cost_per_apt.value.trim(),
      options: rows('#pf-opts', ['label', 'price', 'url', 'details']), attachments: rows('#pf-atts', ['title', 'url']),
      allow_abstain: F.allow_abstain.checked, secret: F.secret.checked, allow_change: F.allow_change.checked, require_final: F.require_final.checked,
      results_reveal: F.results_reveal.value, majority_rule: F.majority_rule.value, majority_basis: F.majority_basis.value,
      majority_custom_pct: F.majority_custom_pct.value.trim(), min_participation_pct: F.min_participation_pct.value.trim() || '0',
      opens_at: F.when.value === 'later' ? F.opens_at.value : '', closes_at: F.closes_at.value,
      eligible: F.elig_all.checked ? 'all' : $$('#pf-elig-list input:checked').map((i) => i.value),
    };
    if (!F.closes_at.value) { err.textContent = 'יש להגדיר מועד סיום'; err.classList.remove('hidden'); return; }
    if (F.when.value === 'later' && !F.opens_at.value) { err.textContent = 'יש להגדיר מועד פתיחה'; err.classList.remove('hidden'); return; }
    await busy(e.submitter, async () => {
      try {
        const saved = await A('admin_poll_save', { p_id: p ? p.id : null, p: payload });
        st.id = saved.id;
        if (after === 'preview') { go('detail'); setTimeout(() => previewPoll(), 400); return; }
        if (after === 'publish') { if (await publishFlow(saved)) return; }
        toast('נשמר'); go('detail');
      } catch (ex) { err.textContent = ex.message; err.classList.remove('hidden'); err.scrollIntoView({ block: 'center' }); }
    });
  });
}

async function publishFlow(p) {
  const when = p.opens_at && Date.parse(p.opens_at) > Date.now() + 60_000 ? `תיפתח ב-${fmtDT(p.opens_at)}` : 'תיפתח מיד';
  const ok = await confirmDialog({ title: 'פרסום ההצבעה', ok: 'פרסום', cancel: 'חזרה',
    body: `"${p.title}" ${when} ותסתיים ב-${fmtDT(p.closes_at)}. ${p.eligible_n} דירות זכאיות. לאחר הפרסום לא ניתן לשנות שאלה, אפשרויות, זכאות וכללי רוב. לפרסם?` });
  if (!ok) return false;
  try { const r = await A('admin_poll_publish', { p_id: p.id }); toast('ההצבעה פורסמה'); st.id = r.id; go('detail'); return true; }
  catch (e) { X.err(e); return false; }
}

async function previewPoll() {
  const p = st.poll; if (!p) return;
  openModal(html`<div class="modal-head"><h2>תצוגה מקדימה – כך יראו הדיירים</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body">${pollDetail({ ...p, phase: p.phase === 'draft' ? 'active' : p.phase, apartment: '—', my: { voted: false, option_ids: null } }, 'preview')}</div>
    <div class="modal-foot"><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-lg', label: 'תצוגה מקדימה' });
}

// ------------------------------------------------------------------ פעולות
const sel = () => st.poll;
function waModal(text, title) {
  const m = openModal(html`<div class="modal-head"><h2>${title}</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><textarea id="wa-t" rows="7" dir="rtl" style="width:100%">${text}</textarea><p class="muted small">אפשר לערוך את הנוסח לפני השליחה. הקישור מוביל ישירות להצבעה (לאחר כניסה עם קוד אישי).</p></div>
    <div class="modal-foot"><a class="btn btn-wa" id="wa-go" href="${waLink(text)}" target="_blank" rel="noopener">פתיחה בוואטסאפ</a><button class="btn btn-outline" id="wa-copy">העתקת הטקסט</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-lg', label: title });
  const t = m.el.querySelector('#wa-t'); t.addEventListener('input', () => { m.el.querySelector('#wa-go').href = waLink(t.value); });
  m.el.querySelector('#wa-copy').addEventListener('click', async () => { await copyText(t.value); toast('הטקסט הועתק'); });
}
const reasonDialog = (o) => confirmDialog({ danger: true, input: { label: o.label, textarea: true, required: true }, ...o });

function csvRows(p) {
  const rows = [['נושא', p.title], ['סטטוס', badgeOf(p)[0]], ['נפתחה', fmtDT(p.opens_at)], ['מסתיימת / הסתיימה', fmtDT(p.closes_at)], ['הרוב הנדרש', p.rule_text],
    ['אחוז השתתפות מינימלי', p.min_pct + '%'], ['דירות זכאיות', p.eligible_n], ['דירות שהצביעו', p.voted_n], ['אחוז השתתפות', p.participation_pct + '%'], [], ];
  if (p.results_visible && p.options.length) { rows.push(['אפשרות', 'קולות (דירות)', 'אחוז מהמשתתפות']); p.options.forEach((o) => rows.push([o.label, o.count, o.pct + '%'])); rows.push([]); }
  rows.push(['דירה', 'הצביעה', p.apartments.some((a) => a.choice) ? 'הבחירה' : '']);
  p.apartments.forEach((a) => rows.push([a.number, a.voted ? 'כן' : 'לא', a.choice || '']));
  return rows;
}

function printReport(p) {
  const [lbl] = badgeOf(p);
  const m = openModal(html`<div class="modal-head"><h2>דוח הצבעה</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <div class="modal-body"><h1>${p.title}</h1><p>${p.description || ''}</p>
      <p><b>סטטוס:</b> ${lbl} · <b>מועד:</b> ${fmtDT(p.opens_at)} – ${fmtDT(p.closes_at)}${p.decided_at ? html` · <b>מועד ההחלטה:</b> ${fmtDT(p.decided_at)}` : ''}</p>
      <p><b>הרוב הנדרש:</b> ${p.rule_text}. <b>השתתפות מינימלית:</b> ${p.min_pct ? p.min_pct + '%' : 'לא נדרשה'}.</p>
      <p><b>דירות זכאיות:</b> ${p.eligible_n} · <b>הצביעו:</b> ${p.voted_n} (${p.participation_pct}%) · <b>לא הצביעו:</b> ${p.eligible_n - p.voted_n} · ${p.secret ? 'הצבעה חשאית' : 'הצבעה גלויה לוועד'}</p>
      ${p.results_visible ? html`<table style="width:100%;border-collapse:collapse"><thead><tr><th style="text-align:right">אפשרות</th><th>קולות</th><th>אחוז</th></tr></thead><tbody>${p.options.map((o) => html`<tr><td>${o.label}${o.is_winner ? ' ✓' : ''}</td><td>${o.count}</td><td>${o.pct}%</td></tr>`)}</tbody></table>` : html`<p>התפלגות הקולות טרם נחשפה.</p>`}
      <p class="small" style="margin-top:1rem">${LEGAL_NOTE}</p><p class="small muted">הופק ${fmtDT(new Date().toISOString())}</p></div>
    <div class="modal-foot no-print"><button class="btn btn-primary" id="rp-print">הדפסה / שמירה כ-PDF</button><button class="btn btn-ghost" data-close>סגירה</button></div>`, { cls: 'modal-lg', label: 'דוח הצבעה' });
  m.el.querySelector('#rp-print').addEventListener('click', () => { document.body.classList.add('printing'); const done = () => { document.body.classList.remove('printing'); window.removeEventListener('afterprint', done); }; window.addEventListener('afterprint', done); window.print(); });
}

function execModal(p) {
  const x = p.exec;
  const m = openModal(html`<div class="modal-head"><h2>עדכון ביצוע ההחלטה</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="ef"><div class="modal-body"><label class="field"><span>סטטוס ביצוע</span><select name="status">${Object.entries(EXEC).map(([k, l]) => html`<option value="${k}" ${x.status === k ? 'selected' : ''}>${l}</option>`)}</select></label>
      <label class="field"><span>עדכון לדיירים</span><textarea name="note" rows="3" maxlength="1000">${x.note || ''}</textarea></label>
      <label class="field"><span>תאריך ביצוע משוער</span><input type="date" name="est" value="${x.est_date || ''}"></label>
      <div id="ex-docs">${(x.docs || []).map((d) => html`<div class="opt-row" style="grid-template-columns:1fr 2fr auto"><input data-f="title" value="${d.title}" placeholder="שם מסמך / תמונה"><input data-f="url" dir="ltr" value="${d.url}" placeholder="https://…"><button type="button" class="btn btn-ghost btn-sm" data-act="a-rm-row">✕</button></div>`)}</div>
      <button type="button" class="btn btn-outline btn-sm" id="ex-add">+ מסמך / תמונה (קישור)</button></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">שמירה</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-lg', label: 'ביצוע ההחלטה' });
  m.el.querySelector('#ex-add').addEventListener('click', () => m.el.querySelector('#ex-docs').insertAdjacentHTML('beforeend', '<div class="opt-row" style="grid-template-columns:1fr 2fr auto"><input data-f="title" placeholder="שם מסמך / תמונה"><input data-f="url" dir="ltr" placeholder="https://…"><button type="button" class="btn btn-ghost btn-sm" data-act="a-rm-row">✕</button></div>'));
  m.el.querySelector('#ef').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    const docs = [...m.el.querySelectorAll('#ex-docs .opt-row')].map((r) => ({ title: r.querySelector('[data-f=title]').value.trim(), url: r.querySelector('[data-f=url]').value.trim() })).filter((d) => d.url);
    try { await A('admin_poll_set_exec', { p_id: p.id, p_status: f.status.value, p_note: f.note.value, p_est_date: f.est.value || null, p_docs: docs }); m.close(); toast('עודכן'); rerender(); }
    catch (ex) { toast(ex.message, 'err', 6000); }
  });
}

function extendModal(p) {
  const m = openModal(html`<div class="modal-head"><h2>הארכת ההצבעה</h2><button class="x" data-close aria-label="סגירה">×</button></div>
    <form id="xf"><div class="modal-body"><p>מועד הסיום הנוכחי: <b>${fmtDT(p.closes_at)}</b>. ניתן להאריך עד 30 יום בכל פעם; ההארכה מתועדת ומוצגת לדיירים.</p>
      <label class="field"><span>מועד סיום חדש</span><input type="datetime-local" name="to" required value="${localInput(new Date(Date.parse(p.closes_at) + 48 * 3600e3).toISOString())}"></label>
      <label class="field"><span>סיבת ההארכה</span><textarea name="why" rows="2" required></textarea></label></div>
    <div class="modal-foot"><button class="btn btn-primary" type="submit">הארכה</button><button type="button" class="btn btn-ghost" data-close>ביטול</button></div></form>`, { cls: 'modal-sm', label: 'הארכה' });
  m.el.querySelector('#xf').addEventListener('submit', async (e) => {
    e.preventDefault(); const f = e.target.elements;
    try { await A('admin_poll_extend', { p_id: p.id, p_closes_at: f.to.value, p_reason: f.why.value }); m.close(); toast('ההצבעה הוארכה'); rerender(); } catch (ex) { toast(ex.message, 'err', 6000); }
  });
}

onActions(document, {
  'a-new': () => go('form', { poll: null }),
  'a-tab': (d) => { st.tab = d.tab; rerender(); },
  'a-open': (d) => go('detail', { id: d.id }),
  'a-back': () => go('list', { id: null }),
  'a-edit': () => go('form', { poll: sel() }),
  'a-preview': () => previewPoll(),
  'a-toggle': async (d, t) => {
    if (d.on === '1' && !(await confirmDialog({ title: 'הפעלת מודול ההצבעות', ok: 'הפעלה', body: 'הדיירים המאומתים יראו את "הצבעות" בתפריט. ודאו שאימתם את הדיירים במסך "דירות ודיירים".' }))) return;
    await busy(t, async () => { try { await A('admin_set_voting_enabled', { p_enabled: d.on === '1' }); toast(d.on === '1' ? 'המודול הופעל' : 'המודול כובה'); rerender(); } catch (e) { X.err(e); } });
  },
  'a-publish': () => publishFlow(sel()),
  'a-dup': async () => { try { const r = await A('admin_poll_duplicate', { p_id: sel().id }); toast('נוצרה טיוטה חדשה'); go('detail', { id: r.id }); } catch (e) { X.err(e); } },
  'a-deldraft': async () => {
    if (!(await confirmDialog({ title: 'מחיקת טיוטה', danger: true, ok: 'מחיקה', body: 'הטיוטה תימחק. (הצבעה שנפתחה אינה ניתנת למחיקה – אפשר רק לבטל אותה.)' }))) return;
    try { await A('admin_poll_delete_draft', { p_id: sel().id }); toast('נמחקה'); go('list', { id: null }); } catch (e) { X.err(e); }
  },
  'a-extend': () => extendModal(sel()),
  'a-close': async () => {
    const why = await reasonDialog({ title: 'סגירה מוקדמת', ok: 'סגירה', label: 'סיבת הסגירה המוקדמת (תתועד ותוצג)', body: 'ההצבעה תיסגר מיד והתוצאה תחושב לפי הקולות שהתקבלו. לא ניתן לבטל פעולה זו.' });
    if (!why) return;
    try { await A('admin_poll_close', { p_id: sel().id, p_reason: why }); toast('ההצבעה נסגרה'); rerender(); } catch (e) { X.err(e); }
  },
  'a-cancel': async () => {
    const why = await reasonDialog({ title: 'ביטול ההצבעה', ok: 'ביטול ההצבעה', label: 'הסבר לדיירים (יוצג להם)', body: 'ההצבעה תסומן כמבוטלת ותישמר בארכיון, כולל הקולות שהתקבלו. למילוי תיקון מהותי – בטלו ופתחו הצבעה חדשה (שכפול).' });
    if (!why) return;
    try { await A('admin_poll_cancel', { p_id: sel().id, p_reason: why }); toast('ההצבעה בוטלה'); rerender(); } catch (e) { X.err(e); }
  },
  'a-finalize': async () => {
    const note = await confirmDialog({ title: 'אישור סופי של הוועד', ok: 'אישור ופרסום התוצאה', body: `לפי הכללים שהוגדרו התוצאה היא: ${(OUT[sel().provisional_outcome] || [''])[0]}. לאחר האישור התוצאה סופית ומוצגת לדיירים.`, input: { label: 'הערה (לא חובה)' } });
    if (note === null) return;
    try { await A('admin_poll_finalize', { p_id: sel().id, p_note: note || null }); toast('התוצאה אושרה'); rerender(); } catch (e) { X.err(e); }
  },
  'a-exec': () => execModal(sel()),
  'a-wa': () => waModal(waNew(sel()), 'שיתוף הצבעה בוואטסאפ'),
  'a-remind': () => waModal(waRemind(sel()), 'תזכורת הצבעה בוואטסאפ'),
  'a-wa-res': () => waModal(waResult(sel()), 'שיתוף תוצאות בוואטסאפ'),
  'a-csv': () => downloadFile(`vote-${sel().no}.csv`, toCSV(csvRows(sel())), 'text/csv;charset=utf-8'),
  'a-print': () => printReport(sel()),
  'a-copy-pend': async () => { await copyText(sel().apartments.filter((a) => !a.voted).map((a) => a.number).join(', ')); toast('הועתק'); },
  'a-add-opt': () => $('#pf-opts').insertAdjacentHTML('beforeend', `<div class="opt-row"><label class="field"><input data-f="label" placeholder="שם האפשרות / הספק / המועד" maxlength="150"></label><label class="field"><input data-f="price" inputmode="decimal" placeholder="מחיר ₪ (אם רלוונטי)"></label><label class="field"><input data-f="url" dir="ltr" placeholder="קישור להצעה (https://…)"></label><button type="button" class="btn btn-ghost btn-sm" data-act="a-rm-row" aria-label="הסרה">✕</button><label class="field" style="grid-column:1/-1"><input data-f="details" placeholder="פירוט קצר (לא חובה)" maxlength="600"></label></div>`),
  'a-add-att': () => $('#pf-atts').insertAdjacentHTML('beforeend', `<div class="opt-row" style="grid-template-columns:1fr 2fr auto"><label class="field"><input data-f="title" placeholder="שם הקובץ / הצעת מחיר"></label><label class="field"><input data-f="url" dir="ltr" placeholder="קישור https://…"></label><button type="button" class="btn btn-ghost btn-sm" data-act="a-rm-row" aria-label="הסרה">✕</button></div>`),
  'a-rm-row': (d, t) => t.closest('.opt-row').remove(),
});

export { raw, voteLink, pollBadge };
