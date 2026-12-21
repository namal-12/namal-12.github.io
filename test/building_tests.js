// בדיקות שרת למודול ניהול הבניין (006): דיירים, כספים, קבלות, דוחות, תקנונים, פניות, פורטל דייר.
// הרצה:  node test/building_tests.js   (יוצר מסד בדיקות נקי n12b)
process.env.N12_DB = process.env.N12_DB_B || 'n12b';
const { rpc, runSql } = require('./pg-rpc');
const { execSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');

const ROOT = path.join(__dirname, '..');
const ADMIN = '11111111-1111-1111-1111-111111111111';
const A = (fn, args) => rpc(fn, args, { role: 'authenticated', sub: ADMIN });
const R = (fn, args) => rpc(fn, args, { role: 'anon' });

let passed = 0, failed = 0; const failures = [];
async function test(name, fn) {
  try { await fn(); passed++; console.log('  ✔', name); }
  catch (e) { failed++; failures.push([name, e]); console.log('  ✘', name, '\n     ', (e.message || e).toString().split('\n')[0]); }
}
async function rejects(p, re) {
  try { await p; } catch (e) { assert.match(e.message, re, `שגיאה לא צפויה: ${e.message}`); return e; }
  assert.fail(`היה צפוי להיכשל (${re}) אך הצליח`);
}

(async () => {
  console.log('מכין מסד נתונים נקי…');
  execSync(`runuser -u postgres -- psql -q -c "drop database if exists ${process.env.N12_DB}" -c "create database ${process.env.N12_DB}" 2>&1 || true`, { stdio: 'pipe' });
  for (const f of ['test/stub_supabase.sql', 'supabase/schema.sql', 'supabase/006_building_management.sql', 'supabase/007_resident_directory.sql', 'supabase/008_parking.sql', 'supabase/009_optional_email.sql', 'supabase/010_directory_names_only.sql']) {
    const r = await runSql(fs.readFileSync(path.join(ROOT, f), 'utf8'));
    if (r.code !== 0) { console.error(f, r.err); process.exit(1); }
  }
  await runSql(`insert into auth.users(id,email) values ('${ADMIN}','owner@test.il');
    insert into admins(user_id,name,role) values ('${ADMIN}','מנהל ראשי','owner');`);
  const today = (await R('get_public_config')).today;
  const year = Number(today.slice(0, 4)), ym = today.slice(0, 7);

  console.log('\nהרשאות');
  await test('טבלאות חדשות סגורות לגישה ישירה', async () => {
    for (const t of ['suppliers', 'expenses', 'incomes', 'bylaws', 'tickets', 'ticket_messages'])
      await rejects(runSql(`set role anon; select count(*) from ${t};`).then((r) => { if (r.code) throw new Error(r.err); }), /permission denied/);
  });
  await test('פונקציות ניהול חדשות סגורות לאנונימי', async () => {
    for (const fn of ['admin_overview', 'admin_suppliers_list', 'admin_incomes_list', 'admin_report', 'admin_tickets_list', 'admin_fee_matrix'])
      await rejects(R(fn, fn === 'admin_report' ? { p_from: today, p_to: today } : fn === 'admin_fee_matrix' ? { p_year: year } : {}), /permission denied/);
  });

  console.log('\nדירות ודיירים');
  let apt5, res5;
  await test('יצירת דירה עם קומה, אכלוס ודמי ועד; דייר עם סוג (בעלים/שוכר)', async () => {
    await A('admin_update_app_settings', { p: { fee_monthly_default: '250' } });
    apt5 = await A('admin_save_apartment', { p_id: null, p: { number: '5', floor: '2', occupancy: 'rented' } });
    const apt6 = await A('admin_save_apartment', { p_id: null, p: { number: '6', floor: '2', monthly_fee: '300' } });
    res5 = await A('admin_save_resident', { p_id: null, p: { apartment_id: apt5.id, full_name: 'שוכר חמש', phone: '0505555555', role: 'tenant' } });
    await A('admin_save_resident', { p_id: null, p: { apartment_id: apt5.id, full_name: 'בעלים חמש', phone: '0505555556', email: 'owner5@test.il', role: 'owner' } });
    const list = await A('admin_list_apartments');
    const a5 = list.find((a) => a.number === '5'), a6 = list.find((a) => a.number === '6');
    assert.equal(a5.occupancy, 'rented'); assert.equal(Number(a5.fee), 250); assert.equal(Number(a6.fee), 300);
    assert.deepEqual(a5.residents.map((r) => r.role), ['owner', 'tenant']);
    await rejects(A('admin_save_resident', { p_id: null, p: { apartment_id: apt6.id, full_name: 'כפול', email: 'OWNER5@test.il' } }), /כבר משויכת/);
    await rejects(A('admin_save_apartment', { p_id: null, p: { number: '7', occupancy: 'xx' } }), /אכלוס/);
  });

  console.log('\nפורטל דייר: הרשמה וכניסה');
  let tok5;
  await test('הרשמה עם אימייל וסיסמה משייכת לדייר קיים לפי טלפון', async () => {
    const r = await R('resident_signup', { p_apartment: '5', p_name: 'שוכר חמש', p_email: 'Tenant5@Test.il', p_phone: '050-5555555', p_password: 'Secret#2026', p_role: 'tenant' });
    assert.equal(r.ok, true, r.message); tok5 = r.token;
    const me = await R('resident_me', { p_token: tok5 });
    assert.equal(me.id, res5.id); assert.equal(me.email, 'tenant5@test.il'); assert.equal(me.role, 'tenant'); assert.equal(me.verified, false);
  });
  await test('סיסמה חלשה / אימייל תפוס נדחים', async () => {
    const w = await R('resident_signup', { p_apartment: '5', p_name: 'מישהו', p_email: 'x@test.il', p_phone: '0501231234', p_password: '1234' });
    assert.equal(w.error, 'weak_password');
    const t = await R('resident_signup', { p_apartment: '8', p_name: 'מישהו', p_email: 'tenant5@test.il', p_phone: '0501231234', p_password: 'Another#2026' });
    assert.equal(t.error, 'email_taken');
  });
  await test('כניסה באימייל וסיסמה; שגויה נדחית; נעילה אחרי 5 כשלונות', async () => {
    const ok = await R('resident_login_email', { p_email: 'TENANT5@test.il', p_password: 'Secret#2026' });
    assert.equal(ok.ok, true);
    const bad = await R('resident_login_email', { p_email: 'tenant5@test.il', p_password: 'nope-nope' });
    assert.equal(bad.error, 'bad_credentials');
    const none = await R('resident_login_email', { p_email: 'ghost@test.il', p_password: 'nope-nope' });
    assert.equal(none.message, bad.message);
    for (let i = 0; i < 5; i++) await R('resident_login_email', { p_email: 'lock@test.il', p_password: 'x'.repeat(9) });
    assert.equal((await R('resident_login_email', { p_email: 'lock@test.il', p_password: 'x'.repeat(9) })).error, 'locked');
  });
  await test('שינוי סיסמה דורש סיסמה נוכחית', async () => {
    await rejects(R('resident_change_password', { p_token: tok5, p_old: 'wrong', p_new: 'NewSecret#1' }), /הנוכחית שגויה/);
    assert.equal((await R('resident_change_password', { p_token: tok5, p_old: 'Secret#2026', p_new: 'NewSecret#1' })).ok, true);
    assert.equal((await R('resident_login_email', { p_email: 'tenant5@test.il', p_password: 'NewSecret#1' })).ok, true);
    assert.equal((await R('resident_me', { p_token: tok5 })).email, 'tenant5@test.il', 'הטוקן הנוכחי נשאר בתוקף');
  });
  await test('סיסמה זמנית מהוועד ואיפוס בקוד', async () => {
    const list = await A('admin_list_apartments');
    const owner = list.find((a) => a.number === '5').residents.find((r) => r.role === 'owner');
    const t = await A('admin_set_resident_password', { p_id: owner.id });
    assert.match(t.password, /^N12-/);
    assert.equal((await R('resident_login_email', { p_email: 'owner5@test.il', p_password: t.password })).ok, true);
    // איפוס בקוד: ללא Webhook – הודעה מתאימה
    assert.equal((await R('resident_forgot_password', { p_email: 'owner5@test.il' })).ok, false);
    await runSql(`update app_settings set value='https://example.invalid/hook' where key='notify_webhook_url'`);
    assert.equal((await R('resident_forgot_password', { p_email: 'owner5@test.il' })).ok, true);
    const code = (await runSql(`select payload->>'code' from notification_outbox where kind='password_reset' order by id desc limit 1`)).out.trim();
    assert.match(code, /^\d{6}$/);
    assert.equal((await R('resident_reset_password', { p_email: 'owner5@test.il', p_code: '000000', p_new: 'Reset#Pass1' })).ok, code === '000000');
    const ok = await R('resident_reset_password', { p_email: 'owner5@test.il', p_code: code, p_new: 'Reset#Pass1' });
    assert.equal(ok.ok, true); assert.ok(ok.token);
    assert.equal((await R('resident_reset_password', { p_email: 'owner5@test.il', p_code: code, p_new: 'Reset#Pass2' })).ok, false, 'קוד חד-פעמי');
  });

  console.log('\nספקים והוצאות');
  let sup;
  await test('ספק + הוצאה לפי ספק + הוצאה ידנית; מחיקת ספק עם הוצאות משביתה אותו', async () => {
    sup = await A('admin_supplier_save', { p_id: null, p: { name: 'חברת ניקיון', category: 'ניקיון', phone: '03-5555555' } });
    await A('admin_expense_save', { p_id: null, p: { expense_date: today, amount: '1200', category: 'ניקיון', supplier_id: sup.id, description: 'ניקיון חודשי' } });
    await A('admin_expense_save', { p_id: null, p: { expense_date: today, amount: 80.5, category: 'ציוד', payee: 'חנות', description: 'נורות' } });
    const s = (await A('admin_suppliers_list'))[0];
    assert.equal(Number(s.total), 1200); assert.equal(s.count, 1);
    const ex = await A('admin_expenses_list', { p_from: today, p_to: today });
    assert.equal(ex.length, 2); assert.ok(ex.some((e) => e.payee_label === 'חברת ניקיון'));
    await rejects(A('admin_expense_save', { p_id: null, p: { expense_date: today, amount: -5, description: 'x' } }), /סכום/);
    assert.equal(await A('admin_supplier_delete', { p_id: sup.id }), 'deactivated');
  });

  console.log('\nהכנסות וקבלות');
  let inc1;
  await test('תשלום ועד בית עם חודשים → מספר קבלה רץ ומצב חודשים', async () => {
    inc1 = await A('admin_income_save', { p_id: null, p: { kind: 'fee', apartment_id: apt5.id, resident_id: res5.id, income_date: today, amount: 750,
      periods: [`${year}-01`, `${year}-02`, `${year}-03`, `${year}-02`], method: 'transfer' } });
    assert.equal(inc1.receipt_no, 1); assert.deepEqual(inc1.periods, [`${year}-01`, `${year}-02`, `${year}-03`]);
    assert.equal(inc1.payer_name, 'שוכר חמש'); assert.equal(inc1.payer_email, 'tenant5@test.il');
    const inc2 = await A('admin_income_save', { p_id: null, p: { kind: 'other', source: 'השכרת גג לאנטנה', payer_name: 'סלולר בע"מ', income_date: today, amount: 1000 } });
    assert.equal(inc2.receipt_no, 2);
    await rejects(A('admin_income_save', { p_id: null, p: { kind: 'fee', apartment_id: apt5.id, income_date: today, amount: 10, periods: [] } }), /חודשים/);
    await rejects(A('admin_income_save', { p_id: null, p: { kind: 'other', income_date: today, amount: 10, payer_name: 'x' } }), /מקור/);
    const m = await A('admin_fee_matrix', { p_year: year });
    const a5 = m.apartments.find((a) => a.number === '5');
    assert.equal(a5.paid[`${year}-02`], 1); assert.ok(!a5.paid[`${year}-04`]);
  });
  await test('שליחת קבלה במייל נכנסת לתור; שליחה אוטומטית לפי ההגדרה', async () => {
    const r = await A('admin_receipt_email', { p_id: inc1.id });
    assert.ok(r.emailed_at);
    const q = JSON.parse((await runSql(`select payload from notification_outbox where kind='receipt' order by id desc limit 1`)).out);
    assert.equal(q.to, 'tenant5@test.il'); assert.equal(q.receipt.receipt_no, 1);
    await A('admin_update_app_settings', { p: { receipt_auto_email: '1' } });
    const n0 = Number((await runSql(`select count(*) from notification_outbox where kind='receipt'`)).out);
    await A('admin_income_save', { p_id: null, p: { kind: 'fee', apartment_id: apt5.id, resident_id: res5.id, income_date: today, amount: 250, periods: [`${year}-04`] } });
    assert.equal(Number((await runSql(`select count(*) from notification_outbox where kind='receipt'`)).out), n0 + 1);
  });
  await test('ביטול קבלה: נשמר המספר, לא נספר בדוחות ובמצב החודשים', async () => {
    const extra = await A('admin_income_save', { p_id: null, p: { kind: 'fee', apartment_id: apt5.id, income_date: today, amount: 250, periods: [`${year}-05`] } });
    await rejects(A('admin_income_void', { p_id: extra.id, p_reason: '' }), /סיבת/);
    const v = await A('admin_income_void', { p_id: extra.id, p_reason: 'נרשם בטעות' });
    assert.equal(v.voided, true);
    const m = await A('admin_fee_matrix', { p_year: year });
    assert.ok(!m.apartments.find((a) => a.number === '5').paid[`${year}-05`]);
  });

  console.log('\nדוחות ולוח בקרה');
  await test('דוח חודשי: סיכומים, קטגוריות ויתרה', async () => {
    await A('admin_update_app_settings', { p: { opening_balance: '500' } });
    const from = `${ym}-01`;
    const r = await A('admin_report', { p_from: from, p_to: today });
    assert.equal(Number(r.income), 750 + 1000 + 250);
    assert.equal(Number(r.expense), 1280.5);
    assert.equal(Number(r.balance_start), 500);
    assert.equal(Number(r.balance_end), 500 + 2000 - 1280.5);
    assert.equal(r.incomes.length, 3); assert.equal(r.expenses.length, 2);
    assert.equal(r.expense_by_category[0].category, 'ניקיון');
    assert.ok(r.income_by_source.some((s) => s.source === 'השכרת גג לאנטנה'));
  });
  await test('לוח בקרה: יתרה, גבייה החודש, חייבים, 12 חודשים', async () => {
    const d = await A('admin_overview');
    assert.equal(Number(d.balance), 500 + 2000 - 1280.5);
    assert.equal(d.months.length, 12);
    assert.ok('pending' in d && 'upcoming' in d, 'כולל נתוני הזמנות');
    const paidNow = [`${year}-01`, `${year}-02`, `${year}-03`, `${year}-04`].includes(ym);
    assert.equal(d.owing_month.some((a) => a.number === '5'), !paidNow);
    assert.ok(d.residents_pending.some((r) => r.full_name === 'שוכר חמש'));
  });

  console.log('\nפורטל דייר: קבלות, תקנונים ופניות');
  await test('קבלות מוצגות רק לדייר מאומת ורק של הדירה שלו', async () => {
    assert.equal((await R('resident_receipts', { p_token: tok5 })).verified, false);
    await A('admin_set_resident_verified', { p_id: res5.id, p_verified: true });
    const r = await R('resident_receipts', { p_token: tok5 });
    assert.equal(r.verified, true); assert.equal(r.receipts.length, 2, 'ללא קבלה מבוטלת וללא הכנסה של מקור אחר');
    assert.ok(r.receipts.every((x) => x.apartment_id === apt5.id));
    const h = await R('resident_home', { p_token: tok5 });
    assert.equal(h.paid[`${year}-01`], 1);
    const other = await R('resident_signup', { p_apartment: '9', p_name: 'דייר תשע', p_email: 'nine@test.il', p_phone: '0509999999', p_password: 'Nine#Pass99' });
    await runSql(`update residents set verified = true where email = 'nine@test.il'`);
    assert.equal((await R('resident_receipts', { p_token: other.token })).receipts.length, 0);
  });
  await test('תקנונים: רק מפורסמים מוצגים לדייר מחובר', async () => {
    await A('admin_bylaw_save', { p_id: null, p: { title: 'תקנון חניה', body: 'סעיף 1\nסעיף 2' } });
    await A('admin_bylaw_save', { p_id: null, p: { title: 'טיוטה', body: 'x', published: false } });
    const b = await R('resident_bylaws', { p_token: tok5 });
    assert.deepEqual(b.map((x) => x.title), ['תקנון חניה']);
    await rejects(R('resident_bylaws', { p_token: 'z'.repeat(40) }), /פג תוקף/);
  });
  await test('פנייה: דייר פותח → ועד עונה ומשנה סטטוס → דייר רואה; דירה אחרת לא רואה', async () => {
    const t = await R('resident_ticket_create', { p_token: tok5, p_category: 'תקלה', p_subject: 'נורה שרופה בלובי', p_body: 'הנורה ליד המעלית לא עובדת' });
    assert.equal(t.ticket_no, 1); assert.equal(t.status, 'open');
    const u = await A('admin_ticket_update', { p_id: t.id, p_reply: 'נטפל מחר', p_status: 'in_progress' });
    assert.equal(u.messages.length, 2); assert.equal(u.status, 'in_progress');
    const mine = await R('resident_tickets', { p_token: tok5 });
    assert.equal(mine[0].messages[1].body, 'נטפל מחר'); assert.ok(!('phone' in mine[0]));
    const nine = (await R('resident_login_email', { p_email: 'nine@test.il', p_password: 'Nine#Pass99' })).token;
    assert.equal((await R('resident_tickets', { p_token: nine })).length, 0);
    await rejects(R('resident_ticket_reply', { p_token: nine, p_id: t.id, p_body: 'hi' }), /לא נמצאה/);
    assert.equal((await A('admin_overview')).tickets_open, 1);
    assert.ok(Number((await runSql(`select count(*) from notification_outbox where kind='ticket_new'`)).out) >= 1);
  });

  await test('הרשמה מתחברת לדייר קיים לפי שם ומוחקת כפילות', async () => {
    const apt = await A('admin_save_apartment', { p_id: null, p: { number: '39' } });
    await A('admin_save_resident', { p_id: null, p: { apartment_id: apt.id, full_name: 'בת-אל שובל' } });
    await A('admin_save_resident', { p_id: null, p: { apartment_id: apt.id, full_name: 'בת אל  שובל' } });
    await A('admin_save_resident', { p_id: null, p: { apartment_id: apt.id, full_name: 'עמרי שובל' } });
    const r = await R('resident_signup', { p_apartment: '39', p_name: 'בת אל שובל', p_email: 'batel@test.il', p_phone: '0509111345', p_password: 'Batel#Pass1' });
    assert.equal(r.ok, true, r.message);
    const rows = (await A('admin_list_apartments')).find((a) => a.number === '39').residents;
    assert.equal(rows.length, 2, JSON.stringify(rows.map((x) => x.full_name)));
    const b = rows.find((x) => x.email === 'batel@test.il');
    assert.ok(b && b.has_account); assert.equal(b.full_name, 'בת אל שובל');
  });

  await test('הרשמה בלי אימייל וכניסה עם טלפון', async () => {
    const r = await R('resident_signup', { p_apartment: '44', p_name: 'בלי מייל', p_email: '', p_phone: '052-444-4444', p_password: 'NoMail#Pass1' });
    assert.equal(r.ok, true, r.message);
    const me = await R('resident_me', { p_token: r.token }); assert.equal(me.email, null);
    const l = await R('resident_login_email', { p_email: '0524444444', p_password: 'NoMail#Pass1' });
    assert.equal(l.ok, true, l.message);
    const bad = await R('resident_login_email', { p_email: '0524444444', p_password: 'wrong' });
    assert.equal(bad.error, 'bad_credentials'); assert.match(bad.message, /הטלפון/);
    const dup = await R('resident_signup', { p_apartment: '45', p_name: 'מישהו אחר', p_email: '', p_phone: '0524444444', p_password: 'Other#Pass12' });
    assert.equal(dup.error, 'phone_taken');
    const miss = await R('resident_signup', { p_apartment: '45', p_name: 'מישהו אחר', p_email: 'x@', p_phone: '0524444445', p_password: 'Other#Pass12' });
    assert.equal(miss.ok, false);
    await R('resident_update_profile', { p_token: r.token, p: { full_name: 'בלי מייל', phone: '0524444444', email: '' } });
  });

  console.log('\nאלפון דיירים');
  await test('אלפון: דייר לא מאומת לא רואה, דייר מאומת רואה ועורך רק את עצמו', async () => {
    const ed = await R('resident_signup', { p_apartment: '12', p_name: 'חבר ועד', p_email: 'owner@test.il', p_phone: '0521112222', p_password: 'Owner#Pass1' });
    const unv = await R('resident_directory', { p_token: ed.token });
    assert.equal(unv.verified, false); assert.equal(unv.apartments.length, 0);
    for (const id of (await runSql(`select string_agg(id::text, ',') from residents where lower(email) in ('owner@test.il','tenant5@test.il','nine@test.il')`)).out.trim().split(','))
      await A('admin_set_resident_verified', { p_id: id, p_verified: true });
    const d5 = await R('resident_directory', { p_token: tok5 });
    assert.equal(d5.verified, true); assert.equal(d5.can_edit_all, false);
    const nine = d5.apartments.find((a) => a.number === '9').residents[0];
    assert.equal(nine.phone, null, 'טלפון של שכן מוסתר כשלא שותף'); assert.equal(nine.email, null);
    assert.equal(nine.role, 'owner', 'בעלים/שוכר מוצג'); assert.equal(nine.can_edit, false); assert.equal(d5.apartments.find((a) => a.number === '9').occupancy, null, 'אכלוס מוסתר מדיירים');
    await rejects(R('resident_directory_save', { p_token: tok5, p_id: nine.id, p: { full_name: 'פריצה' } }), /רק את הפרטים שלך ושל מי שגר איתך/);
    await rejects(R('resident_directory_save', { p_token: tok5, p_id: null, p: { full_name: 'חדש', apartment: '77' } }), /רק ועד הבית/);
    const me = d5.apartments.find((a) => a.number === '5').residents.find((r) => r.mine);
    const pic = 'data:image/jpeg;base64,/9j/4AAQSkZJRg==';
    await R('resident_directory_save', { p_token: tok5, p_id: me.id, p: { full_name: 'שוכר חמש מעודכן', phone: '0505555555', parking: '14', photo: pic, role: 'owner' } });
    const after = await runSql(`select full_name||'|'||role||'|'||parking||'|'||(photo is not null) from residents where id='${me.id}'`);
    assert.equal(after.out.trim(), 'שוכר חמש מעודכן|tenant|14|true', 'דייר לא משנה לעצמו סוג דייר; חניה ותמונה נשמרות');
    await rejects(R('resident_directory_save', { p_token: tok5, p_id: me.id, p: { full_name: 'x y', photo: 'javascript:alert(1)' } }), /התמונה/);
    // בן דירה: אפשר לערוך שם/חניה/תמונה, לא טלפון
    const mate = (await runSql(`insert into residents(apartment_id, full_name, phone, role, code_hash) select apartment_id, 'שותפה בדירה', '0509990000', 'tenant', 'x' from residents where id='${me.id}' returning id`)).out.trim().split('\n')[0].trim();
    const dm = await R('resident_directory', { p_token: tok5 });
    assert.equal(dm.apartments.find((a) => a.number === '5').residents.find((r) => r.id === mate).can_edit, true);
    await R('resident_directory_save', { p_token: tok5, p_id: mate, p: { full_name: 'שותפה מעודכנת', parking: '15', phone: '0501111111', role: 'owner' } });
    assert.equal((await runSql(`select full_name||'|'||parking||'|'||phone||'|'||role from residents where id='${mate}'`)).out.trim(), 'שותפה מעודכנת|15|0509990000|tenant');
    const tokNine = (await R('resident_login_email', { p_email: 'nine@test.il', p_password: 'Nine#Pass99' })).token;
    const d9 = await R('resident_directory', { p_token: tokNine });
    const me9 = d9.apartments.find((a) => a.number === '5').residents.find((r) => r.id === me.id);
    assert.equal(me9.phone, null, 'טלפון לא מוצג לשכנים'); assert.equal(me9.parking, '14'); assert.equal(me9.photo, pic);
    assert.equal(d5.apartments.find((a) => a.number === '5').residents.find((r) => r.mine).email, 'tenant5@test.il', 'דייר רואה את הפרטים של עצמו');
  });
  await test('אלפון: דייר שהאימייל שלו של מנהל עורך, מוסיף ומוחק', async () => {
    const tok = (await R('resident_login_email', { p_email: 'owner@test.il', p_password: 'Owner#Pass1' })).token;
    const d = await R('resident_directory', { p_token: tok });
    assert.equal(d.can_edit_all, true);
    assert.equal(d.apartments.find((a) => a.number === '9').residents[0].phone, null, 'גם ועד לא רואה טלפונים באזור האישי');
    assert.equal((await R('resident_me', { p_token: tok })).is_committee, true);
    assert.equal((await R('resident_me', { p_token: tok5 })).is_committee, false);
    const n = await R('resident_directory_save', { p_token: tok, p_id: null, p: { full_name: 'דיירת חדשה', apartment: '88', phone: '0541234567', role: 'tenant' } });
    const nine = d.apartments.find((a) => a.number === '9').residents[0];
    const before9 = (await runSql(`select coalesce(phone,'')||'|'||coalesce(email,'') from residents where id='${nine.id}'`)).out.trim();
    await R('resident_directory_save', { p_token: tok, p_id: nine.id, p: { full_name: 'דייר תשע', role: 'tenant' } });
    assert.equal((await runSql(`select coalesce(phone,'')||'|'||coalesce(email,'') from residents where id='${nine.id}'`)).out.trim(), before9, 'עריכת שם לא מוחקת טלפון ואימייל');
    await rejects(R('resident_directory_save', { p_token: tok, p_id: nine.id, p: { full_name: 'דייר תשע', email: 'other@test.il' } }), /רק בניהול/);
    await rejects(R('resident_directory_delete', { p_token: tok, p_id: nine.id }), /רק בניהול/);
    assert.equal((await R('resident_directory_delete', { p_token: tok, p_id: n.id })).ok, true);
    await rejects(R('resident_directory_delete', { p_token: tok5, p_id: nine.id }), /רק ועד הבית/);
    const apt9 = d.apartments.find((a) => a.number === '9');
    await R('resident_directory_set_occupancy', { p_token: tok, p_apartment_id: apt9.id, p_occupancy: 'rented' });
    assert.equal((await R('resident_directory', { p_token: tok })).apartments.find((a) => a.number === '9').occupancy, 'rented');
    await rejects(R('resident_directory_set_occupancy', { p_token: tok5, p_apartment_id: apt9.id, p_occupancy: 'owner' }), /רק ועד הבית/);
    assert.equal((await A('admin_save_apartment', { p_id: null, p: { number: '901' } })).occupancy, 'unset', 'דירה חדשה: לא נבחר');
    const nw = await R('resident_directory_save', { p_token: tok, p_id: null, p: { full_name: 'דייר חניה', apartment: '82', parking: 'B-12, 13' } });
    let dd = await R('resident_directory', { p_token: tok });
    const a82 = dd.apartments.find((a) => a.number === '82');
    assert.equal(a82.residents.find((x) => x.id === nw.id).parking, 'B-12, 13');
    await R('resident_directory_set_parking', { p_token: tok, p_apartment_id: a82.id, p_parking: '77' });
    await rejects(R('resident_directory_set_parking', { p_token: tok5, p_apartment_id: a82.id, p_parking: '1' }), /רק ועד הבית/);
    assert.equal((await A('admin_list_apartments')).find((a) => a.number === '82').parking, '77');
    await A('admin_set_apartment_parking', { p_id: a82.id, p_parking: '  ' });
    assert.equal((await A('admin_list_apartments')).find((a) => a.number === '82').parking, null);
    const a903 = await A('admin_save_apartment', { p_id: null, p: { number: '903', parking: '5' } });
    assert.equal(a903.parking, '5');
  });

  console.log('\nגיבוי ושחזור');
  await test('גיבוי כולל את הטבלאות החדשות ושחזור שומר על מספור קבלות', async () => {
    const bak = await A('admin_export_backup');
    assert.ok(bak.tables.incomes.length >= 4 && bak.tables.tickets.length === 1 && bak.tables.suppliers.length === 1);
    await A('admin_restore_backup', { p: bak });
    const n = await A('admin_income_save', { p_id: null, p: { kind: 'other', source: 'תרומה', payer_name: 'שכן', income_date: today, amount: 50 } });
    assert.equal(n.receipt_no, Math.max(...bak.tables.incomes.map((i) => i.receipt_no)) + 1);
  });

  console.log(`\nסיכום: ${passed} עברו, ${failed} נכשלו`);
  if (failed) { for (const [n, e] of failures) console.log('\n✘', n, '\n', e.stack || e); process.exit(1); }
})().catch((e) => { console.error(e); process.exit(1); });
