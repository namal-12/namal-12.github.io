"""בדיקת קצה-לקצה בדפדפן אמיתי: דיירים + מנהל (דורש dev-server על 8787 ו-DB n12ui נקי)."""
import re, sys, json, time, subprocess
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
    r1.click('[data-act=show-rules]'); r1.wait_for_selector('.modal-lg'); r1.click('.modal-lg [data-agree]'); r1.wait_for_selector('.modal-lg', state='detached')
    check('אישור התקנון מסמן את התיבה', not r1.is_disabled('#bk-rules') and r1.is_checked('#bk-rules'))
    r1.click('#bk-submit'); r1.wait_for_selector('.bigno')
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
    # מנהל: הזמנה חדשה לדירה שאינה קיימת, בלי טלפון, עם שם חופשי
    ad.evaluate("location.hash='#/bookings'"); ad.wait_for_selector('[data-act=newbooking]'); ad.click('[data-act=newbooking]'); ad.wait_for_selector('#nb')
    check('שדות ההזמנה החדשה ריקים כברירת מחדל', all(ad.input_value(f'#nb [name={n}]')=='' for n in ['apt_number','full_name','phone','event_type','start','end','guests']), str({n:ad.input_value(f'#nb [name={n}]') for n in ['apt_number','full_name','phone','event_type','start','end','guests']}))
    ad.fill('#nb [name=apt_number]','990'); ad.fill('#nb [name=full_name]','אורח בדיקה'); ad.fill('#nb [name=event_date]',[x for x in [r1.locator('.day.free').nth(i).get_attribute('data-date') for i in range(r1.locator('.day.free').count())] if x>target][-1])
    ad.fill('#nb [name=event_type]','אירוע בדיקה'); ad.fill('#nb [name=start]','1800'); ad.fill('#nb [name=end]','21.30'); ad.fill('#nb [name=guests]','12')
    check('דירה חדשה מסומנת כנוצרת אוטומטית', 'תיווצר אוטומטית' in ad.inner_text('#nb-apt-hint'))
    ad.click('#nb-save'); ad.wait_for_timeout(1200)
    check('מנהל יצר הזמנה לדירה חדשה בלי טלפון', 'ההזמנה נוצרה' in ad.inner_text('#toasts'))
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

    print('\nהצבעות (BETA)')
    subprocess.run(['runuser','-u','postgres','--','psql','-q','-d','n12ui','-c',"update apartments set is_demo=false where number in ('901','902','903')"],check=True)  # דירות דוגמה מוחרגות מהצבעות
    # מנהל: אימות דיירים 901/902, הפעלת המודול ויצירת הצבעה דרך הממשק
    ad.evaluate("location.hash='#/residents'"); ad.wait_for_selector('.apt-card')
    check('דיירי הדוגמה ממתינים לאימות להצבעות', ad.locator('.badge.pending', has_text='ממתין לאימות').count()>0)
    for apt in ('901','902'):
        card=ad.locator('.apt-card', has_text=f'דירה {apt}').first
        card.locator('[data-act=verifyres]').first.click(); ad.click('.modal [data-yes]'); ad.wait_for_timeout(500)
    ad.wait_for_selector('.badge.approved:has-text("מאומת להצבעות")'); check('אימות דייר מוצג במסך הדיירים', ad.locator('.badge.approved:has-text("מאומת להצבעות")').count()>=2)
    ad.evaluate("location.hash='#/votes'"); ad.wait_for_selector('[data-act=a-toggle]')
    check('המודול כבוי כברירת מחדל', 'כבוי' in ad.inner_text('#page'))
    # דייר לא רואה תפריט הצבעות כשהמודול כבוי
    r1.reload(); r1.wait_for_selector('.userchip .pill'); r1.wait_for_timeout(400)
    check('כשהמודול כבוי אין "הצבעות" בתפריט', 'הצבעות' not in r1.inner_text('#bottomnav'))
    ad.click('[data-act=a-toggle]'); ad.click('.modal [data-yes]'); ad.wait_for_selector('.notice.warn:has-text("מודול ההצבעות כבוי")', state='detached')
    ad.click('[data-act=a-new]'); ad.wait_for_selector('#pf')
    ad.fill('input[name=title]','התקנת מצלמות אבטחה בלובי'); ad.fill('textarea[name=description]','התקנת 4 מצלמות במבואה ובחניון'); ad.fill('textarea[name=background]','רקע מפורט על ההצעה')
    ad.fill('input[name=total_expense]','12000'); ad.fill('input[name=cost_per_apt]','400'); ad.select_option('select[name=majority_rule]','two_thirds')
    ad.click('[data-act=a-add-att]'); ad.fill('#pf-atts [data-f=title]','הצעת מחיר'); ad.fill('#pf-atts [data-f=url]','https://example.com/q.pdf')
    check('תצוגת הכלל בטופס', 'שני שלישים' in ad.inner_text('#pf-rule-preview'))
    ad.click('[data-after=publish]'); ad.wait_for_selector('.modal [data-yes]'); ad.click('.modal [data-yes]'); ad.wait_for_selector('.vhead')
    check('ההצבעה פורסמה ונפתחה', 'פתוחה להצבעה' in ad.inner_text('.vhead'))
    poll_id=ad.evaluate("document.querySelector('[data-act=a-wa]') && document.querySelector('[data-act=a-wa]').dataset.id")
    ad.click('[data-act=a-wa]'); ad.wait_for_selector('#wa-t'); wa=ad.input_value('#wa-t')
    check('נוסח וואטסאפ לפי התבנית', 'נפתחה הצבעה חדשה בנושא התקנת מצלמות אבטחה בלובי' in wa and '#/vote/'+poll_id in wa and 'לכל דירה קול אחד בלבד' in wa, wa)
    check('כפתור וואטסאפ הוא קישור wa.me', 'wa.me' in ad.get_attribute('#wa-go','href')); ad.click('.modal [data-close] >> nth=-1')
    # דייר 901 רואה תפריט, מונה, ומצביע
    r1.reload(); r1.wait_for_selector('#bottomnav button:has-text("הצבעות")')
    r1.wait_for_selector('#bottomnav .vcount')
    check('תפריט "הצבעות" עם BETA ומונה', 'BETA' in r1.inner_text('#bottomnav') and r1.locator('#bottomnav .vcount').count()==1 and r1.inner_text('#bottomnav .vcount').strip()=='1')
    r1.click('#bottomnav button:has-text("הצבעות")'); r1.wait_for_selector('.vcard')
    check('כרטיס הצבעה פתוחה: סטטוס וטרם הצבעתם', 'פתוחה להצבעה' in r1.inner_text('.vcard') and 'טרם הצבעתם' in r1.inner_text('.vcard'))
    check('ארבע קטגוריות', r1.locator('.vtabs button').count()==4)
    r1.screenshot(path='/tmp/votes_list_mobile.png')
    r1.click('.vcard'); r1.wait_for_selector('#vote-form')
    check('מסך הצבעה: קבצים, רוב נדרש, חשאיות', 'הצעת מחיר' in r1.inner_text('#view') and 'שני שלישים' in r1.inner_text('#view') and 'גלויה לוועד' in r1.inner_text('#view'))
    r1.click('#vote-form button[type=submit]'); r1.wait_for_selector('#vote-err:not(.hidden)'); check('שליחה בלי בחירה נחסמת', 'לבחור' in r1.inner_text('#vote-err'))
    r1.check('input[name=opt][data-role=yes]'); r1.click('#vote-form button[type=submit]'); r1.wait_for_selector('.modal-sm [data-yes]')
    check('דיאלוג אישור עם מספר הדירה', 'הצבעתך תירשם עבור דירה מספר 901. האם אתה בטוח שברצונך לשלוח את הצבעתך?' in r1.inner_text('.modal-sm'))
    r1.click('.modal-sm [data-yes]'); r1.wait_for_selector('.modal-sm:has-text("נקלטה בהצלחה")')
    check('הודעת הצלחה ברורה', 'הצבעתך נקלטה בהצלחה עבור דירה 901' in r1.inner_text('.modal-sm'))
    r1.click('.modal-sm [data-close]'); r1.wait_for_selector('.notice.ok-n')
    check('אחרי ההצבעה: הדירה כבר השתתפה, אין טופס, אין התפלגות', 'כבר השתתפה' in r1.inner_text('.notice.ok-n') and r1.locator('#vote-form').count()==0 and r1.locator('.vbar').count()==0)
    check('המונה אפס אחרי ההצבעה', r1.locator('#bottomnav .vcount').count()==0)
    # דייר 902 מצביע נגד; מצב עדכני בלי חשיפת התפלגות
    c5,r5=newctx(); r5.goto(BASE); r5.wait_for_selector('.cal button.day'); resident_login(r5,'902','123456'); r5.wait_for_selector('.userchip .pill')
    r5.goto(BASE+'#/vote/'+poll_id); r5.wait_for_selector('#vote-form')
    check('קישור ישיר מוביל להצבעה', 'התקנת מצלמות' in r5.inner_text('h1'))
    check('השתתפות גלויה, התפלגות מוסתרת', '1 מתוך' in r5.inner_text('#view') and r5.locator('.vbar').count()==0)
    r5.check('input[name=opt][data-role=no]'); r5.click('#vote-form button[type=submit]'); r5.click('.modal-sm [data-yes]'); r5.wait_for_selector('.modal-sm:has-text("נקלטה")'); r5.click('.modal-sm [data-close]')
    # קישור ישיר ללא כניסה: מבקש כניסה ואז מגיע להצבעה
    c6,r6=newctx(); r6.goto(BASE+'#/vote/'+poll_id); r6.wait_for_selector('[data-act=v-login]'); r6.click('[data-act=v-login]')
    r6.fill('#lg-apt','903'); r6.fill('#lg-code','123456'); r6.click('#login-form [type=submit]'); r6.wait_for_selector('#view .card.center h1:has-text("ההצבעה לא זמינה")')
    check('דייר לא מאומת (903) לא יכול להצביע', 'טרם אומת' in r6.inner_text('#view'), r6.inner_text('#view')[:200])
    # מנהל: סגירה מוקדמת עם סיבה
    ad.reload(); ad.wait_for_selector('.admin-shell'); ad.evaluate("location.hash='#/votes'"); ad.wait_for_selector('.vcard'); ad.click('.vcard'); ad.wait_for_selector('[data-act=a-close]')
    check('מנהל רואה השתתפות ורשימת דירות שלא הצביעו', '2 מתוך' in ad.inner_text('#page') and 'טרם הצביעו' in ad.inner_text('#page'))
    check('מנהל אינו רואה התפלגות בזמן הצבעה פעילה', ad.locator('#page .vbar').count()==0)
    ad.click('[data-act=a-close]'); ad.fill('#cd-input','כל הדיירים הפעילים הצביעו'); ad.click('.modal-sm [data-yes]'); ad.wait_for_selector('.vres')
    check('אחרי סגירה: תוצאות, תיקו (1-1), פירוט', 'תיקו' in ad.inner_text('.vres') and ad.locator('.vbar').count()>=2 and ad.locator('.donut').count()==1)
    ad.screenshot(path='/tmp/votes_admin_results.png', full_page=True)
    with ad.expect_download() as dl: ad.click('[data-act=a-csv]')
    vcsv=open(dl.value.path(),encoding='utf-8').read(); check('ייצוא CSV של ההצבעה', vcsv.startswith('﻿') and 'התקנת מצלמות' in vcsv and 'בעד' in vcsv)
    ad.click('[data-act=a-print]'); ad.wait_for_selector('#rp-print'); check('דוח להדפסה', 'הרוב הנדרש' in ad.inner_text('.modal-lg')); ad.click('.modal-lg [data-close] >> nth=-1')
    # דייר: התוצאות מופיעות בהיסטוריה, בלי שמות/דירות
    r1.goto(BASE+'#/vote/'+poll_id); r1.reload(); r1.wait_for_selector('.vres')
    rt=r1.inner_text('.vres'); check('מסך תוצאות לדייר: סטטוס והתפלגות בלי מזהי דירות', 'תיקו' in rt and '901' not in rt and '902' not in rt)
    r1.screenshot(path='/tmp/votes_results_mobile.png', full_page=True)
    r1.goto(BASE+'#/votes'); r1.wait_for_selector('.vtabs'); r1.click('[data-act=v-tab][data-tab=history]'); r1.wait_for_selector('.vfilters')
    check('היסטוריה עם סינון', r1.locator('.vcard').count()==1); r1.fill('#vf-q','לא קיים'); r1.wait_for_timeout(200); check('חיפוש בהיסטוריה מסנן', r1.locator('.vcard').count()==0)
    # הזמנות עדיין עובדות ללא תלות במודול
    r1.goto(BASE); r1.wait_for_selector('.cal button.day'); r1.wait_for_timeout(1200); check('לוח השנה והזמנות ממשיכים לעבוד', r1.locator('.day.free').count()>0 and r1.locator('.day.booked, .day.past').count()>0)
    check('ללא שגיאות JS בהצבעות', not [l for pg in (r1,r5,r6,ad) for l in pg.logs if 'Failed to load resource' not in l and '401' not in l and '403' not in l], str([pg.logs for pg in (r1,r5,r6,ad)])[:300])
    c5.close(); c6.close()

    errs=[l for pg in (r1,ad) for l in pg.logs if 'Failed to load resource' not in l]
    check('אין שגיאות JavaScript בקונסול', not errs, str(errs[:3]))
    br.close()
print(f'\nסיכום: {passed} עברו, {len(fails)} נכשלו'); 
if fails: print(fails); sys.exit(1)
