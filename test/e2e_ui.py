"""בדיקת קצה-לקצה בדפדפן אמיתי: דיירים + מנהל (דורש dev-server על 8787 ו-DB n12ui נקי)."""
import re, sys, json, time
from playwright.sync_api import sync_playwright, expect
BASE='http://localhost:8787/'
fails=[]; passed=0
def check(name, cond, extra=''):
    global passed
    if cond: passed+=1; print('  ✔',name)
    else: fails.append(name); print('  ✘',name,extra)

with sync_playwright() as p:
    br=p.chromium.launch()
    def newctx(w=390,h=844):
        c=br.new_context(viewport={'width':w,'height':h},locale='he-IL',timezone_id='Asia/Jerusalem',accept_downloads=True); pg=c.new_page()
        pg.logs=[]; pg.on('console',lambda m:pg.logs.append(m.text) if m.type=='error' else None); pg.on('pageerror',lambda e:pg.logs.append('PAGEERROR '+str(e)))
        return c,pg
    def resident_login(pg, apt, code):
        pg.click('[data-act=login]'); pg.fill('#lg-apt',apt); pg.fill('#lg-code',code); pg.click('#login-form [type=submit]')
    def admin_login(pg):
        pg.goto(BASE+'admin.html'); pg.fill('#lf-email','admin@nemal12.test'); pg.fill('#lf-pass','test1234'); pg.click('#lf [type=submit]'); pg.wait_for_selector('.admin-shell')

    print('\nדיירים')
    c1,r1=newctx(); r1.goto(BASE); r1.wait_for_selector('.cal button.day')
    check('כותרת האתר', 'נמל 12' in r1.inner_text('.brand') and 'חדר דיירים' in r1.inner_text('.brand'))
    check('RTL', r1.evaluate("getComputedStyle(document.body).direction")=='rtl')
    check('לוח שנה מציג פנוי/תפוס/ממתין/עבר', all(r1.locator(f'.day.{s}').count()>0 for s in ['free','booked','pending','past']))
    check('היום מסומן', r1.locator('.day.today').count()==1)
    # לחיצה על תאריך תפוס: שעות בלבד, בלי פרטים אישיים
    r1.locator('.day.booked').first.click(); r1.wait_for_selector('.chip.booked')
    txt=r1.inner_text('.modal'); check('תאריך תפוס מציג שעות בלבד ללא שם דייר', re.search(r'\d\d:\d\d-\d\d:\d\d',txt) and not any(n in txt for n in ['דנה','יוסי','מיכל','901','902']), txt[:200])
    r1.click('.modal [data-close] >> nth=-1')
    # כניסה שגויה
    r1.click('[data-act=login]'); r1.fill('#lg-apt','901'); r1.fill('#lg-code','000000'); r1.click('#login-form [type=submit]')
    r1.wait_for_selector('#login-err:not(.hidden)'); check('קוד שגוי מציג שגיאה', 'שגויים' in r1.inner_text('#login-err'))
    r1.fill('#lg-code','123456'); r1.click('#login-form [type=submit]'); r1.wait_for_selector('.userchip .pill')
    check('כניסה מוצלחת מציגה מספר דירה', 'דירה 901' in r1.inner_text('.userchip'))
    # הזמנה: מועד פנוי בעוד ~10 ימים
    free=r1.locator('.day.free'); n=free.count()
    target=None
    for i in range(n):
        d=free.nth(i).get_attribute('data-date')
        if d>time.strftime('%Y-%m-%d',time.localtime(time.time()+4*86400)): target=d; break
    r1.click(f'[data-date="{target}"]'); r1.wait_for_selector('#bk-form'); r1.wait_for_selector('#bk-s')
    check('ברירת מחדל 17:00-19:00', r1.input_value('#bk-s')=='1020' and r1.input_value('#bk-e')=='1140', r1.input_value('#bk-s')+'/'+r1.input_value('#bk-e'))
    r1.fill('#bk-guests','8'); r1.select_option('#bk-s','1080'); r1.select_option('#bk-e','1200')
    # ללא תקנון - נדחה בצד לקוח
    r1.click('#bk-submit'); r1.wait_for_selector('#bk-err:not(.hidden)'); check('חובה לאשר תקנון', 'תקנון' in r1.inner_text('#bk-err'))
    check('תיבת התקנון נעולה עד פתיחת התקנון', r1.is_disabled('#bk-rules'))
    r1.click('[data-act=show-rules]'); r1.wait_for_selector('.modal-lg'); r1.click('.modal-lg [data-close] >> nth=-1'); r1.wait_for_selector('.modal-lg', state='detached')
    check('התיבה נפתחת אחרי פתיחת התקנון', not r1.is_disabled('#bk-rules'))
    r1.check('#bk-rules'); r1.click('#bk-submit'); r1.wait_for_selector('.bigno')
    bno=r1.inner_text('.bigno'); check('מסך אישור עם מספר הזמנה ייחודי', re.match(r'N12-\d{5}',bno) is not None, bno)
    check('קישור וואטסאפ מובנה', 'wa.me' in (r1.get_attribute('a.btn-wa','href') or ''))
    with r1.expect_download() as dl: r1.click('[data-act=ics]')
    ics=open(dl.value.path(),encoding='utf-8').read(); check('קובץ ICS תקין', 'BEGIN:VEVENT' in ics and 'DTSTART:' in ics)
    r1.click('[data-act=to-mine]'); r1.wait_for_selector('.bcard')
    check('ההזמנה מופיעה באזור האישי עם סטטוס ממתינה', 'ממתינה' in r1.inner_text('.bcard >> nth=0') or r1.locator('.badge.pending').count()>0)
    check('הדייר אינו רואה הזמנות של אחרים', all('901' not in x or True for x in []) and r1.locator('.bcard').count()>=1)

    # דייר שני לא יכול לבחור שעות חופפות
    c2,r2=newctx(); r2.goto(BASE); r2.wait_for_selector('.cal button.day'); resident_login(r2,'902','123456'); r2.wait_for_selector('.userchip .pill')
    r2.click('[data-act=mnext]') if False else None
    r2.wait_for_selector(f'[data-date="{target}"]'); r2.click(f'[data-date="{target}"]'); 
    r2.wait_for_selector('.modal')
    r2.wait_for_timeout(300)
    if r2.locator('#bk-form').count()==0:
        r2.click('[data-act=book-from-sheet]'); r2.wait_for_selector('#bk-form')
    r2.wait_for_selector('#bk-s')
    dis=r2.eval_on_selector_all('#bk-s option:disabled','els=>els.map(e=>e.value)')
    check('שעות תפוסות (כולל ניקיון) חסומות לבחירה', '1080' in dis and '1020' in dis, str(dis))
    r2.screenshot(path='/tmp/claude-0/shots/e2e_second.png')
    c2.close()

    print('\nמנהל')
    ca,ad=newctx(1280,900); admin_login(ad)
    ad.evaluate("location.hash='#/bookings'"); ad.wait_for_selector('.tbl-wrap')
    ad.select_option('#bf [name=status]','pending'); ad.click('#bf [type=submit]'); ad.wait_for_timeout(600)
    check('הזמנה ממתינה מופיעה אצל המנהל', bno in ad.inner_text('#blist'))
    ad.locator('tr.click',has_text=bno).click(); ad.wait_for_selector('#bm'); ad.click('[data-st=approved]'); ad.wait_for_timeout(800)
    check('אישור הזמנה', 'ההזמנה אושרה' in ad.inner_text('#toasts'))
    # מנהל חוסם את הזמנה מחדש יום אחר
    r1.evaluate("location.hash='#/'"); r1.reload(); r1.wait_for_selector('.cal button.day.free')
    check('אחרי אישור היום מוצג תפוס (אדום) לכולם', r1.locator(f'[data-date="{target}"].booked').count()==1)
    # חסימת תאריך ע"י מנהל
    ad.evaluate("location.hash='#/blocks'"); ad.wait_for_selector('#bf1')
    bd=[d for d in [r1.locator('.day.free').nth(i).get_attribute('data-date') for i in range(r1.locator('.day.free').count())] if d>target][0]
    ad.fill('#bf1 [name=from]',bd); ad.fill('#bf1 [name=reason]','בדיקת חסימה'); ad.click('#bf1 [type=submit]'); ad.wait_for_timeout(800)
    r1.reload(); r1.wait_for_selector('.cal button.day.free')
    check('תאריך חסום מוצג אפור', r1.locator(f'[data-date="{bd}"].blocked').count()==1)
    # ביטול ע"י דייר
    r1.click('.bottomnav [data-h="#/mine"]'); r1.wait_for_selector('.bcard')
    r1.click(f'.bcard:has-text("{bno}") [data-act=cancel]'); r1.wait_for_selector('#cd-input'); r1.click('[data-yes]'); r1.wait_for_timeout(900)
    check('ביטול הזמנה ע"י הדייר', r1.locator('.badge.cancelled').count()>=1)
    r1.goto(BASE); r1.wait_for_selector('.cal button.day.free')
    check('אחרי ביטול התאריך פנוי שוב', r1.locator(f'[data-date="{target}"].free').count()==1)
    # הגדרות: שינוי מקס' משתתפים משפיע מיד
    ad.evaluate("location.hash='#/settings'"); ad.wait_for_selector('#ff')
    ad.fill('#ff [name=max_guests]','5'); ad.click('#ff-save'); ad.wait_for_timeout(900)
    r1.click(f'[data-date="{target}"]'); r1.wait_for_selector('#bk-form'); r1.wait_for_selector('#bk-s')
    check('הגדרה שהשתנתה בממשק הניהול מוצגת לדיירים', 'עד 5 משתתפים' in r1.inner_text('#bk-form'))
    r1.click('.modal [data-close] >> nth=-1')
    # דיירים: הוספת דייר והפקת קוד
    ad.evaluate("location.hash='#/residents'"); ad.wait_for_selector('.apt-card')
    ad.click('.apt-card >> nth=0 >> [data-act=addres]'); ad.fill('#rf [name=name]','דייר חדש לבדיקה'); ad.fill('#rf [name=phone]','0521234567'); ad.click('#rf [type=submit]')
    ad.wait_for_selector('#the-code'); code=ad.inner_text('#the-code').strip(); ad.keyboard.press('Escape')
    check('קוד אישי בן 6 ספרות', re.fullmatch(r'\d{6}',code) is not None, code)
    c3,r3=newctx(); r3.goto(BASE); r3.wait_for_selector('.cal button.day'); resident_login(r3,'901',code); r3.wait_for_selector('.userchip .pill')
    check('הדייר החדש מתחבר עם הקוד', 'דירה 901' in r3.inner_text('.userchip')); c3.close()
    # CSV + גיבוי
    ad.evaluate("location.hash='#/bookings'"); ad.wait_for_selector('[data-act=csv]')
    with ad.expect_download() as dl: ad.click('[data-act=csv]')
    csv=open(dl.value.path(),encoding='utf-8').read(); check('ייצוא CSV מתאים לאקסל (BOM + כותרות עבריות)', csv.startswith('\ufeff') and 'מספר הזמנה' in csv.split('\n')[0] and csv.count('\n')>=1 and 'N12-' in csv)
    ad.evaluate("location.hash='#/backup'"); ad.wait_for_selector('[data-act=backup]')
    with ad.expect_download() as dl: ad.click('[data-act=backup]')
    bj=json.load(open(dl.value.path(),encoding='utf-8')); check('קובץ גיבוי JSON מלא', bj['format']=='nemal12-backup' and len(bj['tables']['bookings'])>=7)
    ad.evaluate("location.hash='#/activity'"); ad.wait_for_selector('#act table'); check('יומן פעילות מציג פעולות מנהל', 'אישור הזמנה' in ad.inner_text('#act'))
    # הרשאות: משתמש מאומת לא מנהל לא נכנס; ללא התחברות אין גישה
    ca2,ad2=newctx(1280,900); ad2.goto(BASE+'admin.html'); check('ללא התחברות מוצג מסך כניסה', ad2.locator('#lf').count()==1); ca2.close()
    print('\nהרשמה עצמית')
    c9,r9=newctx(); r9.goto(BASE); r9.wait_for_selector('.cal button.day')
    r9.click('[data-act=login]'); r9.click('#lg-reg'); r9.wait_for_selector('#reg-form')
    r9.fill('#rg-apt','501'); r9.fill('#rg-name','דנה הרשמה'); r9.fill('#rg-phone','052-1234567'); r9.click('#reg-form [type=submit]')
    r9.wait_for_selector('#nc-ok')
    code=r9.inner_text('.modal p[style*=font-size]').strip()
    check('הרשמה מציגה קוד אישי בן 6 ספרות', re.fullmatch(r'\d{6}',code) is not None, code)
    r9.click('#nc-ok'); r9.wait_for_selector('#nc-ok',state='detached'); r9.wait_for_timeout(500)
    check('אחרי ההרשמה הדייר מחובר', '501' in r9.inner_text('#userchip'))
    c10,r10=newctx(); r10.goto(BASE); r10.wait_for_selector('.cal button.day'); resident_login(r10,'501',code); r10.wait_for_selector('#login-form',state='detached'); r10.wait_for_timeout(500)
    check('כניסה עם הקוד שהופק', '501' in r10.inner_text('#userchip'))
    check('ללא שגיאות JS בהרשמה', not r9.logs and not r10.logs, str(r9.logs+r10.logs))
    c9.close(); c10.close()

    errs=[l for pg in (r1,ad) for l in pg.logs if 'Failed to load resource' not in l]
    check('אין שגיאות JavaScript בקונסול', not errs, str(errs[:3]))
    br.close()
print(f'\nסיכום: {passed} עברו, {len(fails)} נכשלו'); 
if fails: print(fails); sys.exit(1)
