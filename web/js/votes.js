// מודול הצבעות דיירים (BETA): מסכי דיירים + רכיבי תצוגה משותפים (גם למסך הניהול).
import { html, raw, mount, $, toast, openModal, confirmDialog, busy, onActions, fmtDateTimeIL, money, copyText } from './common.js';

export const CAT = { general: 'כללי', maintenance: 'תחזוקה ותיקונים', finance: 'כספים והוצאות', vendor: 'ספקים', rules: 'תקנון ונהלים', meeting: 'אסיפה', other: 'אחר' };
export const TYPE = { yes_no: 'בעד / נגד / נמנע', single: 'בחירה יחידה', multi: 'בחירה מרובה', survey: 'סקר העדפות (לא מחייב)', vendor: 'בחירה בין ספקים / הצעות מחיר', date: 'בחירת מועד (לאסיפה)' };
export const EXEC = { todo: 'טרם בוצע', in_progress: 'בטיפול', waiting_vendor: 'ממתין לספק', done: 'בוצע', superseded: 'בוטל בהחלטה נוספת' };
export const OUT = {
  approved: ['ההצעה אושרה', 'ok'], rejected: ['ההצעה נדחתה', 'bad'], no_majority: ['לא הושג הרוב הנדרש', 'bad'],
  no_quorum: ['לא הושג אחוז ההשתתפות המינימלי', 'bad'], tie: ['תיקו', 'gray'], survey_done: ['סקר הסתיים', 'gray'],
  pending_final: ['ממתין לאימות סופי של הוועד', 'warn'], cancelled: ['ההצבעה בוטלה', 'gray'],
};
export const LEGAL_NOTE = 'המערכת מנהלת ומתעדת הצבעות בלבד. תוקפה המחייב של החלטה תלוי בדין, בתקנון הבית המשותף ובסוג ההחלטה. הצבעה דיגיטלית אינה בהכרח תקפה משפטית באופן אוטומטי.';
const PALETTE = ['#5b6a37', '#c26a14', '#3a6f8f', '#8a4b9a', '#a8893a', '#2f7f7b', '#b05a7a', '#6b6b6b'];
const ROLE_COLOR = { yes: '#3f7d3a', no: '#b93a2e', abstain: '#a3a297' };

// ------------------------------------------------------------------ עזרים משותפים
export const fmtDT = (iso) => fmtDateTimeIL(iso);
export const voteLink = (id) => new URL(`./#/vote/${id}`, location.href).href;

export function badgeOf(p) {
  if (p.phase === 'draft') return ['טיוטה', 'gray'];
  if (p.phase === 'scheduled') return ['מתוזמנת', 'warn'];
  if (p.phase === 'active') return ['פתוחה להצבעה', 'warn'];
  if (p.outcome && OUT[p.outcome]) return OUT[p.outcome];
  return ['הסתיימה', 'gray'];
}
export const pollBadge = (p) => { const [l, c] = badgeOf(p); return html`<span class="vbadge ${c}">${l}</span>`; };

export function remainingText(p) {
  if (p.phase !== 'active') return '';
  const skew = Date.parse(p.server_now) - (p.__t0 || Date.now());
  const ms = Date.parse(p.closes_at) - (Date.now() + skew);
  if (ms <= 0) return 'ההצבעה מסתיימת כעת';
  const m = Math.floor(ms / 60000), d = Math.floor(m / 1440), h = Math.floor((m % 1440) / 60), mm = m % 60;
  if (d >= 1) return `נותרו ${d} ${d === 1 ? 'יום' : 'ימים'}${h ? ` ו-${h} שעות` : ''}`;
  if (h >= 1) return `נותרו ${h} שעות${mm ? ` ו-${mm} דקות` : ''}`;
  return `נותרו ${mm} דקות`;
}
export const stamp = (p) => { p.__t0 = Date.now(); return p; };

export function progress(p) {
  const pct = Math.min(100, Math.max(0, Number(p.participation_pct) || 0));
  return html`<div class="pbar-wrap"><div class="pbar" role="progressbar" aria-valuemin="0" aria-valuemax="100" aria-valuenow="${pct}" aria-label="אחוז השתתפות">
    <i style="width:${pct}%"></i>${p.min_pct > 0 ? html`<b class="pmin" style="inset-inline-start:${p.min_pct}%" title="אחוז השתתפות מינימלי נדרש: ${p.min_pct}%"></b>` : ''}</div>
    <div class="small muted">${p.voted_n} מתוך ${p.eligible_n} דירות השתתפו (${pct}%)${p.min_pct > 0 ? ` · נדרש מינימום ${p.min_pct}%` : ''}</div></div>`;
}

const optColor = (o, i) => ROLE_COLOR[o.role] || PALETTE[i % PALETTE.length];

export function donut(p) {
  const total = p.options.reduce((s, o) => s + (o.count || 0), 0);
  if (!total) return html`<div class="donut empty" aria-hidden="true"><span>אין<br>קולות</span></div>`;
  let acc = 0; const stops = p.options.map((o, i) => { const a = acc; acc += (o.count || 0) * 100 / total; return `${optColor(o, i)} ${a.toFixed(2)}% ${acc.toFixed(2)}%`; });
  return html`<div class="donut" style="background:conic-gradient(${raw(stops.join(','))})" role="img" aria-label="תרשים עוגה של התפלגות הקולות"><span>${p.voted_n}<small>דירות</small></span></div>`;
}

export function bars(p) {
  const max = Math.max(1, ...p.options.map((o) => o.count || 0));
  return html`<div class="vbars">${p.options.map((o, i) => html`<div class="vbar ${o.is_winner ? 'win' : ''}">
    <div class="vbar-top"><span class="lbl"><i style="background:${optColor(o, i)}"></i>${o.label}${o.is_winner ? html` <b class="wintag">✓ ${p.outcome === 'rejected' ? 'הכריעה' : 'נבחרה'}</b>` : ''}</span>
      <span class="val"><b>${o.count}</b> דירות · ${o.pct}%</span></div>
    <div class="vbar-track"><i style="width:${(o.count || 0) * 100 / max}%;background:${optColor(o, i)}"></i></div></div>`)}</div>`;
}

export function resultsBlock(p) {
  const notVoted = p.eligible_n - p.voted_n;
  const [lbl, cls] = badgeOf(p);
  return html`<section class="card vres" aria-label="תוצאות">
    <h2>תוצאות ההצבעה</h2>
    ${p.phase === 'closed' || p.phase === 'ended' ? html`<div class="vresult ${cls}"><b>${lbl}</b>${p.winner_label && p.is_decision && ['approved', 'rejected'].includes(p.outcome) && p.type !== 'yes_no' ? html`<span>נבחרה האפשרות: <b>${p.winner_label}</b></span>` : ''}
      ${p.outcome === 'pending_final' ? html`<span>התוצאה תתפרסם סופית לאחר אישור הוועד.</span>` : ''}</div>` : html`<div class="notice warn">תוצאות ביניים – ההצבעה עדיין פתוחה.</div>`}
    <div class="vres-grid">${donut(p)}${bars(p)}</div>
    <div class="vstats">
      <div><b>${p.eligible_n}</b><span>דירות זכאיות</span></div><div><b>${p.voted_n}</b><span>דירות שהצביעו</span></div>
      <div><b>${notVoted}</b><span>דירות שלא הצביעו</span></div><div><b>${p.participation_pct}%</b><span>אחוז השתתפות</span></div></div>
    <dl class="kv" style="margin-top:.8rem">
      <dt>הרוב הנדרש</dt><dd>${p.rule_text}</dd>
      ${p.is_decision && p.basis_n != null ? html`<dt>בסיס החישוב בפועל</dt><dd>${p.basis_n} קולות</dd>` : ''}
      <dt>השתתפות מינימלית</dt><dd>${p.min_pct > 0 ? html`${p.min_pct}% · ${p.quorum_met === true ? '✔ הושגה' : p.quorum_met === false ? '✘ לא הושגה' : 'ייבדק בסיום'}` : 'לא נדרשה'}</dd>
      ${p.is_decision && p.majority_met != null ? html`<dt>הרוב הנדרש הושג?</dt><dd>${p.majority_met ? '✔ כן' : '✘ לא'}</dd>` : ''}
      ${p.decided_at ? html`<dt>מועד ההחלטה</dt><dd>${fmtDT(p.decided_at)}</dd>` : ''}
    </dl></section>`;
}

function metaBlock(p) {
  return html`<dl class="kv">
    <dt>קטגוריה</dt><dd>${CAT[p.category] || p.category}</dd>
    <dt>סוג הצבעה</dt><dd>${TYPE[p.type]}</dd>
    <dt>נפתחה</dt><dd>${fmtDT(p.opens_at)}</dd>
    <dt>מסתיימת</dt><dd>${fmtDT(p.closes_at)}${p.extended_count ? html` <span class="muted small">(הוארכה ${p.extended_count > 1 ? p.extended_count + ' פעמים' : 'פעם אחת'}; מועד מקורי ${fmtDT(p.original_closes_at)})</span>` : ''}</dd>
    <dt>הרוב הנדרש</dt><dd>${p.rule_text}</dd>
    <dt>השתתפות מינימלית</dt><dd>${p.min_pct > 0 ? p.min_pct + '%' : 'לא נדרשה'}</dd>
    <dt>פרטיות</dt><dd>${p.secret ? '🔒 חשאית – איש אינו יכול לדעת מה בחרה כל דירה' : 'גלויה לוועד (ללא פרסום שמות או דירות בתוצאות)'}</dd>
    <dt>שינוי הצבעה</dt><dd>${p.allow_change ? 'מותר עד לסגירת ההצבעה' : 'לא ניתן לשנות לאחר השליחה'}</dd>
    <dt>חשיפת תוצאות</dt><dd>${p.results_reveal === 'live' ? 'ההתפלגות מוצגת בזמן אמת' : 'ההתפלגות תוצג בתום ההצבעה (אחוז ההשתתפות מוצג כל העת)'}</dd>
    ${p.total_expense != null ? html`<dt>סך ההוצאה</dt><dd>${money(p.total_expense)}</dd>` : ''}
    ${p.cost_per_apt != null ? html`<dt>עלות משוערת לדירה</dt><dd>${money(p.cost_per_apt)}</dd>` : ''}
    ${p.require_final ? html`<dt>אימות סופי</dt><dd>התוצאה תאושר סופית על ידי הוועד</dd>` : ''}
  </dl>`;
}

function execBlock(p) {
  const x = p.exec || {};
  if (p.outcome !== 'approved' || !p.is_decision) return '';
  return html`<section class="card" aria-label="ביצוע ההחלטה"><h2>ביצוע ההחלטה</h2>
    <p><span class="vbadge ${x.status === 'done' ? 'ok' : x.status === 'superseded' ? 'gray' : 'warn'}">${EXEC[x.status] || x.status}</span>
      ${x.est_date ? html` · צפי ביצוע: <b>${x.est_date.split('-').reverse().join('/')}</b>` : ''}</p>
    ${x.note ? html`<p>${x.note}</p>` : ''}
    ${(x.docs || []).length ? html`<ul class="links">${x.docs.map((d) => html`<li><a href="${d.url}" target="_blank" rel="noopener noreferrer">${d.title}</a></li>`)}</ul>` : ''}
    ${(x.updates || []).length ? html`<details><summary>היסטוריית עדכונים</summary><ul class="timeline">${x.updates.map((u) => html`<li><b>${EXEC[u.status] || u.status}</b> · <span class="muted small">${fmtDT(u.at)}</span>${u.note ? html`<br>${u.note}` : ''}</li>`)}</ul></details>` : ''}
  </section>`;
}

// מסך הצבעה מלא (דייר / תצוגה מקדימה / מנהל). mode: 'resident' | 'preview' | 'admin'
export function pollDetail(p, mode = 'resident') {
  const canVote = mode === 'resident' && p.phase === 'active' && (!p.my.voted || p.allow_change);
  const myIds = p.my && p.my.option_ids || [];
  const multi = p.type === 'multi';
  const myLabels = p.options.filter((o) => myIds.includes(o.id)).map((o) => o.label);
  return html`
    <div class="vhead"><div><h1>${p.title}</h1><div class="vhead-meta">${pollBadge(p)}
      ${p.phase === 'active' ? html`<span class="v-remaining" data-vrem>${remainingText(p)}</span>` : ''}
      ${p.secret ? html`<span class="vbadge gray">🔒 חשאית</span>` : ''}</div></div></div>
    ${p.phase === 'cancelled' ? html`<div class="notice bad"><b>ההצבעה בוטלה.</b> ${p.cancel_reason || ''}</div>` : ''}
    ${p.closed_how === 'early' && p.close_reason ? html`<div class="notice warn"><b>ההצבעה נסגרה מוקדם:</b> ${p.close_reason}</div>` : ''}
    ${mode === 'resident' && p.my.voted ? html`<div class="notice ok-n">✔ <b>דירה ${p.apartment} כבר השתתפה בהצבעה.</b>
      ${myLabels.length ? html` הבחירה שנקלטה: <b>${myLabels.join(', ')}</b>.` : p.secret ? ' הבחירה חשאית ואינה מוצגת.' : ''}
      ${p.allow_change && p.phase === 'active' ? ' אפשר לשנות את הבחירה עד לסגירת ההצבעה.' : ''}</div>` : ''}
    ${mode === 'resident' && p.phase === 'active' && !p.my.voted ? html`<div class="notice warn">טרם הצבעתם. לכל דירה קול אחד בלבד – בחירתכם תירשם עבור דירה ${p.apartment}.</div>` : ''}
    <section class="card"><h2>על מה מצביעים?</h2>
      ${p.description ? html`<p class="lead">${p.description}</p>` : ''}
      ${p.background ? html`<div class="vbg">${p.background}</div>` : ''}
      ${(p.attachments || []).length ? html`<h3>קבצים וקישורים</h3><ul class="links">${p.attachments.map((a) => html`<li><a href="${a.url}" target="_blank" rel="noopener noreferrer">${a.title}</a></li>`)}</ul>` : ''}
    </section>
    <section class="card">${metaBlock(p)}</section>
    ${canVote ? html`<section class="card" aria-label="הצבעה"><h2>${p.my.voted ? 'שינוי ההצבעה' : 'ההצבעה שלכם'}</h2>
      <form id="vote-form" data-id="${p.id}" novalidate><fieldset class="vopts"><legend class="sr-only">אפשרויות</legend>
        <p class="muted small">${multi ? 'ניתן לבחור כמה אפשרויות.' : 'יש לבחור אפשרות אחת.'}</p>
        ${p.options.map((o) => html`<label class="check vopt"><input type="${multi ? 'checkbox' : 'radio'}" name="opt" value="${o.id}" data-role="${o.role}" ${myIds.includes(o.id) ? 'checked' : ''}>
          <span class="grow"><b>${o.label}</b>${o.price != null ? html` <span class="vprice">${money(o.price)}</span>` : ''}
            ${o.details ? html`<span class="hint">${o.details}</span>` : ''}
            ${o.url ? html`<a class="small" href="${o.url}" target="_blank" rel="noopener noreferrer">לצפייה בהצעה ↗</a>` : ''}</span></label>`)}
      </fieldset>
      <div class="form-error hidden" id="vote-err" role="alert"></div>
      <button class="btn btn-primary btn-lg" type="submit">${p.my.voted ? 'עדכון ההצבעה' : 'שליחת ההצבעה'}</button></form></section>` : ''}
    ${mode === 'preview' ? html`<section class="card" aria-label="תצוגה מקדימה של האפשרויות"><h2>האפשרויות שיוצגו לדיירים</h2><div class="vopts">
      ${p.options.map((o) => html`<div class="check vopt"><span class="grow"><b>${o.label}</b>${o.price != null ? html` <span class="vprice">${money(o.price)}</span>` : ''}${o.details ? html`<span class="hint">${o.details}</span>` : ''}</span></div>`)}</div></section>` : ''}
    ${p.results_visible && p.phase !== 'cancelled' ? resultsBlock(p) : (p.phase === 'active' || mode === 'preview') && p.phase !== 'cancelled' ? html`<section class="card"><h2>השתתפות</h2>${progress(p)}
      ${mode === 'preview' ? '' : html`<p class="muted small" style="margin-top:.6rem">${p.min_pct > 0 ? 'ההתפלגות המלאה של הקולות תוצג בתום ההצבעה.' : 'התפלגות הקולות תוצג בתום ההצבעה.'}</p>`}</section>` : ''}
    ${p.phase === 'cancelled' || (p.phase === 'ended' && !p.results_visible) ? html`<section class="card"><h2>השתתפות</h2>${progress(p)}</section>` : ''}
    ${execBlock(p)}
    <p class="muted small vlegal">${LEGAL_NOTE}</p>`;
}

// ------------------------------------------------------------------ כרטיס הצבעה ברשימות
export function pollCard(p, { admin = false, action = 'v-open' } = {}) {
  const [, cls] = badgeOf(p);
  return html`<article class="card vcard ${cls}" data-act="${action}" data-id="${p.id}" tabindex="0" role="link" aria-label="${p.title}">
    <div class="top"><h3>${p.title}</h3>${pollBadge(p)}</div>
    ${p.description ? html`<p class="vdesc">${p.description}</p>` : ''}
    <div class="vmeta"><span>נפתחה ${fmtDT(p.opens_at).slice(0, 10)}</span><span>מסתיימת ${fmtDT(p.closes_at)}</span>
      ${p.phase === 'active' ? html`<b class="v-remaining" data-vrem>${remainingText(p)}</b>` : ''}</div>
    ${progress(p)}
    <div class="vfoot">
      ${!admin && p.phase === 'active' ? (p.my.voted ? html`<span class="vchip ok">✔ דירתכם הצביעה</span>` : html`<span class="vchip warn">● טרם הצבעתם</span>`) : ''}
      ${!admin && p.phase !== 'active' && p.my.voted ? html`<span class="vchip ok">✔ דירתכם השתתפה</span>` : ''}
      ${p.outcome === 'approved' && p.exec && p.is_decision ? html`<span class="vchip gray">ביצוע: ${EXEC[p.exec.status]}</span>` : ''}
      <span class="grow"></span><button class="btn btn-outline btn-sm" type="button" tabindex="-1">${admin ? 'ניהול' : 'פרטים'}</button></div>
  </article>`;
}

export function waNew(p) {
  return `דיירים יקרים, נפתחה הצבעה חדשה בנושא ${p.title}. ניתן להצביע עד לתאריך ${fmtDT(p.closes_at)}. הכניסה להצבעה באמצעות הקישור הבא: ${voteLink(p.id)} . לכל דירה קול אחד בלבד.`;
}
export function waRemind(p) {
  return `תזכורת: ההצבעה בנושא ${p.title} עדיין פתוחה עד ${fmtDT(p.closes_at)}. עד כה השתתפו ${p.voted_n} מתוך ${p.eligible_n} דירות. הכניסה להצבעה: ${voteLink(p.id)} . לכל דירה קול אחד בלבד.`;
}
export function waResult(p) {
  const [l] = badgeOf(p);
  return `דיירים יקרים, ההצבעה בנושא ${p.title} הסתיימה. תוצאה: ${l}${p.winner_label && p.type !== 'yes_no' && p.outcome === 'approved' ? ` (נבחרה האפשרות: ${p.winner_label})` : ''}. השתתפו ${p.voted_n} מתוך ${p.eligible_n} דירות (${p.participation_pct}%). פרטים מלאים באתר: ${voteLink(p.id)}`;
}
export const waLink = (text) => `https://wa.me/?text=${encodeURIComponent(text)}`;

// ------------------------------------------------------------------ בקר דיירים
let C = null;            // הקשר מהאפליקציה הראשית
let timer = null;
const ui = { tab: 'open', q: '', year: '', month: '', cat: '', out: '' };
let cache = null, current = null;

export function initVotes(ctx) { C = ctx; }
export function stopTimers() { if (timer) { clearInterval(timer); timer = null; } }

function tick(list) {
  stopTimers();
  timer = setInterval(() => {
    document.querySelectorAll('[data-vrem]').forEach((el, i) => { const p = list[i]; if (p) el.textContent = remainingText(p); });
    if (current && current.phase === 'active' && Date.parse(current.closes_at) - (Date.now() + (Date.parse(current.server_now) - current.__t0)) < -1500 && C.S.view === 'vote') { stopTimers(); showVote(current.id); }
  }, 20000);
}

function needLogin(title) {
  mount(C.view, html`<div class="card center" style="max-width:480px;margin:2rem auto"><h1>${title}</h1>
    <p>כדי לצפות בהצבעות ולהשתתף בהן יש להזדהות עם מספר דירה וקוד אישי.</p><button class="btn btn-primary" data-act="v-login">כניסת דיירים</button></div>`);
}

export async function refreshPending() {
  const S = C.S;
  if (!S.cfg || !S.cfg.voting_enabled || !S.token) { S.votePending = 0; return; }
  try { S.votePending = Number(await C.authed('vote_pending_count')) || 0; } catch { S.votePending = 0; }
}

const matchFilters = (p) => {
  if (ui.q && !(`${p.title} ${p.description}`.toLowerCase().includes(ui.q.toLowerCase()))) return false;
  const d = p.decided_at || p.closes_at;
  const jer = (iso, o) => new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Jerusalem', ...o }).format(new Date(iso));
  if (ui.year && jer(d, { year: 'numeric' }) !== ui.year) return false;
  if (ui.month && String(Number(jer(d, { month: '2-digit' }))) !== ui.month) return false;
  if (ui.cat && p.category !== ui.cat) return false;
  if (ui.out === 'approved' && p.outcome !== 'approved') return false;
  if (ui.out === 'rejected' && p.outcome !== 'rejected') return false;
  if (ui.out === 'other' && !['no_majority', 'no_quorum', 'tie', 'survey_done', 'cancelled'].includes(p.outcome)) return false;
  return true;
};

export async function showVotesHome() {
  const S = C.S, view = C.view; stopTimers(); current = null;
  document.title = 'הצבעות | נמל 12';
  if (!S.cfg.voting_enabled) return mount(view, html`<div class="card center" style="max-width:520px;margin:2rem auto"><h1>הצבעות</h1><p>מודול ההצבעות אינו פעיל כרגע.</p></div>`);
  if (!S.me) return needLogin('הצבעות');
  mount(view, html`<div class="loading-screen"><div><div class="spinner"></div>טוען הצבעות…</div></div>`);
  let ov;
  try { ov = await C.authed('vote_overview'); } catch (e) { return C.fail(e); }
  if (!ov.enabled) return mount(view, html`<div class="card center" style="max-width:520px;margin:2rem auto"><h1>הצבעות</h1><p>מודול ההצבעות אינו פעיל כרגע.</p></div>`);
  if (ov.verified === false) {
    return mount(view, html`<div class="card" style="max-width:560px;margin:2rem auto"><h1>הצבעות <span class="beta">BETA</span></h1>
      <div class="notice warn"><b>החשבון שלכם טרם אומת.</b> כדי להבטיח קול אחד לכל דירה, ועד הבית מאמת את השיוך של כל דייר לדירתו לפני שניתן להשתתף בהצבעות.</div>
      <p>פנו לוועד הבית וביקשו לאמת את החשבון שלכם (דירה ${S.me.apartment}). לאחר האימות רעננו את הדף.</p></div>`);
  }
  for (const k of ['open', 'mine', 'history', 'decisions']) ov[k].forEach(stamp);
  cache = ov; S.votePending = ov.pending; C.renderChrome();
  draw();
}

function draw() {
  const S = C.S, view = C.view, ov = cache; if (!ov) return;
  const tabs = [['open', 'הצבעות פתוחות', ov.open.length, ov.pending], ['mine', 'ההצבעות שלי', ov.mine.length], ['history', 'היסטוריה', ov.history.length], ['decisions', 'החלטות הבניין', ov.decisions.length]];
  const list = ov[ui.tab];
  const years = [...new Set(ov.history.map((p) => new Intl.DateTimeFormat('en-GB', { timeZone: 'Asia/Jerusalem', year: 'numeric' }).format(new Date(p.decided_at || p.closes_at))))].sort().reverse();
  const shown = ui.tab === 'history' ? list.filter(matchFilters) : list;
  mount(view, html`
    <div class="page-head"><h1>הצבעות <span class="beta" title="המודול בגרסת בדיקה">BETA</span></h1></div>
    ${ov.pending ? html`<div class="notice warn"><b>${ov.pending === 1 ? 'יש הצבעה אחת שממתינה לדירה שלכם' : `יש ${ov.pending} הצבעות שממתינות לדירה שלכם`}.</b></div>` : ''}
    <div class="vtabs" role="tablist">${tabs.map(([k, l, n, hot]) => html`<button role="tab" aria-selected="${ui.tab === k}" data-act="v-tab" data-tab="${k}" class="${ui.tab === k ? 'on' : ''}">${l} <span class="n ${hot ? 'hot' : ''}">${hot || n}</span></button>`)}</div>
    ${ui.tab === 'history' ? html`<div class="vfilters card"><label class="field"><span class="sr-only">חיפוש</span><input type="search" id="vf-q" placeholder="חיפוש לפי נושא…" value="${ui.q}"></label>
      <label class="field"><span class="sr-only">שנה</span><select id="vf-year"><option value="">כל השנים</option>${years.map((y) => html`<option ${ui.year === y ? 'selected' : ''}>${y}</option>`)}</select></label>
      <label class="field"><span class="sr-only">חודש</span><select id="vf-month"><option value="">כל החודשים</option>${['ינואר', 'פברואר', 'מרץ', 'אפריל', 'מאי', 'יוני', 'יולי', 'אוגוסט', 'ספטמבר', 'אוקטובר', 'נובמבר', 'דצמבר'].map((n, i) => html`<option value="${i + 1}" ${ui.month === String(i + 1) ? 'selected' : ''}>${n}</option>`)}</select></label>
      <label class="field"><span class="sr-only">נושא</span><select id="vf-cat"><option value="">כל הנושאים</option>${Object.entries(CAT).map(([k, l]) => html`<option value="${k}" ${ui.cat === k ? 'selected' : ''}>${l}</option>`)}</select></label>
      <label class="field"><span class="sr-only">תוצאה</span><select id="vf-out"><option value="">כל התוצאות</option><option value="approved" ${ui.out === 'approved' ? 'selected' : ''}>אושרו</option><option value="rejected" ${ui.out === 'rejected' ? 'selected' : ''}>נדחו</option><option value="other" ${ui.out === 'other' ? 'selected' : ''}>ללא החלטה / בוטלו</option></select></label></div>` : ''}
    <div class="blist" id="vlist">${shown.length ? shown.map((p) => pollCard(p)) : html`<div class="card empty">${{ open: 'אין כרגע הצבעות פתוחות.', mine: 'דירתכם טרם השתתפה בהצבעות.', history: 'לא נמצאו הצבעות שהסתיימו.', decisions: 'עדיין אין החלטות מאושרות.' }[ui.tab]}</div>`}</div>
    <p class="muted small vlegal">${LEGAL_NOTE}</p>`);
  for (const [id, key] of [['vf-q', 'q'], ['vf-year', 'year'], ['vf-month', 'month'], ['vf-cat', 'cat'], ['vf-out', 'out']]) {
    const el = $('#' + id); if (!el) continue;
    el.addEventListener(key === 'q' ? 'input' : 'change', () => {
      ui[key] = el.value;
      const box = $('#vlist'); const arr = cache.history.filter(matchFilters);
      mount(box, arr.length ? html`${arr.map((p) => pollCard(p))}` : html`<div class="card empty">לא נמצאו הצבעות לפי הסינון.</div>`);
    });
  }
  tick(shown);
}

export async function showVote(id) {
  const S = C.S, view = C.view; stopTimers();
  if (!S.cfg.voting_enabled) return mount(view, html`<div class="card center" style="max-width:520px;margin:2rem auto"><h1>הצבעות</h1><p>מודול ההצבעות אינו פעיל כרגע.</p></div>`);
  if (!S.me) { S.afterLogin = () => C.route(); return needLogin('כניסה להצבעה'); }
  mount(view, html`<div class="loading-screen"><div><div class="spinner"></div>טוען…</div></div>`);
  let p;
  try { p = stamp(await C.authed('vote_get', { p_id: id })); }
  catch (e) {
    if (e.sessionExpired) return C.fail(e);
    return mount(view, html`<div class="card center" style="max-width:520px;margin:2rem auto"><h1>ההצבעה לא זמינה</h1><p>${e.message}</p><a class="btn btn-primary" href="#/votes">לכל ההצבעות</a></div>`);
  }
  current = p; document.title = `${p.title} | נמל 12`;
  mount(view, html`<p><a href="#/votes" class="btn btn-ghost btn-sm">← כל ההצבעות</a></p>${pollDetail(p, 'resident')}`);
  const form = $('#vote-form');
  if (form) form.addEventListener('submit', (e) => { e.preventDefault(); submitVote(p, form); });
  if (p.phase === 'active') tick([p]);
}

async function submitVote(p, form) {
  const err = $('#vote-err'); err.classList.add('hidden');
  const ids = [...form.querySelectorAll('input[name=opt]:checked')].map((i) => i.value);
  if (!ids.length) { err.textContent = 'יש לבחור אפשרות לפני השליחה'; err.classList.remove('hidden'); return; }
  if (p.type === 'multi' && ids.length > 1 && form.querySelector('input[data-role=abstain]:checked')) { err.textContent = 'לא ניתן לשלב "נמנע" עם אפשרויות אחרות'; err.classList.remove('hidden'); return; }
  const chosen = p.options.filter((o) => ids.includes(o.id)).map((o) => o.label).join(', ');
  const ok = await confirmDialog({ title: 'אישור שליחת הצבעה',
    body: `הצבעתך תירשם עבור דירה מספר ${p.apartment}. האם אתה בטוח שברצונך לשלוח את הצבעתך?${p.secret ? '' : ` (הבחירה: ${chosen})`}`,
    ok: p.my.voted ? 'כן, עדכן את ההצבעה' : 'כן, שלח הצבעה', cancel: 'חזרה' });
  if (!ok) return;
  await busy(form.querySelector('[type=submit]'), async () => {
    try {
      const r = await C.authed('vote_cast', { p_poll: p.id, p_options: ids });
      const m = openModal(html`<div class="modal-head"><h2>✔ ההצבעה נקלטה</h2></div>
        <div class="modal-body" style="text-align:center"><p class="lead"><b>הצבעתך נקלטה בהצלחה עבור דירה ${r.apartment}.</b></p>
          <p class="muted">${r.changed ? 'הבחירה הקודמת הוחלפה – לא נוסף קול נוסף.' : 'תודה על ההשתתפות! לכל דירה קול אחד, ובני הבית האחרים רואים שהדירה כבר הצביעה.'}</p></div>
        <div class="modal-foot"><button class="btn btn-primary" data-close>סגירה</button></div>`, { cls: 'modal-sm', label: 'ההצבעה נקלטה' });
      void m;
      await refreshPending(); C.renderChrome(); showVote(p.id);
    } catch (e) {
      if (e.sessionExpired) return C.fail(e);
      err.textContent = e.message; err.classList.remove('hidden');
      if (/כבר השתתפה|הסתיימה|בוטלה/.test(e.message)) setTimeout(() => showVote(p.id), 1500);
    }
  });
}

const activate = (fn) => (d, t, e) => fn(d, t, e);
onActions(document, {
  'v-login': () => { C.S.afterLogin = () => C.route(); C.openLogin(); },
  'v-tab': activate((d) => { ui.tab = d.tab; draw(); }),
  'v-open': activate((d) => { location.hash = '#/vote/' + d.id; }),
});
document.addEventListener('keydown', (e) => {
  if (e.key !== 'Enter') return; const t = e.target.closest && e.target.closest('.vcard'); if (t) t.click();
});

export { copyText, toast };
