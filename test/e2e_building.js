// בדיקת דפדפן מקצה לקצה לניהול הבניין והאזור האישי.
// דורש: npm run dev:db  ואז  npm run dev  (שרת פיתוח על 8787), ו-Playwright מותקן.
// הרצה:  node test/e2e_building.js
const { chromium } = require('playwright');
const BASE = process.env.BASE || 'http://localhost:8787/';
let passed = 0, failed = 0;
const check = (name, ok, extra = '') => { if (ok) { passed++; console.log('  ✔', name); } else { failed++; console.log('  ✘', name, extra); } };

(async () => {
  const b = await chromium.launch();
  const errors = [];
  const ctx = async (w = 390, h = 844) => { const c = await b.newContext({ viewport: { width: w, height: h }, locale: 'he-IL' }); const p = await c.newPage();
    p.on('pageerror', (e) => errors.push(e.message)); p.on('console', (m) => { if (m.type() === 'error') errors.push(m.text()); }); return p; };
  const email = `e2e${Date.now()}@test.il`;

  // 1. דייר נרשם
  const r = await ctx();
  await r.goto(BASE); await r.waitForSelector('#login-form');
  check('לא מחובר → מסך כניסה בטלפון וסיסמה', await r.locator('#login-form [name=email]').count() === 1);
  await r.click('.auth-card [data-act=atab][data-t=register]'); await r.waitForSelector('#reg-form');
  await r.click('#reg-form .seg label:has-text("שוכר")');
  await r.fill('[name=name]', 'בדיקה אוטומטית'); await r.fill('[name=apt]', '906'); await r.fill('[name=email]', email);
  await r.fill('[name=phone]', '0547770000'); await r.fill('[name=pw]', 'E2e#Pass1'); await r.fill('[name=pw2]', 'E2e#Pass1');
  await r.click('#reg-form [type=submit]'); await r.waitForSelector('.tiles');
  check('הרשמה → עמוד אישי', (await r.innerText('.home-hello')).includes('דירה 906'));
  check('חשבון חדש ממתין לאישור', (await r.innerText('#view')).includes('ממתין לאישור'));

  // 2. תשלומים ופניות מוצגים "בקרוב"; הפנייה נפתחת ישירות בשרת
  const soon = r.locator('.tiles .tile.soon');
  check('אריחי תשלומים ופניות באפור עם "בקרוב"', await soon.count() === 2 && (await soon.first().innerText()).includes('בקרוב'));
  check('אין חודשי ועד בית בעמוד הבית', await r.locator('#view .mchips').count() === 0);
  await r.evaluate(async () => { const { rpc } = await import('/js/api.js');
    await rpc('resident_ticket_create', { p_token: localStorage.getItem('n12_token'), p_category: 'תקלה', p_subject: 'דלת הכניסה לא ננעלת', p_body: 'הדלת הראשית נשארת פתוחה' }); });

  // 3. ועד: אישור דייר, תשלום וקבלה, מענה לפנייה
  const a = await ctx(1366, 900);
  await a.goto(BASE + 'admin.html'); await a.fill('#lf-email', 'admin@nemal12.test'); await a.fill('#lf-pass', 'test1234'); await a.click('#lf [type=submit]');
  await a.waitForSelector('.dash-grid');
  check('לוח בקרה מציג מצב כספי', (await a.innerText('#page')).includes('יתרה בקופה'));
  const ver = a.locator(`[data-act=dashverify][data-name="בדיקה אוטומטית"]`);
  check('הדייר מופיע בממתינים לאישור', await ver.count() === 1);
  await ver.click(); await a.click('.modal [data-yes]'); await a.waitForTimeout(600);
  await a.goto(BASE + 'admin.html#/incomes'); await a.waitForSelector('[data-act=incnew]'); await a.click('[data-act=incnew]');
  await a.waitForSelector('#incf');
  const apt = await a.locator('#incf [name=apartment_id] option:has-text("דירה 906")').getAttribute('value');
  await a.selectOption('#incf [name=apartment_id]', apt); await a.waitForTimeout(300);
  await a.selectOption('#incf [name=resident_id]', { label: 'בדיקה אוטומטית (שוכר)' });
  await a.click('#mpick label:not(.paid) >> nth=0'); await a.click('#mpick label:not(.paid) >> nth=1');
  await a.fill('#incf [name=amount]', '500'); await a.click('#incf [type=submit]');
  await a.waitForSelector('.receipt'); const rc = await a.innerText('.receipt');
  check('תשלום ועד בית מפיק קבלה עם החודשים והסכום', rc.includes('500') && rc.includes('דמי ועד בית'));
  check('קבלה – כפתורי הדפסה ווואטסאפ', await a.locator('.modal [data-rc=print]').count() === 1 && await a.locator('.modal a.btn-wa').count() === 1);
  await a.click('.modal [data-close] >> nth=0');
  await a.click('[data-act=inctab][data-t=matrix]'); await a.waitForSelector('.matrix');
  check('טבלת ועד בית שנתית', await a.locator('.matrix .mx.ok').count() >= 2);
  // הוצאה
  await a.goto(BASE + 'admin.html#/expenses'); await a.waitForSelector('[data-act=expnew]'); await a.click('[data-act=expnew] >> nth=0'); await a.waitForSelector('#expf');
  await a.fill('#expf [name=amount]', '120'); await a.fill('#expf [name=category]', 'תחזוקה ותיקונים'); await a.fill('#expf [name=payee]', 'מנעולן'); await a.fill('#expf [name=description]', 'תיקון מנעול');
  await a.click('#expf [type=submit]'); await a.waitForSelector('td:has-text("תיקון מנעול")');
  check('רישום הוצאה ידנית', true);
  await a.goto(BASE + 'admin.html#/reports'); await a.waitForSelector('.report');
  check('דוח חודשי כולל את ההוצאה וההכנסה', (await a.innerText('.report')).includes('תיקון מנעול') && (await a.innerText('.report')).includes('בדיקה אוטומטית'));
  await a.goto(BASE + 'admin.html#/tickets'); await a.waitForSelector('[data-act=topen]'); await a.click('tr:has-text("דלת הכניסה") [data-act=topen]');
  await a.waitForSelector('#tf'); await a.fill('#tf [name=reply]', 'המנעולן יגיע מחר'); await a.selectOption('#tf [name=status]', 'in_progress'); await a.click('.modal [data-send]');
  await a.waitForTimeout(600);

  // 4. עמודי קבלות ופניות מציגים "בקרוב"
  await r.goto(BASE + '#/receipts'); await r.waitForTimeout(400);
  check('עמוד קבלות מציג "בקרוב"', (await r.innerText('#view')).includes('בקרוב') && await r.locator('.rc-row').count() === 0);
  await r.goto(BASE + '#/tickets'); await r.waitForTimeout(400);
  check('עמוד פניות מציג "בקרוב"', (await r.innerText('#view')).includes('בקרוב'));
  // 5. שינוי סיסמה, יציאה וכניסה מחדש
  await r.goto(BASE + '#/profile'); await r.waitForSelector('#cpf');
  await r.fill('#cpf [name=old]', 'E2e#Pass1'); await r.fill('#cpf [name=pw]', 'E2e#Pass2'); await r.fill('#cpf [name=pw2]', 'E2e#Pass2'); await r.click('#cpf [type=submit]'); await r.waitForTimeout(700);
  await r.click('.userchip [data-act=logout]'); await r.waitForSelector('#login-form');
  await r.fill('#login-form [name=email]', '054-777-0000'); await r.fill('#login-form [name=pw]', 'E2e#Pass1'); await r.click('#login-form [type=submit]');
  await r.waitForSelector('#au-err:not(.hidden)'); check('סיסמה ישנה נדחית', true);
  await r.fill('#login-form [name=pw]', 'E2e#Pass2'); await r.click('#login-form [type=submit]'); await r.waitForSelector('.tiles');
  check('כניסה עם הסיסמה החדשה', true);
  // 6. מועדון דיירים עדיין עובד
  await r.goto(BASE + '#/calendar'); await r.waitForSelector('.cal button.day');
  check('לוח השנה של חדר הדיירים נטען', await r.locator('.cal button.day').count() > 27);
  await r.goto(BASE + '#/bylaws'); await r.waitForSelector('.bylaw');
  check('תקנוני הבניין כוללים את תקנון חדר הדיירים', (await r.innerText('#view')).includes('תקנון חדר הדיירים'));
  check('התקנונים סגורים כברירת מחדל', await r.locator('details.bylaw[open]').count() === 0);

  check('אין שגיאות בקונסול', errors.length === 0, JSON.stringify(errors));
  console.log(`\nסיכום: ${passed} עברו, ${failed} נכשלו`);
  await b.close();
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(1); });
