/**
 * נמל 12 | חדר דיירים — חיווי ליומן גוגל שלכם.
 * מקבל Webhook מהמערכת בכל הזמנה חדשה / אישור / עדכון / ביטול,
 * ומוסיף/מעדכן/מוחק אירוע ביומן ברירת המחדל שלכם, ושולח לכם מייל.
 *
 * הגדרה (חד-פעמית): ראו README ← "חיווי ליומן גוגל".
 * ב-Project Settings ← Script properties מגדירים:  SECRET = (אותו סוד שמוגדר בממשק הניהול)
 * אופציונלי: CALENDAR_ID = מזהה יומן ייעודי (ברירת מחדל: היומן הראשי שלכם)
 */
var TZ = 'Asia/Jerusalem';
var ADMIN_URL = 'https://shovalomri-alt.github.io/nemal12/admin.html';

function doPost(e) {
  var props = PropertiesService.getScriptProperties();
  var data;
  try { data = JSON.parse(e.postData.contents); } catch (err) { return out_({ ok: false, error: 'bad json' }); }
  var secret = props.getProperty('SECRET');
  if (!secret || data.secret !== secret) return out_({ ok: false, error: 'unauthorized' });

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

function out_(o) {
  return ContentService.createTextOutput(JSON.stringify(o)).setMimeType(ContentService.MimeType.JSON);
}
