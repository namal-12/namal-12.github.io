/**
 * נמל 12 | ניהול הבניין — חיווי ליומן גוגל ושליחת מיילים מהחשבון שלכם.
 * מקבל Webhook מהמערכת:
 *  - בכל הזמנה חדשה / אישור / עדכון / ביטול: מוסיף/מעדכן/מוחק אירוע ביומן ושולח לכם מייל.
 *  - receipt: שולח לדייר קבלה במייל (HTML).
 *  - ticket_new: שולח לכם מייל על פנייה חדשה / תגובה של דייר.
 *  - ticket_update: שולח לדייר עדכון על הפנייה שלו.
 *  - password_reset: שולח לדייר קוד לאיפוס סיסמה.
 * אחרי עדכון הקוד: Deploy ← Manage deployments ← עריכה (עיפרון) ← Version: New version ← Deploy (הכתובת נשארת זהה).
 *
 * הגדרה (חד-פעמית): ראו README ← "חיווי ליומן גוגל".
 * ב-Project Settings ← Script properties מגדירים:  SECRET = (אותו סוד שמוגדר בממשק הניהול)
 * אופציונלי: CALENDAR_ID = מזהה יומן ייעודי (ברירת מחדל: היומן הראשי שלכם)
 */
var TZ = 'Asia/Jerusalem';
var ADMIN_URL = 'https://namal-12.github.io/admin.html';
var PORTAL_URL = 'https://namal-12.github.io/';

function doPost(e) {
  var props = PropertiesService.getScriptProperties();
  var data;
  try { data = JSON.parse(e.postData.contents); } catch (err) { return out_({ ok: false, error: 'bad json' }); }
  var secret = props.getProperty('SECRET');
  if (!secret || data.secret !== secret) return out_({ ok: false, error: 'unauthorized' });

  var kind = data.kind || '';
  var p = data.payload || {};
  if (kind === 'receipt') return out_(receipt_(p));
  if (kind === 'ticket_new') return out_(ticketNew_(p));
  if (kind === 'ticket_update') return out_(ticketUpdate_(p));
  if (kind === 'password_reset') return out_(passwordReset_(p));

  var b = data.booking || {};
  if (!b.booking_no) return out_({ ok: false, error: 'no booking' });

  var cal = props.getProperty('CALENDAR_ID')
    ? CalendarApp.getCalendarById(props.getProperty('CALENDAR_ID'))
    : CalendarApp.getDefaultCalendar();
  var ev = find_(cal, b.booking_no);

  if (b.status === 'cancelled' || b.status === 'rejected') {
    if (ev) ev.deleteEvent();
    mail_(b, data.kind, b.status === 'rejected' ? 'נדחתה' : 'בוטלה');
    return out_({ ok: true, action: 'deleted' });
  }

  var start = at_(b.event_date, b.start_min), end = at_(b.event_date, b.end_min);
  var pending = b.status === 'pending';
  var title = (pending ? '⏳ ממתין לאישור · ' : '') + (b.facility_name || 'חדר דיירים') +
              ' · דירה ' + b.apt_number + ' · ' + (b.event_type || '');
  var desc = [
    'מספר הזמנה: ' + b.booking_no,
    'סטטוס: ' + (pending ? 'ממתין לאישור הוועד' : 'מאושר'),
    'שם: ' + b.full_name + ' (דירה ' + b.apt_number + ')',
    'טלפון: ' + b.phone,
    'סוג אירוע: ' + b.event_type,
    'משתתפים: ' + b.guests,
    b.notes ? 'הערות: ' + b.notes : ''
  ].filter(Boolean).join('\n');

  // יום מלא: אירוע של יום שלם, באדום. (הממתין לאישור מסומן בכותרת)
  if (ev) ev.deleteEvent();
  var day = at_(b.event_date, 0);
  if (b.full_day) {
    ev = cal.createAllDayEvent(title, day, { description: desc });
    ev.addPopupReminder(720);
  } else {
    ev = cal.createEvent(title, start, end, { description: desc });
    ev.addPopupReminder(60);
  }
  ev.setColor(CalendarApp.EventColor.RED);
  mail_(b, data.kind, null);
  return out_({ ok: true, action: ev ? 'upserted' : 'none' });
}

// בדיקה ידנית: הריצו את הפונקציה כדי לאשר הרשאות (פעם אחת) ולוודא שהיומן נגיש.
function authorize() {
  CalendarApp.getDefaultCalendar().getName();
  Logger.log('ההרשאות אושרו עבור: ' + Session.getEffectiveUser().getEmail());
}

function find_(cal, no) {
  no = String(no);
  var from = new Date(Date.now() - 30 * 864e5), to = new Date(Date.now() + 800 * 864e5);
  var list = cal.getEvents(from, to, { search: no });
  for (var i = 0; i < list.length; i++) {
    if ((list[i].getDescription() || '').indexOf('מספר הזמנה: ' + no) === 0) return list[i];
  }
  return null;
}

function at_(dateStr, min) {
  if (min >= 1440) {
    var d = Utilities.parseDate(dateStr + ' 00:00', TZ, 'yyyy-MM-dd HH:mm');
    return new Date(d.getTime() + 24 * 36e5 + (min - 1440) * 6e4);
  }
  var h = ('0' + Math.floor(min / 60)).slice(-2), m = ('0' + (min % 60)).slice(-2);
  return Utilities.parseDate(dateStr + ' ' + h + ':' + m, TZ, 'yyyy-MM-dd HH:mm');
}

function mail_(b, kind, cancelWord) {
  var to = Session.getEffectiveUser().getEmail();
  var what = cancelWord ? 'הזמנה ' + cancelWord
           : kind === 'booking_updated' ? 'הזמנה עודכנה'
           : b.status === 'pending' ? 'הזמנה חדשה (ממתינה לאישור)'
           : kind === 'booking_approved' && b.created_by !== 'resident' ? 'הזמנה נוצרה ע"י הוועד'
           : 'הזמנה חדשה';
  var d = b.event_date.split('-').reverse().join('/');
  var hh = function (m) { return ('0' + Math.floor(m / 60)).slice(-2) + ':' + ('0' + (m % 60)).slice(-2); };
  MailApp.sendEmail(to, 'חדר דיירים: ' + what + ' – דירה ' + b.apt_number + ', ' + d,
    what + '\n\nדירה ' + b.apt_number + ' – ' + b.full_name + ' (' + b.phone + ')\n' +
    d + ', ' + hh(b.start_min) + '-' + hh(b.end_min) + '\nסוג אירוע: ' + b.event_type +
    '\nמשתתפים: ' + b.guests + '\nמספר הזמנה: ' + b.booking_no +
    (b.status === 'pending' ? '\n\nלאישור או דחייה (נדרשת כניסת ועד):\n' : '\n\nלצפייה בהזמנה באתר הניהול:\n') +
    ADMIN_URL + '#/bookings/' + b.booking_no);
}

// ---------------------------------------------------------------- מיילים לדיירים
var MONTHS_ = ['ינואר', 'פברואר', 'מרץ', 'אפריל', 'מאי', 'יוני', 'יולי', 'אוגוסט', 'ספטמבר', 'אוקטובר', 'נובמבר', 'דצמבר'];
function esc_(s) { return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]; }); }
function money_(n) { return '₪' + Number(n || 0).toLocaleString('he-IL', { maximumFractionDigits: 2 }); }
function dmy_(s) { return String(s || '').slice(0, 10).split('-').reverse().join('/'); }
function periods_(list) {
  return (list || []).slice().sort().map(function (ym) { var a = ym.split('-'); return MONTHS_[Number(a[1]) - 1] + ' ' + a[0]; }).join(', ');
}
var METHODS_ = { transfer: 'העברה בנקאית', cash: 'מזומן', check: 'צ׳ק', bit: 'ביט', paybox: 'פייבוקס', credit: 'כרטיס אשראי', standing: 'הוראת קבע', other: 'אחר' };
function wrap_(title, inner) {
  return '<div dir="rtl" style="font-family:Arial,sans-serif;max-width:560px;margin:auto;border:1px solid #ddd;border-radius:12px;padding:20px;color:#23271b">' +
    '<h2 style="color:#434f26;margin-top:0">' + esc_(title) + '</h2>' + inner + '</div>';
}
function send_(to, subject, html, plain) {
  if (!to) return { ok: false, error: 'no recipient' };
  MailApp.sendEmail({ to: to, subject: subject, htmlBody: html, body: plain || subject, name: 'ועד הבית' });
  return { ok: true };
}

function receipt_(p) {
  var r = p.receipt || {};
  var forTxt = r.kind === 'fee' ? 'דמי ועד בית: ' + periods_(r.periods) : (r.source || 'הכנסה');
  var row = function (l, v) { return v ? '<tr><td style="color:#666;padding:6px 0;width:35%">' + esc_(l) + '</td><td style="padding:6px 0">' + esc_(v) + '</td></tr>' : ''; };
  var html = wrap_((r.building_name || 'ועד הבית') + ' – קבלה מס׳ ' + r.receipt_no,
    '<p>שלום ' + esc_(r.payer_name) + ',<br>תודה על התשלום! להלן הקבלה:</p>' +
    '<table style="width:100%;border-collapse:collapse">' +
    row('מספר קבלה', String(r.receipt_no)) + row('תאריך', dmy_(r.income_date)) +
    row('התקבל מאת', r.payer_name + (r.apt_number ? ' · דירה ' + r.apt_number : '')) + row('עבור', forTxt) +
    row('אמצעי תשלום', METHODS_[r.method] || r.method || '') + row('אסמכתא', r.reference) + row('הערות', r.notes) + '</table>' +
    '<p style="background:#f2f5e8;border-radius:8px;padding:12px;font-size:18px"><b>סה״כ התקבל: ' + money_(r.amount) + '</b></p>' +
    (r.voided ? '<p style="color:#b93a2e"><b>קבלה זו בוטלה.</b></p>' : '') +
    '<p style="color:#666;font-size:13px">' + esc_(r.receipt_footer || '') + (r.treasurer_name ? '<br>' + esc_(r.treasurer_name) : '') + '</p>' +
    '<p style="font-size:13px">כל הקבלות שלכם זמינות באזור האישי: <a href="' + PORTAL_URL + '#/receipts">' + PORTAL_URL + '</a></p>');
  return send_(p.to, 'קבלה מס׳ ' + r.receipt_no + ' – ' + (r.building_name || 'ועד הבית'), html, 'קבלה מס׳ ' + r.receipt_no + ' על סך ' + money_(r.amount));
}

function ticketNew_(p) {
  var to = Session.getEffectiveUser().getEmail();
  var html = wrap_((p.is_reply ? 'תגובה חדשה בפנייה #' : 'פנייה חדשה #') + p.ticket_no + ': ' + p.subject,
    '<p><b>דירה ' + esc_(p.apt_number) + ' – ' + esc_(p.full_name) + '</b>' + (p.phone ? ' (' + esc_(p.phone) + ')' : '') + '<br>נושא: ' + esc_(p.category || '') + '</p>' +
    '<p style="white-space:pre-wrap;background:#f6f4ee;border-radius:8px;padding:12px">' + esc_(p.body) + '</p>' +
    '<p><a href="' + ADMIN_URL + '#/tickets">לטיפול בפנייה בממשק הניהול</a></p>');
  return send_(to, (p.is_reply ? 'תגובה בפנייה #' : 'פנייה חדשה #') + p.ticket_no + ' – דירה ' + p.apt_number + ': ' + p.subject, html);
}

function ticketUpdate_(p) {
  var st = { open: 'פתוחה', in_progress: 'בטיפול', resolved: 'טופלה', closed: 'סגורה' }[p.status] || p.status;
  var html = wrap_('עדכון בפנייה #' + p.ticket_no + ': ' + p.subject,
    '<p>שלום ' + esc_(p.to_name || '') + ',</p><p>סטטוס הפנייה: <b>' + esc_(st) + '</b></p>' +
    (p.reply ? '<p style="white-space:pre-wrap;background:#f2f5e8;border-radius:8px;padding:12px">' + esc_(p.reply) + '</p>' : '') +
    '<p><a href="' + PORTAL_URL + '#/tickets">לצפייה ולהוספת תגובה באזור האישי</a></p>');
  return send_(p.to, 'עדכון בפנייה #' + p.ticket_no + ' – ' + (p.building_name || 'ועד הבית'), html);
}

function passwordReset_(p) {
  var html = wrap_('איפוס סיסמה – האזור האישי',
    '<p>שלום ' + esc_(p.to_name || '') + ',</p><p>הקוד לאיפוס הסיסמה שלכם:</p>' +
    '<p style="font-size:28px;letter-spacing:6px;font-weight:bold;direction:ltr;text-align:center">' + esc_(p.code) + '</p>' +
    '<p style="color:#666;font-size:13px">הקוד בתוקף 30 דקות. אם לא ביקשתם לאפס סיסמה – התעלמו מהודעה זו.</p>');
  return send_(p.to, 'קוד לאיפוס סיסמה – ' + (p.building_name || 'האזור האישי'), html, 'הקוד לאיפוס הסיסמה: ' + p.code);
}

function out_(o) {
  return ContentService.createTextOutput(JSON.stringify(o)).setMimeType(ContentService.MimeType.JSON);
}
