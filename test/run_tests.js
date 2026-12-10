// בדיקות אוטומטיות לשכבת השרת (מסד הנתונים).  הרצה:  node test/run_tests.js
// דורש Postgres מקומי. יוצר מסד בדיקות נקי (n12) בכל הרצה.
const { rpc, runSql } = require('./pg-rpc');
const { execSync } = require('node:child_process');
const path = require('node:path');
const assert = require('node:assert/strict');

const ROOT = path.join(__dirname, '..');
const ADMIN = '11111111-1111-1111-1111-111111111111';   // owner
const ADMIN2 = '22222222-2222-2222-2222-222222222222';  // מנהל רגיל
const OUTSIDER = '33333333-3333-3333-3333-333333333333'; // משתמש מאומת שאינו מנהל

let RV = 1;
const A = (fn, args) => rpc(fn, args, { role: 'authenticated', sub: ADMIN });
const A2 = (fn, args) => rpc(fn, args, { role: 'authenticated', sub: ADMIN2 });
const R = (fn, args) => rpc(fn, args, { role: 'anon' });

const addDays = (s, n) => { const d = new Date(s + 'T12:00:00Z'); d.setUTCDate(d.getUTCDate() + n); return d.toISOString().slice(0, 10); };
const dow = (s) => new Date(s + 'T12:00:00Z').getUTCDay();

let passed = 0, failed = 0; const failures = [];
async function test(name, fn) {
  try { await fn(); passed++; console.log('  ✔', name); }
  catch (e) { failed++; failures.push([name, e]); console.log('  ✘', name, '\n     ', (e.message || e).toString().split('\n')[0]); }
}
async function rejects(p, re, msg) {
  try { await p; } catch (e) { assert.match(e.message, re, msg || `שגיאה לא צפויה: ${e.message}`); return e; }
  assert.fail(`היה צפוי להיכשל (${re}) אך הצליח`);
}

(async () => {
  console.log('מכין מסד נתונים נקי…');
  const sh = (c) => execSync(c, { stdio: 'pipe' }).toString();
  sh(`runuser -u postgres -- psql -q -c "drop database if exists n12" -c "create database n12" 2>&1 || true`);
  for (const f of ['test/stub_supabase.sql', 'supabase/schema.sql']) {
    const r = await runSql(require('node:fs').readFileSync(path.join(ROOT, f), 'utf8'));
    if (r.code !== 0) { console.error(r.err); process.exit(1); }
  }
  await runSql(`
    insert into auth.users(id,email) values ('${ADMIN}','owner@test.il'),('${ADMIN2}','admin2@test.il'),('${OUTSIDER}','user@test.il');
    insert into admins(user_id,name,role) values ('${ADMIN}','מנהל ראשי','owner'),('${ADMIN2}','מנהל משנה','admin');`);

  const cfg = await R('get_public_config');
  const F = cfg.facilities[0].id;
  const today = cfg.today;
  const d = (n) => addDays(today, n);
  // תאריך בימי חול (ללא קשר לחסימות חוזרות שנבדוק בנפרד)
  const D1 = d(10), D2 = d(11), D3 = d(12);

  // הגדרות בדיקה: ללא אישור ועד (כדי שהזמנות יהיו מאושרות), מכסה 2 לחודש
  const setF = (p) => A('admin_update_facility', { p_id: F, p });
  await setF({ require_approval: false, max_bookings_per_apt_month: 3, buffer_min: 60, min_advance_hours: 24,
               max_advance_days: 90, cancel_deadline_hours: 48, max_guests: 40, max_duration_min: 480, booking_mode: 'both',
               open_min: 480, close_min: 1380, time_step_min: 30, allow_resident_edit: true });

  // דירות ודיירים
  const imp = await A('admin_import_residents', { p_rows: [
    { apt: '1', name: 'דייר אחד', phone: '050-1111111' },
    { apt: '2', name: 'דייר שתיים', phone: '0502222222' },
    { apt: '3', name: 'דייר שלוש', phone: '0503333333' },
    { apt: '4', name: 'דייר ארבע', phone: '0504444444' },
  ] });
  const code = Object.fromEntries(imp.map((x) => [x.apt, x.code]));
  const login = async (apt) => (await R('resident_login', { p_apartment: apt, p_code: code[apt] })).token;
  const book = (tok, o = {}) => R('resident_create_booking', {
    p_token: tok, p_facility: F, p_date: o.date ?? D1, p_start: o.s ?? 600, p_end: o.e ?? 840, p_event_type: o.type ?? 'יום הולדת',
    p_guests: o.guests ?? 15, p_notes: o.notes ?? null, p_full_name: o.name ?? null, p_phone: o.phone ?? null, p_rules_version: ('rv' in o) ? o.rv : RV });

  console.log('\nהרשאות וגישה');
  await test('אנונימי לא יכול לקרוא טבלאות ישירות', async () => {
    for (const t of ['bookings', 'residents', 'sessions', 'admins', 'activity_log', 'apartments'])
      await rejects(runSql(`set role anon; select count(*) from ${t};`).then((r) => { if (r.code) throw new Error(r.err); }), /permission denied/);
  });
  await test('אנונימי לא יכול לכתוב/למחוק ישירות', async () => {
    await rejects(runSql(`set role anon; delete from bookings;`).then((r) => { if (r.code) throw new Error(r.err); }), /permission denied/);
    await rejects(runSql(`set role authenticated; update facilities set max_guests=1000;`).then((r) => { if (r.code) throw new Error(r.err); }), /permission denied/);
  });
  await test('אנונימי לא יכול להפעיל פונקציות ניהול', async () => {
    await rejects(R('admin_dashboard'), /permission denied/);
    await rejects(R('admin_list_bookings'), /permission denied/);
    await rejects(R('admin_export_backup'), /permission denied/);
  });
  await test('משתמש מאומת שאינו מנהל נדחה', async () => {
    await rejects(rpc('admin_dashboard', {}, { role: 'authenticated', sub: OUTSIDER }), /אין הרשאת מנהל/);
    await rejects(rpc('admin_update_facility', { p_id: F, p: { max_guests: 999 } }, { role: 'authenticated', sub: OUTSIDER }), /אין הרשאת מנהל/);
  });
  await test('פונקציות פנימיות סגורות לדפדפן', async () => {
    await rejects(R('_session_resident', { p_token: 'x'.repeat(30) }), /permission denied/);
    await rejects(R('_gen_code'), /permission denied/);
  });
  await test('מנהל משנה לא יכול לבצע פעולות של מנהל ראשי (גיבוי/שחזור/הוספת מנהל)', async () => {
    await rejects(A2('admin_export_backup'), /מנהל ראשי/);
    await rejects(A2('admin_add_admin', { p_email: 'x@y.il', p_name: 'xx' }), /מנהל ראשי/);
    assert.ok((await A2('admin_dashboard')).upcoming === 0);
  });

  console.log('\nהתחברות דיירים');
  await test('קוד שגוי נדחה, קוד נכון מתקבל, ללא חשיפה אם הדירה קיימת', async () => {
    const bad = await R('resident_login', { p_apartment: '1', p_code: '000000' });
    const none = await R('resident_login', { p_apartment: '999', p_code: '000000' });
    assert.equal(bad.ok, false); assert.equal(none.ok, false);
    assert.equal(bad.message, none.message);
    const ok = await R('resident_login', { p_apartment: ' 1 ', p_code: code['1'] });
    assert.equal(ok.ok, true); assert.ok(ok.token.length >= 40); assert.equal(ok.resident.apartment, '1');
  });
  await test('הגבלת ניסיונות: אחרי 5 כשלונות הדירה ננעלת (גם לקוד נכון)', async () => {
    for (let i = 0; i < 5; i++) await R('resident_login', { p_apartment: '4', p_code: '999999' });
    const r = await R('resident_login', { p_apartment: '4', p_code: code['4'] });
    assert.equal(r.ok, false); assert.equal(r.error, 'locked'); assert.match(r.message, /דקות/);
    // איפוס קוד ע"י מנהל פותח את הנעילה
    code['4'] = (await A('admin_reset_code', { p_id: (await A('admin_list_apartments')).find((a) => a.number === '4').residents[0].id })).code;
    assert.equal((await R('resident_login', { p_apartment: '4', p_code: code['4'] })).ok, true);
  });
  await test('טוקן לא תקין / ללא טוקן נדחה', async () => {
    const e = await rejects(R('resident_my_bookings', { p_token: 'a'.repeat(48) }), /פג תוקף/);
    assert.equal(e.detail, 'session_expired');
    await rejects(book(null), /פג תוקף/);
  });
  await test('יציאה מבטלת את הטוקן', async () => {
    const t = await login('3'); await R('resident_logout', { p_token: t });
    await rejects(R('resident_me', { p_token: t }), /פג תוקף/);
  });

  const t1 = await login('1'), t2 = await login('2'), t3 = await login('3');

  console.log('\nהזמנות ומניעת כפילויות');
  let b1;
  await test('הזמנה תקינה נוצרת עם מספר ייחודי, גרסת תקנון וזמן אישור', async () => {
    const r = await book(t1, { date: D1, s: 600, e: 840 });
    assert.equal(r.ok, true); b1 = r.booking;
    assert.match(b1.booking_no, /^N12-\d{5}$/); assert.equal(b1.status, 'approved');
    assert.equal(b1.rules_version, 1); assert.ok(b1.rules_accepted_at);
    assert.equal(b1.apt_number, '1');
    assert.equal(b1.admin_notes, undefined, 'דייר לא אמור לראות הערות פנימיות');
  });
  await test('הזמנה חופפת מדירה אחרת נדחית', async () => {
    await rejects(book(t2, { date: D1, s: 660, e: 780 }), /תפוס/);
    await rejects(book(t2, { date: D1, s: 540, e: 660 }), /תפוס/);
    await rejects(book(t2, { date: D1, s: 600, e: 840 }), /תפוס/);
  });
  await test('זמן ניקיון: הזמנה צמודה (בתוך שעת הניקיון) נדחית, אחריה מותרת', async () => {
    await rejects(book(t2, { date: D1, s: 840, e: 900 }), /תפוס/);          // מתחיל ישר בסיום
    await rejects(book(t2, { date: D1, s: 480, e: 600 }), /תפוס/);          // מסתיים ישר בתחילת הקודמת (גם הוא צריך ניקיון)
    const ok = await book(t2, { date: D1, s: 900, e: 1020 });                // 15:00 – בדיוק שעה אחרי
    assert.equal(ok.ok, true);
    await R('resident_cancel_booking', { p_token: t2, p_id: ok.booking.id });
  });
  await test('אילוץ מסד הנתונים חוסם כפילות גם עקיפת הלוגיקה (הכנסה ישירה)', async () => {
    const r = await runSql(`insert into bookings(facility_id,apartment_id,apt_number,full_name,phone,event_date,start_min,end_min,start_ts,end_ts,block_range,event_type,guests,status)
      select facility_id,apartment_id,'1','x y','0501234567',event_date,start_min,end_min,start_ts,end_ts,block_range,'t',1,'approved' from bookings where id='${b1.id}';`);
    assert.notEqual(r.code, 0); assert.match(r.err, /bookings_no_overlap|conflicting key/);
  });
  await test('10 בקשות במקביל לאותו מועד: בדיוק אחת מצליחה', async () => {
    const tokens = [t1, t2, t3];
    const res = await Promise.allSettled(Array.from({ length: 10 }, (_, i) =>
      book(tokens[i % 3], { date: D3, s: 600, e: 720, type: 'מקביל ' + i })));
    const okN = res.filter((x) => x.status === 'fulfilled').length;
    assert.equal(okN, 1, `הצליחו ${okN} הזמנות`);
    const n = await runSql(`select count(*) from bookings where event_date='${D3}' and status in ('pending','approved');`);
    assert.equal(n.out.trim(), '1');
    for (const x of res.filter((x) => x.status === 'rejected')) assert.match(x.reason.message, /תפוס|נתפס/);
  });
  await test('בקשות במקביל לחלון חופף חלקית: רק אחת, והשאר נדחות', async () => {
    const day = d(20);
    const slots = [[600, 720], [660, 780], [700, 800], [540, 640], [630, 700], [720, 840]];
    const res = await Promise.allSettled(slots.map(([s, e], i) => book([t1, t2, t3][i % 3], { date: day, s, e })));
    const wins = res.filter((x) => x.status === 'fulfilled').map((x) => x.value.booking);
    // לכל זוג מנצחות אין חפיפה כולל ניקיון
    for (let i = 0; i < wins.length; i++) for (let j = i + 1; j < wins.length; j++) {
      const a = wins[i], b = wins[j];
      const gapOk = a.end_min + 60 <= b.start_min || b.end_min + 60 <= a.start_min;
      assert.ok(gapOk, `חפיפה בין ${a.start_min}-${a.end_min} ל-${b.start_min}-${b.end_min}`);
    }
    assert.ok(wins.length >= 1);
  });
  await test('מכסה חודשית לדירה לא נעקפת בבקשות במקביל', async () => {
    await setF({ max_bookings_per_apt_month: 1 });
    // דירה חדשה בלי הזמנות; 4 בקשות במקביל בימים שונים באותו חודש
    const imp2 = await A('admin_import_residents', { p_rows: [{ apt: '50', name: 'דייר חמישים', phone: '0505050505' }] });
    const t50 = (await R('resident_login', { p_apartment: '50', p_code: imp2[0].code })).token;
    const base = d(30); const m = base.slice(0, 7);
    const days = [base, addDays(base, 1), addDays(base, 2), addDays(base, 3)].filter((x) => x.startsWith(m));
    const res = await Promise.allSettled(days.map((x) => book(t50, { date: x, s: 600, e: 720 })));
    const okN = res.filter((r) => r.status === 'fulfilled').length;
    assert.equal(okN, 1, `הצליחו ${okN} הזמנות עם מכסה 1`);
    await setF({ max_bookings_per_apt_month: 3 });
  });

  console.log('\nחוקי הזמנה (כולם מוגדרים במסד, לא בקוד)');
  const t4 = await login('4');
  await test('שעות מחוץ לשעות הפעילות נדחות', async () => {
    await rejects(book(t3, { date: d(15), s: 360, e: 480 }), /שעות הפעילות/);
    await rejects(book(t3, { date: d(15), s: 1300, e: 1400 }), /שעות הפעילות/);
  });
  await test('שעת סיום לפני התחלה / טווח לא תקין נדחה', async () => {
    await rejects(book(t3, { date: d(15), s: 720, e: 720 }), /תקין/);
    await rejects(book(t3, { date: d(15), s: 800, e: 720 }), /תקין/);
  });
  await test('משך מקסימלי, קפיצות זמן', async () => {
    await rejects(book(t3, { date: d(15), s: 540, e: 1080 }), /משך ההזמנה המקסימלי/);
    await rejects(book(t3, { date: d(15), s: 545, e: 600 }), /קפיצות/);
  });
  await test('מספר משתתפים מקסימלי ומינימלי', async () => {
    await rejects(book(t3, { date: d(15), guests: 41 }), /מספר המשתתפים המקסימלי/);
    await rejects(book(t3, { date: d(15), guests: 0 }), /משתתפים/);
  });
  await test('הזמנה מוקדם מדי / רחוק מדי', async () => {
    await rejects(book(t3, { date: today }), /מראש/);
    await rejects(book(t3, { date: d(91) }), /ימים מראש/);
    await rejects(book(t3, { date: d(-3) }), /מראש|עבר/);
  });
  await test('חובה לאשר את גרסת התקנון הנוכחית', async () => {
    await rejects(book(t3, { date: d(15), rv: null }), /תקנון/);
    await rejects(book(t3, { date: d(15), rv: 99 }), /תקנון/);
  });
  await test('שדות: טלפון ושם לא תקינים, סוג אירוע חסר', async () => {
    await rejects(book(t3, { date: d(15), phone: '12' }), /טלפון/);
    await rejects(book(t3, { date: d(15), name: 'א' }), /שם/);
    await rejects(book(t3, { date: d(15), type: '' }), /סוג אירוע/);
  });
  await test('מכסה חודשית לדירה', async () => {
    await setF({ max_bookings_per_apt_month: 1 });
    const day = d(25), m = day.slice(0, 7);
    const day2 = day.startsWith(m) && addDays(day, 1).startsWith(m) ? addDays(day, 1) : addDays(day, -1);
    const ok = await book(t3, { date: day, s: 600, e: 720 });
    assert.equal(ok.ok, true);
    await rejects(book(t3, { date: day2, s: 600, e: 720 }), /מכסת ההזמנות החודשית/);
    await R('resident_cancel_booking', { p_token: t3, p_id: ok.booking.id });
    assert.equal((await book(t3, { date: day2, s: 600, e: 720 })).ok, true); // ביטול משחרר מכסה
    await setF({ max_bookings_per_apt_month: 3 });
  });
  await test('מצב "יום שלם בלבד"', async () => {
    await setF({ booking_mode: 'full_day' });
    await rejects(book(t4, { date: d(40), s: 600, e: 720 }), /יום שלם/);
    const r = await book(t4, { date: d(40), s: 480, e: 1380, guests: 20 });
    assert.equal(r.booking.full_day, true);
    await R('resident_cancel_booking', { p_token: t4, p_id: r.booking.id });
    await setF({ booking_mode: 'hours' });
    await rejects(book(t4, { date: d(41), s: 480, e: 1380 }), /משך ההזמנה/); // בלי "יום שלם" גם חל משך מקסימלי
    await setF({ booking_mode: 'both' });
  });
  await test('דייר חסום לא יכול להזמין', async () => {
    const apt = (await A('admin_list_apartments')).find((a) => a.number === '4');
    await A('admin_upsert_resident', { p_id: apt.residents[0].id, p_apartment: apt.id, p_full_name: 'דייר ארבע', p_phone: '0504444444', p_blocked: true, p_blocked_reason: 'בדיקה' });
    await rejects(book(t4, { date: d(45) }), /נחסם/);
    await A('admin_upsert_resident', { p_id: apt.residents[0].id, p_apartment: apt.id, p_full_name: 'דייר ארבע', p_phone: '0504444444', p_blocked: false });
    assert.equal((await book(t4, { date: d(45) })).ok, true);
  });
  await test('חסימות: תאריך, שעות וחוזרת', async () => {
    const bl = await A('admin_create_block', { p_facility: F, p_from: d(50), p_to: d(51), p_reason: 'שיפוץ' });
    assert.equal(bl.conflicts, 0);
    await rejects(book(t3, { date: d(50) }), /חסום/);
    await rejects(book(t3, { date: d(51), s: 1020, e: 1110 }), /חסום/);
    await A('admin_delete_block', { p_id: bl.id });
    const bh = await A('admin_create_block', { p_facility: F, p_from: d(52), p_start_min: 600, p_end_min: 720 });
    await rejects(book(t3, { date: d(52), s: 660, e: 780 }), /חסום/);
    assert.equal((await book(t3, { date: d(52), s: 840, e: 960 })).ok, true);
    await A('admin_delete_block', { p_id: bh.id });
    const day = d(60);
    const rb = await A('admin_create_recurring_block', { p_facility: F, p_weekday: dow(day), p_start_min: 0, p_end_min: 1440, p_reason: 'סגור בכל שבוע' });
    await rejects(book(t3, { date: day }), /חסום/);
    await rejects(book(t3, { date: addDays(day, 7) }), /חסום/);
    await A('admin_delete_recurring_block', { p_id: rb.id });
    assert.equal((await book(t3, { date: day, s: 600, e: 720 })).ok, true);
  });
  await test('יצירת חסימה על הזמנה קיימת מחזירה התראת התנגשות', async () => {
    const bl = await A('admin_create_block', { p_facility: F, p_from: D1 });
    assert.ok(bl.conflicts >= 1);
    await A('admin_delete_block', { p_id: bl.id });
  });

  console.log('\nלוח שנה (ללא פרטים אישיים)');
  await test('לוח שנה מציג סטטוסים ושעות בלבד, בלי שמות/טלפונים', async () => {
    const cal = await R('get_calendar', { p_facility: F, p_from: addDays(D1, -2), p_to: addDays(D1, 2) });
    const text = JSON.stringify(cal);
    for (const secret of ['דייר אחד', '0501111111', '050-1111111', 'יום הולדת', 'N12-', 'apt_number']) assert.ok(!text.includes(secret), `דליפה: ${secret}`);
    const day = cal.days.find((x) => x.d === D1);
    assert.equal(day.state, 'booked'); assert.deepEqual(day.iv.map((i) => [i.s, i.e, i.k]), [[600, 840, 'booked']]);
    assert.equal(cal.days.find((x) => x.d === addDays(D1, 1)).iv.length >= 0, true);
    assert.equal(cal.days.find((x) => x.d === addDays(today, -1)) === undefined, true);
  });
  await test('סימון "ההזמנה שלי" רק לדירה המחוברת', async () => {
    const mine = await R('get_calendar', { p_facility: F, p_from: D1, p_to: D1, p_token: t1 });
    const other = await R('get_calendar', { p_facility: F, p_from: D1, p_to: D1, p_token: t2 });
    assert.equal(mine.days[0].iv[0].m, true); assert.equal(other.days[0].iv[0].m, false);
  });
  await test('מצבי יום: עבר/פנוי/חסום/ממתין/רחוק', async () => {
    const cal = await R('get_calendar', { p_facility: F, p_from: addDays(today, -2), p_to: d(100) > d(62) ? d(60) : d(100) });
    assert.equal(cal.days[0].state, 'past');
    assert.equal(cal.days.find((x) => x.d === d(5)).state, 'free');
    const far = await R('get_calendar', { p_facility: F, p_from: d(89), p_to: d(95) });
    assert.equal(far.days.find((x) => x.d === d(95)).state, 'closed');
    const bl = await A('admin_create_block', { p_facility: F, p_from: d(7) });
    assert.equal((await R('get_calendar', { p_facility: F, p_from: d(7), p_to: d(7) })).days[0].state, 'blocked');
    await A('admin_delete_block', { p_id: bl.id });
    await setF({ require_approval: true });
    const p = await book(t2, { date: d(8), s: 600, e: 720 });
    assert.equal(p.booking.status, 'pending');
    assert.equal((await R('get_calendar', { p_facility: F, p_from: d(8), p_to: d(8) })).days[0].state, 'pending');
    await A('admin_set_booking_status', { p_id: p.booking.id, p_status: 'approved' });
    assert.equal((await R('get_calendar', { p_facility: F, p_from: d(8), p_to: d(8) })).days[0].state, 'booked');
    await A('admin_set_booking_status', { p_id: p.booking.id, p_status: 'rejected', p_note: 'בדיקה' });
    assert.equal((await R('get_calendar', { p_facility: F, p_from: d(8), p_to: d(8) })).days[0].state, 'free', 'דחייה משחררת את המועד');
    await setF({ require_approval: false });
  });
  await test('טווח לוח שנה מוגבל', async () => {
    await rejects(R('get_calendar', { p_facility: F, p_from: today, p_to: d(100) }), /טווח/);
  });

  console.log('\nביטול ועריכה על ידי דיירים');
  let c1;
  await test('דייר מבטל את ההזמנה שלו; ניתן להזמין שוב את המועד', async () => {
    c1 = (await book(t3, { date: d(70), s: 600, e: 720 })).booking;
    assert.equal(c1.can_cancel, true);
    const r = await R('resident_cancel_booking', { p_token: t3, p_id: c1.id, p_reason: 'שינוי תוכניות' });
    assert.equal(r.booking.status, 'cancelled');
    assert.equal((await book(t2, { date: d(70), s: 600, e: 720 })).ok, true);
    await rejects(R('resident_cancel_booking', { p_token: t3, p_id: c1.id }), /כבר בוטלה/);
  });
  await test('דייר לא יכול לבטל או לערוך הזמנה של דירה אחרת', async () => {
    await rejects(R('resident_cancel_booking', { p_token: t1, p_id: (await runSql(`select id from bookings where event_date='${d(70)}' and status='approved'`)).out.trim() }), /לא נמצאה/);
    await rejects(R('resident_update_booking', { p_token: t3, p_id: b1.id, p_date: D1, p_start: 600, p_end: 720, p_event_type: 'x1', p_guests: 5, p_notes: null, p_full_name: null, p_phone: null }), /לא נמצאה/);
    const row = (await runSql(`select status, event_type from bookings where id='${b1.id}'`)).out.trim();
    assert.equal(row, 'approved|יום הולדת');
  });
  await test('אין ביטול אחרי מועד הביטול המותר', async () => {
    // הזמנה שנוצרה ע"י מנהל בתוך חלון 48 שעות
    const nb = await A('admin_create_booking', { p_data: { facility_id: F, apartment_id: (await A('admin_list_apartments')).find((a) => a.number === '3').id,
      full_name: 'דייר שלוש', phone: '0503333333', event_date: d(1), start_min: 1000, end_min: 1100, event_type: 'בדיקה', guests: 5 } });
    assert.equal(nb.can_cancel, false);
    await rejects(R('resident_cancel_booking', { p_token: t3, p_id: nb.id }), /חלף המועד האחרון לביטול/);
    await rejects(R('resident_update_booking', { p_token: t3, p_id: nb.id, p_date: d(1), p_start: 1000, p_end: 1100, p_event_type: 'בדיקה', p_guests: 5, p_notes: null, p_full_name: null, p_phone: null }), /חלף המועד/);
    // מנהל עדיין יכול לבטל
    assert.equal((await A('admin_set_booking_status', { p_id: nb.id, p_status: 'cancelled', p_note: 'בדיקה' })).status, 'cancelled');
  });
  await test('עריכה: שינוי שעות, חפיפה נדחית והמצב נשמר', async () => {
    const upd = (o) => R('resident_update_booking', { p_token: t1, p_id: b1.id, p_date: D1, p_start: 600, p_end: 840, p_event_type: 'יום הולדת', p_guests: 15, p_notes: null, p_full_name: null, p_phone: null, ...o });
    const ok = await upd({ p_start: 630, p_end: 870, p_guests: 20 });
    assert.equal(ok.booking.start_min, 630); assert.equal(ok.booking.guests, 20);
    // יצירת הזמנה של דירה 2 צמוד אחרי, ואז ניסיון להאריך אל תוכה
    const other = await book(t2, { date: D1, s: 960, e: 1080 });
    await rejects(upd({ p_start: 630, p_end: 930 }), /תפוס/);
    const row = (await runSql(`select start_min,end_min from bookings where id='${b1.id}'`)).out.trim();
    assert.equal(row, '630|870');
    await R('resident_cancel_booking', { p_token: t2, p_id: other.booking.id });
  });
  await test('עריכה מחזירה לאישור ועד כשנדרש אישור', async () => {
    await setF({ require_approval: true });
    const r = await R('resident_update_booking', { p_token: t1, p_id: b1.id, p_date: D1, p_start: 600, p_end: 840, p_event_type: 'יום הולדת', p_guests: 15, p_notes: 'שונה', p_full_name: null, p_phone: null });
    assert.equal(r.booking.status, 'pending');
    await A('admin_set_booking_status', { p_id: b1.id, p_status: 'approved' });
    await setF({ require_approval: false });
  });
  await test('כיבוי עריכה בהגדרות חוסם עריכה אך לא ביטול', async () => {
    await setF({ allow_resident_edit: false });
    await rejects(R('resident_update_booking', { p_token: t1, p_id: b1.id, p_date: D1, p_start: 600, p_end: 840, p_event_type: 'יום הולדת', p_guests: 15, p_notes: null, p_full_name: null, p_phone: null }), /עריכת הזמנה/);
    await setF({ allow_resident_edit: true });
  });
  await test('ההזמנות שלי: עתידיות והיסטוריה', async () => {
    const mine = await R('resident_my_bookings', { p_token: t3 });
    assert.ok(mine.upcoming.length >= 1); assert.ok(mine.history.some((x) => x.status === 'cancelled'));
    for (const x of [...mine.upcoming, ...mine.history]) assert.equal(x.apt_number, '3');
  });

  console.log('\nניהול');
  await test('מנהל יוצר הזמנה בשם דייר, מעדכן תשלום והערה פנימית', async () => {
    const ap = (await A('admin_list_apartments')).find((a) => a.number === '2');
    const nb = await A('admin_create_booking', { p_data: { facility_id: F, apartment_id: ap.id, resident_id: ap.residents[0].id, event_date: d(80), start_min: 600, end_min: 700, event_type: 'אירוע ועד', guests: 10, admin_notes: 'שולם במזומן' } });
    assert.equal(nb.created_by, 'admin'); assert.equal(nb.full_name, 'דייר שתיים'); assert.equal(nb.admin_notes, 'שולם במזומן');
    const up = await A('admin_update_booking', { p_id: nb.id, p_data: { payment_status: 'paid', payment_amount: 150, admin_notes: 'עודכן', start_min: 620, end_min: 740 } });
    assert.equal(up.payment_status, 'paid'); assert.equal(up.start_min, 620);
    await rejects(A('admin_create_booking', { p_data: { facility_id: F, apartment_id: ap.id, full_name: 'שם', phone: '0501234567', event_date: d(80), start_min: 700, end_min: 800, event_type: 'בדיקה', guests: 3 } }), /תפוס/);
  });
  await test('מנהל יוצר הזמנה בשם כל דייר/דירה: בלי טלפון, דירה חדשה שנוצרת אוטומטית', async () => {
    const ap = await A('admin_upsert_apartment', { p_id: null, p_number: '91' });
    const nb = await A('admin_create_booking', { p_data: { facility_id: F, apartment_id: ap.id, full_name: 'אורחת חיצונית', phone: '', event_date: d(83), start_min: 600, end_min: 700, event_type: 'אירוע', guests: 5 } });
    assert.equal(nb.apt_number, '91'); assert.equal(nb.full_name, 'אורחת חיצונית');
    assert.equal((await runSql(`select phone from bookings where id='${nb.id}'`)).out.trim(), '');
    await A('admin_set_booking_status', { p_id: nb.id, p_status: 'cancelled', p_note: 'בדיקה' });
    await rejects(A('admin_create_booking', { p_data: { facility_id: F, apartment_id: ap.id, full_name: 'א', phone: '', event_date: d(83), start_min: 600, end_min: 700, event_type: 'אירוע', guests: 5 } }), /שם מלא/);
  });
  await test('תשלום ופיקדון נרשמים מההגדרות בעת הזמנה', async () => {
    await setF({ payment_required: true, fee_amount: 200, deposit_amount: 300, payment_instructions: 'ביט 050-0000000' });
    const r = await book(t3, { date: d(85), s: 600, e: 720 });
    assert.equal(r.booking.payment_status, 'unpaid'); assert.equal(Number(r.booking.payment_amount), 200); assert.equal(r.booking.deposit_status, 'pending');
    const dash = await A('admin_dashboard'); assert.ok(dash.unpaid >= 1);
    await A('admin_update_booking', { p_id: r.booking.id, p_data: { payment_status: 'paid', deposit_status: 'held' } });
    await setF({ payment_required: false, fee_amount: 0, deposit_amount: 0 });
  });
  await test('לוח בקרה וחיפוש/סינון הזמנות', async () => {
    const dash = await A('admin_dashboard');
    assert.ok(dash.bookings_this_month >= 0 && dash.upcoming > 0); assert.ok(dash.next_event);
    const all = await A('admin_list_bookings', { p_status: 'all' });
    assert.ok(all.total >= 5);
    const q = await A('admin_list_bookings', { p_q: 'דייר שתיים' });
    assert.ok(q.rows.length >= 1 && q.rows.every((x) => x.full_name.includes('דייר שתיים') || x.apt_number === '2'));
    const c = await A('admin_list_bookings', { p_status: 'cancelled' });
    assert.ok(c.rows.every((x) => x.status === 'cancelled'));
    const noInj = await A('admin_list_bookings', { p_q: "'; drop table bookings; --" });
    assert.equal(noInj.total, 0);
    assert.ok((await A('admin_list_bookings', { p_status: 'all' })).total >= 5);
  });
  await test('ניהול תקנון: גרסאות ושמירת הגרסה שאושרה בהזמנה', async () => {
    const v = await A('admin_publish_rules', { p_items: ['סעיף ראשון חדש', 'סעיף שני', '   '] });
    assert.equal(v.version, 2); RV = 2;
    const cur = await R('get_rules');
    assert.deepEqual(cur.items, ['סעיף ראשון חדש', 'סעיף שני']);
    await rejects(book(t3, { date: d(86), rv: 1 }), /תקנון/);  // גרסה ישנה לא מתקבלת
    const r = await book(t3, { date: d(86), s: 600, e: 720, rv: 2 });
    assert.equal(r.booking.rules_version, 2);
    assert.equal((await R('get_rules', { p_version: 1 })).items.length, 15); // היסטוריה נשמרת
    await rejects(A('admin_publish_rules', { p_items: [] }), /לפחות סעיף/);
  });
  await test('הגדרות: ולידציה וערכים לא תקינים', async () => {
    await rejects(setF({ open_min: 900, close_min: 800 }), /לא תקין/);
    await rejects(setF({ max_guests: -1 }), /לא תקין/);
    await rejects(setF({ booking_mode: 'weird' }), /לא תקין/);
    const f = (await A('admin_list_facilities'))[0]; assert.equal(f.max_guests, 40);
  });
  await test('שינוי הגדרות משפיע מיד (שעות פעילות)', async () => {
    await setF({ close_min: 1200 });
    await rejects(book(t2, { date: d(90 - 1), s: 1140, e: 1260 }), /שעות הפעילות/);
    await setF({ close_min: 1380 });
  });
  await test('ייבוא דיירים, שימוש חוזר בדירה קיימת, ולידציה', async () => {
    const r = await A('admin_import_residents', { p_rows: [{ apt: '3', name: 'בן זוג', phone: '0507777777' }] });
    assert.equal(r[0].code.length, 6);
    const apt3 = (await A('admin_list_apartments')).find((a) => a.number === '3');
    assert.equal(apt3.residents.length, 2);
    await rejects(A('admin_import_residents', { p_rows: [{ apt: '', name: 'x y', phone: '0501234567' }] }), /מספר דירה/);
    await rejects(A('admin_import_residents', { p_rows: [{ apt: '9', name: 'שם', phone: 'abc' }] }), /טלפון/);
  });
  await test('איפוס קוד מנתק התחברויות קיימות והקוד הישן לא תקף', async () => {
    const apt = (await A('admin_list_apartments')).find((a) => a.number === '3');
    const oldCode = code['3'];
    const newCode = (await A('admin_reset_code', { p_id: apt.residents[0].id })).code;
    await rejects(R('resident_my_bookings', { p_token: t3 }), /פג תוקף/);
    assert.equal((await R('resident_login', { p_apartment: '3', p_code: oldCode })).ok, false);
    assert.equal((await R('resident_login', { p_apartment: '3', p_code: newCode })).ok, true);
    code['3'] = newCode;
  });
  await test('הקודים נשמרים מוצפנים בלבד', async () => {
    const r = await runSql(`select code_hash from residents limit 3;`);
    for (const line of r.out.trim().split('\n')) assert.match(line, /^\$2[aby]\$/);
    assert.ok(!r.out.includes(code['1']));
  });
  await test('דירה עם הזמנות לא נמחקת; דירה ריקה כן', async () => {
    const apts = await A('admin_list_apartments');
    await rejects(A('admin_delete_apartment', { p_id: apts.find((a) => a.number === '1').id }), /הזמנות/);
    const n = await A('admin_upsert_apartment', { p_id: null, p_number: '77' });
    await rejects(A('admin_upsert_apartment', { p_id: null, p_number: '77' }), /כבר קיימת/);
    await A('admin_delete_apartment', { p_id: n.id });
  });
  await test('יומן פעילות מתעד פעולות מנהלים ודיירים', async () => {
    const log = await A('admin_activity', { p_limit: 500 });
    const actions = new Set(log.rows.map((x) => x.action));
    for (const a of ['booking.create', 'booking.cancel', 'booking.update', 'facility.update', 'block.create', 'rules.publish', 'resident.reset_code', 'resident.import'])
      assert.ok(actions.has(a), 'חסר ביומן: ' + a);
    assert.ok(log.rows.some((x) => x.actor_type === 'resident') && log.rows.some((x) => x.actor_type === 'admin'));
    await rejects(R('admin_activity'), /permission denied/);
  });
  await test('ניהול מנהלים: הוספה, השבתה, הגנה על המנהל האחרון', async () => {
    await rejects(A('admin_add_admin', { p_email: 'nobody@x.il', p_name: 'אין כזה' }), /לא נמצא משתמש/);
    await A('admin_add_admin', { p_email: 'USER@test.il', p_name: 'מנהל חדש' });
    assert.ok((await rpc('admin_dashboard', {}, { role: 'authenticated', sub: OUTSIDER })).upcoming >= 0);
    await A('admin_set_admin_active', { p_user: OUTSIDER, p_active: false });
    await rejects(rpc('admin_dashboard', {}, { role: 'authenticated', sub: OUTSIDER }), /אין הרשאת מנהל/);
    await rejects(A('admin_set_admin_active', { p_user: ADMIN, p_active: false }), /לא ניתן להשבית/);
  });

  console.log('\nהכנה להתראות עתידיות');
  await test('תור התראות: אירוע נרשם בכל יצירה/שינוי סטטוס, כולל פרטי קשר', async () => {
    const apt = (await A('admin_list_apartments')).find((a) => a.number === '2');
    await A('admin_upsert_resident', { p_id: apt.residents[0].id, p_apartment: apt.id, p_full_name: 'דייר שתיים', p_phone: '0502222222', p_email: 'Two@Example.com' });
    await rejects(A('admin_upsert_resident', { p_id: apt.residents[0].id, p_apartment: apt.id, p_full_name: 'דייר שתיים', p_email: 'not-an-email' }), /אימייל/);
    const tk = await login('2');
    const b = await book(tk, { date: d(33), s: 600, e: 720, rv: RV });
    await A('admin_set_booking_status', { p_id: b.booking.id, p_status: 'cancelled', p_note: 'x' });
    const r = await runSql(`select kind, recipient_email, payload->>'booking_no' from notification_outbox where booking_id='${b.booking.id}' order by id;`);
    const lines = r.out.trim().split('\n');
    assert.equal(lines.length, 2); assert.match(lines[0], /^booking_approved\|two@example\.com\|N12-/); assert.match(lines[1], /^booking_cancelled\|/);
    await rejects(R('resident_me', { p_token: 'x'.repeat(30) }), /פג תוקף/);
    await rejects(runSql(`set role anon; select * from notification_outbox;`).then((x) => { if (x.code) throw new Error(x.err); }), /permission denied/);
  });

  console.log('\nהרחבה למתקנים נוספים');
  await test('מתקן נוסף: יצירה והזמנה עצמאית באותו מועד', async () => {
    const f2 = await A('admin_create_facility', { p_name: 'מועדון דיירים', p_slug: 'club' });
    assert.ok(f2.id);
    await rejects(A('admin_create_facility', { p_name: 'כפול', p_slug: 'club' }), /כבר קיים/);
    await A('admin_update_facility', { p_id: f2.id, p: { require_approval: false, max_bookings_per_apt_month: 0, booking_mode: 'both' } });
    assert.equal((await R('get_public_config')).facilities.length, 2);
    const tk = await login('2');
    const day = d(15);
    const r = await R('resident_create_booking', { p_token: tk, p_facility: f2.id, p_date: day, p_start: 600, p_end: 720, p_event_type: 'מפגש', p_guests: 5, p_notes: null, p_full_name: null, p_phone: null, p_rules_version: RV });
    assert.equal(r.booking.facility_name, 'מועדון דיירים');
    const cal1 = await R('get_calendar', { p_facility: F, p_from: day, p_to: day });
    assert.equal(cal1.days[0].iv.filter((i) => i.s === 600 && i.e === 720).length, 0, 'הזמנת מתקן אחד לא אמורה להופיע במתקן אחר');
    await setF({ active: true });
    await A('admin_update_facility', { p_id: f2.id, p: { active: false } });
    await rejects(R('resident_create_booking', { p_token: tk, p_facility: f2.id, p_date: d(16), p_start: 600, p_end: 720, p_event_type: 'מפגש', p_guests: 5, p_notes: null, p_full_name: null, p_phone: null, p_rules_version: RV }), /אינו זמין/);
  });

  console.log('\nשעון קיץ/חורף (Asia/Jerusalem)');
  await test('אותה שעה מקומית = הפרש UTC שונה בקיץ ובחורף', async () => {
    const r = await runSql(`select local_ts('2027-07-15', 600) at time zone 'UTC', local_ts('2027-01-15', 600) at time zone 'UTC';`);
    assert.equal(r.out.trim(), '2027-07-15 07:00:00|2027-01-15 08:00:00');
  });
  await test('יום מעבר שעון (אביב 2027): חישוב הזמנה ושעות נשמרים נכון', async () => {
    await setF({ max_advance_days: 1000, min_advance_hours: 0, max_bookings_per_apt_month: 0 });
    const r = await book(t2, { date: '2027-03-26', s: 600, e: 720 }); // יום ו' – מעבר לשעון קיץ ב-2027-03-26
    const row = (await runSql(`select (start_ts at time zone 'UTC'), (end_ts at time zone 'UTC') from bookings where id='${r.booking.id}'`)).out.trim();
    assert.equal(row, '2027-03-26 07:00:00|2027-03-26 09:00:00');  // כבר +03:00
    const r2 = await book(t2, { date: '2027-03-25', s: 600, e: 720 });
    const row2 = (await runSql(`select (start_ts at time zone 'UTC') from bookings where id='${r2.booking.id}'`)).out.trim();
    assert.equal(row2, '2027-03-25 08:00:00');                       // עוד +02:00
    await setF({ max_advance_days: 90, min_advance_hours: 24, max_bookings_per_apt_month: 3 });
  });

  console.log('\nבקשה בהתראה קצרה');
  await test('כבוי כברירת מחדל: נדחה; מופעל: מתקבל כבקשה ממתינה עם סימון, גם כשאין אישור ועד; עבר – תמיד נדחה', async () => {
    const tk = await login('3');
    await setF({ min_advance_hours: 72, max_bookings_per_apt_month: 0, require_approval: false });
    assert.equal((await A('admin_list_facilities'))[0].allow_short_notice, false);
    await rejects(book(tk, { date: d(2), s: 1200, e: 1260 }), /72 שעות מראש/);
    await setF({ allow_short_notice: true });
    const r = await book(tk, { date: d(2), s: 1200, e: 1260 });
    assert.equal(r.booking.status, 'pending');
    const note = (await runSql(`select admin_notes from bookings where id='${r.booking.id}'`)).out.trim();
    assert.match(note, /התראה קצרה/);
    await rejects(book(tk, { date: addDays(today, -1), s: 600, e: 660 }), /מראש|שעבר/);
    // הזמנה רחוקה מספיק אינה מסומנת ומאושרת אוטומטית (אין צורך באישור)
    const far = await book(tk, { date: d(81), s: 600, e: 660 });
    assert.equal(far.booking.status, 'approved');
    assert.equal((await runSql(`select coalesce(admin_notes,'') from bookings where id='${far.booking.id}'`)).out.trim(), '');
    // הוועד מאשר ידנית
    assert.equal((await A('admin_set_booking_status', { p_id: r.booking.id, p_status: 'approved' })).status, 'approved');
    await A('admin_set_booking_status', { p_id: r.booking.id, p_status: 'cancelled', p_note: 'בדיקה' });
    await A('admin_set_booking_status', { p_id: far.booking.id, p_status: 'cancelled', p_note: 'בדיקה' });
    await setF({ min_advance_hours: 24, allow_short_notice: false, max_bookings_per_apt_month: 3 });
  });

  console.log('\nגיבוי ושחזור');
  await test('ייצוא → נתונים משתנים → שחזור מחזיר את המצב המדויק', async () => {
    const before = (await runSql(`select count(*), coalesce(sum(guests),0), (select count(*) from residents), (select max(version) from rules_versions) from bookings;`)).out.trim();
    const bak = await A('admin_export_backup');
    assert.equal(bak.format, 'nemal12-backup');
    assert.ok(bak.tables.bookings.length > 5 && bak.tables.residents.length >= 4);
    // השחתה
    await runSql(`delete from bookings where event_date > current_date + 50; update residents set full_name='שם שגוי'; delete from rules_versions where version=2;`);
    const counts = await A('admin_restore_backup', { p: bak });
    assert.ok(counts.bookings > 5);
    const after = (await runSql(`select count(*), coalesce(sum(guests),0), (select count(*) from residents), (select max(version) from rules_versions) from bookings;`)).out.trim();
    assert.equal(after, before);
    assert.ok(!(await runSql(`select 1 from residents where full_name='שם שגוי'`)).out.trim());
    // התחברויות קיימות מתבטלות בשחזור, אך קודי הדיירים נשמרו – התחברות מחדש עובדת
    await rejects(R('resident_my_bookings', { p_token: t2 }), /פג תוקף/);
    assert.equal((await R('resident_login', { p_apartment: '1', p_code: code['1'] })).ok, true);
    const t2b = await login('2');
    // מספור הזמנות ממשיך מהמקום הנכון
    const nb = await book(t2b, { date: d(88), s: 600, e: 720, rv: 2 });
    const nums = (await runSql(`select count(*) - count(distinct booking_no) from bookings`)).out.trim();
    assert.equal(nums, '0'); assert.ok(nb.ok);
    // מניעת כפילויות עדיין פעילה אחרי שחזור
    await rejects(book(await login('3'), { date: d(88), s: 600, e: 660, rv: 2 }), /תפוס/);
    await rejects(A('admin_restore_backup', { p: { format: 'other' } }), /אינו קובץ גיבוי/);
  });
  await test('הסרת נתוני דוגמה', async () => {
    await runSql(`insert into apartments(number,is_demo) values ('D1',true); insert into residents(apartment_id,full_name,code_hash,is_demo) select id,'דמו',extensions.crypt('1',extensions.gen_salt('bf',4)),true from apartments where number='D1';`);
    const r = await A('admin_remove_demo_data');
    assert.ok(r.apartments >= 1 && r.residents >= 1);
    assert.equal((await runSql(`select count(*) from apartments where number='D1'`)).out.trim(), '0');
  });

  console.log('\nהרשמה עצמית ו-Webhook ליומן');
  const REG = (o) => R('resident_register', { p_apartment: '77', p_name: 'דיירת חדשה', p_phone: '052-7777777', p_code: null, p_building_code: null, ...o });
  await test('הרשמה פתוחה: יוצרת דירה ודייר, מפיקה קוד, וההתחברות עובדת', async () => {
    assert.equal((await R('get_public_config')).registration_mode, 'open');
    const r = await REG({});
    assert.equal(r.ok, true); assert.match(r.generated_code, /^\d{6}$/); assert.equal(r.resident.apartment, '77');
    assert.equal((await R('resident_me', { p_token: r.token })).full_name, 'דיירת חדשה');
    const l = await R('resident_login', { p_apartment: '77', p_code: r.generated_code });
    assert.equal(l.ok, true);
    assert.equal((await R('resident_login', { p_apartment: '77', p_code: '000001' })).ok, false);
  });
  await test('קוד שבחר הדייר: חוקיות, חולשה וייחודיות בדירה', async () => {
    assert.equal((await REG({ p_apartment: '78', p_phone: '0521110001', p_code: '12345' })).error, 'weak_code');
    assert.equal((await REG({ p_apartment: '78', p_phone: '0521110001', p_code: '111111' })).error, 'weak_code');
    assert.equal((await REG({ p_apartment: '78', p_phone: '0521110001', p_code: '123456' })).error, 'weak_code');
    const ok = await REG({ p_apartment: '78', p_phone: '0521110001', p_code: '482915' });
    assert.equal(ok.ok, true); assert.equal(ok.generated_code, null);
    const clash = await REG({ p_apartment: '78', p_name: 'שכן', p_phone: '0521110002', p_code: '482915' });
    assert.equal(clash.error, 'code_taken');
    assert.equal((await REG({ p_apartment: '78', p_name: 'שכן', p_phone: '0521110002', p_code: '739104' })).ok, true);
    assert.equal((await R('resident_login', { p_apartment: '78', p_code: '739104' })).resident.full_name, 'שכן');
  });
  await test('שחזור קוד שנשכח: אותה דירה ואותו טלפון מחליפים קוד ומנתקים מכשירים', async () => {
    const first = await REG({ p_apartment: '79', p_phone: '0523330000', p_code: '246801' });
    const second = await REG({ p_apartment: '79', p_phone: '052-333-0000', p_code: '135790' });
    assert.equal(second.ok, true); assert.equal(second.resident.id, first.resident.id);
    assert.equal((await R('resident_login', { p_apartment: '79', p_code: '246801' })).ok, false);
    assert.equal((await R('resident_login', { p_apartment: '79', p_code: '135790' })).ok, true);
    await rejects(R('resident_me', { p_token: first.token }), /פג תוקף/);
    assert.equal((await runSql(`select count(*) from residents where apartment_id=(select id from apartments where number='79')`)).out.trim(), '1');
  });
  await test('ולידציה: דירה/שם/טלפון לא תקינים; דייר חסום לא מתחבר מחדש', async () => {
    assert.equal((await REG({ p_apartment: '<b>' })).error, 'invalid');
    assert.equal((await REG({ p_apartment: '' })).error, 'invalid');
    assert.equal((await REG({ p_apartment: '80', p_name: 'א' })).error, 'invalid');
    assert.equal((await REG({ p_apartment: '80', p_phone: 'abc' })).error, 'invalid');
    assert.equal((await REG({ p_apartment: '12א', p_phone: '0524440000' })).ok, true);
    await runSql(`update residents set blocked=true where apartment_id=(select id from apartments where number='12א')`);
    assert.equal((await REG({ p_apartment: '12א', p_phone: '0524440000' })).error, 'blocked');
    await runSql(`update apartments set active=false where number='12א'`);
    assert.equal((await REG({ p_apartment: '12א', p_phone: '0524440009' })).error, 'closed');
  });
  await test('מגבלות: מקסימום דיירים לדירה והגבלת קצב לדירה', async () => {
    for (let i = 0; i < 8; i++) assert.equal((await REG({ p_apartment: '81', p_name: 'דייר ' + i, p_phone: '05255500' + (10 + i) })).ok, true);
    assert.equal((await REG({ p_apartment: '81', p_name: 'עוד אחד', p_phone: '0525550099' })).error, 'rate');
    await runSql(`delete from login_attempts where key like 'reg:%'`);
    assert.equal((await REG({ p_apartment: '81', p_name: 'עוד אחד', p_phone: '0525550099' })).error, 'full');
    await runSql(`delete from login_attempts where key like 'reg:%'`);
  });
  await test('מצב "קוד בניין" ומצב כבוי; הגדרות מוגנות להרשאת מנהל', async () => {
    await rejects(A('admin_update_app_settings', { p: { registration_mode: 'code' } }), /להגדיר קוד בניין/);
    await rejects(A('admin_update_app_settings', { p: { registration_mode: 'weird' } }), /מצב הרשמה/);
    await rejects(A('admin_update_app_settings', { p: { evil: '1' } }), /לא מוכרת/);
    await rejects(R('admin_update_app_settings', { p: { registration_mode: 'off' } }), /permission denied|אין הרשאה/);
    await A('admin_update_app_settings', { p: { building_code: 'MAGDAL-12', registration_mode: 'code' } });
    assert.equal((await R('get_public_config')).registration_mode, 'code');
    assert.equal((await REG({ p_apartment: '90', p_phone: '0526660000' })).error, 'bad_building_code');
    assert.equal((await REG({ p_apartment: '90', p_phone: '0526660000', p_building_code: 'wrong' })).error, 'bad_building_code');
    assert.equal((await REG({ p_apartment: '90', p_phone: '0526660000', p_building_code: 'MAGDAL-12' })).ok, true);
    // ניחוש קוד בניין מוגבל
    for (let i = 0; i < 10; i++) await REG({ p_apartment: '91', p_phone: '0526660001', p_building_code: 'x' + i });
    assert.equal((await REG({ p_apartment: '91', p_phone: '0526660001', p_building_code: 'MAGDAL-12' })).error, 'locked');
    await runSql(`delete from login_attempts where key = 'regcode:*'`);
    // הסודות לא נרשמים ביומן הפעילות
    const log = (await runSql(`select details::text from activity_log where action='settings.update' order by id desc limit 1`)).out;
    assert.ok(!/MAGDAL/.test(log));
    await A('admin_update_app_settings', { p: { registration_mode: 'off' } });
    assert.equal((await REG({ p_apartment: '92', p_phone: '0526660002' })).error, 'closed');
    await A('admin_update_app_settings', { p: { registration_mode: 'open' } });
    assert.equal((await REG({ p_apartment: '92', p_phone: '0526660002' })).ok, true);
  });
  await test('Webhook: הגדרה מוגבלת ל-https, ולעולם לא מכשיל הזמנה; עדכון מועד נרשם בתור', async () => {
    await rejects(A('admin_update_app_settings', { p: { notify_webhook_url: 'http://insecure.example' } }), /https/);
    await A('admin_update_app_settings', { p: { notify_webhook_url: 'https://script.google.com/macros/s/TEST/exec', notify_webhook_secret: 's3cret' } });
    const tk = (await REG({ p_apartment: '93', p_phone: '0527770000' })).token;
    const b = await book(tk, { date: d(41), s: 600, e: 720, rv: RV });
    assert.ok(b.ok, 'ההזמנה חייבת להצליח גם אם ה-Webhook לא זמין');
    await R('resident_update_booking', { p_token: tk, p_id: b.booking.id, p_date: d(42), p_start: 660, p_end: 780, p_event_type: 'עדכון', p_guests: 5, p_notes: null, p_full_name: null, p_phone: null });
    const kinds = (await runSql(`select kind from notification_outbox where booking_id='${b.booking.id}' order by id`)).out.trim().split('\n');
    assert.deepEqual(kinds, ['booking_approved', 'booking_updated']);
    const pl = JSON.parse((await runSql(`select payload::text from notification_outbox where booking_id='${b.booking.id}' order by id desc limit 1`)).out.trim());
    assert.equal(pl.event_date, d(42)); assert.equal(pl.apt_number, '93'); assert.equal(pl.guests, 5); assert.ok(pl.facility_name);
    await A('admin_update_app_settings', { p: { notify_webhook_url: '', notify_webhook_secret: '' } });
  });


  // =========================================================================  מודול ההצבעות
  console.log('\nמודול הצבעות:');
  const jer = (ms = 0) => new Date(Date.now() + ms).toLocaleString('sv-SE', { timeZone: 'Asia/Jerusalem' }).slice(0, 16);
  const HOUR = 3600e3, DAY = 24 * HOUR;
  const VT = {};   // דירות ודיירים להצבעות
  const mkApt = async (n) => (await A('admin_upsert_apartment', { p_id: null, p_number: n })).id;
  const mkRes = async (aptId, n, name) => { const r = await A('admin_upsert_resident', { p_id: null, p_apartment: aptId, p_full_name: name, p_phone: '05044' + n + '000' }); return r; };
  const tokOf = async (apt, code) => (await R('resident_login', { p_apartment: apt, p_code: code })).token;
  const poll = async (over = {}, ids = null) => {
    const base = { title: 'הצבעת בדיקה', description: 'תיאור', poll_type: 'yes_no', closes_at: jer(2 * DAY), eligible: ids || VT.ids,
                   majority_rule: 'simple', majority_basis: 'valid', min_participation_pct: 0, secret: false, allow_abstain: true };
    const v = await A('admin_poll_save', { p_id: null, p: { ...base, ...over } });
    return v;
  };
  const pub = (id) => A('admin_poll_publish', { p_id: id });
  const optId = (v, role) => v.options.find((o) => o.role === role || o.label === role).id;
  const cast = (tok, pid, ids) => R('vote_cast', { p_token: tok, p_poll: pid, p_options: ids });

  await test('הצבעות: מודול כבוי כברירת מחדל; הפעלה רק ע"י מנהל', async () => {
    VT.ids = []; VT.tok = {}; VT.codes = {};
    for (const n of ['701', '702', '703', '704', '705', '706']) {
      const id = await mkApt(n); VT.ids.push(id); VT.codes[n] = (await mkRes(id, n, 'דייר ' + n)).code; VT.tok[n] = await tokOf(n, VT.codes[n]);
    }
    assert.equal((await R('get_public_config')).voting_enabled, false);
    assert.equal((await R('vote_overview', { p_token: VT.tok['701'] })).enabled, false);
    await rejects(R('admin_set_voting_enabled', { p_enabled: true }), /permission denied|אין הרשאה/);
    await rejects(rpc('admin_set_voting_enabled', { p_enabled: true }, { role: 'authenticated', sub: OUTSIDER }), /אין הרשאת מנהל/);
    const v = await poll({ title: 'כבוי' }); const pv = await pub(v.id);
    await rejects(cast(VT.tok['701'], pv.id, [optId(pv, 'yes')]), /אינו פעיל/);
    await A('admin_set_voting_enabled', { p_enabled: true });
    assert.equal((await R('get_public_config')).voting_enabled, true);
    await A('admin_poll_cancel', { p_id: pv.id, p_reason: 'בדיקת מערכת' });
  });

  await test('הצבעות: אימות דירה – דייר שנרשם לבד אינו מצביע עד שמנהל מאמת; החלפת קוד עצמית מבטלת אימות', async () => {
    const reg = await R('resident_register', { p_apartment: '701', p_name: 'זר', p_phone: '0509998888', p_code: null, p_building_code: null });
    assert.equal(reg.ok, true);
    const ov = await R('vote_overview', { p_token: reg.token });
    assert.equal(ov.verified, false);
    const v = await poll({ title: 'אימות' }); const pv = await pub(v.id);
    await rejects(cast(reg.token, pv.id, [optId(pv, 'yes')]), /טרם אומת/);
    await rejects(R('vote_get', { p_token: reg.token, p_id: pv.id }), /טרם אומת/);
    const apts = await A('admin_list_apartments');
    const rid = apts.find((a) => a.number === '701').residents.find((r) => r.full_name === 'זר').id;
    assert.equal(apts.find((a) => a.number === '701').residents.find((r) => r.full_name === 'דייר 701').verified, true, 'דייר שהוסף ע"י מנהל מאומת');
    await A('admin_set_resident_verified', { p_id: rid, p_verified: true });
    assert.equal((await cast(reg.token, pv.id, [optId(pv, 'abstain')])).ok, true);
    // החלפת קוד עצמית (הרשמה חוזרת עם אותו טלפון) מבטלת אימות
    await R('resident_register', { p_apartment: '701', p_name: 'זר', p_phone: '0509998888', p_code: null, p_building_code: null });
    const again = (await A('admin_list_apartments')).find((a) => a.number === '701').residents.find((r) => r.id === rid);
    assert.equal(again.verified, false);
    await rejects(R('admin_set_resident_verified', { p_id: rid, p_verified: true }), /permission denied|אין הרשאה/);
    await A('admin_poll_cancel', { p_id: pv.id, p_reason: 'סיום בדיקה' });
    await A('admin_set_resident_verified', { p_id: rid, p_verified: false });
  });

  await test('הצבעות: קול אחד לדירה – שני בני זוג במקביל, והשני רואה הודעה מתאימה', async () => {
    const id2 = (await A('admin_list_apartments')).find((a) => a.number === '702').id;
    const sp = await mkRes(id2, '2b', 'בן זוג 702');
    const tok2 = await tokOf('702', sp.code);
    const v = await poll({ title: 'מקביליות' }); const pv = await pub(v.id);
    const yes = optId(pv, 'yes'), no = optId(pv, 'no');
    const res = await Promise.allSettled([cast(VT.tok['702'], pv.id, [yes]), cast(tok2, pv.id, [no]), cast(VT.tok['702'], pv.id, [yes]), cast(tok2, pv.id, [yes])]);
    assert.equal(res.filter((x) => x.status === 'fulfilled').length, 1, 'בדיוק קול אחד מתקבל');
    assert.ok(res.filter((x) => x.status === 'rejected').every((x) => /כבר השתתפה/.test(x.reason.message)));
    assert.equal(Number((await runSql(`select count(*) from poll_participation where poll_id='${pv.id}'`)).out), 1);
    assert.equal(Number((await runSql(`select count(*) from poll_ballots where poll_id='${pv.id}'`)).out), 1);
    await rejects(cast(tok2, pv.id, [yes]), /דירתכם כבר השתתפה בהצבעה/);
    // כפילות גם ברמת המסד: ניסיון הכנסה ישיר נכשל
    const dup = await runSql(`insert into poll_participation(poll_id, apartment_id) select poll_id, apartment_id from poll_participation where poll_id='${pv.id}'`);
    assert.notEqual(dup.code, 0);
    VT.concurrent = pv.id;
  });

  await test('הצבעות: דירה לא זכאית, אפשרות מצבע אחר, אפשרויות לא חוקיות', async () => {
    const v = await poll({ title: 'רק 701-703' }, VT.ids.slice(0, 3)); const pv = await pub(v.id);
    await rejects(cast(VT.tok['705'], pv.id, [optId(pv, 'yes')]), /אינה ברשימת הדירות הזכאיות/);
    await rejects(R('vote_get', { p_token: VT.tok['705'], p_id: pv.id }), /אינה זכאית|לא נמצאה/);
    assert.ok(!(await R('vote_overview', { p_token: VT.tok['705'] })).open.some((c) => c.id === pv.id), 'הצבעה של דירות אחרות אינה מופיעה');
    const other = await poll({ title: 'אחרת' }); const po = await pub(other.id);
    await rejects(cast(VT.tok['701'], pv.id, [optId(po, 'yes')]), /אינה שייכת/);
    await rejects(cast(VT.tok['701'], pv.id, []), /יש לבחור/);
    await rejects(cast(VT.tok['701'], pv.id, ['not-a-uuid']), /בחירה לא תקינה/);
    await rejects(cast(VT.tok['701'], pv.id, [optId(pv, 'yes'), optId(pv, 'no')]), /אפשרות אחת בלבד/);
    await rejects(cast('x'.repeat(40), pv.id, [optId(pv, 'yes')]), /פג תוקף/);
    await rejects(R('vote_cast', { p_token: null, p_poll: pv.id, p_options: [optId(pv, 'yes')] }), /פג תוקף/);
    await A('admin_poll_cancel', { p_id: pv.id, p_reason: 'סיום בדיקה' }); await A('admin_poll_cancel', { p_id: po.id, p_reason: 'סיום בדיקה' });
  });

  await test('הצבעות: אחרי הסגירה אי אפשר להצביע; סגירה מוקדמת דורשת סיבה; סגירה אוטומטית ביומן', async () => {
    const v = await poll({ title: 'סגירה' }); const pv = await pub(v.id);
    await rejects(A('admin_poll_close', { p_id: pv.id, p_reason: '' }), /סיבה/);
    assert.equal((await cast(VT.tok['701'], pv.id, [optId(pv, 'yes')])).ok, true);
    const cl = await A('admin_poll_close', { p_id: pv.id, p_reason: 'כולם הצביעו כבר' });
    assert.equal(cl.phase, 'closed'); assert.equal(cl.closed_how, 'early');
    await rejects(cast(VT.tok['702'], pv.id, [optId(pv, 'yes')]), /הסתיימה/);
    // ניסיון עקיף – כתיבה ישירה למסד אחרי הסגירה נחסמת בטריגר
    const hack = await runSql(`insert into poll_participation(poll_id, apartment_id) values ('${pv.id}', '${VT.ids[2]}')`);
    assert.notEqual(hack.code, 0); assert.match(hack.err, /סגורה/);
    // סגירה אוטומטית בתום הזמן (מדמים: מקדימים את מועד הפתיחה והסיום)
    const w = await poll({ title: 'אוטו' }); const pw = await pub(w.id);
    await runSql(`alter table polls disable trigger polls_guard; update polls set opens_at = now() - interval '2 hours', closes_at = now() - interval '1 hour' where id='${pw.id}'; alter table polls enable trigger polls_guard;`);
    await rejects(cast(VT.tok['703'], pw.id, [optId(pw, 'yes')]), /הסתיימה/);
    const g = await A('admin_poll_get', { p_id: pw.id });
    assert.equal(g.phase, 'closed'); assert.equal(g.closed_how, 'auto'); assert.equal(g.outcome, 'no_majority');
    const lg = (await runSql(`select count(*) from activity_log where action='poll.auto_close' and entity_id='${pw.id}'`)).out.trim();
    assert.equal(lg, '1');
  });

  await test('הצבעות: שינוי הצבעה – אסור כברירת מחדל, מותר כשהוגדר ולא יוצר קול נוסף', async () => {
    const v = await poll({ title: 'ללא שינוי' }); const pv = await pub(v.id);
    await cast(VT.tok['701'], pv.id, [optId(pv, 'yes')]);
    await rejects(cast(VT.tok['701'], pv.id, [optId(pv, 'no')]), /כבר השתתפה/);
    const w = await poll({ title: 'עם שינוי', allow_change: true }); const pw = await pub(w.id);
    const my = async () => (await R('vote_get', { p_token: VT.tok['701'], p_id: pw.id })).my;
    await cast(VT.tok['701'], pw.id, [optId(pw, 'yes')]);
    assert.deepEqual((await my()).option_ids, [optId(pw, 'yes')]);
    const c = await cast(VT.tok['701'], pw.id, [optId(pw, 'no')]);
    assert.equal(c.changed, true);
    assert.deepEqual((await my()).option_ids, [optId(pw, 'no')]);
    assert.equal(Number((await runSql(`select count(*) from poll_ballots where poll_id='${pw.id}'`)).out), 1);
    assert.equal(Number((await runSql(`select count(*) from poll_participation where poll_id='${pw.id}'`)).out), 1);
    // הצבעה חשאית עם אפשרות שינוי
    const s = await poll({ title: 'חשאית משתנה', allow_change: true, secret: true }); const ps = await pub(s.id);
    await cast(VT.tok['702'], ps.id, [optId(ps, 'yes')]);
    await cast(VT.tok['702'], ps.id, [optId(ps, 'no')]);
    assert.equal(Number((await runSql(`select count(*) from poll_ballots where poll_id='${ps.id}'`)).out), 1);
    assert.deepEqual((await R('vote_get', { p_token: VT.tok['702'], p_id: ps.id })).my.option_ids, [optId(ps, 'no')]);
    await A('admin_poll_cancel', { p_id: pv.id, p_reason: 'סיום בדיקה' }); await A('admin_poll_cancel', { p_id: pw.id, p_reason: 'סיום בדיקה' }); await A('admin_poll_cancel', { p_id: ps.id, p_reason: 'סיום בדיקה' });
  });

  await test('הצבעות: חישוב רוב ואחוז השתתפות – טבלת מקרים (נמנעים, תיקו, בסיס חישוב)', async () => {
    // כל מקרה: [כלל, בסיס, מינימום, בעד, נגד, נמנע, זכאיות, צפוי]
    const cases = [
      ['simple', 'valid', 0, 3, 2, 0, 5, 'approved'],
      ['simple', 'valid', 0, 2, 3, 0, 5, 'rejected'],
      ['simple', 'valid', 0, 2, 2, 1, 5, 'tie'],
      ['simple', 'valid', 0, 2, 1, 2, 5, 'approved'],        // נמנעים לא נספרים
      ['simple', 'cast', 0, 2, 1, 2, 5, 'no_majority'],      // נמנעים נספרים בבסיס: 2 מתוך 5 אינו רוב
      ['simple', 'eligible', 0, 3, 0, 0, 5, 'approved'],     // 3 מתוך 5 זכאיות
      ['simple', 'eligible', 0, 2, 0, 0, 5, 'no_majority'],
      ['all_eligible', 'valid', 0, 3, 0, 0, 6, 'no_majority'], // 3 מתוך 6 אינו יותר מ-50%
      ['all_eligible', 'valid', 0, 4, 1, 0, 6, 'approved'],
      ['two_thirds', 'valid', 0, 4, 2, 0, 6, 'approved'],    // 4/6 = 66.67%
      ['two_thirds', 'valid', 0, 3, 2, 0, 6, 'no_majority'],
      ['three_quarters', 'valid', 0, 3, 1, 0, 6, 'approved'], // 75%
      ['three_quarters', 'valid', 0, 4, 2, 0, 6, 'no_majority'],
      ['unanimous', 'valid', 0, 4, 0, 2, 6, 'approved'],     // נמנעים לא פוגעים בפה אחד
      ['unanimous', 'cast', 0, 4, 0, 2, 6, 'no_majority'],
      ['unanimous', 'valid', 0, 4, 1, 0, 6, 'no_majority'],
      ['custom', 'valid', 0, 3, 2, 0, 6, 'no_majority'],     // 60% < 65
      ['simple', 'valid', 50, 2, 0, 0, 6, 'no_quorum'],      // השתתפות 33% < 50%
      ['simple', 'valid', 50, 3, 0, 0, 6, 'approved'],       // 50% בדיוק מספיק
      ['simple', 'valid', 0, 0, 0, 0, 5, 'no_majority'],
    ];
    for (const [rule, basis, min, y, n, ab, el, exp] of cases) {
      const apts = VT.ids.slice(0, el > 6 ? 6 : el);
      const ids = el <= 6 ? apts : apts;
      const v = await poll({ title: `חישוב ${rule}/${basis}`, majority_rule: rule, majority_basis: basis, min_participation_pct: min,
                             majority_custom_pct: rule === 'custom' ? 65 : null }, ids.slice(0, Math.min(el, 6)));
      // מדמים זכאיות נוספות שלא הצביעו
      const pv = await pub(v.id); const names = ['701', '702', '703', '704', '705', '706'];
      let k = 0;
      for (let i = 0; i < y; i++) await cast(VT.tok[names[k++]], pv.id, [optId(pv, 'yes')]);
      for (let i = 0; i < n; i++) await cast(VT.tok[names[k++]], pv.id, [optId(pv, 'no')]);
      for (let i = 0; i < ab; i++) await cast(VT.tok[names[k++]], pv.id, [optId(pv, 'abstain')]);
      const cl = await A('admin_poll_close', { p_id: pv.id, p_reason: 'סגירת בדיקה' });
      assert.equal(cl.outcome, exp, `${rule}/${basis} min=${min} ${y}-${n}-${ab} מתוך ${el}`);
    }
  });

  await test('הצבעות: סוגים נוספים – בחירה יחידה, בחירה מרובה, סקר, ספקים, תאריך', async () => {
    const opts = [{ label: 'חברה א', price: 1000, details: 'הצעה', url: 'https://example.com/a' }, { label: 'חברה ב', price: 900 }, { label: 'חברה ג' }];
    const v = await poll({ title: 'ספקים', poll_type: 'vendor', options: opts }); const pv = await pub(v.id);
    assert.equal(pv.options.filter((o) => o.role !== 'abstain').length, 3);
    const A_ = pv.options.find((o) => o.label === 'חברה א').id, B_ = pv.options.find((o) => o.label === 'חברה ב').id;
    await cast(VT.tok['701'], pv.id, [A_]); await cast(VT.tok['702'], pv.id, [B_]); await cast(VT.tok['703'], pv.id, [B_]);
    await cast(VT.tok['704'], pv.id, [B_]); await cast(VT.tok['705'], pv.id, [A_]);
    const cl = await A('admin_poll_close', { p_id: pv.id, p_reason: 'סגירת בדיקה' });
    assert.equal(cl.outcome, 'approved'); assert.equal(cl.options.find((o) => o.is_winner).label, 'חברה ב');
    // תיקו בין שתי אפשרויות
    const t = await poll({ title: 'תיקו', poll_type: 'single', options: [{ label: 'x' }, { label: 'y' }] }); const pt = await pub(t.id);
    await cast(VT.tok['701'], pt.id, [pt.options[0].id]); await cast(VT.tok['702'], pt.id, [pt.options[1].id]);
    assert.equal((await A('admin_poll_close', { p_id: pt.id, p_reason: 'סגירת בדיקה' })).outcome, 'tie');
    // בחירה מרובה וסקר – ללא החלטה
    const m = await poll({ title: 'מרובה', poll_type: 'multi', options: [{ label: 'א' }, { label: 'ב' }, { label: 'ג' }] }); const pm = await pub(m.id);
    await cast(VT.tok['701'], pm.id, [pm.options[0].id, pm.options[1].id]);
    await rejects(cast(VT.tok['702'], pm.id, [pm.options[0].id, pm.options.find((o) => o.role === 'abstain').id]), /נמנע/);
    await cast(VT.tok['702'], pm.id, [pm.options[1].id]);
    const cm = await A('admin_poll_close', { p_id: pm.id, p_reason: 'סגירת בדיקה' });
    assert.equal(cm.outcome, 'survey_done'); assert.equal(cm.is_decision, false);
    assert.equal(cm.options[1].count, 2); assert.equal(cm.options[0].count, 1);
    assert.equal(cm.options[1].pct, 100);   // אחוז מהדירות שהשתתפו
    // בחירת תאריך
    const dt = await poll({ title: 'אסיפה', poll_type: 'date', category: 'meeting', options: [{ label: '10/1 20:00' }, { label: '12/1 20:30' }] }); const pd = await pub(dt.id);
    await cast(VT.tok['701'], pd.id, [pd.options[1].id]);
    assert.equal((await A('admin_poll_close', { p_id: pd.id, p_reason: 'סגירת בדיקה' })).winner_label, '12/1 20:30');
    await rejects(poll({ title: 'חסר', poll_type: 'single', options: [{ label: 'רק אחת' }] }), /שתי אפשרויות/);
    await rejects(poll({ title: 'כפול', poll_type: 'single', options: [{ label: 'א' }, { label: 'א' }] }), /כפולות/);
    await rejects(poll({ title: 'קישור', poll_type: 'single', options: [{ label: 'א', url: 'javascript:alert(1)' }, { label: 'ב' }] }), /קישור לא תקין/);
    await rejects(poll({ title: 'קישור', attachments: [{ title: 'x', url: 'javascript:alert(1)' }] }), /קישור לא תקין/);
  });

  await test('הצבעות: חשאיות – אין קישור בין דירה לבחירה, אין חשיפת תוצאות לפני הסיום, אין תוכן ביומן', async () => {
    const v = await poll({ title: 'חשאית', secret: true }); const pv = await pub(v.id);
    const yes = optId(pv, 'yes'), no = optId(pv, 'no');
    await cast(VT.tok['701'], pv.id, [yes]); await cast(VT.tok['702'], pv.id, [no]); await cast(VT.tok['703'], pv.id, [yes]);
    assert.equal((await runSql(`select count(*) from poll_ballots where poll_id='${pv.id}' and apartment_id is not null`)).out.trim(), '0');
    const cols = (await runSql(`select column_name from information_schema.columns where table_name in ('poll_ballots','poll_ballot_choices') order by 1`)).out;
    assert.ok(!/resident|voted_at|created_at|name/.test(cols), 'בקלפי אין עמודות זיהוי או זמן: ' + cols);
    // הצבעה פעילה: התפלגות מוסתרת, השתתפות גלויה
    const live = await R('vote_get', { p_token: VT.tok['704'], p_id: pv.id });
    assert.equal(live.voted_n, 3); assert.equal(live.participation_pct, 50); assert.equal(live.results_visible, false);
    assert.ok(live.options.every((o) => o.count === undefined), 'אין מספרים לפני הסיום');
    const adm = await A('admin_poll_get', { p_id: pv.id });
    assert.ok(adm.options.every((o) => o.count === undefined), 'גם מנהל לא רואה התפלגות לפני הסיום');
    assert.equal(adm.apartments.filter((a) => a.voted).length, 3);
    assert.ok(adm.apartments.every((a) => !a.choice), 'אין בחירה לפי דירה בהצבעה חשאית');
    const cl = await A('admin_poll_close', { p_id: pv.id, p_reason: 'סגירת בדיקה' });
    assert.equal(cl.options.find((o) => o.role === 'yes').count, 2);
    assert.ok(cl.apartments.every((a) => !a.choice), 'גם אחרי הסיום אין בחירה לפי דירה');
    const res = await R('vote_get', { p_token: VT.tok['704'], p_id: pv.id });
    assert.ok(!JSON.stringify(res).includes('701'), 'מספרי דירות לא מופיעים במסך התוצאות');
    const log = (await runSql(`select string_agg(details::text, ' ') from activity_log where entity_id='${pv.id}'`)).out;
    assert.ok(!new RegExp(yes).test(log) && !new RegExp(no).test(log), 'מזהי אפשרויות לא ביומן');
    // הצבעה גלויה: מנהל רואה בחירה לפי דירה רק לאחר הסיום
    const o = await poll({ title: 'גלויה' }); const po = await pub(o.id);
    await cast(VT.tok['701'], po.id, [optId(po, 'yes')]);
    assert.ok((await A('admin_poll_get', { p_id: po.id })).apartments.every((a) => !a.choice), 'לפני הסיום אין חשיפה');
    const co = await A('admin_poll_close', { p_id: po.id, p_reason: 'סגירת בדיקה' });
    assert.equal(co.apartments.find((a) => a.number === '701').choice, 'בעד');
    assert.ok(!JSON.stringify(await R('vote_get', { p_token: VT.tok['702'], p_id: po.id })).includes('"choice"'), 'לדיירים אין בחירות לפי דירה');
  });

  await test('הצבעות: חשיפה חיה (כשהוגדר) והתפלגות מוסתרת כברירת מחדל', async () => {
    const v = await poll({ title: 'חיה', results_reveal: 'live' }); const pv = await pub(v.id);
    await cast(VT.tok['701'], pv.id, [optId(pv, 'yes')]);
    const g = await R('vote_get', { p_token: VT.tok['702'], p_id: pv.id });
    assert.equal(g.results_visible, true); assert.equal(g.options.find((o) => o.role === 'yes').count, 1);
    await A('admin_poll_cancel', { p_id: pv.id, p_reason: 'סיום בדיקה' });
  });

  await test('הצבעות: מניעת שינוי – שאלה/אפשרויות/זכאות/כללים נעולים לאחר פתיחה; תוצאה וקלפיות אינן ניתנות לעריכה', async () => {
    const v = await poll({ title: 'נעילה' }); const pv = await pub(v.id);
    await rejects(A('admin_poll_save', { p_id: pv.id, p: { title: 'שונה', closes_at: jer(DAY), eligible: VT.ids } }), /לא ניתן לערוך הצבעה שנפתחה/);
    for (const sql of [`update polls set title='x' where id='${pv.id}'`, `update polls set majority_rule='unanimous' where id='${pv.id}'`,
                       `update polls set secret = not secret where id='${pv.id}'`, `delete from poll_options where poll_id='${pv.id}'`,
                       `delete from poll_eligible where poll_id='${pv.id}'`, `delete from polls where id='${pv.id}'`]) {
      const r = await runSql(sql); assert.notEqual(r.code, 0, sql);
    }
    await cast(VT.tok['703'], pv.id, [optId(pv, 'yes')]);
    const cl = await A('admin_poll_close', { p_id: pv.id, p_reason: 'סגירת בדיקה' });
    for (const sql of [`update polls set outcome='rejected' where id='${pv.id}'`, `update polls set status='published' where id='${pv.id}'`,
                       `update polls set closes_at = closes_at + interval '1 day' where id='${pv.id}'`,
                       `update poll_ballot_choices set option_id = (select id from poll_options where poll_id='${pv.id}' and role='no')`,
                       `delete from poll_ballot_choices`, `delete from poll_ballots where poll_id='${pv.id}'`, `delete from poll_participation where poll_id='${pv.id}'`]) {
      const r = await runSql(sql); assert.notEqual(r.code, 0, sql);
    }
    await rejects(A('admin_poll_extend', { p_id: pv.id, p_closes_at: jer(5 * DAY), p_reason: 'ניסיון' }), /עדיין פתוחה/);
    await rejects(A('admin_poll_cancel', { p_id: pv.id, p_reason: 'ניסיון ביטול' }), /לא נסגרה|טרם נסגרה/);
    await rejects(A('admin_poll_delete_draft', { p_id: pv.id }), /טיוטה בלבד/);
    // אין ל-API שום דרך להצביע בשם דירה אחרת או להכניס קול כמנהל
    // הרשאות: דיירים אינם מגיעים לטבלאות ולפונקציות ניהול
    for (const fn of ['admin_poll_list', 'admin_poll_dashboard']) await rejects(R(fn, {}), /permission denied|אין הרשאה/);
    await rejects(R('_poll_finalize', { p_id: pv.id, p_how: 'auto', p_actor: 'x' }), /permission denied|אין הרשאה/);
    await rejects(R('_poll_sync', {}), /permission denied|אין הרשאה/);
    const direct = await runSql(`set role anon; select * from poll_ballots`); assert.notEqual(direct.code, 0);
    const direct2 = await runSql(`set role authenticated; select * from poll_participation`); assert.notEqual(direct2.code, 0);
    assert.equal(cl.outcome, 'approved');
  });

  await test('הצבעות: טיוטה, תזמון, שכפול, הארכה, ביטול, אימות סופי של הוועד, מחיקת דירה', async () => {
    const d = await poll({ title: 'טיוטה', opens_at: jer(DAY), closes_at: jer(3 * DAY) });
    assert.equal(d.phase, 'draft'); assert.equal(d.editable, true);
    const ed = await A('admin_poll_save', { p_id: d.id, p: { title: 'טיוטה ערוכה', closes_at: jer(3 * DAY), opens_at: jer(DAY), eligible: VT.ids } });
    assert.equal(ed.title, 'טיוטה ערוכה');
    assert.equal((await R('vote_overview', { p_token: VT.tok['701'] })).open.some((c) => c.id === d.id), false, 'טיוטה אינה גלויה לדיירים');
    const sch = await pub(d.id); assert.equal(sch.phase, 'scheduled');
    await rejects(cast(VT.tok['701'], sch.id, [optId(sch, 'yes')]), /טרם נפתחה/);
    assert.equal((await R('vote_overview', { p_token: VT.tok['701'] })).open.some((c) => c.id === d.id), false, 'מתוזמנת אינה גלויה');
    const e2 = await A('admin_poll_save', { p_id: sch.id, p: { title: 'מתוזמנת ערוכה', closes_at: jer(4 * DAY), opens_at: jer(DAY), eligible: VT.ids } });
    assert.equal(e2.title, 'מתוזמנת ערוכה', 'מתוזמנת שטרם נפתחה ניתנת לעריכה');
    const dup = await A('admin_poll_duplicate', { p_id: sch.id }); assert.equal(dup.status, 'draft'); assert.match(dup.title, /^העתק/);
    await A('admin_poll_delete_draft', { p_id: dup.id });
    await rejects(A('admin_poll_save', { p_id: null, p: { title: 'a' } }), /כותרת/);
    await rejects(A('admin_poll_save', { p_id: null, p: { title: 'כותרת', closes_at: jer(DAY), opens_at: jer(2 * DAY) } }), /אחרי מועד הפתיחה/);
    await rejects(A('admin_poll_publish', { p_id: (await poll({ title: 'בלי תאריך', closes_at: null })).id }), /מועד סיום/);
    // הארכה
    const v = await poll({ title: 'להארכה', closes_at: jer(DAY) }); const pv = await pub(v.id);
    await rejects(A('admin_poll_extend', { p_id: pv.id, p_closes_at: jer(2 * DAY), p_reason: '' }), /סיבה/);
    await rejects(A('admin_poll_extend', { p_id: pv.id, p_closes_at: jer(HOUR), p_reason: 'סיבה טובה' }), /מאוחר/);
    const ex = await A('admin_poll_extend', { p_id: pv.id, p_closes_at: jer(2 * DAY), p_reason: 'רוב הדיירים טרם הצביעו' });
    assert.equal(ex.extended_count, 1); assert.ok(new Date(ex.closes_at) > new Date(ex.original_closes_at));
    // ביטול דורש הסבר ושומר את הרשומה בארכיון
    await cast(VT.tok['701'], pv.id, [optId(pv, 'yes')]);
    await rejects(A('admin_poll_cancel', { p_id: pv.id, p_reason: 'ab' }), /הסבר/);
    const cn = await A('admin_poll_cancel', { p_id: pv.id, p_reason: 'נפל פגם בניסוח השאלה' });
    assert.equal(cn.outcome, 'cancelled');
    const res = await R('vote_get', { p_token: VT.tok['701'], p_id: pv.id });
    assert.equal(res.cancel_reason, 'נפל פגם בניסוח השאלה'); assert.equal(res.results_visible, false);
    assert.equal(Number((await runSql(`select count(*) from poll_participation where poll_id='${pv.id}'`)).out), 1, 'קולות שנקלטו נשמרים בארכיון');
    // אימות סופי של הוועד
    const f = await poll({ title: 'אימות סופי', require_final: true }); const pf = await pub(f.id);
    await cast(VT.tok['701'], pf.id, [optId(pf, 'yes')]); await cast(VT.tok['702'], pf.id, [optId(pf, 'yes')]);
    await runSql(`alter table polls disable trigger polls_guard; update polls set opens_at = now() - interval '2 hours', closes_at = now() - interval '1 hour' where id='${pf.id}'; alter table polls enable trigger polls_guard;`);
    const pend = await R('vote_get', { p_token: VT.tok['703'], p_id: pf.id });
    assert.equal(pend.outcome, 'pending_final'); assert.equal(pend.outcome_label, 'ממתין לאימות סופי של הוועד');
    await rejects(cast(VT.tok['703'], pf.id, [optId(pf, 'yes')]), /הסתיימה/);
    const fin = await A('admin_poll_finalize', { p_id: pf.id, p_note: 'אושר בישיבת ועד' });
    assert.equal(fin.outcome, 'approved'); assert.equal(fin.outcome_label, 'ההצעה אושרה');
    // מעקב ביצוע החלטה
    await rejects(A('admin_poll_set_exec', { p_id: pf.id, p_status: 'weird', p_note: '' }), /סטטוס/);
    const ex2 = await A('admin_poll_set_exec', { p_id: pf.id, p_status: 'in_progress', p_note: 'נשלחה הזמנה לספק', p_est_date: '2027-02-01', p_docs: [{ title: 'הצעת מחיר', url: 'https://example.com/q.pdf' }] });
    assert.equal(ex2.exec.status, 'in_progress'); assert.equal(ex2.exec.updates.length, 1);
    const ov = await R('vote_overview', { p_token: VT.tok['703'] });
    assert.ok(ov.decisions.some((c) => c.id === pf.id && c.exec.status === 'in_progress'));
    assert.ok(ov.history.some((c) => c.id === pf.id) && ov.history.some((c) => c.id === pv.id));
    const dash = await A('admin_poll_dashboard', {});
    assert.ok(dash.approved_open >= 1 && dash.finished >= 1);
    // דירה שהשתתפה בהצבעה אינה ניתנת למחיקה
    await rejects(A('admin_delete_apartment', { p_id: VT.ids[0] }), /השתתפה בהצבעה|הוגדרה כזכאית|הזמנות/);
  });

  await test('הצבעות: מונה הצבעות ממתינות, מיון (ממתינות ראשונות) והצבעות שלי', async () => {
    const base = await R('vote_pending_count', { p_token: VT.tok['706'] });
    const a1 = await pub((await poll({ title: 'ממתינה א', closes_at: jer(5 * DAY) })).id);
    const a2 = await pub((await poll({ title: 'ממתינה ב', closes_at: jer(1 * DAY) })).id);
    assert.equal(await R('vote_pending_count', { p_token: VT.tok['706'] }), base + 2);
    await cast(VT.tok['706'], a2.id, [optId(a2, 'yes')]);
    assert.equal(await R('vote_pending_count', { p_token: VT.tok['706'] }), base + 1);
    const ov = await R('vote_overview', { p_token: VT.tok['706'] });
    assert.equal(ov.pending, base + 1);
    const idx = (id) => ov.open.findIndex((c) => c.id === id);
    assert.ok(idx(a1.id) < idx(a2.id), 'ממתינה לפני שהצבעתי');
    assert.ok(ov.mine.some((c) => c.id === a2.id && c.my.voted));
    assert.equal(await R('vote_pending_count', { p_token: 'zzzzzzzzzzzzzzzzzzzzzzzz' }), 0);
  });

  await test('הצבעות: גיבוי ושחזור כוללים הצבעות, ללא מחיקת נתונים', async () => {
    const before = Number((await runSql(`select count(*) from polls`)).out);
    const ballots = Number((await runSql(`select count(*) from poll_ballots`)).out);
    const bak = await A('admin_export_backup');
    assert.ok(bak.tables.polls.length === before && bak.tables.poll_ballots.length === ballots);
    assert.ok(!JSON.stringify(bak).includes('"secret":"'), 'מפתח ה-HMAC אינו בגיבוי');
    const c = await A('admin_restore_backup', { p: bak });
    assert.equal(c.polls, before); assert.equal(c.poll_ballots, ballots);
    assert.equal(Number((await runSql(`select count(*) from polls`)).out), before);
    assert.equal((await R('get_public_config')).voting_enabled, true);
  });

  console.log(`\nסיכום: ${passed} עברו, ${failed} נכשלו`);
  if (failed) { for (const [n, e] of failures) console.log('\n✘', n, '\n', e.stack || e); process.exit(1); }
})().catch((e) => { console.error(e); process.exit(1); });
