-- =============================================================================
--  נמל 12 | חדר דיירים  —  סכמת מסד נתונים, אבטחה ולוגיקת שרת
--  מיועד ל-Supabase (PostgreSQL).  ניתן להריץ שוב ושוב (idempotent).
--
--  עקרונות אבטחה:
--   * כל הטבלאות סגורות (RLS מופעל וללא מדיניות) – אף אחד לא ניגש אליהן ישירות מהדפדפן.
--   * כל הגישה מתבצעת דרך פונקציות (RPC) שרצות בצד השרת ומאמתות הרשאות בעצמן.
--   * דיירים מזדהים עם מספר דירה + קוד אישי; הקוד נשמר מוצפן (bcrypt), עם הגבלת ניסיונות.
--   * מנהלים מזדהים עם Supabase Auth (אימייל+סיסמה) ונמצאים בטבלת admins.
--   * מניעת הזמנות כפולות: נעילת מתקן + אילוץ EXCLUDE ברמת מסד הנתונים.
--   * כל החישובים באזור הזמן Asia/Jerusalem (כולל מעבר שעון קיץ/חורף).
-- =============================================================================

create schema if not exists extensions;
create extension if not exists pgcrypto  with schema extensions;
create extension if not exists btree_gist with schema extensions;

-- ----------------------------------------------------------------------------
--  שדרוג בטוח: מסירים גרסאות ישנות של הפונקציות (הטבלאות והנתונים לא נוגעים). הרצה חוזרת = עדכון.
-- ----------------------------------------------------------------------------
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and not exists (select 1 from pg_depend d where d.objid = p.oid and d.deptype = 'e')
       and (p.proname like 'admin\_%' or p.proname like 'resident\_%' or p.proname like 'get\_%' or p.proname like '\_%'
            or p.proname in ('is_admin', 'local_ts', 'today_local'))
  loop
    execute format('drop function if exists %s cascade', fn.sig);
  end loop;
end $$;

-- ----------------------------------------------------------------------------
--  עזרי זמן
-- ----------------------------------------------------------------------------
create or replace function local_ts(p_date date, p_min int)
returns timestamptz language sql immutable as $$
  select ((p_date::timestamp + make_interval(mins => p_min)) at time zone 'Asia/Jerusalem')
$$;

create or replace function today_local()
returns date language sql stable as $$
  select (now() at time zone 'Asia/Jerusalem')::date
$$;

create or replace function _fmt_min(p_min int)
returns text language sql immutable as $$
  select lpad((p_min / 60)::text, 2, '0') || ':' || lpad((p_min % 60)::text, 2, '0')
$$;

-- ----------------------------------------------------------------------------
--  טבלאות
-- ----------------------------------------------------------------------------
create sequence if not exists booking_seq;

-- מתקנים (כרגע "חדר דיירים"; ניתן להוסיף מתקנים נוספים בעתיד). כל חוקי ההזמנה כאן – לא בקוד.
create table if not exists facilities (
  id                        uuid primary key default gen_random_uuid(),
  slug                      text not null unique,
  name                      text not null,
  description               text,
  active                    boolean not null default true,
  sort_order                int not null default 0,
  open_min                  int not null default 480,    -- שעת פתיחה בדקות מחצות (480 = 08:00)
  close_min                 int not null default 1380,   -- שעת סגירה (1380 = 23:00, עד 1440)
  time_step_min             int not null default 30,     -- רזולוציית בחירת שעות
  booking_mode              text not null default 'full_day',-- hours | full_day | both
  max_duration_min          int not null default 480,    -- משך מקסימלי להזמנת שעות
  buffer_min                int not null default 60,     -- זמן מינימלי בין הזמנות (ניקיון)
  max_guests                int not null default 40,
  max_bookings_per_apt_month int not null default 10,     -- 0 = ללא הגבלה
  max_advance_days          int not null default 365,
  min_advance_hours         int not null default 24,
  allow_short_notice        boolean not null default false, -- בקשה בהתראה קצרה (פחות מ-min_advance_hours): מותרת, אך תמיד ממתינה לאישור הוועד
  cancel_deadline_hours     int not null default 48,     -- עד כמה שעות לפני האירוע ניתן לבטל/לערוך
  allow_resident_edit       boolean not null default true,
  require_approval          boolean not null default true,
  payment_required          boolean not null default false,
  fee_amount                numeric(10,2) not null default 0,
  deposit_amount            numeric(10,2) not null default 0,
  payment_instructions      text,
  created_at                timestamptz not null default now(),
  constraint f_hours   check (open_min >= 0 and close_min <= 1440 and open_min < close_min),
  constraint f_step    check (time_step_min between 5 and 240),
  constraint f_mode    check (booking_mode in ('hours','full_day','both')),
  constraint f_nonneg  check (max_duration_min > 0 and buffer_min >= 0 and max_guests > 0
                              and max_bookings_per_apt_month >= 0 and max_advance_days >= 0
                              and min_advance_hours >= 0 and cancel_deadline_hours >= 0
                              and fee_amount >= 0 and deposit_amount >= 0)
);

create table if not exists app_settings (
  key   text primary key,
  value text not null default ''
);

create table if not exists rules_versions (
  version    int primary key,
  items      jsonb not null,
  created_at timestamptz not null default now(),
  created_by text
);

create table if not exists apartments (
  id         uuid primary key default gen_random_uuid(),
  number     text not null unique,
  notes      text,
  active     boolean not null default true,
  is_demo    boolean not null default false,
  created_at timestamptz not null default now(),
  constraint apt_number check (char_length(number) between 1 and 10)
);

create table if not exists residents (
  id              uuid primary key default gen_random_uuid(),
  apartment_id    uuid not null references apartments(id) on delete cascade,
  full_name       text not null,
  phone           text,
  email           text,            -- לשימוש עתידי בהתראות במייל (אופציונלי)
  code_hash       text not null,
  blocked         boolean not null default false,
  blocked_reason  text,
  is_demo         boolean not null default false,
  code_changed_at timestamptz not null default now(),
  last_login_at   timestamptz,
  created_at      timestamptz not null default now()
);
create index if not exists residents_apt_idx on residents(apartment_id);

create table if not exists sessions (
  token_hash  text primary key,
  resident_id uuid not null references residents(id) on delete cascade,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null
);
create index if not exists sessions_res_idx on sessions(resident_id);

create table if not exists login_attempts (
  id  bigserial primary key,
  key text not null,
  at  timestamptz not null default now(),
  ok  boolean not null default false
);
create index if not exists login_attempts_idx on login_attempts(key, at);

create table if not exists bookings (
  id                uuid primary key default gen_random_uuid(),
  booking_no        text not null unique default ('N12-' || lpad(nextval('booking_seq')::text, 5, '0')),
  facility_id       uuid not null references facilities(id),
  apartment_id      uuid not null references apartments(id),
  resident_id       uuid references residents(id) on delete set null,
  apt_number        text not null,
  full_name         text not null,
  phone             text not null,
  event_date        date not null,
  start_min         int not null,
  end_min           int not null,
  start_ts          timestamptz not null,
  end_ts            timestamptz not null,
  block_range       tstzrange not null,       -- הטווח התפוס כולל זמן ניקיון, משמש לאילוץ הכפילויות
  full_day          boolean not null default false,
  event_type        text not null,
  guests            int not null,
  notes             text,
  admin_notes       text,
  status            text not null default 'pending',
  rules_version     int,
  rules_accepted_at timestamptz,
  payment_status    text not null default 'not_required',
  payment_amount    numeric(10,2) not null default 0,
  deposit_amount    numeric(10,2) not null default 0,
  deposit_status    text not null default 'none',
  created_by        text not null default 'resident',
  decided_at        timestamptz,
  decided_by        text,
  cancelled_at      timestamptz,
  cancelled_by      text,
  cancel_reason     text,
  is_demo           boolean not null default false,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  constraint b_times  check (start_min >= 0 and end_min <= 1440 and start_min < end_min and end_ts > start_ts),
  constraint b_status check (status in ('pending','approved','rejected','cancelled')),
  constraint b_pay    check (payment_status in ('not_required','unpaid','paid','refunded')),
  constraint b_dep    check (deposit_status in ('none','pending','held','returned','kept')),
  constraint b_guests check (guests >= 0),
  -- ★ הגנה סופית מפני כפילויות, גם אם שתי בקשות מגיעות באותו רגע ★
  constraint bookings_no_overlap exclude using gist
    (facility_id with =, block_range with &&) where (status in ('pending','approved'))
);
create index if not exists bookings_fac_date_idx on bookings(facility_id, event_date);
create index if not exists bookings_apt_idx on bookings(apartment_id, event_date);
create index if not exists bookings_status_idx on bookings(status);

-- חסימות חד-פעמיות (תאריך/טווח תאריכים/שעות)
create table if not exists blocks (
  id          uuid primary key default gen_random_uuid(),
  facility_id uuid not null references facilities(id),
  date_from   date not null,
  date_to     date not null,
  start_min   int,               -- null = יום שלם
  end_min     int,
  start_ts    timestamptz not null,
  end_ts      timestamptz not null,
  reason      text,
  created_by  text,
  created_at  timestamptz not null default now(),
  constraint bl_ok check (date_to >= date_from and end_ts > start_ts)
);
create index if not exists blocks_idx on blocks(facility_id, start_ts, end_ts);

-- חסימות חוזרות (כל שבוע ביום מסוים)
create table if not exists recurring_blocks (
  id          uuid primary key default gen_random_uuid(),
  facility_id uuid not null references facilities(id),
  weekday     int not null check (weekday between 0 and 6),  -- 0 = יום ראשון
  start_min   int not null,
  end_min     int not null,
  valid_from  date,
  valid_until date,
  reason      text,
  created_by  text,
  created_at  timestamptz not null default now(),
  constraint rb_ok check (start_min >= 0 and end_min <= 1440 and start_min < end_min)
);

create table if not exists activity_log (
  id          bigserial primary key,
  at          timestamptz not null default now(),
  actor_type  text not null,       -- admin | resident | system
  actor       text,
  action      text not null,
  entity      text,
  entity_id   text,
  details     jsonb not null default '{}'::jsonb
);
create index if not exists activity_at_idx on activity_log(at desc);

-- תור אירועים להתראות עתידיות (מייל/וואטסאפ). המערכת רק מתעדת; אין שליחה ואין תלות בשירות חיצוני.
create table if not exists notification_outbox (
  id              bigserial primary key,
  created_at      timestamptz not null default now(),
  kind            text not null,      -- booking_pending | booking_approved | booking_rejected | booking_cancelled
  booking_id      uuid,
  recipient_name  text,
  recipient_email text,
  recipient_phone text,
  payload         jsonb not null default '{}'::jsonb,
  processed_at    timestamptz
);
create index if not exists outbox_pending_idx on notification_outbox(id) where processed_at is null;

create table if not exists admins (
  user_id    uuid primary key references auth.users(id) on delete cascade,
  name       text not null,
  role       text not null default 'admin' check (role in ('owner','admin')),
  active     boolean not null default true,
  created_at timestamptz not null default now()
);

-- ----------------------------------------------------------------------------
--  נתוני בסיס (תקנון ראשוני, מתקן ראשון, הגדרות כלליות)
-- ----------------------------------------------------------------------------
insert into facilities (slug, name, description)
values ('residents-room', 'חדר דיירים', 'חדר הדיירים של בניין נמל 12')
on conflict (slug) do nothing;

insert into app_settings (key, value) values
  ('building_name', 'נמל 12'),
  ('announcement', ''),
  ('contact_info', '')
on conflict (key) do nothing;

insert into rules_versions (version, items, created_by)
values (1, jsonb_build_array(
  E'האירוע שלי הוא של בני משפחתי הגרים איתי בדירה או של נכדי שאינם גרים איתי והוא מסוג האירועים המפורסמים והמאושרים להתבצע במועדון כדוגמת: יום הולדת, שבת חתן, ברית, ערבי חג. יידוע לי כי תפוסת המועדון המרבית הינה עד 50 איש בלבד!',
  E'ידוע לי כי חל איסור מוחלט להשאיר ילדים בפעילות המועדון ללא השגחת מבוגר.',
  E'הנני מצהיר כי אין לי חובות לקופת הוועד.',
  E'ידוע לי כי הגישה למועדון בעת האירוע ובעת ההכנות לאירוע הינה מדלת המילוט/מחוץ למבנה ולא מהלובי הראשי והנני מתחייב להשתמש בשלט המורה על כך לצורך הכוונה של אורחי.',
  E'ימי הולדת במקרה של יציאה לשירותים נדרש ליווי של מבוגר וסגירה של דלת הלובי!!',
  E'הנני מתחייב להגיש רק כיבוד שהובא למועדון והוכן מראש ידוע לי כי חל איסור על בישול או צליה מכל סוג שהוא בתחומי החדר או מחוצה לו למעט מיחם לשתייה חמה.',
  E'ידוע לי כי המועדון הוא אזור ללא עישון. המעשנים ייעשו זאת מחוץ למועדון.',
  E'ידוע לי כי אין לתלות על קירות המועדון מאומה כולל לא בדבק דו צדדי או מסמרים (לצורך תליית קישוטים ישנם ווים בפינות חדר הדיירים ורק באמצעותם מותר לתלות בסיום יש לאסוף את הקישוטים ולקחת אתכם) וכן אסור להפעיל פירוטכניקה משום סוג בחדר או בסביבתו.',
  E'הנני מתחייב להחזיר בסיום האירוע אך לא יאוחר מהבוקר שלמחרת את המפתח.',
  E'עם סיום האירוע ולאחר צאת האורחים הנני מתחייב לוודא סגירת חלונות, דלתות, ברזים, תאורה ומזגן ולפנות את האשפה מחוץ לחדר דיירים.',
  E'הנני מצהיר כי בדקתי היטב את החדר ואת הציוד עוד לפני שקיבלתי את המפתח ומצאתי אותו ראוי לשימוש ולקיום האירוע שלי ומתחייב להחזיר את החדר בדיוק כפי שקיבלתי אותו בבוקר שלמחרת האירוע.',
  E'יש לנקות ולשטוף את החדר דיירים והשירותים בסיום השימוש כולל המטבחון!',
  E'ידוע לי והנני מתחייב לשמור על רמת רעש סבירה ומקובלת ולסיים את האירוע עד השעה 23:00 ביום חול או במוצ"ש, או עד שעה לפני כניסת שבת.',
  E'עלות הזמנת חדר הדיירים ליום: 50 ₪ באמצע שבוע, ו-150 ₪ בסוף שבוע (שישי החל מכניסת שבת ועד שבת / ערב חג).',
  E'ידוע לי כי ביטוח הבניין אינו מכסה ביטוח התקהלות ואני מתחייב לדאוג לכך באופן עצמאי.'
), 'system')
on conflict (version) do nothing;

-- ----------------------------------------------------------------------------
--  נעילת טבלאות: RLS פעיל וללא מדיניות = אין גישה ישירה מהדפדפן
-- ----------------------------------------------------------------------------
alter table facilities       enable row level security;
alter table app_settings     enable row level security;
alter table rules_versions   enable row level security;
alter table apartments       enable row level security;
alter table residents        enable row level security;
alter table sessions         enable row level security;
alter table login_attempts   enable row level security;
alter table bookings         enable row level security;
alter table blocks           enable row level security;
alter table recurring_blocks enable row level security;
alter table activity_log     enable row level security;
alter table admins           enable row level security;
alter table notification_outbox enable row level security;

revoke all on all tables    in schema public from anon, authenticated;
revoke all on all sequences in schema public from anon, authenticated;

-- ----------------------------------------------------------------------------
--  פונקציות עזר פנימיות (אינן נגישות מהדפדפן)
-- ----------------------------------------------------------------------------
create or replace function _log(p_actor_type text, p_actor text, p_action text,
                                p_entity text, p_entity_id text, p_details jsonb default '{}'::jsonb)
returns void language sql security definer set search_path = public as $$
  insert into activity_log(actor_type, actor, action, entity, entity_id, details)
  values (p_actor_type, p_actor, p_action, p_entity, p_entity_id, coalesce(p_details, '{}'::jsonb))
$$;


-- רישום אירועי הזמנה בתור ההתראות (כולל פרטי קשר של הדייר אם קיימים)
create or replace function _queue_booking_notification()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_email text; v_phone text; v_name text;
begin
  if tg_op = 'UPDATE' and new.status = old.status then return new; end if;
  select r.email into v_email from residents r where r.id = new.resident_id;
  v_phone := new.phone; v_name := new.full_name;
  insert into notification_outbox(kind, booking_id, recipient_name, recipient_email, recipient_phone, payload)
  values ('booking_' || new.status, new.id, v_name, v_email, v_phone,
          jsonb_build_object('booking_no', new.booking_no, 'event_date', new.event_date, 'start_min', new.start_min,
                             'end_min', new.end_min, 'event_type', new.event_type, 'apt_number', new.apt_number,
                             'status', new.status, 'reason', new.cancel_reason));
  delete from notification_outbox where created_at < now() - interval '180 days';
  return new;
end $$;

drop trigger if exists bookings_notify on bookings;
create trigger bookings_notify after insert or update of status on bookings
  for each row execute function _queue_booking_notification();

create or replace function is_admin()
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from admins a where a.user_id = auth.uid() and a.active)
$$;

create or replace function _require_admin(p_owner boolean default false)
returns admins language plpgsql stable security definer set search_path = public as $$
declare a admins;
begin
  select * into a from admins where user_id = auth.uid() and active;
  if not found then
    raise exception 'אין הרשאת מנהל' using errcode = '42501';
  end if;
  if p_owner and a.role <> 'owner' then
    raise exception 'פעולה זו זמינה למנהל ראשי בלבד' using errcode = '42501';
  end if;
  return a;
end $$;

create or replace function _admin_label()
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select a.name from admins a where a.user_id = auth.uid()), 'מנהל')
$$;

create or replace function _session_resident(p_token text)
returns residents language plpgsql security definer set search_path = public, extensions as $$
declare r residents;
begin
  if p_token is null or length(p_token) < 20 or length(p_token) > 200 then
    return null;
  end if;
  select re.* into r
    from sessions s
    join residents re on re.id = s.resident_id
    join apartments a on a.id = re.apartment_id
   where s.token_hash = encode(digest(p_token, 'sha256'), 'hex')
     and s.expires_at > now() and a.active;
  if not found then return null; end if;
  return r;
end $$;

create or replace function _need_resident(p_token text)
returns residents language plpgsql security definer set search_path = public, extensions as $$
declare r residents;
begin
  r := _session_resident(p_token);
  if r.id is null then
    raise exception 'פג תוקף ההתחברות, יש להתחבר מחדש' using detail = 'session_expired';
  end if;
  return r;
end $$;

create or replace function _gen_code()
returns text language plpgsql volatile security definer set search_path = public, extensions as $$
declare b bytea := gen_random_bytes(4); n bigint;
begin
  n := get_byte(b,0)::bigint * 16777216 + get_byte(b,1)::bigint * 65536 + get_byte(b,2)::bigint * 256 + get_byte(b,3)::bigint;
  return lpad((n % 1000000)::text, 6, '0');
end $$;

create or replace function _hash_code(p_code text)
returns text language sql volatile security definer set search_path = public, extensions as $$
  select crypt(p_code, gen_salt('bf', 8))
$$;

create or replace function _norm_phone(p text)
returns text language sql immutable as $$
  select regexp_replace(coalesce(p, ''), '[^0-9+]', '', 'g')
$$;

create or replace function _validate_fields(p_name text, p_phone text, p_type text, p_notes text)
returns void language plpgsql immutable as $$
begin
  if char_length(coalesce(p_name,'')) < 2 or char_length(p_name) > 80 then
    raise exception 'יש להזין שם מלא';
  end if;
  if _norm_phone(p_phone) !~ '^\+?[0-9]{9,14}$' then
    raise exception 'מספר הטלפון אינו תקין';
  end if;
  if char_length(coalesce(p_type,'')) < 2 or char_length(p_type) > 60 then
    raise exception 'יש לציין סוג אירוע';
  end if;
  if char_length(coalesce(p_notes,'')) > 500 then
    raise exception 'ההערות ארוכות מדי (עד 500 תווים)';
  end if;
end $$;

-- בדיקת תקינות של מועד הזמנה לפי חוקי המתקן.  p_enforce=false = מנהל (בודק רק מבנה, חסימות וכפילויות)
create or replace function _validate_slot(f facilities, p_date date, p_s int, p_e int, p_guests int,
                                          p_apt uuid, p_exclude uuid, p_enforce boolean)
returns void language plpgsql security definer set search_path = public, extensions as $$
declare
  v_start timestamptz; v_end timestamptz; v_range tstzrange; v_full boolean; v_cnt int;
  v_dow int;
begin
  if p_date is null or p_s is null or p_e is null then
    raise exception 'יש לבחור תאריך ושעות';
  end if;
  if p_s < 0 or p_e > 1440 or p_s >= p_e then
    raise exception 'טווח השעות שנבחר אינו תקין';
  end if;
  v_start := local_ts(p_date, p_s);
  v_end   := local_ts(p_date, p_e);
  v_range := tstzrange(v_start, v_end + make_interval(mins => f.buffer_min), '[)');

  if p_enforce then
    v_full := f.booking_mode in ('full_day','both') and p_s = f.open_min and p_e = f.close_min;
    if f.booking_mode = 'full_day' and not v_full then
      raise exception 'ניתן להזמין את החדר ליום שלם בלבד';
    end if;
    if p_s < f.open_min or p_e > f.close_min then
      raise exception 'שעות הפעילות של החדר: % עד %', _fmt_min(f.open_min), _fmt_min(f.close_min);
    end if;
    if not v_full and (p_s % f.time_step_min <> 0 or p_e % f.time_step_min <> 0) then
      raise exception 'ניתן לבחור שעות בקפיצות של % דקות', f.time_step_min;
    end if;
    if not v_full and (p_e - p_s) > f.max_duration_min then
      raise exception 'משך ההזמנה המקסימלי הוא % שעות', round(f.max_duration_min / 60.0, 1);
    end if;
    if p_guests is null or p_guests < 1 then
      raise exception 'יש להזין מספר משתתפים משוער';
    end if;
    if p_guests > f.max_guests then
      raise exception 'מספר המשתתפים המקסימלי בחדר הוא %', f.max_guests;
    end if;
    if v_start < now() + make_interval(hours => f.min_advance_hours)
       and not (f.allow_short_notice and v_start > now()) then
      if f.min_advance_hours > 0 then
        raise exception 'יש להזמין לפחות % שעות מראש', f.min_advance_hours;
      else
        raise exception 'לא ניתן להזמין מועד שכבר עבר';
      end if;
    end if;
    if p_date > today_local() + f.max_advance_days then
      raise exception 'ניתן להזמין עד % ימים מראש', f.max_advance_days;
    end if;
    if f.max_bookings_per_apt_month > 0 then
      select count(*) into v_cnt from bookings b
       where b.facility_id = f.id and b.apartment_id = p_apt
         and b.status in ('pending','approved')
         and b.event_date >= date_trunc('month', p_date)::date
         and b.event_date <  (date_trunc('month', p_date) + interval '1 month')::date
         and (p_exclude is null or b.id <> p_exclude);
      if v_cnt >= f.max_bookings_per_apt_month then
        raise exception 'הדירה הגיעה למכסת ההזמנות החודשית (% בחודש)', f.max_bookings_per_apt_month;
      end if;
    end if;
  end if;

  v_dow := extract(dow from p_date)::int;
  if exists (select 1 from blocks bl where bl.facility_id = f.id and bl.start_ts < v_end and bl.end_ts > v_start)
     or exists (select 1 from recurring_blocks rb
                 where rb.facility_id = f.id and rb.weekday = v_dow
                   and (rb.valid_from is null or rb.valid_from <= p_date)
                   and (rb.valid_until is null or rb.valid_until >= p_date)
                   and rb.start_min < p_e and rb.end_min > p_s) then
    raise exception 'המועד חסום להזמנות על ידי ועד הבית';
  end if;

  if exists (select 1 from bookings b
              where b.facility_id = f.id and b.status in ('pending','approved')
                and b.block_range && v_range
                and (p_exclude is null or b.id <> p_exclude)) then
    raise exception 'המועד שנבחר כבר תפוס (כולל % דקות ניקיון בין הזמנות)', f.buffer_min;
  end if;
end $$;

create or replace function _booking_json(b bookings, p_admin boolean default false)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare f facilities; j jsonb; v_ok boolean;
begin
  select * into f from facilities where id = b.facility_id;
  j := to_jsonb(b) - 'block_range';
  if not p_admin then
    j := j - 'admin_notes' - 'is_demo' - 'decided_by';
  end if;
  v_ok := b.status in ('pending','approved') and now() <= b.start_ts - make_interval(hours => f.cancel_deadline_hours);
  j := j || jsonb_build_object(
    'facility_name', f.name,
    'can_cancel', v_ok,
    'can_edit', v_ok and f.allow_resident_edit
  );
  return j;
end $$;

-- ----------------------------------------------------------------------------
--  API ציבורי: תצורה, תקנון, לוח שנה
-- ----------------------------------------------------------------------------
create or replace function get_public_config()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  return jsonb_build_object(
    'tz', 'Asia/Jerusalem',
    'today', to_char(today_local(), 'YYYY-MM-DD'),
    'building_name', (select value from app_settings where key = 'building_name'),
    'announcement',  (select value from app_settings where key = 'announcement'),
    'contact_info',  (select value from app_settings where key = 'contact_info'),
    'rules_version', (select max(version) from rules_versions),
    'facilities', coalesce((select jsonb_agg(to_jsonb(f) - 'created_at' order by f.sort_order, f.name)
                              from facilities f where f.active), '[]'::jsonb)
  );
end $$;

create or replace function get_rules(p_version int default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r rules_versions;
begin
  if p_version is null then
    select * into r from rules_versions order by version desc limit 1;
  else
    select * into r from rules_versions where version = p_version;
  end if;
  if not found then raise exception 'גרסת התקנון לא נמצאה'; end if;
  return jsonb_build_object('version', r.version, 'items', r.items, 'created_at', r.created_at);
end $$;

-- לוח שנה: ללא פרטים אישיים. m = ההזמנה שייכת לדירה המחוברת.
create or replace function get_calendar(p_facility uuid, p_from date, p_to date, p_token text default null)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare f facilities; me residents; v_today date := today_local(); result jsonb;
begin
  select * into f from facilities where id = p_facility and active;
  if not found then raise exception 'המתקן לא נמצא'; end if;
  if p_from is null or p_to is null or p_to < p_from or p_to - p_from > 62 then
    raise exception 'טווח תאריכים לא תקין';
  end if;
  me := _session_resident(p_token);

  select coalesce(jsonb_agg(jsonb_build_object('d', to_char(t.d, 'YYYY-MM-DD'), 'state', t.state, 'iv', t.ivs) order by t.d), '[]'::jsonb)
    into result
  from (
    select days.d,
      case
        when days.d < v_today then 'past'
        when days.d = v_today and now() >= local_ts(days.d, f.close_min) then 'past'
        when days.d > v_today + f.max_advance_days then 'closed'
        when agg.fully_blocked then 'blocked'
        when agg.has_booked then 'booked'
        when agg.has_pending then 'pending'
        else 'free'
      end as state,
      agg.ivs
    from (select g::date as d from generate_series(p_from, p_to, interval '1 day') g) days
    cross join lateral (
      select coalesce(jsonb_agg(jsonb_build_object('s', x.s, 'e', x.e, 'k', x.k, 'm', x.m) order by x.s), '[]'::jsonb) as ivs,
             coalesce(bool_or(x.k = 'blocked' and x.s <= f.open_min and x.e >= f.close_min), false) as fully_blocked,
             coalesce(bool_or(x.k = 'booked'), false)  as has_booked,
             coalesce(bool_or(x.k = 'pending'), false) as has_pending
      from (
        select b.start_min as s, b.end_min as e,
               case b.status when 'approved' then 'booked' else 'pending' end as k,
               (me.id is not null and b.apartment_id = me.apartment_id) as m
          from bookings b
         where b.facility_id = f.id and b.event_date = days.d and b.status in ('pending','approved')
        union all
        select greatest(0, floor(extract(epoch from (bl.start_ts - local_ts(days.d, 0))) / 60))::int,
               least(1440, ceil(extract(epoch from (bl.end_ts - local_ts(days.d, 0))) / 60))::int,
               'blocked', false
          from blocks bl
         where bl.facility_id = f.id and bl.start_ts < local_ts(days.d, 1440) and bl.end_ts > local_ts(days.d, 0)
        union all
        select rb.start_min, rb.end_min, 'blocked', false
          from recurring_blocks rb
         where rb.facility_id = f.id and rb.weekday = extract(dow from days.d)::int
           and (rb.valid_from is null or rb.valid_from <= days.d)
           and (rb.valid_until is null or rb.valid_until >= days.d)
      ) x
    ) agg
  ) t;
  return jsonb_build_object('facility_id', f.id, 'days', result);
end $$;

-- ----------------------------------------------------------------------------
--  API דיירים
-- ----------------------------------------------------------------------------
create or replace function resident_login(p_apartment text, p_code text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_key text := lower(btrim(coalesce(p_apartment, '')));
  v_fails int; v_first timestamptz; r residents; v_apt apartments; v_token text;
begin
  if v_key = '' or coalesce(p_code, '') = '' or length(v_key) > 10 or length(p_code) > 32 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין מספר דירה וקוד אישי');
  end if;

  delete from login_attempts where at < now() - interval '1 day';
  delete from sessions where expires_at < now();

  select count(*), min(at) into v_fails, v_first
    from login_attempts where key = v_key and not ok and at > now() - interval '15 minutes';
  if v_fails >= 5 then
    return jsonb_build_object('ok', false, 'error', 'locked',
      'message', 'בוצעו יותר מדי ניסיונות כושלים. נסו שוב בעוד ' ||
                 greatest(1, ceil(extract(epoch from (v_first + interval '15 minutes' - now())) / 60))::int || ' דקות.');
  end if;

  select a.* into v_apt from apartments a where lower(a.number) = v_key and a.active;
  if found then
    select re.* into r from residents re
     where re.apartment_id = v_apt.id and re.code_hash = crypt(p_code, re.code_hash)
     limit 1;
  end if;

  if r.id is null then
    insert into login_attempts(key, ok) values (v_key, false);
    return jsonb_build_object('ok', false, 'error', 'bad_credentials',
                              'message', 'מספר הדירה או הקוד האישי שגויים');
  end if;

  delete from login_attempts where key = v_key;
  v_token := encode(gen_random_bytes(24), 'hex');
  insert into sessions(token_hash, resident_id, expires_at)
  values (encode(digest(v_token, 'sha256'), 'hex'), r.id, now() + interval '30 days');
  update residents set last_login_at = now() where id = r.id;

  return jsonb_build_object('ok', true, 'token', v_token,
    'resident', jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                                   'apartment', v_apt.number, 'blocked', r.blocked));
end $$;

create or replace function resident_logout(p_token text)
returns void language plpgsql volatile security definer set search_path = public, extensions as $$
begin
  delete from sessions where token_hash = encode(digest(coalesce(p_token, ''), 'sha256'), 'hex');
end $$;

create or replace function resident_me(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare r residents; a apartments;
begin
  r := _need_resident(p_token);
  select * into a from apartments where id = r.apartment_id;
  return jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                            'apartment', a.number, 'blocked', r.blocked);
end $$;

create or replace function resident_my_bookings(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public, extensions as $$
declare r residents;
begin
  r := _need_resident(p_token);
  return jsonb_build_object(
    'upcoming', coalesce((select jsonb_agg(_booking_json(b) order by b.start_ts)
                            from bookings b
                           where b.apartment_id = r.apartment_id and b.status in ('pending','approved') and b.end_ts > now()), '[]'::jsonb),
    'history',  coalesce((select jsonb_agg(y.j order by y.k desc)
                            from (select _booking_json(x) as j, x.start_ts as k from bookings x
                                   where x.apartment_id = r.apartment_id
                                     and not (x.status in ('pending','approved') and x.end_ts > now())
                                   order by x.start_ts desc limit 200) y), '[]'::jsonb));
end $$;

create or replace function resident_create_booking(
  p_token text, p_facility uuid, p_date date, p_start int, p_end int,
  p_event_type text, p_guests int, p_notes text, p_full_name text, p_phone text, p_rules_version int)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  r residents; a apartments; f facilities; b bookings;
  v_name text; v_phone text; v_type text; v_notes text; v_status text; v_full boolean; v_short boolean; v_anote text;
begin
  r := _need_resident(p_token);
  if r.blocked then
    raise exception 'החשבון שלכם נחסם לביצוע הזמנות. לבירורים פנו לוועד הבית.';
  end if;
  select * into a from apartments where id = r.apartment_id;

  -- נעילת המתקן: מסדרת את כל ההזמנות במקביל בתור (מונע כפילויות ועקיפת מכסות)
  select * into f from facilities where id = p_facility and active for update;
  if not found then raise exception 'המתקן אינו זמין להזמנות'; end if;

  if p_rules_version is distinct from (select max(version) from rules_versions) then
    raise exception 'יש לאשר את הגרסה העדכנית של תקנון חדר הדיירים';
  end if;

  v_name  := btrim(coalesce(nullif(btrim(p_full_name), ''), r.full_name));
  v_phone := _norm_phone(coalesce(nullif(btrim(p_phone), ''), r.phone));
  v_type  := btrim(coalesce(p_event_type, ''));
  v_notes := nullif(btrim(coalesce(p_notes, '')), '');
  perform _validate_fields(v_name, v_phone, v_type, v_notes);
  perform _validate_slot(f, p_date, p_start, p_end, p_guests, a.id, null, true);

  v_short := f.allow_short_notice and local_ts(p_date, p_start) < now() + make_interval(hours => f.min_advance_hours);
  v_status := case when f.require_approval or v_short then 'pending' else 'approved' end;
  v_anote := case when v_short then 'בקשה בהתראה קצרה (פחות מ-' || f.min_advance_hours || ' שעות מראש) – נדרש אישור ידני של הוועד' end;
  v_full := f.booking_mode in ('full_day','both') and p_start = f.open_min and p_end = f.close_min;

  begin
    insert into bookings (facility_id, apartment_id, resident_id, apt_number, full_name, phone,
        event_date, start_min, end_min, start_ts, end_ts, block_range, full_day,
        event_type, guests, notes, admin_notes, status, rules_version, rules_accepted_at,
        payment_status, payment_amount, deposit_amount, deposit_status, created_by,
        decided_at, decided_by)
    values (f.id, a.id, r.id, a.number, v_name, v_phone,
        p_date, p_start, p_end, local_ts(p_date, p_start), local_ts(p_date, p_end),
        tstzrange(local_ts(p_date, p_start), local_ts(p_date, p_end) + make_interval(mins => f.buffer_min), '[)'),
        v_full, v_type, p_guests, v_notes, v_anote, v_status, p_rules_version, now(),
        case when f.payment_required then 'unpaid' else 'not_required' end,
        case when f.payment_required then f.fee_amount else 0 end,
        case when f.payment_required then f.deposit_amount else 0 end,
        case when f.payment_required and f.deposit_amount > 0 then 'pending' else 'none' end,
        'resident',
        case when v_status = 'approved' then now() end,
        case when v_status = 'approved' then 'אוטומטי' end)
    returning * into b;
  exception when exclusion_violation then
    raise exception 'המועד שנבחר נתפס זה עתה על ידי הזמנה אחרת. אנא בחרו מועד אחר.';
  end;

  perform _log('resident', 'דירה ' || a.number || ' – ' || r.full_name, 'booking.create', 'booking', b.id::text,
               jsonb_build_object('booking_no', b.booking_no, 'date', p_date, 'start', _fmt_min(p_start), 'end', _fmt_min(p_end), 'status', v_status, 'short_notice', v_short));
  return jsonb_build_object('ok', true, 'booking', _booking_json(b));
end $$;

create or replace function resident_update_booking(
  p_token text, p_id uuid, p_date date, p_start int, p_end int,
  p_event_type text, p_guests int, p_notes text, p_full_name text, p_phone text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  r residents; f facilities; b bookings; v_fid uuid;
  v_name text; v_phone text; v_type text; v_notes text; v_status text; v_changed boolean; v_full boolean; v_short boolean;
begin
  r := _need_resident(p_token);
  select facility_id into v_fid from bookings where id = p_id and apartment_id = r.apartment_id;
  if not found then raise exception 'ההזמנה לא נמצאה'; end if;
  select * into f from facilities where id = v_fid for update;
  select * into b from bookings where id = p_id and apartment_id = r.apartment_id for update;

  if r.blocked then raise exception 'החשבון שלכם נחסם לביצוע הזמנות. לבירורים פנו לוועד הבית.'; end if;
  if not f.allow_resident_edit then raise exception 'עריכת הזמנה על ידי דיירים אינה מאופשרת. ניתן לבטל וליצור הזמנה חדשה.'; end if;
  if b.status not in ('pending','approved') then raise exception 'לא ניתן לערוך הזמנה שבוטלה או נדחתה'; end if;
  if now() > b.start_ts - make_interval(hours => f.cancel_deadline_hours) then
    raise exception 'חלף המועד האחרון לעריכת ההזמנה (% שעות לפני האירוע)', f.cancel_deadline_hours;
  end if;

  v_name  := btrim(coalesce(nullif(btrim(p_full_name), ''), b.full_name));
  v_phone := _norm_phone(coalesce(nullif(btrim(p_phone), ''), b.phone));
  v_type  := btrim(coalesce(p_event_type, b.event_type));
  v_notes := nullif(btrim(coalesce(p_notes, '')), '');
  perform _validate_fields(v_name, v_phone, v_type, v_notes);
  perform _validate_slot(f, p_date, p_start, p_end, p_guests, b.apartment_id, b.id, true);

  v_changed := (p_date, p_start, p_end) is distinct from (b.event_date, b.start_min, b.end_min);
  v_short := f.allow_short_notice and v_changed and local_ts(p_date, p_start) < now() + make_interval(hours => f.min_advance_hours);
  v_status := case when v_changed and (f.require_approval or v_short) then 'pending' else b.status end;
  v_full := f.booking_mode in ('full_day','both') and p_start = f.open_min and p_end = f.close_min;

  begin
    update bookings set
        event_date = p_date, start_min = p_start, end_min = p_end,
        start_ts = local_ts(p_date, p_start), end_ts = local_ts(p_date, p_end),
        block_range = tstzrange(local_ts(p_date, p_start), local_ts(p_date, p_end) + make_interval(mins => f.buffer_min), '[)'),
        full_day = v_full, event_type = v_type, guests = p_guests, notes = v_notes,
        full_name = v_name, phone = v_phone, status = v_status,
        admin_notes = case when v_short then 'בקשה בהתראה קצרה (פחות מ-' || f.min_advance_hours || ' שעות מראש) – נדרש אישור ידני של הוועד' else admin_notes end,
        decided_at = case when v_status <> b.status then null else decided_at end,
        decided_by = case when v_status <> b.status then null else decided_by end,
        updated_at = now()
     where id = b.id returning * into b;
  exception when exclusion_violation then
    raise exception 'המועד שנבחר נתפס זה עתה על ידי הזמנה אחרת. אנא בחרו מועד אחר.';
  end;

  perform _log('resident', 'דירה ' || b.apt_number || ' – ' || r.full_name, 'booking.update', 'booking', b.id::text,
               jsonb_build_object('booking_no', b.booking_no, 'date', p_date, 'start', _fmt_min(p_start), 'end', _fmt_min(p_end), 'status', v_status));
  return jsonb_build_object('ok', true, 'booking', _booking_json(b));
end $$;

create or replace function resident_cancel_booking(p_token text, p_id uuid, p_reason text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; f facilities; b bookings; v_fid uuid;
begin
  r := _need_resident(p_token);
  select facility_id into v_fid from bookings where id = p_id and apartment_id = r.apartment_id;
  if not found then raise exception 'ההזמנה לא נמצאה'; end if;
  select * into f from facilities where id = v_fid for update;
  select * into b from bookings where id = p_id and apartment_id = r.apartment_id for update;

  if b.status not in ('pending','approved') then raise exception 'ההזמנה כבר בוטלה או נדחתה'; end if;
  if now() > b.start_ts - make_interval(hours => f.cancel_deadline_hours) then
    raise exception 'חלף המועד האחרון לביטול ההזמנה (% שעות לפני האירוע). לביטול פנו לוועד הבית.', f.cancel_deadline_hours;
  end if;

  update bookings set status = 'cancelled', cancelled_at = now(), cancelled_by = 'resident',
         cancel_reason = nullif(btrim(coalesce(p_reason, '')), ''), updated_at = now()
   where id = b.id returning * into b;

  perform _log('resident', 'דירה ' || b.apt_number || ' – ' || r.full_name, 'booking.cancel', 'booking', b.id::text,
               jsonb_build_object('booking_no', b.booking_no));
  return jsonb_build_object('ok', true, 'booking', _booking_json(b));
end $$;

-- ----------------------------------------------------------------------------
--  API מנהלים
-- ----------------------------------------------------------------------------
create or replace function admin_whoami()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare a admins;
begin
  a := _require_admin();
  return jsonb_build_object('user_id', a.user_id, 'name', a.name, 'role', a.role,
                            'email', (select u.email from auth.users u where u.id = a.user_id));
end $$;

create or replace function admin_dashboard()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_today date := today_local(); m_start date; m_end date;
begin
  perform _require_admin();
  m_start := date_trunc('month', v_today)::date;
  m_end := (m_start + interval '1 month')::date;
  return jsonb_build_object(
    'bookings_this_month', (select count(*) from bookings where event_date >= m_start and event_date < m_end and status in ('pending','approved')),
    'upcoming', (select count(*) from bookings where end_ts > now() and status in ('pending','approved')),
    'pending',  (select count(*) from bookings where status = 'pending' and end_ts > now()),
    'cancellations_month', (select count(*) from bookings where status = 'cancelled' and cancelled_at >= local_ts(m_start, 0) and cancelled_at < local_ts(m_end, 0)),
    'unpaid', (select count(*) from bookings where status = 'approved' and payment_status = 'unpaid' and payment_amount > 0),
    'next_event', (select _booking_json(b, true) from bookings b where status = 'approved' and end_ts > now() order by start_ts limit 1),
    'pending_list', coalesce((select jsonb_agg(y.j order by y.k)
                                from (select _booking_json(x, true) as j, x.start_ts as k from bookings x
                                       where x.status = 'pending' and x.end_ts > now() order by x.start_ts limit 10) y), '[]'::jsonb)
  );
end $$;

create or replace function admin_list_bookings(
  p_status text default null, p_from date default null, p_to date default null, p_q text default null,
  p_facility uuid default null, p_limit int default 100, p_offset int default 0, p_sort text default 'date_desc')
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_q text := nullif(btrim(coalesce(p_q, '')), ''); v_total int; v_rows jsonb; v_lim int := least(greatest(coalesce(p_limit, 100), 1), 5000);
begin
  perform _require_admin();
  if v_q is not null then v_q := '%' || replace(replace(v_q, '%', ''), '_', '') || '%'; end if;

  select count(*) into v_total from bookings b
   where (p_facility is null or b.facility_id = p_facility)
     and (p_from is null or b.event_date >= p_from) and (p_to is null or b.event_date <= p_to)
     and (p_status is null or p_status = 'all'
          or (p_status = 'active'   and b.status in ('pending','approved'))
          or (p_status = 'upcoming' and b.status in ('pending','approved') and b.end_ts > now())
          or b.status = p_status)
     and (v_q is null or b.booking_no ilike v_q or b.full_name ilike v_q or b.apt_number ilike v_q or b.phone ilike v_q or b.event_type ilike v_q);

  select coalesce(jsonb_agg(y.j order by y.k), '[]'::jsonb) into v_rows
  from (
    select _booking_json(b, true) as j,
           case when p_sort = 'date_asc' then extract(epoch from b.start_ts) else -extract(epoch from b.start_ts) end as k
      from bookings b
     where (p_facility is null or b.facility_id = p_facility)
       and (p_from is null or b.event_date >= p_from) and (p_to is null or b.event_date <= p_to)
       and (p_status is null or p_status = 'all'
            or (p_status = 'active'   and b.status in ('pending','approved'))
            or (p_status = 'upcoming' and b.status in ('pending','approved') and b.end_ts > now())
            or b.status = p_status)
       and (v_q is null or b.booking_no ilike v_q or b.full_name ilike v_q or b.apt_number ilike v_q or b.phone ilike v_q or b.event_type ilike v_q)
     order by k
     limit v_lim offset greatest(coalesce(p_offset, 0), 0)
  ) y;
  return jsonb_build_object('total', v_total, 'rows', v_rows);
end $$;

create or replace function admin_set_booking_status(p_id uuid, p_status text, p_note text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; b bookings; v_fid uuid; f facilities;
begin
  a := _require_admin();
  if p_status not in ('pending','approved','rejected','cancelled') then raise exception 'סטטוס לא תקין'; end if;
  select facility_id into v_fid from bookings where id = p_id;
  if not found then raise exception 'ההזמנה לא נמצאה'; end if;
  select * into f from facilities where id = v_fid for update;
  select * into b from bookings where id = p_id for update;
  begin
    update bookings set status = p_status,
           decided_at = case when p_status in ('approved','rejected') then now() else decided_at end,
           decided_by = case when p_status in ('approved','rejected') then a.name else decided_by end,
           cancelled_at = case when p_status = 'cancelled' then now() when p_status in ('pending','approved') then null else cancelled_at end,
           cancelled_by = case when p_status = 'cancelled' then 'admin' when p_status in ('pending','approved') then null else cancelled_by end,
           cancel_reason = case when p_status in ('cancelled','rejected') then nullif(btrim(coalesce(p_note, '')), '') else cancel_reason end,
           updated_at = now()
     where id = b.id returning * into b;
  exception when exclusion_violation then
    raise exception 'לא ניתן להחזיר את ההזמנה: המועד נתפס בינתיים על ידי הזמנה אחרת';
  end;
  perform _log('admin', a.name, 'booking.status.' || p_status, 'booking', b.id::text,
               jsonb_build_object('booking_no', b.booking_no, 'note', p_note));
  return _booking_json(b, true);
end $$;

create or replace function admin_create_booking(p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare
  a admins; f facilities; ap apartments; b bookings; r residents;
  v_date date; v_s int; v_e int; v_guests int; v_name text; v_phone text; v_type text; v_notes text; v_status text; v_full boolean;
  v_res uuid;
begin
  a := _require_admin();
  select * into f from facilities where id = (p_data->>'facility_id')::uuid for update;
  if not found then raise exception 'המתקן לא נמצא'; end if;
  select * into ap from apartments where id = (p_data->>'apartment_id')::uuid;
  if not found then raise exception 'יש לבחור דירה'; end if;
  v_res := nullif(p_data->>'resident_id', '')::uuid;
  if v_res is not null then select * into r from residents where id = v_res and apartment_id = ap.id; end if;

  v_date := (p_data->>'event_date')::date; v_s := (p_data->>'start_min')::int; v_e := (p_data->>'end_min')::int;
  v_guests := coalesce(nullif(p_data->>'guests', '')::int, 0);
  v_name := btrim(coalesce(nullif(p_data->>'full_name', ''), r.full_name, ''));
  v_phone := _norm_phone(coalesce(nullif(p_data->>'phone', ''), r.phone, ''));
  v_type := btrim(coalesce(p_data->>'event_type', ''));
  v_notes := nullif(btrim(coalesce(p_data->>'notes', '')), '');
  v_status := coalesce(nullif(p_data->>'status', ''), 'approved');
  if v_status not in ('approved','pending') then raise exception 'סטטוס התחלתי לא תקין'; end if;
  perform _validate_fields(v_name, case when v_phone = '' then '0500000000' else v_phone end, v_type, v_notes); -- טלפון אינו חובה בהזמנה שנוצרת ע"י הוועד
  perform _validate_slot(f, v_date, v_s, v_e, v_guests, ap.id, null, false);
  v_full := f.booking_mode in ('full_day','both') and v_s = f.open_min and v_e = f.close_min;

  begin
    insert into bookings (facility_id, apartment_id, resident_id, apt_number, full_name, phone,
        event_date, start_min, end_min, start_ts, end_ts, block_range, full_day,
        event_type, guests, notes, admin_notes, status, payment_status, payment_amount, deposit_amount, deposit_status,
        created_by, decided_at, decided_by)
    values (f.id, ap.id, v_res, ap.number, v_name, v_phone,
        v_date, v_s, v_e, local_ts(v_date, v_s), local_ts(v_date, v_e),
        tstzrange(local_ts(v_date, v_s), local_ts(v_date, v_e) + make_interval(mins => f.buffer_min), '[)'),
        v_full, v_type, v_guests, v_notes, nullif(btrim(coalesce(p_data->>'admin_notes', '')), ''), v_status,
        case when f.payment_required then 'unpaid' else 'not_required' end,
        case when f.payment_required then f.fee_amount else 0 end,
        case when f.payment_required then f.deposit_amount else 0 end,
        case when f.payment_required and f.deposit_amount > 0 then 'pending' else 'none' end,
        'admin', now(), a.name)
    returning * into b;
  exception when exclusion_violation then
    raise exception 'המועד שנבחר כבר תפוס';
  end;
  perform _log('admin', a.name, 'booking.create', 'booking', b.id::text,
               jsonb_build_object('booking_no', b.booking_no, 'apartment', ap.number, 'date', v_date));
  return _booking_json(b, true);
end $$;

create or replace function admin_update_booking(p_id uuid, p_data jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare
  a admins; f facilities; b bookings; v_fid uuid;
  v_date date; v_s int; v_e int; v_guests int; v_name text; v_phone text; v_type text; v_notes text; v_full boolean;
  v_pay text; v_dep text;
begin
  a := _require_admin();
  select facility_id into v_fid from bookings where id = p_id;
  if not found then raise exception 'ההזמנה לא נמצאה'; end if;
  select * into f from facilities where id = v_fid for update;
  select * into b from bookings where id = p_id for update;

  v_date := coalesce((p_data->>'event_date')::date, b.event_date);
  v_s := coalesce((p_data->>'start_min')::int, b.start_min);
  v_e := coalesce((p_data->>'end_min')::int, b.end_min);
  v_guests := coalesce((p_data->>'guests')::int, b.guests);
  v_name := btrim(coalesce(p_data->>'full_name', b.full_name));
  v_phone := _norm_phone(coalesce(p_data->>'phone', b.phone));
  v_type := btrim(coalesce(p_data->>'event_type', b.event_type));
  v_notes := case when p_data ? 'notes' then nullif(btrim(coalesce(p_data->>'notes', '')), '') else b.notes end;
  v_pay := coalesce(p_data->>'payment_status', b.payment_status);
  v_dep := coalesce(p_data->>'deposit_status', b.deposit_status);
  perform _validate_fields(v_name, v_phone, v_type, v_notes);
  if v_pay not in ('not_required','unpaid','paid','refunded') or v_dep not in ('none','pending','held','returned','kept') then
    raise exception 'סטטוס תשלום לא תקין';
  end if;
  if b.status in ('pending','approved') and (v_date, v_s, v_e) is distinct from (b.event_date, b.start_min, b.end_min) then
    perform _validate_slot(f, v_date, v_s, v_e, v_guests, b.apartment_id, b.id, false);
  end if;
  v_full := f.booking_mode in ('full_day','both') and v_s = f.open_min and v_e = f.close_min;

  begin
    update bookings set
        event_date = v_date, start_min = v_s, end_min = v_e,
        start_ts = local_ts(v_date, v_s), end_ts = local_ts(v_date, v_e),
        block_range = tstzrange(local_ts(v_date, v_s), local_ts(v_date, v_e) + make_interval(mins => f.buffer_min), '[)'),
        full_day = v_full, event_type = v_type, guests = v_guests, notes = v_notes,
        admin_notes = case when p_data ? 'admin_notes' then nullif(btrim(coalesce(p_data->>'admin_notes', '')), '') else admin_notes end,
        full_name = v_name, phone = v_phone,
        payment_status = v_pay, deposit_status = v_dep,
        payment_amount = coalesce((p_data->>'payment_amount')::numeric, payment_amount),
        deposit_amount = coalesce((p_data->>'deposit_amount')::numeric, deposit_amount),
        updated_at = now()
     where id = b.id returning * into b;
  exception when exclusion_violation then
    raise exception 'המועד שנבחר כבר תפוס';
  end;
  perform _log('admin', a.name, 'booking.update', 'booking', b.id::text,
               jsonb_build_object('booking_no', b.booking_no, 'changes', p_data));
  return _booking_json(b, true);
end $$;

-- חסימות
create or replace function admin_list_blocks(p_facility uuid default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return jsonb_build_object(
    'blocks', coalesce((select jsonb_agg(to_jsonb(x) - 'start_ts' - 'end_ts' order by x.date_from)
                          from (select * from blocks where (p_facility is null or facility_id = p_facility) and date_to >= today_local() - 30) x), '[]'::jsonb),
    'recurring', coalesce((select jsonb_agg(to_jsonb(x) order by x.weekday, x.start_min)
                             from recurring_blocks x where (p_facility is null or facility_id = p_facility)), '[]'::jsonb));
end $$;

create or replace function admin_create_block(p_facility uuid, p_from date, p_to date default null, p_start_min int default null, p_end_min int default null, p_reason text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; f facilities; bl blocks; v_to date; v_s timestamptz; v_e timestamptz; v_conf int;
begin
  a := _require_admin();
  select * into f from facilities where id = p_facility for update;
  if not found then raise exception 'המתקן לא נמצא'; end if;
  if p_from is null then raise exception 'יש לבחור תאריך'; end if;
  v_to := coalesce(p_to, p_from);
  if v_to < p_from then raise exception 'תאריך הסיום מוקדם מתאריך ההתחלה'; end if;
  if (p_start_min is null) <> (p_end_min is null) then raise exception 'יש לבחור שעת התחלה וסיום'; end if;
  if p_start_min is null then
    v_s := local_ts(p_from, 0); v_e := local_ts(v_to, 1440);
  else
    if p_start_min < 0 or p_end_min > 1440 or p_start_min >= p_end_min then raise exception 'טווח שעות לא תקין'; end if;
    v_to := p_from; v_s := local_ts(p_from, p_start_min); v_e := local_ts(p_from, p_end_min);
  end if;
  insert into blocks (facility_id, date_from, date_to, start_min, end_min, start_ts, end_ts, reason, created_by)
  values (f.id, p_from, v_to, p_start_min, p_end_min, v_s, v_e, nullif(btrim(coalesce(p_reason, '')), ''), a.name)
  returning * into bl;
  select count(*) into v_conf from bookings b
   where b.facility_id = f.id and b.status in ('pending','approved') and b.start_ts < v_e and b.end_ts > v_s;
  perform _log('admin', a.name, 'block.create', 'block', bl.id::text,
               jsonb_build_object('from', p_from, 'to', v_to, 'start', p_start_min, 'end', p_end_min, 'reason', p_reason, 'conflicts', v_conf));
  return jsonb_build_object('id', bl.id, 'conflicts', v_conf);
end $$;

create or replace function admin_delete_block(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins;
begin
  a := _require_admin();
  delete from blocks where id = p_id;
  if not found then raise exception 'החסימה לא נמצאה'; end if;
  perform _log('admin', a.name, 'block.delete', 'block', p_id::text, '{}'::jsonb);
end $$;

create or replace function admin_create_recurring_block(p_facility uuid, p_weekday int, p_start_min int, p_end_min int,
                                                        p_valid_from date default null, p_valid_until date default null, p_reason text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; rb recurring_blocks; v_conf int;
begin
  a := _require_admin();
  if p_weekday not between 0 and 6 then raise exception 'יום בשבוע לא תקין'; end if;
  if p_start_min < 0 or p_end_min > 1440 or p_start_min >= p_end_min then raise exception 'טווח שעות לא תקין'; end if;
  insert into recurring_blocks (facility_id, weekday, start_min, end_min, valid_from, valid_until, reason, created_by)
  values (p_facility, p_weekday, p_start_min, p_end_min, p_valid_from, p_valid_until, nullif(btrim(coalesce(p_reason, '')), ''), a.name)
  returning * into rb;
  select count(*) into v_conf from bookings b
   where b.facility_id = p_facility and b.status in ('pending','approved') and b.end_ts > now()
     and extract(dow from b.event_date)::int = p_weekday and b.start_min < p_end_min and b.end_min > p_start_min
     and (p_valid_from is null or b.event_date >= p_valid_from) and (p_valid_until is null or b.event_date <= p_valid_until);
  perform _log('admin', a.name, 'block.recurring.create', 'recurring_block', rb.id::text, to_jsonb(rb));
  return jsonb_build_object('id', rb.id, 'conflicts', v_conf);
end $$;

create or replace function admin_delete_recurring_block(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins;
begin
  a := _require_admin();
  delete from recurring_blocks where id = p_id;
  if not found then raise exception 'החסימה לא נמצאה'; end if;
  perform _log('admin', a.name, 'block.recurring.delete', 'recurring_block', p_id::text, '{}'::jsonb);
end $$;

-- דירות ודיירים
create or replace function admin_list_apartments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'number', a.number, 'notes', a.notes, 'active', a.active, 'is_demo', a.is_demo,
      'bookings_total', (select count(*) from bookings b where b.apartment_id = a.id),
      'bookings_future', (select count(*) from bookings b where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()),
      'residents', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email,
                                  'blocked', r.blocked, 'blocked_reason', r.blocked_reason, 'last_login_at', r.last_login_at, 'is_demo', r.is_demo)
                                  order by r.created_at)
                               from residents r where r.apartment_id = a.id), '[]'::jsonb))
      order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
    from apartments a), '[]'::jsonb);
end $$;

create or replace function admin_upsert_apartment(p_id uuid, p_number text, p_notes text default null, p_active boolean default true)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; ap apartments; v_num text := btrim(coalesce(p_number, ''));
begin
  a := _require_admin();
  if v_num = '' or char_length(v_num) > 10 then raise exception 'מספר דירה לא תקין'; end if;
  begin
    if p_id is null then
      insert into apartments (number, notes, active) values (v_num, nullif(btrim(coalesce(p_notes, '')), ''), coalesce(p_active, true)) returning * into ap;
      perform _log('admin', a.name, 'apartment.create', 'apartment', ap.id::text, jsonb_build_object('number', v_num));
    else
      update apartments set number = v_num, notes = nullif(btrim(coalesce(p_notes, '')), ''), active = coalesce(p_active, true)
       where id = p_id returning * into ap;
      if not found then raise exception 'הדירה לא נמצאה'; end if;
      perform _log('admin', a.name, 'apartment.update', 'apartment', ap.id::text, jsonb_build_object('number', v_num, 'active', p_active));
    end if;
  exception when unique_violation then
    raise exception 'דירה עם מספר זה כבר קיימת';
  end;
  return to_jsonb(ap);
end $$;

create or replace function admin_delete_apartment(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; ap apartments;
begin
  a := _require_admin();
  select * into ap from apartments where id = p_id;
  if not found then raise exception 'הדירה לא נמצאה'; end if;
  if exists (select 1 from bookings where apartment_id = p_id) then
    raise exception 'לא ניתן למחוק דירה שיש לה הזמנות (גם היסטוריות). ניתן להשבית אותה במקום.';
  end if;
  delete from apartments where id = p_id;
  perform _log('admin', a.name, 'apartment.delete', 'apartment', p_id::text, jsonb_build_object('number', ap.number));
end $$;

create or replace function admin_upsert_resident(p_id uuid, p_apartment uuid, p_full_name text, p_phone text default null,
                                                 p_blocked boolean default false, p_blocked_reason text default null,
                                                 p_email text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; r residents; v_code text; v_name text := btrim(coalesce(p_full_name, '')); v_phone text := nullif(_norm_phone(p_phone), '');
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
begin
  a := _require_admin();
  if char_length(v_name) < 2 or char_length(v_name) > 80 then raise exception 'יש להזין שם דייר'; end if;
  if (v_phone is null and btrim(coalesce(p_phone, '')) <> '') or (v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$') then
    raise exception 'מספר הטלפון אינו תקין';
  end if;
  if v_email is not null and v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'כתובת האימייל אינה תקינה'; end if;
  if p_id is null then
    if not exists (select 1 from apartments where id = p_apartment) then raise exception 'יש לבחור דירה'; end if;
    v_code := _gen_code();
    insert into residents (apartment_id, full_name, phone, email, code_hash, blocked, blocked_reason)
    values (p_apartment, v_name, v_phone, v_email, _hash_code(v_code), coalesce(p_blocked, false), nullif(btrim(coalesce(p_blocked_reason, '')), ''))
    returning * into r;
    perform _log('admin', a.name, 'resident.create', 'resident', r.id::text, jsonb_build_object('name', v_name));
    return jsonb_build_object('id', r.id, 'code', v_code);
  else
    update residents set full_name = v_name, phone = v_phone, email = v_email, blocked = coalesce(p_blocked, false),
           blocked_reason = case when coalesce(p_blocked, false) then nullif(btrim(coalesce(p_blocked_reason, '')), '') else null end
     where id = p_id returning * into r;
    if not found then raise exception 'הדייר לא נמצא'; end if;
    perform _log('admin', a.name, case when r.blocked then 'resident.block' else 'resident.update' end, 'resident', r.id::text,
                 jsonb_build_object('name', v_name, 'blocked', r.blocked, 'reason', r.blocked_reason));
    return jsonb_build_object('id', r.id);
  end if;
end $$;

create or replace function admin_delete_resident(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; r residents;
begin
  a := _require_admin();
  delete from residents where id = p_id returning * into r;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  perform _log('admin', a.name, 'resident.delete', 'resident', p_id::text, jsonb_build_object('name', r.full_name));
end $$;

create or replace function admin_reset_code(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; r residents; v_code text;
begin
  a := _require_admin();
  v_code := _gen_code();
  update residents set code_hash = _hash_code(v_code), code_changed_at = now() where id = p_id returning * into r;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  delete from sessions where resident_id = p_id;
  delete from login_attempts where key = lower((select number from apartments where id = r.apartment_id));
  perform _log('admin', a.name, 'resident.reset_code', 'resident', p_id::text, jsonb_build_object('name', r.full_name));
  return jsonb_build_object('code', v_code);
end $$;

-- ייבוא רשימת דיירים: [{"apt":"12","name":"...","phone":"..."}]  ← מחזיר קוד אישי לכל דייר
create or replace function admin_import_residents(p_rows jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; x jsonb; v_apt text; v_name text; v_phone text; v_email text; v_code text; v_aid uuid; v_out jsonb := '[]'::jsonb; v_n int := 0;
begin
  a := _require_admin();
  if jsonb_typeof(p_rows) <> 'array' then raise exception 'פורמט לא תקין'; end if;
  if jsonb_array_length(p_rows) > 300 then raise exception 'ניתן לייבא עד 300 שורות בכל פעם'; end if;
  for x in select * from jsonb_array_elements(p_rows) loop
    v_apt := btrim(coalesce(x->>'apt', '')); v_name := btrim(coalesce(x->>'name', '')); v_phone := nullif(_norm_phone(x->>'phone'), ''); v_email := nullif(lower(btrim(coalesce(x->>'email', ''))), '');
    if v_email is not null and v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then raise exception 'אימייל לא תקין בשורה % (דירה %)', v_n + 1, v_apt; end if;
    if v_apt = '' or char_length(v_apt) > 10 then raise exception 'מספר דירה לא תקין בשורה %: "%"', v_n + 1, v_apt; end if;
    if char_length(v_name) < 2 then raise exception 'שם חסר בשורה % (דירה %)', v_n + 1, v_apt; end if;
    if (v_phone is null and btrim(coalesce(x->>'phone', '')) <> '') or (v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$') then
      raise exception 'טלפון לא תקין בשורה % (דירה %)', v_n + 1, v_apt;
    end if;
    insert into apartments (number) values (v_apt) on conflict (number) do nothing;
    select id into v_aid from apartments where number = v_apt;
    v_code := _gen_code();
    insert into residents (apartment_id, full_name, phone, email, code_hash) values (v_aid, v_name, v_phone, v_email, _hash_code(v_code));
    v_out := v_out || jsonb_build_object('apt', v_apt, 'name', v_name, 'phone', v_phone, 'code', v_code);
    v_n := v_n + 1;
  end loop;
  perform _log('admin', a.name, 'resident.import', 'resident', null, jsonb_build_object('count', v_n));
  return v_out;
end $$;

-- תקנון
create or replace function admin_publish_rules(p_items jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; v_ver int; x jsonb; v_clean jsonb := '[]'::jsonb;
begin
  a := _require_admin();
  if jsonb_typeof(p_items) <> 'array' then raise exception 'פורמט לא תקין'; end if;
  for x in select * from jsonb_array_elements(p_items) loop
    if jsonb_typeof(x) <> 'string' then raise exception 'פורמט סעיף לא תקין'; end if;
    if btrim(x #>> '{}') <> '' then
      if char_length(x #>> '{}') > 600 then raise exception 'סעיף ארוך מדי (עד 600 תווים)'; end if;
      v_clean := v_clean || to_jsonb(btrim(x #>> '{}'));
    end if;
  end loop;
  if jsonb_array_length(v_clean) = 0 then raise exception 'התקנון חייב להכיל לפחות סעיף אחד'; end if;
  if jsonb_array_length(v_clean) > 60 then raise exception 'ניתן להגדיר עד 60 סעיפים'; end if;
  select coalesce(max(version), 0) + 1 into v_ver from rules_versions;
  insert into rules_versions (version, items, created_by) values (v_ver, v_clean, a.name);
  perform _log('admin', a.name, 'rules.publish', 'rules', v_ver::text, jsonb_build_object('items', jsonb_array_length(v_clean)));
  return jsonb_build_object('version', v_ver);
end $$;

-- הגדרות
create or replace function admin_list_facilities()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(to_jsonb(f) - 'created_at' order by f.sort_order, f.name) from facilities f), '[]'::jsonb);
end $$;

create or replace function admin_update_facility(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; f facilities;
begin
  a := _require_admin();
  select * into f from facilities where id = p_id for update;
  if not found then raise exception 'המתקן לא נמצא'; end if;
  begin
    update facilities set
      name = coalesce(nullif(btrim(p->>'name'), ''), name),
      description = case when p ? 'description' then nullif(btrim(coalesce(p->>'description', '')), '') else description end,
      active = coalesce((p->>'active')::boolean, active),
      open_min = coalesce((p->>'open_min')::int, open_min),
      close_min = coalesce((p->>'close_min')::int, close_min),
      time_step_min = coalesce((p->>'time_step_min')::int, time_step_min),
      booking_mode = coalesce(p->>'booking_mode', booking_mode),
      max_duration_min = coalesce((p->>'max_duration_min')::int, max_duration_min),
      buffer_min = coalesce((p->>'buffer_min')::int, buffer_min),
      max_guests = coalesce((p->>'max_guests')::int, max_guests),
      max_bookings_per_apt_month = coalesce((p->>'max_bookings_per_apt_month')::int, max_bookings_per_apt_month),
      max_advance_days = coalesce((p->>'max_advance_days')::int, max_advance_days),
      min_advance_hours = coalesce((p->>'min_advance_hours')::int, min_advance_hours),
      allow_short_notice = coalesce((p->>'allow_short_notice')::boolean, allow_short_notice),
      cancel_deadline_hours = coalesce((p->>'cancel_deadline_hours')::int, cancel_deadline_hours),
      allow_resident_edit = coalesce((p->>'allow_resident_edit')::boolean, allow_resident_edit),
      require_approval = coalesce((p->>'require_approval')::boolean, require_approval),
      payment_required = coalesce((p->>'payment_required')::boolean, payment_required),
      fee_amount = coalesce((p->>'fee_amount')::numeric, fee_amount),
      deposit_amount = coalesce((p->>'deposit_amount')::numeric, deposit_amount),
      payment_instructions = case when p ? 'payment_instructions' then nullif(btrim(coalesce(p->>'payment_instructions', '')), '') else payment_instructions end
    where id = p_id returning * into f;
  exception
    when check_violation then raise exception 'ערך לא תקין בהגדרות (בדקו שעות פעילות ומספרים שליליים)';
    when invalid_text_representation or numeric_value_out_of_range then raise exception 'ערך מספרי לא תקין בהגדרות';
  end;
  perform _log('admin', a.name, 'facility.update', 'facility', p_id::text, p);
  return to_jsonb(f) - 'created_at';
end $$;

create or replace function admin_create_facility(p_name text, p_slug text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; f facilities; v_slug text;
begin
  a := _require_admin();
  if char_length(btrim(coalesce(p_name, ''))) < 2 then raise exception 'יש להזין שם מתקן'; end if;
  v_slug := coalesce(nullif(btrim(p_slug), ''), 'facility-' || substr(encode(gen_random_bytes(4), 'hex'), 1, 6));
  insert into facilities (slug, name, sort_order) values (v_slug, btrim(p_name), (select coalesce(max(sort_order), 0) + 1 from facilities)) returning * into f;
  perform _log('admin', a.name, 'facility.create', 'facility', f.id::text, jsonb_build_object('name', f.name));
  return to_jsonb(f) - 'created_at';
exception when unique_violation then raise exception 'מזהה המתקן כבר קיים';
end $$;

create or replace function admin_get_app_settings()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_object_agg(key, value) from app_settings), '{}'::jsonb);
end $$;

create or replace function admin_update_app_settings(p jsonb)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; k text;
begin
  a := _require_admin();
  for k in select * from jsonb_object_keys(p) loop
    if k not in ('building_name','announcement','contact_info') then raise exception 'הגדרה לא מוכרת: %', k; end if;
    if char_length(p->>k) > 1000 then raise exception 'הטקסט ארוך מדי'; end if;
    insert into app_settings(key, value) values (k, btrim(coalesce(p->>k, '')))
    on conflict (key) do update set value = excluded.value;
  end loop;
  perform _log('admin', a.name, 'settings.update', 'settings', null, p);
end $$;

-- יומן פעילות
create or replace function admin_activity(p_limit int default 100, p_offset int default 0, p_q text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_q text := nullif(btrim(coalesce(p_q, '')), '');
begin
  perform _require_admin();
  if v_q is not null then v_q := '%' || replace(replace(v_q, '%', ''), '_', '') || '%'; end if;
  return jsonb_build_object(
    'total', (select count(*) from activity_log l where v_q is null or l.action ilike v_q or l.actor ilike v_q or l.details::text ilike v_q),
    'rows', coalesce((select jsonb_agg(to_jsonb(x) order by x.id desc)
                       from (select * from activity_log l where v_q is null or l.action ilike v_q or l.actor ilike v_q or l.details::text ilike v_q
                              order by l.id desc limit least(greatest(coalesce(p_limit, 100), 1), 500) offset greatest(coalesce(p_offset, 0), 0)) x), '[]'::jsonb));
end $$;

-- ניהול מנהלים
create or replace function admin_list_admins()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(jsonb_build_object('user_id', a.user_id, 'name', a.name, 'role', a.role, 'active', a.active,
                                                       'email', u.email, 'created_at', a.created_at) order by a.created_at)
                     from admins a left join auth.users u on u.id = a.user_id), '[]'::jsonb);
end $$;

create or replace function admin_add_admin(p_email text, p_name text, p_role text default 'admin')
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; v_uid uuid;
begin
  a := _require_admin(true);
  if p_role not in ('admin','owner') then raise exception 'תפקיד לא תקין'; end if;
  if char_length(btrim(coalesce(p_name, ''))) < 2 then raise exception 'יש להזין שם'; end if;
  select id into v_uid from auth.users where lower(email) = lower(btrim(coalesce(p_email, '')));
  if not found then
    raise exception 'לא נמצא משתמש עם האימייל הזה. יש ליצור אותו תחילה ב-Supabase (Authentication ← Users ← Add user).';
  end if;
  insert into admins (user_id, name, role) values (v_uid, btrim(p_name), p_role)
  on conflict (user_id) do update set name = excluded.name, role = excluded.role, active = true;
  perform _log('admin', a.name, 'admin.add', 'admin', v_uid::text, jsonb_build_object('email', p_email, 'role', p_role));
end $$;

create or replace function admin_set_admin_active(p_user uuid, p_active boolean)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins;
begin
  a := _require_admin(true);
  if p_user = a.user_id and not p_active then raise exception 'לא ניתן להשבית את המשתמש שלכם'; end if;
  update admins set active = p_active where user_id = p_user;
  if not found then raise exception 'המנהל לא נמצא'; end if;
  if not exists (select 1 from admins where active and role = 'owner') then
    raise exception 'חייב להישאר לפחות מנהל ראשי פעיל אחד';
  end if;
  perform _log('admin', a.name, case when p_active then 'admin.enable' else 'admin.disable' end, 'admin', p_user::text, '{}'::jsonb);
end $$;

-- גיבוי ושחזור (למנהל ראשי בלבד)
create or replace function admin_export_backup()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t text; v jsonb := '{}'::jsonb; d jsonb;
begin
  perform _require_admin(true);
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log'] loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb) from %I x', t) into d;
    v := v || jsonb_build_object(t, d);
  end loop;
  return jsonb_build_object('format', 'nemal12-backup', 'version', 1, 'exported_at', now(), 'tables', v);
end $$;

create or replace function admin_restore_backup(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; t text; v_tables jsonb; v_counts jsonb := '{}'::jsonb; v_n int;
begin
  a := _require_admin(true);
  if p->>'format' is distinct from 'nemal12-backup' or p ? 'tables' is not true then
    raise exception 'הקובץ אינו קובץ גיבוי תקין של המערכת';
  end if;
  v_tables := p->'tables';
  -- מחיקה לפי סדר תלויות
  delete from sessions; delete from login_attempts;
  delete from bookings; delete from blocks; delete from recurring_blocks;
  delete from residents; delete from apartments; delete from rules_versions;
  delete from app_settings; delete from facilities; delete from activity_log;
  -- הכנסה לפי סדר תלויות
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log'] loop
    if v_tables ? t then
      execute format('insert into %I select * from jsonb_populate_recordset(null::%I, $1)', t, t) using v_tables->t;
      get diagnostics v_n = row_count;
      v_counts := v_counts || jsonb_build_object(t, v_n);
    end if;
  end loop;
  perform setval('booking_seq', coalesce((select max(substring(booking_no from '[0-9]+$')::bigint) from bookings), 0) + 1, false);
  perform setval(pg_get_serial_sequence('activity_log', 'id'), coalesce((select max(id) from activity_log), 0) + 1, false);
  insert into app_settings(key, value) values ('building_name','נמל 12'),('announcement',''),('contact_info','') on conflict do nothing;
  perform _log('admin', a.name, 'backup.restore', 'system', null, v_counts);
  return v_counts;
end $$;

-- הסרת נתוני הדוגמה
create or replace function admin_remove_demo_data()
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; n1 int; n2 int; n3 int;
begin
  a := _require_admin(true);
  delete from bookings where is_demo;                     get diagnostics n1 = row_count;
  delete from residents where is_demo;                    get diagnostics n2 = row_count;
  delete from apartments where is_demo and not exists (select 1 from bookings b where b.apartment_id = apartments.id);
  get diagnostics n3 = row_count;
  perform _log('admin', a.name, 'demo.remove', 'system', null, jsonb_build_object('bookings', n1, 'residents', n2, 'apartments', n3));
  return jsonb_build_object('bookings', n1, 'residents', n2, 'apartments', n3);
end $$;

-- ===== 002: הרשמה עצמית + Webhook ליומן =====
-- שליחת קריאות HTTP מהמסד (חינמי ומובנה ב-Supabase). אם לא זמין (למשל בבדיקות מקומיות) – מדלגים.
do $$ begin
  create extension if not exists pg_net with schema extensions;
exception when others then
  raise notice 'pg_net לא זמין – התראות Webhook לא יישלחו';
end $$;

insert into app_settings(key, value) values
  ('registration_mode', 'open'),      -- open = הרשמה חופשית | code = דורשת קוד בניין | off = כבויה
  ('building_code', ''),
  ('notify_webhook_url', ''),
  ('notify_webhook_secret', '')
on conflict (key) do nothing;

-- ---------------------------------------------------------------- תור ההתראות: פרטים מלאים + עדכוני מועד
create or replace function _queue_booking_notification()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_email text; v_kind text; v_fac text;
begin
  if tg_op = 'UPDATE' and new.status = old.status
     and new.event_date = old.event_date and new.start_min = old.start_min and new.end_min = old.end_min then
    return new;
  end if;
  v_kind := case when tg_op = 'UPDATE' and new.status = old.status then 'booking_updated'
                 else 'booking_' || new.status end;
  select r.email into v_email from residents r where r.id = new.resident_id;
  select f.name into v_fac from facilities f where f.id = new.facility_id;
  insert into notification_outbox(kind, booking_id, recipient_name, recipient_email, recipient_phone, payload)
  values (v_kind, new.id, new.full_name, v_email, new.phone,
          jsonb_build_object('booking_no', new.booking_no, 'event_date', new.event_date, 'start_min', new.start_min,
                             'end_min', new.end_min, 'event_type', new.event_type, 'apt_number', new.apt_number,
                             'status', new.status, 'reason', new.cancel_reason, 'full_name', new.full_name,
                             'phone', new.phone, 'guests', new.guests, 'notes', new.notes,
                             'facility_name', v_fac, 'full_day', new.full_day, 'created_by', new.created_by));
  delete from notification_outbox where created_at < now() - interval '180 days';
  return new;
end $$;

drop trigger if exists bookings_notify on bookings;
create trigger bookings_notify
  after insert or update of status, event_date, start_min, end_min on bookings
  for each row execute function _queue_booking_notification();

-- ---------------------------------------------------------------- שליחת Webhook (יומן גוגל) – לעולם לא מכשיל הזמנה
create or replace function _send_webhook()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare v_url text; v_secret text;
begin
  select value into v_url    from app_settings where key = 'notify_webhook_url';
  select value into v_secret from app_settings where key = 'notify_webhook_secret';
  if coalesce(v_url, '') !~ '^https://' then return new; end if;
  begin
    execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := 8000)'
      using v_url,
            jsonb_build_object('secret', coalesce(v_secret, ''), 'kind', new.kind, 'booking_id', new.booking_id,
                               'booking', new.payload),
            '{"Content-Type":"application/json"}'::jsonb;
  exception when others then
    raise notice 'webhook failed: %', sqlerrm;
  end;
  return new;
end $$;

drop trigger if exists outbox_webhook on notification_outbox;
create trigger outbox_webhook after insert on notification_outbox
  for each row execute function _send_webhook();

-- ---------------------------------------------------------------- הגדרות כלליות (כולל הרשמה ו-Webhook)
create or replace function admin_update_app_settings(p jsonb)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; k text; v text;
begin
  a := _require_admin();
  for k in select * from jsonb_object_keys(p) loop
    if k not in ('building_name','announcement','contact_info','registration_mode','building_code',
                 'notify_webhook_url','notify_webhook_secret') then
      raise exception 'הגדרה לא מוכרת: %', k;
    end if;
    v := btrim(coalesce(p->>k, ''));
    if char_length(v) > 1000 then raise exception 'הטקסט ארוך מדי'; end if;
    if k = 'registration_mode' and v not in ('open','code','off') then raise exception 'מצב הרשמה לא תקין'; end if;
    if k = 'building_code' and v <> '' and char_length(v) not between 4 and 32 then
      raise exception 'קוד הבניין חייב להיות באורך 4-32 תווים';
    end if;
    if k = 'notify_webhook_url' and v <> '' and v !~ '^https://[^ ]+$' then
      raise exception 'כתובת ה-Webhook חייבת להתחיל ב-https://';
    end if;
    insert into app_settings(key, value) values (k, v)
    on conflict (key) do update set value = excluded.value;
  end loop;
  if coalesce((select value from app_settings where key = 'registration_mode'), 'open') = 'code'
     and coalesce((select value from app_settings where key = 'building_code'), '') = '' then
    raise exception 'במצב "קוד בניין" יש להגדיר קוד בניין';
  end if;
  -- הסודות עצמם לא נרשמים ביומן הפעילות
  perform _log('admin', a.name, 'settings.update', 'settings', null,
               p - 'building_code' - 'notify_webhook_secret' - 'notify_webhook_url');
end $$;

-- ---------------------------------------------------------------- קונפיגורציה ציבורית (כולל מצב הרשמה)
create or replace function get_public_config()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  return jsonb_build_object(
    'tz', 'Asia/Jerusalem',
    'today', to_char(today_local(), 'YYYY-MM-DD'),
    'building_name', (select value from app_settings where key = 'building_name'),
    'announcement',  (select value from app_settings where key = 'announcement'),
    'contact_info',  (select value from app_settings where key = 'contact_info'),
    'registration_mode', coalesce((select value from app_settings where key = 'registration_mode'), 'open'),
    'rules_version', (select max(version) from rules_versions),
    'facilities', coalesce((select jsonb_agg(to_jsonb(f) - 'created_at' order by f.sort_order, f.name)
                              from facilities f where f.active), '[]'::jsonb)
  );
end $$;

-- ---------------------------------------------------------------- הרשמה עצמית של דייר
--  מקבל: דירה, שם, טלפון, קוד אישי (ריק = המערכת מפיקה קוד), קוד בניין (אם נדרש).
--  דייר שנרשם שוב עם אותה דירה ואותו טלפון – הקוד שלו מתחלף (שחזור קוד שנשכח).
create or replace function resident_register(
  p_apartment text, p_name text, p_phone text, p_code text default null, p_building_code text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_mode text := coalesce((select value from app_settings where key = 'registration_mode'), 'open');
  v_bc   text := coalesce((select value from app_settings where key = 'building_code'), '');
  v_apt_txt text := btrim(coalesce(p_apartment, ''));
  v_name text := btrim(coalesce(p_name, ''));
  v_phone text := _norm_phone(p_phone);
  v_code text := btrim(coalesce(p_code, ''));
  v_generated boolean := false;
  v_key text; v_n int; v_apt apartments; r residents; v_token text; v_tries int := 0; v_clash boolean;
begin
  if v_mode = 'off' then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'ההרשמה העצמית אינה פתוחה. פנו לוועד הבית.');
  end if;
  if v_apt_txt !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הדירה אינו תקין');
  end if;
  if char_length(v_name) not between 2 and 60 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין שם מלא (2-60 תווים)');
  end if;
  if v_phone !~ '^\+?[0-9]{9,14}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הטלפון אינו תקין');
  end if;
  if v_code <> '' and (v_code !~ '^[0-9]{6}$' or v_code ~ '^(.)\1{5}$' or v_code in ('123456','654321','012345','123123','121212')) then
    return jsonb_build_object('ok', false, 'error', 'weak_code',
      'message', 'הקוד חייב להיות 6 ספרות, ולא פשוט מדי (למשל 123456). אפשר להשאיר ריק והמערכת תפיק קוד.');
  end if;

  delete from login_attempts where at < now() - interval '1 day';

  -- הגבלות קצב (נגד יצירת חשבונות המוני וניחוש קוד בניין)
  select count(*) into v_n from login_attempts where key = 'reg:*' and at > now() - interval '1 hour';
  if v_n >= 40 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי הרשמות. נסו שוב מאוחר יותר.');
  end if;
  v_key := 'reg:' || lower(v_apt_txt);
  select count(*) into v_n from login_attempts where key = v_key and at > now() - interval '1 hour';
  if v_n >= 8 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי ניסיונות עבור דירה זו. נסו שוב בעוד שעה או פנו לוועד.');
  end if;

  if v_mode = 'code' then
    select count(*) into v_n from login_attempts where key = 'regcode:*' and not ok and at > now() - interval '15 minutes';
    if v_n >= 10 then
      return jsonb_build_object('ok', false, 'error', 'locked', 'message', 'יותר מדי ניסיונות עם קוד בניין שגוי. נסו שוב בעוד 15 דקות.');
    end if;
    if v_bc = '' or btrim(coalesce(p_building_code, '')) <> v_bc then
      insert into login_attempts(key, ok) values ('regcode:*', false);
      return jsonb_build_object('ok', false, 'error', 'bad_building_code', 'message', 'קוד הבניין שגוי');
    end if;
  end if;

  insert into login_attempts(key, ok) values ('reg:*', true), (v_key, true);

  select * into v_apt from apartments where lower(number) = lower(v_apt_txt);
  if found and not v_apt.active then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'הדירה אינה פעילה. פנו לוועד הבית.');
  end if;
  if not found then
    insert into apartments(number) values (v_apt_txt) returning * into v_apt;
  end if;

  select * into r from residents where apartment_id = v_apt.id and _norm_phone(phone) = v_phone limit 1;
  if found and r.blocked then
    return jsonb_build_object('ok', false, 'error', 'blocked', 'message', 'החשבון נחסם. פנו לוועד הבית.');
  end if;
  if not found then
    select count(*) into v_n from residents where apartment_id = v_apt.id;
    if v_n >= 8 then
      return jsonb_build_object('ok', false, 'error', 'full', 'message', 'כבר נרשמו מספר רב של דיירים לדירה זו. פנו לוועד הבית.');
    end if;
  end if;

  -- קוד: מוצע ע"י הדייר או מופק אוטומטית; ייחודי בתוך הדירה (כניסה = דירה + קוד)
  loop
    if v_code = '' then v_code := _gen_code(); v_generated := true; end if;
    select exists(select 1 from residents x where x.apartment_id = v_apt.id
                     and (r.id is null or x.id <> r.id) and x.code_hash = crypt(v_code, x.code_hash)) into v_clash;
    exit when not v_clash;
    if not v_generated then
      return jsonb_build_object('ok', false, 'error', 'code_taken', 'message', 'הקוד כבר בשימוש בדירה. בחרו קוד אחר.');
    end if;
    v_code := ''; v_tries := v_tries + 1;
    exit when v_tries > 20;
  end loop;

  if r.id is null then
    insert into residents(apartment_id, full_name, phone, code_hash)
    values (v_apt.id, v_name, v_phone, _hash_code(v_code)) returning * into r;
  else
    update residents set full_name = v_name, code_hash = _hash_code(v_code), code_changed_at = now()
     where id = r.id returning * into r;
    delete from sessions where resident_id = r.id;
  end if;

  perform _log('resident', 'דירה ' || v_apt.number || ' – ' || v_name, 'resident.register', 'resident', r.id::text,
               jsonb_build_object('apartment', v_apt.number, 'mode', v_mode));

  v_token := encode(gen_random_bytes(24), 'hex');
  insert into sessions(token_hash, resident_id, expires_at)
  values (encode(digest(v_token, 'sha256'), 'hex'), r.id, now() + interval '30 days');
  update residents set last_login_at = now() where id = r.id;

  return jsonb_build_object('ok', true, 'token', v_token,
    'generated_code', case when v_generated then v_code end,
    'resident', jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone,
                                   'apartment', v_apt.number, 'blocked', r.blocked));
end $$;

-- ----------------------------------------------------------------------------
--  הרשאות הרצה: ברירת המחדל סגורה; פותחים רק את ה-API המכוון
-- ----------------------------------------------------------------------------
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;

-- =============================================================================
--  003 — מודול הצבעות דיירים (BETA)
--  בטוח להרצה חוזרת. לא משנה ולא מוחק נתוני הזמנות קיימים.
--  מופיע גם בסוף schema.sql (להתקנה חדשה); להתקנות קיימות: מדביקים ב-SQL Editor ומריצים.
--
--  עקרונות:
--   * כל הגישה דרך פונקציות RPC מאובטחות; הטבלאות סגורות (RLS + ללא הרשאות).
--   * קול אחד לדירה: מפתח ראשי (poll_id, apartment_id) בטבלת ההשתתפות + נעילת ייעוץ + אינדקסים ייחודיים בקלפיות.
--   * בהצבעה חשאית: רישום ההשתתפות (איזו דירה הצביעה) נפרד מתוכן הקלפי, והקלפי אינו נושא דירה/שעה/שם.
--   * תוצאות מחושבות תמיד מהקלפיות שהתקבלו בפועל; לאחר הסגירה אין אפשרות לשנות קלפיות או תוצאה.
-- =============================================================================

-- ---------------------------------------------------------------- גיבוי אוטומטי לפני השינוי (פעם אחת)
-- עותק של כל הטבלאות הקיימות בסכמה backup_pre_voting. אפשר למחוק אותה כשבטוח שהכול תקין: drop schema backup_pre_voting cascade;
do $$
declare t text;
begin
  if not exists (select 1 from information_schema.schemata where schema_name = 'backup_pre_voting') then
    create schema backup_pre_voting;
    foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log','admins'] loop
      execute format('create table backup_pre_voting.%I as table public.%I', t, t);
    end loop;
    revoke all on schema backup_pre_voting from anon, authenticated;
  end if;
end $$;

-- ---------------------------------------------------------------- אימות דיירים (שיוך לדירה מאומת)
alter table residents add column if not exists verified    boolean not null default false;
alter table residents add column if not exists verified_at timestamptz;
alter table residents add column if not exists verified_by text;

insert into app_settings(key, value) values ('voting_enabled', '0') on conflict (key) do nothing;

create sequence if not exists poll_seq;

-- מפתח פנימי ליצירת מזהה קלפי (HMAC). אינו נחשף באף API.
create table if not exists vote_secret (
  id     int primary key default 1 check (id = 1),
  secret text not null
);

-- ---------------------------------------------------------------- טבלאות
create table if not exists polls (
  id                  uuid primary key default gen_random_uuid(),
  poll_no             bigint not null unique default nextval('poll_seq'),
  title               text not null,
  description         text not null default '',
  background          text not null default '',
  category            text not null default 'general',
  poll_type           text not null default 'yes_no',
  status              text not null default 'draft',
  opens_at            timestamptz,
  closes_at           timestamptz,
  original_closes_at  timestamptz,
  extended_count      int  not null default 0,
  total_expense       numeric(12,2),
  cost_per_apt        numeric(12,2),
  secret              boolean not null default false,
  min_participation_pct int not null default 0,
  majority_rule       text not null default 'simple',
  majority_custom_pct numeric(5,2),
  majority_basis      text not null default 'valid',
  allow_abstain       boolean not null default true,
  allow_change        boolean not null default false,
  results_reveal      text not null default 'after_end',
  require_final       boolean not null default false,
  eligible_all        boolean not null default true,
  attachments         jsonb not null default '[]'::jsonb,
  outcome             text,
  decided_at          timestamptz,
  closed_how          text,
  close_reason        text,
  cancel_reason       text,
  created_by          text,
  created_at          timestamptz not null default now(),
  published_at        timestamptz,
  published_by        text,
  exec_status         text not null default 'todo',
  exec_note           text,
  exec_est_date       date,
  exec_docs           jsonb not null default '[]'::jsonb,
  exec_updated_at     timestamptz,
  constraint polls_category check (category in ('general','maintenance','finance','vendor','rules','meeting','other')),
  constraint polls_type check (poll_type in ('yes_no','single','multi','survey','vendor','date')),
  constraint polls_status check (status in ('draft','published','closed','cancelled')),
  constraint polls_rule check (majority_rule in ('simple','all_eligible','two_thirds','three_quarters','unanimous','custom')),
  constraint polls_basis check (majority_basis in ('valid','cast','eligible')),
  constraint polls_reveal check (results_reveal in ('after_end','live')),
  constraint polls_minpct check (min_participation_pct between 0 and 100),
  constraint polls_custom check (majority_rule <> 'custom' or (majority_custom_pct is not null and majority_custom_pct > 0 and majority_custom_pct <= 100)),
  constraint polls_exec check (exec_status in ('todo','in_progress','waiting_vendor','done','superseded')),
  constraint polls_outcome check (outcome is null or outcome in ('approved','rejected','no_majority','no_quorum','tie','survey_done','cancelled')),
  constraint polls_dates check (status = 'draft' or (opens_at is not null and closes_at is not null and closes_at > opens_at))
);
create index if not exists polls_status_idx on polls(status, closes_at);

create table if not exists poll_options (
  id       uuid primary key default gen_random_uuid(),
  poll_id  uuid not null references polls(id) on delete cascade,
  position int  not null,
  label    text not null,
  details  text,
  price    numeric(12,2),
  url      text,
  role     text not null default 'other',
  constraint poll_options_role check (role in ('yes','no','abstain','other')),
  unique (poll_id, position)
);

create table if not exists poll_eligible (
  poll_id      uuid not null references polls(id) on delete cascade,
  apartment_id uuid not null references apartments(id) on delete cascade,
  primary key (poll_id, apartment_id)
);

-- רישום השתתפות: איזו דירה הצביעה (ללא תוכן ההצבעה). מפתח ראשי = קול אחד לדירה.
create table if not exists poll_participation (
  poll_id      uuid not null references polls(id) on delete cascade,
  apartment_id uuid not null references apartments(id) on delete restrict,
  resident_id  uuid references residents(id) on delete set null,
  voted_at     timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  primary key (poll_id, apartment_id)
);

-- קלפיות: בהצבעה חשאית apartment_id ריק, ואין שעה ואין זיהוי.
create table if not exists poll_ballots (
  id           uuid primary key default gen_random_uuid(),
  poll_id      uuid not null references polls(id) on delete cascade,
  ballot_ref   text not null,
  apartment_id uuid references apartments(id) on delete restrict,
  unique (poll_id, ballot_ref)
);
create unique index if not exists poll_ballots_apt_uq on poll_ballots(poll_id, apartment_id) where apartment_id is not null;

create table if not exists poll_ballot_choices (
  ballot_id uuid not null references poll_ballots(id) on delete cascade,
  option_id uuid not null references poll_options(id) on delete cascade,
  primary key (ballot_id, option_id)
);

create table if not exists poll_exec_updates (
  id      bigserial primary key,
  poll_id uuid not null references polls(id) on delete cascade,
  at      timestamptz not null default now(),
  status  text not null,
  note    text,
  by_name text
);
create index if not exists poll_exec_poll_idx on poll_exec_updates(poll_id, at);

do $$ declare t text; begin
  foreach t in array array['vote_secret','polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on table %I from anon, authenticated', t);
  end loop;
  revoke all on sequence poll_seq from anon, authenticated;
  revoke all on sequence poll_exec_updates_id_seq from anon, authenticated;
end $$;

-- ---------------------------------------------------------------- פונקציות עזר
create or replace function _voting_enabled()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_settings where key = 'voting_enabled'), '0') = '1'
$$;

create or replace function _vote_key()
returns text language plpgsql volatile security definer set search_path = public, extensions as $$
declare s text;
begin
  select secret into s from vote_secret where id = 1;
  if s is null then
    insert into vote_secret(id, secret) values (1, encode(gen_random_bytes(32), 'hex')) on conflict (id) do nothing;
    select secret into s from vote_secret where id = 1;
  end if;
  return s;
end $$;

create or replace function _ballot_ref(p_poll uuid, p_apt uuid, p_stable boolean)
returns text language plpgsql volatile security definer set search_path = public, extensions as $$
begin
  if p_stable then
    return encode(hmac(p_poll::text || ':' || p_apt::text, _vote_key(), 'sha256'), 'hex');
  end if;
  return encode(gen_random_bytes(16), 'hex');   -- אין קישור בין הדירה לקלפי
end $$;

create or replace function _local_ts(p text)
returns timestamptz language plpgsql immutable as $$
begin
  if p is null or btrim(p) = '' then return null; end if;
  if p !~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}' then raise exception 'פורמט תאריך/שעה לא תקין'; end if;
  return (replace(left(btrim(p), 16), ' ', 'T')::timestamp) at time zone 'Asia/Jerusalem';
end $$;

create or replace function _poll_phase(p polls)
returns text language sql stable as $$
  select case
    when p.status = 'draft' then 'draft'
    when p.status = 'cancelled' then 'cancelled'
    when p.status = 'closed' then 'closed'
    when now() < p.opens_at then 'scheduled'
    when now() < p.closes_at then 'active'
    else 'ended' end
$$;

create or replace function _poll_editable(p polls)
returns boolean language sql stable as $$
  select p.status = 'draft' or (p.status = 'published' and p.opens_at > now())
$$;

create or replace function _poll_voting_open(p_poll uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from polls where id = p_poll and status = 'published' and now() >= opens_at and now() < closes_at)
$$;

create or replace function _meets(p_rule text, p_custom numeric, p_cnt bigint, p_basis bigint)
returns boolean language sql immutable as $$
  select p_basis > 0 and case p_rule
    when 'simple'         then p_cnt * 2 > p_basis
    when 'all_eligible'   then p_cnt * 2 > p_basis
    when 'two_thirds'     then p_cnt * 3 >= p_basis * 2
    when 'three_quarters' then p_cnt * 4 >= p_basis * 3
    when 'unanimous'      then p_cnt = p_basis
    when 'custom'         then p_cnt * 100 >= p_basis * coalesce(p_custom, 100)
    else false end
$$;

-- ---------------------------------------------------------------- טריגרים: אכיפה ברמת המסד
create or replace function _polls_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if current_setting('n12.restore', true) = '1' then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status <> 'draft' then raise exception 'לא ניתן למחוק הצבעה שנפתחה – אפשר לבטל אותה (היא נשמרת בארכיון)'; end if;
    return old;
  end if;
  if old.status in ('closed','cancelled') and
     (new.status, new.outcome, new.opens_at, new.closes_at, new.decided_at)
       is distinct from (old.status, old.outcome, old.opens_at, old.closes_at, old.decided_at) then
    raise exception 'לא ניתן לשנות הצבעה שהסתיימה או בוטלה';
  end if;
  if not (old.status = 'draft' or (old.status = 'published' and old.opens_at > now())) then
    if (new.title, new.description, new.background, new.category, new.poll_type, new.opens_at, new.total_expense, new.cost_per_apt,
        new.secret, new.min_participation_pct, new.majority_rule, new.majority_custom_pct, new.majority_basis,
        new.allow_abstain, new.allow_change, new.results_reveal, new.require_final, new.eligible_all, new.attachments, new.poll_no)
       is distinct from
       (old.title, old.description, old.background, old.category, old.poll_type, old.opens_at, old.total_expense, old.cost_per_apt,
        old.secret, old.min_participation_pct, old.majority_rule, old.majority_custom_pct, old.majority_basis,
        old.allow_abstain, old.allow_change, old.results_reveal, old.require_final, old.eligible_all, old.attachments, old.poll_no) then
      raise exception 'לא ניתן לשנות שאלה, אפשרויות, זכאות או כללי רוב לאחר פתיחת ההצבעה. יש לבטל ולפתוח הצבעה חדשה (שכפול).';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists polls_guard on polls;
create trigger polls_guard before update or delete on polls for each row execute function _polls_guard();

create or replace function _poll_children_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_poll uuid; p polls;
begin
  if tg_op = 'DELETE' then v_poll := old.poll_id; else v_poll := new.poll_id; end if;
  if current_setting('n12.restore', true) = '1' then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  select * into p from polls where id = v_poll;
  if found and not _poll_editable(p) then
    raise exception 'לא ניתן לשנות אפשרויות או זכאות לאחר פתיחת ההצבעה';
  end if;
  if tg_op = 'DELETE' then return old; else return new; end if;   -- אם ההצבעה נמחקת (טיוטה) – מחיקה מדורגת
end $$;
drop trigger if exists poll_options_guard on poll_options;
create trigger poll_options_guard before insert or update or delete on poll_options for each row execute function _poll_children_guard();
drop trigger if exists poll_eligible_guard on poll_eligible;
create trigger poll_eligible_guard before insert or update or delete on poll_eligible for each row execute function _poll_children_guard();

create or replace function _poll_vote_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_poll uuid; v_ballot uuid;
begin
  if current_setting('n12.restore', true) = '1' then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if tg_table_name = 'poll_ballot_choices' then
    if tg_op = 'DELETE' then v_ballot := old.ballot_id; else v_ballot := new.ballot_id; end if;
    select poll_id into v_poll from poll_ballots where id = v_ballot;
  else
    if tg_op = 'DELETE' then v_poll := old.poll_id; else v_poll := new.poll_id; end if;
  end if;
  -- מחיקה מדורגת של טיוטה (ההצבעה כבר נמחקה) – מותרת
  if v_poll is null or not exists (select 1 from polls where id = v_poll) then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if not _poll_voting_open(v_poll) then
    raise exception 'ההצבעה סגורה – לא ניתן להוסיף או לשנות קולות';
  end if;
  if tg_op = 'UPDATE' and tg_table_name = 'poll_participation' then
    if new.apartment_id is distinct from old.apartment_id or new.poll_id is distinct from old.poll_id then
      raise exception 'לא ניתן לשנות את הדירה של קול שנקלט';
    end if;
  end if;
  if tg_op = 'DELETE' then return old; else return new; end if;
end $$;
drop trigger if exists poll_participation_guard on poll_participation;
create trigger poll_participation_guard before insert or update or delete on poll_participation for each row execute function _poll_vote_guard();
drop trigger if exists poll_ballots_guard on poll_ballots;
create trigger poll_ballots_guard before insert or update or delete on poll_ballots for each row execute function _poll_vote_guard();
drop trigger if exists poll_choices_guard on poll_ballot_choices;
create trigger poll_choices_guard before insert or update or delete on poll_ballot_choices for each row execute function _poll_vote_guard();

-- מניעת מחיקת דירה שהשתתפה בהצבעה (אפשר להשבית אותה)
create or replace function _apartment_vote_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if current_setting('n12.restore', true) = '1' then return old; end if;
  if exists (select 1 from poll_participation where apartment_id = old.id)
     or exists (select 1 from poll_eligible e join polls p on p.id = e.poll_id where e.apartment_id = old.id and p.status <> 'draft') then
    raise exception 'לא ניתן למחוק דירה שהוגדרה כזכאית או השתתפה בהצבעה. אפשר להשבית אותה במקום.';
  end if;
  return old;
end $$;
drop trigger if exists apartments_vote_guard on apartments;
create trigger apartments_vote_guard before delete on apartments for each row execute function _apartment_vote_guard();

-- אימות דייר: רק מנהל מאמת. דייר שנוצר ע"י מנהל מאומת אוטומטית; הרשמה עצמית – לא.
-- החלפת קוד ע"י הדייר עצמו (שחזור קוד) מבטלת את האימות עד לאישור מחדש. שינוי דירה אינו אפשרי לדייר.
create or replace function _residents_verify_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if current_setting('n12.restore', true) = '1' then return new; end if;
  if tg_op = 'INSERT' then
    if is_admin() then
      new.verified := true; new.verified_at := now(); new.verified_by := _admin_label();
    else
      new.verified := false; new.verified_at := null; new.verified_by := null;
    end if;
    return new;
  end if;
  if not is_admin() then
    new.apartment_id := old.apartment_id;
    new.verified_at := old.verified_at; new.verified_by := old.verified_by;
    if new.code_hash is distinct from old.code_hash then
      new.verified := false; new.verified_at := null; new.verified_by := null;
    else
      new.verified := old.verified;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists residents_verify_guard on residents;
create trigger residents_verify_guard before insert or update on residents for each row execute function _residents_verify_guard();

-- ---------------------------------------------------------------- חישוב תוצאות
create or replace function _poll_tally(p polls)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_elig int; v_voted int; v_counts jsonb;
begin
  select count(*) into v_elig  from poll_eligible where poll_id = p.id;
  select count(*) into v_voted from poll_participation where poll_id = p.id;
  select coalesce(jsonb_object_agg(o.id::text, coalesce(c.n, 0)), '{}'::jsonb) into v_counts
    from poll_options o
    left join (select bc.option_id, count(*) n
                 from poll_ballot_choices bc join poll_ballots b on b.id = bc.ballot_id
                where b.poll_id = p.id group by bc.option_id) c on c.option_id = o.id
   where o.poll_id = p.id;
  return jsonb_build_object('eligible', v_elig, 'voted', v_voted, 'counts', v_counts);
end $$;

-- הערכת תוצאה לפי הכללים שהוגדרו. outcome: approved|rejected|no_majority|no_quorum|tie|survey_done
create or replace function _poll_eval(p polls, t jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_elig bigint := (t->>'eligible')::bigint; v_voted bigint := (t->>'voted')::bigint;
  v_quorum boolean; v_basis bigint; v_out text; v_win uuid; v_wlabel text; v_lead bigint := 0; v_top int := 0;
  v_yes bigint := 0; v_no bigint := 0; v_valid bigint := 0; o record; v_cnt bigint; v_rule text;
begin
  v_quorum := v_voted * 100 >= v_elig * p.min_participation_pct;
  if p.poll_type in ('multi','survey') then
    return jsonb_build_object('outcome', 'survey_done', 'quorum_met', v_quorum, 'majority_met', null, 'basis', null, 'lead', null);
  end if;
  for o in select * from poll_options where poll_id = p.id order by position loop
    v_cnt := coalesce((t->'counts'->>o.id::text)::bigint, 0);
    if o.role = 'yes' then v_yes := v_cnt; elsif o.role = 'no' then v_no := v_cnt; end if;
    if o.role <> 'abstain' then
      v_valid := v_valid + v_cnt;
      if v_cnt > v_lead then v_lead := v_cnt; v_win := o.id; v_wlabel := o.label; v_top := 1;
      elsif v_cnt = v_lead then v_top := v_top + 1; end if;
    end if;
  end loop;
  v_basis := case when p.majority_rule = 'all_eligible' then v_elig
                  else case p.majority_basis when 'eligible' then v_elig when 'cast' then v_voted else v_valid end end;
  v_rule := p.majority_rule;
  if p.poll_type = 'yes_no' then v_lead := v_yes; end if;

  if not v_quorum then
    v_out := 'no_quorum';
  elsif p.poll_type = 'yes_no' then
    if v_yes = v_no and v_yes > 0 then v_out := 'tie';
    elsif v_yes > v_no then v_out := case when _meets(v_rule, p.majority_custom_pct, v_yes, v_basis) then 'approved' else 'no_majority' end;
    elsif v_no > v_yes then v_out := 'rejected';
    else v_out := 'no_majority'; end if;
    select id, label into v_win, v_wlabel from poll_options where poll_id = p.id and role = case when v_out = 'rejected' then 'no' else 'yes' end;
    if v_out not in ('approved','rejected') then v_win := null; v_wlabel := null; end if;
  else
    if v_lead = 0 then v_out := 'no_majority';
    elsif v_top > 1 then v_out := 'tie'; v_win := null; v_wlabel := null;
    elsif _meets(v_rule, p.majority_custom_pct, v_lead, v_basis) then v_out := 'approved';
    else v_out := 'no_majority'; v_win := null; v_wlabel := null; end if;
  end if;
  if v_out not in ('approved','rejected') then v_win := null; v_wlabel := null; end if;
  return jsonb_build_object('outcome', v_out, 'quorum_met', v_quorum, 'basis', v_basis, 'lead', v_lead,
                            'majority_met', case when p.poll_type = 'yes_no' then _meets(v_rule, p.majority_custom_pct, v_yes, v_basis)
                                                 else _meets(v_rule, p.majority_custom_pct, v_lead, v_basis) end,
                            'winner_id', v_win, 'winner_label', v_wlabel);
end $$;

create or replace function _poll_rule_text(p polls)
returns text language sql immutable as $$
  select case
    when p.poll_type in ('multi','survey') then 'סקר לא מחייב – אין החלטה ואין דרישת רוב'
    else (case p.majority_rule
            when 'simple' then 'רוב רגיל (יותר מ-50%)'
            when 'all_eligible' then 'רוב מכלל הדירות הזכאיות (יותר מ-50% מכל הדירות הזכאיות)'
            when 'two_thirds' then 'רוב של שני שלישים (לפחות 66.7%)'
            when 'three_quarters' then 'רוב של 75% לפחות'
            when 'unanimous' then 'פה אחד (100%)'
            else 'רוב של ' || trim(trailing '.' from trim(trailing '0' from p.majority_custom_pct::text)) || '% לפחות' end)
         || (case when p.majority_rule = 'all_eligible' then ''
                  else (case p.majority_basis
                          when 'valid' then ', מתוך ההצבעות התקפות (נמנעים אינם נספרים בבסיס החישוב)'
                          when 'cast' then ', מתוך כלל הדירות שהצביעו (נמנעים נספרים בבסיס החישוב)'
                          else ', מתוך כלל הדירות הזכאיות (דירה שלא הצביעה נספרת כבסיס חישוב)' end) end)
  end
$$;

-- סיום הצבעה: חישוב ושמירת תוצאה סופית. נקרא רק מפונקציות פנימיות.
create or replace function _poll_finalize(p_id uuid, p_how text, p_actor text)
returns void language plpgsql volatile security definer set search_path = public as $$
declare p polls; t jsonb; ev jsonb; v_at timestamptz;
begin
  select * into p from polls where id = p_id for update;
  if not found or p.status <> 'published' then return; end if;
  t := _poll_tally(p); ev := _poll_eval(p, t);
  v_at := case when p_how = 'auto' then p.closes_at else now() end;
  update polls set status = 'closed', outcome = ev->>'outcome', decided_at = v_at, closed_how = p_how where id = p.id;
  perform _log(case when p_actor = 'system' then 'system' else 'admin' end, p_actor,
               case p_how when 'auto' then 'poll.auto_close' when 'finalized' then 'poll.finalize' else 'poll.close' end,
               'poll', p.id::text, jsonb_build_object('title', p.title, 'outcome', ev->>'outcome', 'eligible', t->>'eligible', 'voted', t->>'voted'));
end $$;

create or replace function _poll_sync()
returns void language plpgsql volatile security definer set search_path = public as $$
declare x uuid;
begin
  for x in select id from polls where status = 'published' and closes_at <= now() and not require_final order by closes_at for update skip locked loop
    perform _poll_finalize(x, 'auto', 'system');
  end loop;
end $$;

-- ---------------------------------------------------------------- בניית תצוגת הצבעה (לדייר / למנהל)
create or replace function _outcome_label(p_out text)
returns text language sql immutable as $$
  select case p_out
    when 'approved' then 'ההצעה אושרה' when 'rejected' then 'ההצעה נדחתה'
    when 'no_majority' then 'לא הושג הרוב הנדרש' when 'no_quorum' then 'לא הושג אחוז ההשתתפות המינימלי'
    when 'tie' then 'תיקו' when 'survey_done' then 'סקר הסתיים'
    when 'pending_final' then 'ממתין לאימות סופי של הוועד' when 'cancelled' then 'ההצבעה בוטלה' else null end
$$;

create or replace function _poll_view(p polls, p_apt uuid, p_admin boolean, p_full boolean)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  ph text := _poll_phase(p); t jsonb := _poll_tally(p); ev jsonb; v_show boolean; v_out text;
  v_voted bigint := (t->>'voted')::bigint; v_elig bigint := (t->>'eligible')::bigint;
  v_opts jsonb; v_my jsonb := jsonb_build_object('voted', false, 'option_ids', null); v_ids jsonb; v_has boolean;
  v_exec jsonb; v_ref text;
begin
  v_show := p.status <> 'cancelled' and (ph in ('ended','closed') or (ph = 'active' and p.results_reveal = 'live'));
  if p.status <> 'cancelled' and ph in ('ended','closed') then ev := _poll_eval(p, t); end if;
  v_out := case when p.status = 'cancelled' then 'cancelled'
                when p.status = 'closed' then p.outcome
                when ph = 'ended' then 'pending_final' end;

  if p_full or v_show then
    select coalesce(jsonb_agg(
             jsonb_build_object('id', o.id, 'label', o.label, 'details', o.details, 'price', o.price, 'url', o.url, 'role', o.role)
             || case when v_show then jsonb_build_object(
                  'count', coalesce((t->'counts'->>o.id::text)::int, 0),
                  'pct', case when v_voted > 0 then round(coalesce((t->'counts'->>o.id::text)::numeric, 0) * 100 / v_voted, 1) else 0 end,
                  'is_winner', ev is not null and (ev->>'winner_id') = o.id::text)
                else '{}'::jsonb end
             order by o.position), '[]'::jsonb)
      into v_opts from poll_options o where o.poll_id = p.id;
  else
    v_opts := '[]'::jsonb;
  end if;

  if p_apt is not null then
    select exists (select 1 from poll_participation where poll_id = p.id and apartment_id = p_apt) into v_has;
    if v_has then
      if not p.secret then
        select jsonb_agg(bc.option_id) into v_ids from poll_ballots b join poll_ballot_choices bc on bc.ballot_id = b.id
         where b.poll_id = p.id and b.apartment_id = p_apt;
      elsif p.allow_change then
        v_ref := _ballot_ref(p.id, p_apt, true);
        select jsonb_agg(bc.option_id) into v_ids from poll_ballots b join poll_ballot_choices bc on bc.ballot_id = b.id
         where b.poll_id = p.id and b.ballot_ref = v_ref;
      end if;
      v_my := jsonb_build_object('voted', true, 'option_ids', v_ids);
    end if;
  end if;

  v_exec := jsonb_build_object('status', p.exec_status, 'note', p.exec_note, 'est_date', p.exec_est_date, 'docs', p.exec_docs, 'updated_at', p.exec_updated_at);
  if p_full then
    v_exec := v_exec || jsonb_build_object('updates', coalesce((select jsonb_agg(jsonb_build_object('at', u.at, 'status', u.status, 'note', u.note) order by u.at desc)
                                                                  from poll_exec_updates u where u.poll_id = p.id), '[]'::jsonb));
  end if;

  return jsonb_build_object(
    'id', p.id, 'no', p.poll_no, 'title', p.title, 'description', p.description, 'category', p.category, 'type', p.poll_type,
    'status', p.status, 'phase', ph, 'server_now', now(),
    'opens_at', p.opens_at, 'closes_at', p.closes_at, 'original_closes_at', p.original_closes_at, 'extended_count', p.extended_count,
    'secret', p.secret, 'allow_change', p.allow_change, 'allow_abstain', p.allow_abstain, 'results_reveal', p.results_reveal,
    'min_pct', p.min_participation_pct, 'majority_rule', p.majority_rule, 'majority_basis', p.majority_basis,
    'majority_custom_pct', p.majority_custom_pct, 'rule_text', _poll_rule_text(p), 'require_final', p.require_final,
    'total_expense', p.total_expense, 'cost_per_apt', p.cost_per_apt,
    'eligible_n', v_elig, 'voted_n', v_voted,
    'participation_pct', case when v_elig > 0 then round(v_voted * 100.0 / v_elig, 1) else 0 end,
    'my', v_my, 'results_visible', v_show,
    'outcome', v_out, 'outcome_label', _outcome_label(v_out),
    'quorum_met', case when ev is not null then (ev->>'quorum_met')::boolean end,
    'majority_met', case when ev is not null then (ev->>'majority_met')::boolean end,
    'basis_n', case when ev is not null then (ev->>'basis')::bigint end,
    'winner_label', case when v_out in ('approved','rejected') then ev->>'winner_label' end,
    'provisional_outcome', case when p_admin and ph = 'ended' then ev->>'outcome' end,
    'decided_at', p.decided_at, 'closed_how', p.closed_how, 'close_reason', p.close_reason, 'cancel_reason', p.cancel_reason,
    'published_at', p.published_at, 'created_at', p.created_at,
    'is_decision', p.poll_type not in ('multi','survey'),
    'exec', v_exec,
    'options', v_opts
  ) || case when p_full then jsonb_build_object('background', p.background, 'attachments', p.attachments)
            else '{}'::jsonb end;
end $$;

-- ---------------------------------------------------------------- API לדיירים
create or replace function vote_overview(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; v jsonb;
begin
  r := _need_resident(p_token);
  if not _voting_enabled() then return jsonb_build_object('enabled', false); end if;
  if not r.verified then return jsonb_build_object('enabled', true, 'verified', false); end if;
  perform _poll_sync();
  with c as (
    select _poll_view(p, r.apartment_id, false, false) as card, _poll_phase(p) as ph,
           exists (select 1 from poll_participation x where x.poll_id = p.id and x.apartment_id = r.apartment_id) as voted,
           p.closes_at as closes, coalesce(p.decided_at, p.closes_at) as decided, p.outcome as outc, p.poll_type as typ
      from polls p
     where p.status <> 'draft' and exists (select 1 from poll_eligible e where e.poll_id = p.id and e.apartment_id = r.apartment_id)
  )
  select jsonb_build_object(
    'enabled', true, 'verified', true, 'apartment', (select number from apartments where id = r.apartment_id),
    'pending', count(*) filter (where ph = 'active' and not voted),
    'open',      coalesce(jsonb_agg(card order by voted, closes)       filter (where ph = 'active'), '[]'::jsonb),
    'mine',      coalesce(jsonb_agg(card order by closes desc)         filter (where voted), '[]'::jsonb),
    'history',   coalesce(jsonb_agg(card order by decided desc)        filter (where ph in ('closed','cancelled','ended')), '[]'::jsonb),
    'decisions', coalesce(jsonb_agg(card order by decided desc)        filter (where outc = 'approved' and typ not in ('multi','survey')), '[]'::jsonb))
    into v from c;
  return v;
end $$;

create or replace function vote_pending_count(p_token text)
returns int language plpgsql stable security definer set search_path = public, extensions as $$
declare r residents;
begin
  r := _session_resident(p_token);
  if r.id is null or not r.verified or not _voting_enabled() then return 0; end if;
  return (select count(*) from polls p
           where p.status = 'published' and now() >= p.opens_at and now() < p.closes_at
             and exists (select 1 from poll_eligible e where e.poll_id = p.id and e.apartment_id = r.apartment_id)
             and not exists (select 1 from poll_participation x where x.poll_id = p.id and x.apartment_id = r.apartment_id));
end $$;

create or replace function vote_get(p_token text, p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; p polls;
begin
  r := _need_resident(p_token);
  if not _voting_enabled() then raise exception 'מודול ההצבעות אינו פעיל כרגע'; end if;
  if not r.verified then raise exception 'החשבון שלך טרם אומת על ידי ועד הבית'; end if;
  perform _poll_sync();
  select * into p from polls where id = p_id;
  if not found or p.status = 'draft' or not exists (select 1 from poll_eligible where poll_id = p.id and apartment_id = r.apartment_id) then
    raise exception 'ההצבעה לא נמצאה או שדירתכם אינה זכאית להשתתף בה';
  end if;
  return _poll_view(p, r.apartment_id, false, true) || jsonb_build_object('apartment', (select number from apartments where id = r.apartment_id));
end $$;

create or replace function vote_cast(p_token text, p_poll uuid, p_options jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  r residents; p polls; v_ids uuid[]; v_n int; v_abst int; v_ph text; v_apt text; v_bid uuid; v_changed boolean := false;
  v_ref text; pt poll_participation; v_has boolean;
begin
  r := _need_resident(p_token);
  if not _voting_enabled() then raise exception 'מודול ההצבעות אינו פעיל כרגע'; end if;
  if not r.verified then raise exception 'החשבון שלך טרם אומת על ידי ועד הבית ולכן אינו מורשה להצביע'; end if;
  perform _poll_sync();
  select * into p from polls where id = p_poll;
  if not found or p.status = 'draft' then raise exception 'ההצבעה לא נמצאה'; end if;
  if not exists (select 1 from poll_eligible where poll_id = p.id and apartment_id = r.apartment_id) then
    raise exception 'דירתכם אינה ברשימת הדירות הזכאיות להצבעה זו';
  end if;
  v_ph := _poll_phase(p);
  if v_ph = 'cancelled' then raise exception 'ההצבעה בוטלה'; end if;
  if v_ph = 'scheduled' then raise exception 'ההצבעה טרם נפתחה'; end if;
  if v_ph in ('ended','closed') then raise exception 'ההצבעה הסתיימה ולא ניתן להצביע'; end if;

  if p_options is null or jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) = 0 or jsonb_array_length(p_options) > 40 then
    raise exception 'יש לבחור אפשרות להצבעה';
  end if;
  if exists (select 1 from jsonb_array_elements_text(p_options) x
              where x !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') then
    raise exception 'בחירה לא תקינה';
  end if;
  select array_agg(distinct x::uuid) into v_ids from jsonb_array_elements_text(p_options) x;
  select count(*) into v_n from poll_options where poll_id = p.id and id = any (v_ids);
  if v_n <> cardinality(v_ids) then raise exception 'הבחירה אינה שייכת להצבעה זו'; end if;
  select count(*) into v_abst from poll_options where poll_id = p.id and id = any (v_ids) and role = 'abstain';
  if p.poll_type = 'multi' then
    if v_abst > 0 and cardinality(v_ids) > 1 then raise exception 'לא ניתן לשלב "נמנע" עם אפשרויות אחרות'; end if;
  elsif cardinality(v_ids) <> 1 then
    raise exception 'יש לבחור אפשרות אחת בלבד';
  end if;

  -- מניעת הצבעות במקביל מאותה דירה
  perform pg_advisory_xact_lock(hashtextextended(p.id::text || ':' || r.apartment_id::text, 0));
  select * into pt from poll_participation where poll_id = p.id and apartment_id = r.apartment_id;
  v_has := found;
  if v_has and not p.allow_change then
    raise exception 'דירתכם כבר השתתפה בהצבעה';
  end if;

  v_ref := _ballot_ref(p.id, r.apartment_id, p.allow_change);
  begin
    if v_has then
      if p.secret then
        select id into v_bid from poll_ballots where poll_id = p.id and ballot_ref = v_ref;
      else
        select id into v_bid from poll_ballots where poll_id = p.id and apartment_id = r.apartment_id;
      end if;
      if v_bid is null then raise exception 'לא ניתן לעדכן את ההצבעה (שגיאת שלמות)'; end if;
      delete from poll_ballot_choices where ballot_id = v_bid;
      update poll_participation set updated_at = now(), resident_id = r.id where poll_id = p.id and apartment_id = r.apartment_id;
      v_changed := true;
    else
      insert into poll_participation(poll_id, apartment_id, resident_id) values (p.id, r.apartment_id, r.id);
      insert into poll_ballots(poll_id, ballot_ref, apartment_id)
      values (p.id, v_ref, case when p.secret then null else r.apartment_id end) returning id into v_bid;
    end if;
    insert into poll_ballot_choices(ballot_id, option_id) select v_bid, unnest(v_ids);
  exception when unique_violation then
    raise exception 'דירתכם כבר השתתפה בהצבעה';
  end;

  select number into v_apt from apartments where id = r.apartment_id;
  perform _log('resident', 'דירה ' || v_apt, case when v_changed then 'vote.change' else 'vote.cast' end, 'poll', p.id::text,
               jsonb_build_object('title', p.title, 'apartment', v_apt));      -- ללא תוכן הבחירה
  return jsonb_build_object('ok', true, 'apartment', v_apt, 'changed', v_changed,
                            'view', _poll_view(p, r.apartment_id, false, true));
end $$;

-- ---------------------------------------------------------------- API למנהלים
create or replace function admin_set_voting_enabled(p_enabled boolean)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins;
begin
  a := _require_admin();
  insert into app_settings(key, value) values ('voting_enabled', case when p_enabled then '1' else '0' end)
  on conflict (key) do update set value = excluded.value;
  perform _log('admin', a.name, case when p_enabled then 'voting.enable' else 'voting.disable' end, 'settings', null, '{}'::jsonb);
end $$;

create or replace function admin_set_resident_verified(p_id uuid, p_verified boolean)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; r residents; v_apt text;
begin
  a := _require_admin();
  select * into r from residents where id = p_id;
  if not found then raise exception 'דייר לא נמצא'; end if;
  update residents set verified = p_verified, verified_at = case when p_verified then now() end,
                       verified_by = case when p_verified then a.name end where id = p_id;
  select number into v_apt from apartments where id = r.apartment_id;
  perform _log('admin', a.name, case when p_verified then 'resident.verify' else 'resident.unverify' end, 'resident', p_id::text,
               jsonb_build_object('name', r.full_name, 'apartment', v_apt));
end $$;

create or replace function admin_verify_all_residents()
returns int language plpgsql volatile security definer set search_path = public as $$
declare a admins; n int;
begin
  a := _require_admin(true);
  update residents set verified = true, verified_at = now(), verified_by = a.name where not verified and not is_demo;
  get diagnostics n = row_count;
  perform _log('admin', a.name, 'resident.verify_all', 'resident', null, jsonb_build_object('count', n));
  return n;
end $$;

create or replace function admin_poll_save(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare
  a admins; v polls; v_id uuid; v_title text; v_type text; v_cat text; v_rule text; v_basis text; v_reveal text;
  v_opens timestamptz; v_closes timestamptz; v_exp numeric; v_cost numeric; v_secret boolean; v_min int; v_custom numeric;
  v_abst boolean; v_chg boolean; v_final boolean; v_all boolean; v_att jsonb := '[]'::jsonb; o jsonb; v_pos int := 0; v_labels text[] := '{}';
  v_lbl text; x jsonb; v_url text; v_elig jsonb;
begin
  a := _require_admin();
  if p_id is not null then
    select * into v from polls where id = p_id for update;
    if not found then raise exception 'הצבעה לא נמצאה'; end if;
    if not _poll_editable(v) then raise exception 'לא ניתן לערוך הצבעה שנפתחה. אפשר לבטל ולשכפל להצבעה חדשה.'; end if;
  end if;

  v_title := btrim(coalesce(p->>'title', ''));
  if char_length(v_title) not between 3 and 140 then raise exception 'כותרת ההצבעה חייבת להיות באורך 3-140 תווים'; end if;
  if char_length(coalesce(p->>'description', '')) > 2000 then raise exception 'התיאור הקצר ארוך מדי (עד 2000 תווים)'; end if;
  if char_length(coalesce(p->>'background', '')) > 10000 then raise exception 'הרקע המפורט ארוך מדי'; end if;
  v_type := coalesce(p->>'poll_type', 'yes_no');
  v_cat := coalesce(p->>'category', 'general');
  v_rule := coalesce(p->>'majority_rule', 'simple');
  v_basis := coalesce(p->>'majority_basis', 'valid');
  v_reveal := coalesce(p->>'results_reveal', 'after_end');
  if v_type not in ('yes_no','single','multi','survey','vendor','date') then raise exception 'סוג הצבעה לא מוכר'; end if;
  if v_cat not in ('general','maintenance','finance','vendor','rules','meeting','other') then raise exception 'קטגוריה לא מוכרת'; end if;
  if v_rule not in ('simple','all_eligible','two_thirds','three_quarters','unanimous','custom') then raise exception 'כלל רוב לא מוכר'; end if;
  if v_basis not in ('valid','cast','eligible') then raise exception 'בסיס חישוב לא מוכר'; end if;
  if v_reveal not in ('after_end','live') then raise exception 'הגדרת חשיפת תוצאות לא מוכרת'; end if;
  v_opens  := _local_ts(p->>'opens_at');
  v_closes := _local_ts(p->>'closes_at');
  if coalesce(p->>'total_expense', '') !~ '^(\d{1,10}(\.\d{1,2})?)?$' or coalesce(p->>'cost_per_apt', '') !~ '^(\d{1,10}(\.\d{1,2})?)?$' then
    raise exception 'סכום לא תקין'; end if;
  v_exp := nullif(p->>'total_expense', '')::numeric; v_cost := nullif(p->>'cost_per_apt', '')::numeric;
  v_secret := coalesce((p->>'secret')::boolean, false);
  if coalesce(p->>'min_participation_pct', '0') !~ '^\d{1,3}$' or coalesce(p->>'min_participation_pct', '0')::int > 100 then
    raise exception 'אחוז השתתפות מינימלי חייב להיות בין 0 ל-100'; end if;
  v_min := coalesce(p->>'min_participation_pct', '0')::int;
  if v_rule = 'custom' then
    if coalesce(p->>'majority_custom_pct', '') !~ '^\d{1,3}(\.\d{1,2})?$' or (p->>'majority_custom_pct')::numeric not between 1 and 100 then
      raise exception 'אחוז הרוב המותאם חייב להיות בין 1 ל-100'; end if;
    v_custom := (p->>'majority_custom_pct')::numeric;
  end if;
  v_abst := coalesce((p->>'allow_abstain')::boolean, true);
  v_chg := coalesce((p->>'allow_change')::boolean, false);
  v_final := coalesce((p->>'require_final')::boolean, false);
  v_all := coalesce(p->'eligible' = '"all"'::jsonb, true);
  if v_type in ('multi','survey') then v_rule := 'simple'; v_basis := 'valid'; end if;
  if v_closes is not null and v_opens is not null and v_closes <= v_opens then raise exception 'מועד הסיום חייב להיות אחרי מועד הפתיחה'; end if;

  if jsonb_typeof(coalesce(p->'attachments', '[]'::jsonb)) <> 'array' or jsonb_array_length(coalesce(p->'attachments', '[]'::jsonb)) > 12 then
    raise exception 'ניתן לצרף עד 12 קישורים'; end if;
  for x in select * from jsonb_array_elements(coalesce(p->'attachments', '[]'::jsonb)) loop
    v_url := btrim(coalesce(x->>'url', ''));
    if v_url = '' then continue; end if;
    if (v_url !~* '^https?://[^\s<>\"'']+$' or char_length(v_url) > 500 or char_length(v_url) < 10) then raise exception 'קישור לא תקין: %', left(v_url, 60); end if;
    v_att := v_att || jsonb_build_array(jsonb_build_object('title', left(btrim(coalesce(nullif(x->>'title', ''), v_url)), 100), 'url', v_url));
  end loop;

  -- אפשרויות
  if v_type <> 'yes_no' then
    if jsonb_typeof(coalesce(p->'options', '[]'::jsonb)) <> 'array' then raise exception 'אפשרויות לא תקינות'; end if;
    for o in select * from jsonb_array_elements(coalesce(p->'options', '[]'::jsonb)) loop
      v_lbl := btrim(coalesce(o->>'label', ''));
      if v_lbl = '' then continue; end if;
      if char_length(v_lbl) > 150 then raise exception 'שם אפשרות ארוך מדי'; end if;
      if lower(v_lbl) = any (v_labels) then raise exception 'אפשרויות כפולות: %', v_lbl; end if;
      v_labels := v_labels || lower(v_lbl);
    end loop;
    if cardinality(v_labels) < 2 then raise exception 'יש להגדיר לפחות שתי אפשרויות'; end if;
    if cardinality(v_labels) > 20 then raise exception 'ניתן להגדיר עד 20 אפשרויות'; end if;
  end if;

  if p_id is null then
    insert into polls(title, description, background, category, poll_type, opens_at, closes_at, total_expense, cost_per_apt, secret,
                      min_participation_pct, majority_rule, majority_custom_pct, majority_basis, allow_abstain, allow_change, results_reveal,
                      require_final, eligible_all, attachments, created_by)
    values (v_title, btrim(coalesce(p->>'description', '')), btrim(coalesce(p->>'background', '')), v_cat, v_type, v_opens, v_closes, v_exp, v_cost, v_secret,
            v_min, v_rule, v_custom, v_basis, v_abst, v_chg, v_reveal, v_final, v_all, v_att, a.name)
    returning id into v_id;
  else
    v_id := p_id;
    update polls set title = v_title, description = btrim(coalesce(p->>'description', '')), background = btrim(coalesce(p->>'background', '')),
           category = v_cat, poll_type = v_type, opens_at = v_opens, closes_at = v_closes, total_expense = v_exp, cost_per_apt = v_cost,
           secret = v_secret, min_participation_pct = v_min, majority_rule = v_rule, majority_custom_pct = v_custom, majority_basis = v_basis,
           allow_abstain = v_abst, allow_change = v_chg, results_reveal = v_reveal, require_final = v_final, eligible_all = v_all, attachments = v_att
     where id = v_id;
    delete from poll_options where poll_id = v_id;
    delete from poll_eligible where poll_id = v_id;
  end if;

  if v_type = 'yes_no' then
    insert into poll_options(poll_id, position, label, role) values (v_id, 1, 'בעד', 'yes'), (v_id, 2, 'נגד', 'no');
    v_pos := 2;
  else
    for o in select * from jsonb_array_elements(p->'options') loop
      v_lbl := btrim(coalesce(o->>'label', ''));
      if v_lbl = '' then continue; end if;
      v_pos := v_pos + 1;
      v_url := btrim(coalesce(o->>'url', ''));
      if v_url <> '' and (v_url !~* '^https?://[^\s<>\"'']+$' or char_length(v_url) > 500 or char_length(v_url) < 10) then raise exception 'קישור לא תקין באפשרות: %', v_lbl; end if;
      if coalesce(o->>'price', '') !~ '^(\d{1,10}(\.\d{1,2})?)?$' then raise exception 'מחיר לא תקין באפשרות: %', v_lbl; end if;
      insert into poll_options(poll_id, position, label, details, price, url)
      values (v_id, v_pos, v_lbl, left(nullif(btrim(coalesce(o->>'details', '')), ''), 600), nullif(o->>'price', '')::numeric, nullif(v_url, ''));
    end loop;
  end if;
  if v_abst then insert into poll_options(poll_id, position, label, role) values (v_id, v_pos + 1, 'נמנע', 'abstain'); end if;

  v_elig := coalesce(p->'eligible', '"all"'::jsonb);
  if v_all then
    insert into poll_eligible(poll_id, apartment_id) select v_id, id from apartments where active and not is_demo;
  else
    if jsonb_typeof(v_elig) <> 'array' then raise exception 'רשימת הדירות הזכאיות אינה תקינה'; end if;
    insert into poll_eligible(poll_id, apartment_id)
    select v_id, ap.id from apartments ap where ap.active and ap.id::text in (select jsonb_array_elements_text(v_elig));
  end if;

  perform _log('admin', a.name, case when p_id is null then 'poll.create' else 'poll.update' end, 'poll', v_id::text, jsonb_build_object('title', v_title));
  return admin_poll_get(v_id);
end $$;

create or replace function admin_poll_publish(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_n int; v_e int;
begin
  a := _require_admin();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'draft' and not (p.status = 'published' and p.opens_at > now()) then raise exception 'ההצבעה כבר פורסמה'; end if;
  if p.closes_at is null then raise exception 'יש להגדיר מועד סיום'; end if;
  if p.opens_at is null or p.opens_at < now() then p.opens_at := now(); end if;
  if p.closes_at < p.opens_at + interval '10 minutes' then raise exception 'מועד הסיום חייב להיות לפחות 10 דקות אחרי הפתיחה (ובעתיד)'; end if;
  select count(*) into v_n from poll_options where poll_id = p.id and role <> 'abstain';
  if v_n < 2 then raise exception 'יש להגדיר לפחות שתי אפשרויות'; end if;
  if p.eligible_all and p.status = 'draft' then
    delete from poll_eligible where poll_id = p.id;
    insert into poll_eligible(poll_id, apartment_id) select p.id, id from apartments where active and not is_demo;
  end if;
  select count(*) into v_e from poll_eligible where poll_id = p.id;
  if v_e < 1 then raise exception 'יש לבחור לפחות דירה אחת זכאית'; end if;
  update polls set status = 'published', opens_at = p.opens_at, original_closes_at = coalesce(original_closes_at, p.closes_at),
         published_at = coalesce(published_at, now()), published_by = a.name where id = p.id;
  perform _log('admin', a.name, 'poll.publish', 'poll', p.id::text,
               jsonb_build_object('title', p.title, 'opens_at', p.opens_at, 'closes_at', p.closes_at, 'eligible', v_e, 'secret', p.secret));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_duplicate(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_id uuid;
begin
  a := _require_admin();
  select * into p from polls where id = p_id;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  insert into polls(title, description, background, category, poll_type, total_expense, cost_per_apt, secret, min_participation_pct,
                    majority_rule, majority_custom_pct, majority_basis, allow_abstain, allow_change, results_reveal, require_final,
                    eligible_all, attachments, created_by)
  values ('העתק – ' || left(p.title, 125), p.description, p.background, p.category, p.poll_type, p.total_expense, p.cost_per_apt, p.secret,
          p.min_participation_pct, p.majority_rule, p.majority_custom_pct, p.majority_basis, p.allow_abstain, p.allow_change,
          p.results_reveal, p.require_final, p.eligible_all, p.attachments, a.name) returning id into v_id;
  insert into poll_options(poll_id, position, label, details, price, url, role)
    select v_id, position, label, details, price, url, role from poll_options where poll_id = p.id;
  insert into poll_eligible(poll_id, apartment_id) select v_id, e.apartment_id from poll_eligible e join apartments ap on ap.id = e.apartment_id where e.poll_id = p.id and ap.active;
  perform _log('admin', a.name, 'poll.duplicate', 'poll', v_id::text, jsonb_build_object('from', p.id, 'title', p.title));
  return admin_poll_get(v_id);
end $$;

create or replace function admin_poll_delete_draft(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  select * into p from polls where id = p_id;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'draft' then raise exception 'ניתן למחוק טיוטה בלבד. הצבעה שנפתחה מבטלים ואינה נמחקת.'; end if;
  delete from polls where id = p_id;
  perform _log('admin', a.name, 'poll.delete_draft', 'poll', p_id::text, jsonb_build_object('title', p.title));
end $$;

create or replace function admin_poll_extend(p_id uuid, p_closes_at text, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_new timestamptz := _local_ts(p_closes_at);
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' or now() >= p.closes_at then raise exception 'ניתן להאריך רק הצבעה שעדיין פתוחה או מתוזמנת'; end if;
  if v_new is null or v_new <= p.closes_at then raise exception 'המועד החדש חייב להיות מאוחר מהמועד הנוכחי'; end if;
  if v_new > p.closes_at + interval '30 days' then raise exception 'ניתן להאריך עד 30 יום בכל פעם'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'יש לציין סיבה להארכה'; end if;
  update polls set closes_at = v_new, extended_count = extended_count + 1 where id = p.id;
  perform _log('admin', a.name, 'poll.extend', 'poll', p.id::text,
               jsonb_build_object('title', p.title, 'from', p.closes_at, 'to', v_new, 'reason', left(p_reason, 300)));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_close(p_id uuid, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' or now() < p.opens_at then raise exception 'ניתן לסגור רק הצבעה פעילה'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'יש לציין סיבה לסגירה מוקדמת'; end if;
  update polls set closes_at = least(closes_at, now()), close_reason = left(btrim(p_reason), 500), closed_how = 'early' where id = p.id;
  if not p.require_final then perform _poll_finalize(p.id, 'early', a.name); end if;
  perform _log('admin', a.name, 'poll.close_early', 'poll', p.id::text, jsonb_build_object('title', p.title, 'reason', left(p_reason, 300)));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_finalize(p_id uuid, p_note text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' or now() < p.closes_at then raise exception 'ניתן לאשר סופית רק הצבעה שהסתיימה וממתינה לאימות'; end if;
  if p_note is not null and btrim(p_note) <> '' then update polls set close_reason = left(btrim(p_note), 500) where id = p.id; end if;
  perform _poll_finalize(p.id, 'finalized', a.name);
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_cancel(p_id uuid, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' then raise exception 'ניתן לבטל רק הצבעה שפורסמה וטרם נסגרה (טיוטה אפשר למחוק)'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'יש לציין הסבר לדיירים על הביטול'; end if;
  update polls set status = 'cancelled', outcome = 'cancelled', decided_at = now(), cancel_reason = left(btrim(p_reason), 500) where id = p.id;
  perform _log('admin', a.name, 'poll.cancel', 'poll', p.id::text, jsonb_build_object('title', p.title, 'reason', left(p_reason, 300)));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_set_exec(p_id uuid, p_status text, p_note text, p_est_date text default null, p_docs jsonb default '[]'::jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_docs jsonb := '[]'::jsonb; x jsonb; v_url text; v_date date;
begin
  a := _require_admin();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'closed' or p.outcome <> 'approved' then raise exception 'ניתן לעדכן ביצוע רק להחלטה שאושרה'; end if;
  if p_status not in ('todo','in_progress','waiting_vendor','done','superseded') then raise exception 'סטטוס ביצוע לא מוכר'; end if;
  if p_est_date is not null and btrim(p_est_date) <> '' then
    if p_est_date !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'תאריך לא תקין'; end if;
    v_date := p_est_date::date;
  end if;
  if char_length(coalesce(p_note, '')) > 1000 then raise exception 'ההערה ארוכה מדי'; end if;
  for x in select * from jsonb_array_elements(coalesce(p_docs, '[]'::jsonb)) loop
    v_url := btrim(coalesce(x->>'url', ''));
    if v_url = '' then continue; end if;
    if (v_url !~* '^https?://[^\s<>\"'']+$' or char_length(v_url) > 500 or char_length(v_url) < 10) then raise exception 'קישור לא תקין'; end if;
    v_docs := v_docs || jsonb_build_array(jsonb_build_object('title', left(btrim(coalesce(nullif(x->>'title', ''), v_url)), 100), 'url', v_url));
  end loop;
  update polls set exec_status = p_status, exec_note = nullif(btrim(coalesce(p_note, '')), ''), exec_est_date = v_date,
         exec_docs = v_docs, exec_updated_at = now() where id = p.id;
  insert into poll_exec_updates(poll_id, status, note, by_name) values (p.id, p_status, nullif(btrim(coalesce(p_note, '')), ''), a.name);
  perform _log('admin', a.name, 'poll.exec', 'poll', p.id::text, jsonb_build_object('title', p.title, 'status', p_status));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_get(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; p polls; v_ph text; v_apts jsonb; v_ids jsonb; v_show_choice boolean; v_log jsonb;
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  v_ph := _poll_phase(p);
  v_show_choice := not p.secret and p.status <> 'cancelled' and v_ph in ('ended','closed');
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', ap.id, 'number', ap.number,
           'voted', pt.apartment_id is not null, 'voted_at', pt.voted_at,
           'verified_residents', (select count(*) from residents r where r.apartment_id = ap.id and r.verified),
           'choice', case when v_show_choice then (select string_agg(o.label, ', ' order by o.position)
                                                     from poll_ballots b join poll_ballot_choices bc on bc.ballot_id = b.id
                                                     join poll_options o on o.id = bc.option_id
                                                    where b.poll_id = p.id and b.apartment_id = ap.id) end)
           order by (case when ap.number ~ '^[0-9]+$' then lpad(ap.number, 6, '0') else ap.number end)), '[]'::jsonb)
    into v_apts
    from poll_eligible e join apartments ap on ap.id = e.apartment_id
    left join poll_participation pt on pt.poll_id = p.id and pt.apartment_id = ap.id
   where e.poll_id = p.id;
  select coalesce(jsonb_agg(e.apartment_id), '[]'::jsonb) into v_ids from poll_eligible e where e.poll_id = p.id;
  select coalesce(jsonb_agg(jsonb_build_object('at', l.at, 'actor', l.actor, 'action', l.action, 'details', l.details - 'title') order by l.at desc), '[]'::jsonb)
    into v_log from activity_log l where l.entity = 'poll' and l.entity_id = p.id::text and l.action not in ('vote.cast','vote.change');
  return _poll_view(p, null, true, true) || jsonb_build_object(
    'apartments', v_apts, 'eligible_ids', v_ids, 'eligible_all', p.eligible_all, 'log', v_log,
    'unverified_residents', (select count(*) from residents where not verified),
    'editable', _poll_editable(p));
end $$;

create or replace function admin_poll_list()
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins;
begin
  a := _require_admin();
  perform _poll_sync();
  return coalesce((select jsonb_agg(_poll_view(p, null, true, false) order by p.created_at desc) from polls p), '[]'::jsonb);
end $$;

create or replace function admin_poll_dashboard()
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; v jsonb;
begin
  a := _require_admin();
  perform _poll_sync();
  select jsonb_build_object(
    'enabled', _voting_enabled(),
    'active',    count(*) filter (where _poll_phase(p) = 'active'),
    'scheduled', count(*) filter (where _poll_phase(p) = 'scheduled'),
    'drafts',    count(*) filter (where p.status = 'draft'),
    'pending_final', count(*) filter (where _poll_phase(p) = 'ended'),
    'finished',  count(*) filter (where p.status = 'closed'),
    'no_majority', count(*) filter (where p.outcome in ('no_majority','no_quorum','tie')),
    'approved_open', count(*) filter (where p.outcome = 'approved' and p.exec_status in ('todo','in_progress','waiting_vendor')),
    'avg_participation', (select round(avg(case when e.n > 0 then pt.n * 100.0 / e.n end), 1)
                            from polls x
                            join lateral (select count(*) n from poll_eligible where poll_id = x.id) e on true
                            join lateral (select count(*) n from poll_participation where poll_id = x.id) pt on true
                           where x.status = 'closed'),
    'unverified_residents', (select count(*) from residents where not verified),
    'verified_residents', (select count(*) from residents where verified)
  ) into v from polls p;
  return v;
end $$;

-- ---------------------------------------------------------------- הרחבות לפונקציות קיימות
create or replace function get_public_config()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  return jsonb_build_object(
    'tz', 'Asia/Jerusalem',
    'today', to_char(today_local(), 'YYYY-MM-DD'),
    'building_name', (select value from app_settings where key = 'building_name'),
    'announcement',  (select value from app_settings where key = 'announcement'),
    'contact_info',  (select value from app_settings where key = 'contact_info'),
    'registration_mode', coalesce((select value from app_settings where key = 'registration_mode'), 'open'),
    'voting_enabled', _voting_enabled(),
    'rules_version', (select max(version) from rules_versions),
    'facilities', coalesce((select jsonb_agg(to_jsonb(f) - 'created_at' order by f.sort_order, f.name)
                              from facilities f where f.active), '[]'::jsonb)
  );
end $$;

create or replace function admin_list_apartments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'number', a.number, 'notes', a.notes, 'active', a.active, 'is_demo', a.is_demo,
      'bookings_total', (select count(*) from bookings b where b.apartment_id = a.id),
      'bookings_future', (select count(*) from bookings b where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()),
      'residents', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email,
                                  'blocked', r.blocked, 'blocked_reason', r.blocked_reason, 'last_login_at', r.last_login_at, 'is_demo', r.is_demo,
                                  'verified', r.verified, 'verified_at', r.verified_at, 'verified_by', r.verified_by)
                                  order by r.created_at)
                               from residents r where r.apartment_id = a.id), '[]'::jsonb))
      order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
    from apartments a), '[]'::jsonb);
end $$;

-- גיבוי ושחזור כולל את נתוני ההצבעות (מפתח ה-HMAC הפנימי אינו נכלל בגיבוי)
create or replace function admin_export_backup()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t text; v jsonb := '{}'::jsonb; d jsonb;
begin
  perform _require_admin(true);
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log',
                           'polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates'] loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb) from %I x', t) into d;
    v := v || jsonb_build_object(t, d);
  end loop;
  return jsonb_build_object('format', 'nemal12-backup', 'version', 2, 'exported_at', now(), 'tables', v);
end $$;

create or replace function admin_restore_backup(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; t text; v_tables jsonb; v_counts jsonb := '{}'::jsonb; v_n int;
begin
  a := _require_admin(true);
  if p->>'format' is distinct from 'nemal12-backup' or p ? 'tables' is not true then
    raise exception 'הקובץ אינו קובץ גיבוי תקין של המערכת';
  end if;
  v_tables := p->'tables';
  perform set_config('n12.restore', '1', true);
  delete from sessions; delete from login_attempts;
  delete from poll_exec_updates; delete from poll_ballot_choices; delete from poll_ballots; delete from poll_participation;
  delete from poll_eligible; delete from poll_options; delete from polls;
  delete from bookings; delete from blocks; delete from recurring_blocks;
  delete from residents; delete from apartments; delete from rules_versions;
  delete from app_settings; delete from facilities; delete from activity_log;
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log',
                           'polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates'] loop
    if v_tables ? t then
      execute format('insert into %I select * from jsonb_populate_recordset(null::%I, $1)', t, t) using v_tables->t;
      get diagnostics v_n = row_count;
      v_counts := v_counts || jsonb_build_object(t, v_n);
    end if;
  end loop;
  perform setval('booking_seq', coalesce((select max(substring(booking_no from '[0-9]+$')::bigint) from bookings), 0) + 1, false);
  perform setval('poll_seq', coalesce((select max(poll_no) from polls), 0) + 1, false);
  perform setval(pg_get_serial_sequence('activity_log', 'id'), coalesce((select max(id) from activity_log), 0) + 1, false);
  perform setval(pg_get_serial_sequence('poll_exec_updates', 'id'), coalesce((select max(id) from poll_exec_updates), 0) + 1, false);
  insert into app_settings(key, value) values ('building_name','נמל 12'),('announcement',''),('contact_info',''),('voting_enabled','0') on conflict do nothing;
  perform set_config('n12.restore', '0', true);
  perform _log('admin', a.name, 'backup.restore', 'system', null, v_counts);
  return v_counts;
end $$;

-- ---------------------------------------------------------------- הרשאות הרצה
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking',
                          'vote_overview','vote_pending_count','vote_get','vote_cast'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;

-- =============================================================================
--  006 — ניהול בניין: דירות ודיירים (בעלים/שוכרים), ספקים, הוצאות, הכנסות וקבלות,
--        דוחות, תקנונים, פניות דיירים, ופורטל דייר עם כניסה באימייל וסיסמה.
--  בטוח להרצה חוזרת. לא משנה ולא מוחק נתונים קיימים (רק מוסיף טבלאות/עמודות/פונקציות).
--  מופיע גם בסוף schema.sql (להתקנה חדשה); להתקנות קיימות: מדביקים ב-SQL Editor ומריצים.
-- =============================================================================

-- ---------------------------------------------------------------- דירות ודיירים: שדות נוספים
alter table apartments add column if not exists floor       text;
alter table apartments add column if not exists occupancy   text not null default 'owner';   -- owner = בעלים גרים | rented = מושכרת | vacant = ריקה
alter table apartments add column if not exists monthly_fee numeric(10,2);                   -- null = ברירת המחדל מההגדרות
do $$ begin
  alter table apartments add constraint apt_occupancy check (occupancy in ('owner','rented','vacant'));
exception when duplicate_object then null; end $$;

alter table residents add column if not exists role          text not null default 'owner';  -- owner = בעל דירה | tenant = שוכר | family = בן משפחה
alter table residents add column if not exists password_hash text;
alter table residents add column if not exists registered_at timestamptz;
alter table residents add column if not exists reset_hash    text;
alter table residents add column if not exists reset_expires timestamptz;
alter table residents add column if not exists notes         text;
do $$ begin
  alter table residents add constraint res_role check (role in ('owner','tenant','family'));
exception when duplicate_object then null; end $$;
create unique index if not exists residents_email_uq on residents (lower(email)) where email is not null;

-- ---------------------------------------------------------------- ספקים, הוצאות, הכנסות
create table if not exists suppliers (
  id           uuid primary key default gen_random_uuid(),
  name         text not null,
  category     text,
  contact_name text,
  phone        text,
  email        text,
  notes        text,
  active       boolean not null default true,
  created_at   timestamptz not null default now(),
  constraint sup_name check (char_length(name) between 2 and 80)
);

create table if not exists expenses (
  id           uuid primary key default gen_random_uuid(),
  expense_date date not null,
  amount       numeric(12,2) not null check (amount > 0),
  category     text not null default 'כללי',
  supplier_id  uuid references suppliers(id) on delete set null,
  payee        text,                         -- שם המוטב כשאין ספק ברשימה
  description  text not null,
  method       text,
  reference    text,                         -- מספר חשבונית / אסמכתא
  notes        text,
  created_by   text,
  created_at   timestamptz not null default now()
);
create index if not exists expenses_date_idx on expenses(expense_date);

create sequence if not exists receipt_seq start 1;
create table if not exists incomes (
  id          uuid primary key default gen_random_uuid(),
  receipt_no  bigint not null unique default nextval('receipt_seq'),
  kind        text not null check (kind in ('fee','other')),   -- fee = ועד בית | other = מקור אחר
  income_date date not null,
  amount      numeric(12,2) not null check (amount > 0),
  apartment_id uuid references apartments(id) on delete set null,
  apt_number  text,
  resident_id uuid references residents(id) on delete set null,
  payer_name  text not null,
  payer_email text,
  payer_phone text,
  periods     text[] not null default '{}',                    -- חודשים ששולמו: 'YYYY-MM'
  source      text,                                            -- מקור ההכנסה (כשאינה ועד בית)
  method      text,
  reference   text,
  notes       text,
  voided      boolean not null default false,
  void_reason text,
  voided_at   timestamptz,
  emailed_at  timestamptz,
  created_by  text,
  created_at  timestamptz not null default now()
);
create index if not exists incomes_date_idx on incomes(income_date);
create index if not exists incomes_apt_idx on incomes(apartment_id);

-- ---------------------------------------------------------------- תקנונים ופניות
create table if not exists bylaws (
  id         uuid primary key default gen_random_uuid(),
  title      text not null,
  body       text not null default '',
  category   text,
  sort_order int not null default 0,
  published  boolean not null default true,
  updated_at timestamptz not null default now(),
  updated_by text,
  created_at timestamptz not null default now(),
  constraint bylaw_title check (char_length(title) between 2 and 120)
);

create sequence if not exists ticket_seq start 1;
create table if not exists tickets (
  id           uuid primary key default gen_random_uuid(),
  ticket_no    bigint not null unique default nextval('ticket_seq'),
  resident_id  uuid references residents(id) on delete set null,
  apartment_id uuid references apartments(id) on delete set null,
  apt_number   text,
  full_name    text,
  category     text not null default 'תקלה',
  subject      text not null,
  status       text not null default 'open' check (status in ('open','in_progress','resolved','closed')),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  resolved_at  timestamptz
);
create table if not exists ticket_messages (
  id         bigserial primary key,
  ticket_id  uuid not null references tickets(id) on delete cascade,
  author_type text not null check (author_type in ('resident','admin')),
  author     text,
  body       text not null,
  at         timestamptz not null default now()
);
create index if not exists ticket_msgs_idx on ticket_messages(ticket_id, at);

alter table suppliers       enable row level security;
alter table expenses        enable row level security;
alter table incomes         enable row level security;
alter table bylaws          enable row level security;
alter table tickets         enable row level security;
alter table ticket_messages enable row level security;
revoke all on suppliers, expenses, incomes, bylaws, tickets, ticket_messages from anon, authenticated;

insert into app_settings(key, value) values
  ('fee_monthly_default', '0'),
  ('opening_balance', '0'),
  ('receipt_auto_email', '0'),
  ('receipt_footer', 'תודה! קבלה זו הופקה באופן ממוחשב על ידי ועד הבית.'),
  ('treasurer_name', ''),
  ('expense_categories', 'ניקיון
חשמל
מים
מעלית
גינון
תחזוקה ותיקונים
ביטוח
דמי ניהול
ציוד
אחר')
on conflict (key) do nothing;

-- ---------------------------------------------------------------- עזרים
create or replace function _jt(p jsonb, k text, maxlen int default 500)
returns text language plpgsql immutable as $$
declare v text := nullif(btrim(coalesce(p->>k, '')), '');
begin
  if v is not null and char_length(v) > maxlen then raise exception 'הטקסט בשדה "%" ארוך מדי', k; end if;
  return v;
end $$;

create or replace function _setting(k text, d text default '')
returns text language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_settings where key = k), d)
$$;

create or replace function _apt_fee(a apartments)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(a.monthly_fee, nullif(_setting('fee_monthly_default', '0'), '')::numeric, 0)
$$;

create or replace function _valid_email(p text)
returns boolean language sql immutable as $$
  select coalesce(p, '') ~ '^[^@\s]+@[^@\s]+\.[^@\s]{2,}$' and char_length(p) <= 120
$$;

-- תור מיילים (נשלח דרך אותו Webhook של Google Apps Script)
create or replace function _queue_mail(p_kind text, p_name text, p_email text, p_payload jsonb)
returns void language sql security definer set search_path = public as $$
  insert into notification_outbox(kind, recipient_name, recipient_email, payload)
  values (p_kind, p_name, p_email,
          coalesce(p_payload, '{}'::jsonb) || jsonb_build_object('to', p_email, 'to_name', p_name,
                                                                 'building_name', _setting('building_name', 'נמל 12')))
$$;

-- שליחת Webhook: מוסיף גם kind/payload כלליים (לקבלות, פניות ואיפוס סיסמה)
create or replace function _send_webhook()
returns trigger language plpgsql security definer set search_path = public, extensions as $$
declare v_url text; v_secret text;
begin
  select value into v_url    from app_settings where key = 'notify_webhook_url';
  select value into v_secret from app_settings where key = 'notify_webhook_secret';
  if coalesce(v_url, '') !~ '^https://' then return new; end if;
  begin
    execute 'select net.http_post(url := $1, body := $2, headers := $3, timeout_milliseconds := 8000)'
      using v_url,
            jsonb_build_object('secret', coalesce(v_secret, ''), 'kind', new.kind, 'booking_id', new.booking_id,
                               'booking', new.payload, 'payload', new.payload),
            '{"Content-Type":"application/json"}'::jsonb;
  exception when others then
    raise notice 'webhook failed: %', sqlerrm;
  end;
  return new;
end $$;

create or replace function _income_json(i incomes)
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(i) || jsonb_build_object(
    'building_name', _setting('building_name', 'נמל 12'),
    'treasurer_name', _setting('treasurer_name', ''),
    'receipt_footer', _setting('receipt_footer', ''))
$$;

create or replace function _queue_receipt_mail(i incomes, p_email text)
returns void language plpgsql security definer set search_path = public as $$
begin
  perform _queue_mail('receipt', i.payer_name, p_email, jsonb_build_object('receipt', _income_json(i)));
  update incomes set emailed_at = now() where id = i.id;
end $$;

-- ---------------------------------------------------------------- הגדרות (כולל ועד בית וקבלות)
create or replace function admin_update_app_settings(p jsonb)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; k text; v text;
begin
  a := _require_admin();
  for k in select * from jsonb_object_keys(p) loop
    if k not in ('building_name','announcement','contact_info','registration_mode','building_code',
                 'notify_webhook_url','notify_webhook_secret',
                 'fee_monthly_default','opening_balance','receipt_auto_email','receipt_footer','treasurer_name','expense_categories') then
      raise exception 'הגדרה לא מוכרת: %', k;
    end if;
    v := btrim(coalesce(p->>k, ''));
    if char_length(v) > 1000 then raise exception 'הטקסט ארוך מדי'; end if;
    if k = 'registration_mode' and v not in ('open','code','off') then raise exception 'מצב הרשמה לא תקין'; end if;
    if k = 'building_code' and v <> '' and char_length(v) not between 4 and 32 then
      raise exception 'קוד הבניין חייב להיות באורך 4-32 תווים';
    end if;
    if k = 'notify_webhook_url' and v <> '' and v !~ '^https://[^ ]+$' then
      raise exception 'כתובת ה-Webhook חייבת להתחיל ב-https://';
    end if;
    if k in ('fee_monthly_default','opening_balance') then
      if v = '' then v := '0'; end if;
      if v !~ '^-?[0-9]{1,9}(\.[0-9]{1,2})?$' then raise exception 'יש להזין סכום תקין'; end if;
      if k = 'fee_monthly_default' and v::numeric < 0 then raise exception 'דמי ועד חודשיים לא יכולים להיות שליליים'; end if;
    end if;
    if k = 'receipt_auto_email' and v not in ('0','1') then raise exception 'ערך לא תקין'; end if;
    insert into app_settings(key, value) values (k, v)
    on conflict (key) do update set value = excluded.value;
  end loop;
  if _setting('registration_mode', 'open') = 'code' and _setting('building_code') = '' then
    raise exception 'במצב "קוד בניין" יש להגדיר קוד בניין';
  end if;
  perform _log('admin', a.name, 'settings.update', 'settings', null,
               p - 'building_code' - 'notify_webhook_secret' - 'notify_webhook_url');
end $$;

-- ---------------------------------------------------------------- דירות ודיירים (ניהול)
create or replace function admin_list_apartments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'number', a.number, 'notes', a.notes, 'active', a.active, 'is_demo', a.is_demo,
      'floor', a.floor, 'occupancy', a.occupancy, 'monthly_fee', a.monthly_fee, 'fee', _apt_fee(a),
      'bookings_total', (select count(*) from bookings b where b.apartment_id = a.id),
      'bookings_future', (select count(*) from bookings b where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()),
      'residents', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email,
                                  'role', r.role, 'notes', r.notes, 'has_account', r.password_hash is not null, 'registered_at', r.registered_at,
                                  'blocked', r.blocked, 'blocked_reason', r.blocked_reason, 'last_login_at', r.last_login_at, 'is_demo', r.is_demo,
                                  'verified', r.verified, 'verified_at', r.verified_at, 'verified_by', r.verified_by)
                                  order by case r.role when 'owner' then 0 when 'tenant' then 1 else 2 end, r.created_at)
                               from residents r where r.apartment_id = a.id), '[]'::jsonb))
      order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
    from apartments a), '[]'::jsonb);
end $$;

create or replace function admin_save_apartment(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; ap apartments; v_num text := _jt(p, 'number', 10); v_occ text := coalesce(_jt(p, 'occupancy', 10), 'owner');
  v_fee numeric;
begin
  a := _require_admin();
  if v_num is null then raise exception 'מספר דירה לא תקין'; end if;
  if v_occ not in ('owner','rented','vacant') then raise exception 'סטטוס אכלוס לא תקין'; end if;
  if _jt(p, 'monthly_fee', 12) is not null then
    if _jt(p, 'monthly_fee', 12) !~ '^[0-9]{1,7}(\.[0-9]{1,2})?$' then raise exception 'דמי ועד לא תקינים'; end if;
    v_fee := _jt(p, 'monthly_fee', 12)::numeric;
  end if;
  begin
    if p_id is null then
      insert into apartments (number, notes, active, floor, occupancy, monthly_fee)
      values (v_num, _jt(p, 'notes', 200), coalesce((p->>'active')::boolean, true), _jt(p, 'floor', 10), v_occ, v_fee)
      returning * into ap;
      perform _log('admin', a.name, 'apartment.create', 'apartment', ap.id::text, jsonb_build_object('number', v_num));
    else
      update apartments set number = v_num, notes = _jt(p, 'notes', 200), active = coalesce((p->>'active')::boolean, true),
             floor = _jt(p, 'floor', 10), occupancy = v_occ, monthly_fee = v_fee
       where id = p_id returning * into ap;
      if not found then raise exception 'הדירה לא נמצאה'; end if;
      perform _log('admin', a.name, 'apartment.update', 'apartment', ap.id::text, jsonb_build_object('number', v_num, 'active', ap.active));
    end if;
  exception when unique_violation then
    raise exception 'דירה עם מספר זה כבר קיימת';
  end;
  return to_jsonb(ap);
end $$;

create or replace function admin_save_resident(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; r residents; v_code text; v_name text := _jt(p, 'full_name', 80);
  v_phone text := nullif(_norm_phone(p->>'phone'), ''); v_email text := lower(_jt(p, 'email', 120));
  v_role text := coalesce(_jt(p, 'role', 10), 'owner'); v_apt uuid := nullif(p->>'apartment_id', '')::uuid;
begin
  a := _require_admin();
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם דייר'; end if;
  if (v_phone is null and _jt(p, 'phone', 30) is not null) or (v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$') then
    raise exception 'מספר הטלפון אינו תקין';
  end if;
  if v_email is not null and not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
  if v_role not in ('owner','tenant','family') then raise exception 'סוג דייר לא תקין'; end if;
  if v_email is not null and exists (select 1 from residents x where lower(x.email) = v_email and x.id is distinct from p_id) then
    raise exception 'כתובת האימייל כבר משויכת לדייר אחר';
  end if;
  if p_id is null then
    if not exists (select 1 from apartments where id = v_apt) then raise exception 'יש לבחור דירה'; end if;
    v_code := _gen_code();
    insert into residents (apartment_id, full_name, phone, email, role, notes, code_hash)
    values (v_apt, v_name, v_phone, v_email, v_role, _jt(p, 'notes', 300), _hash_code(v_code))
    returning * into r;
    perform _log('admin', a.name, 'resident.create', 'resident', r.id::text, jsonb_build_object('name', v_name, 'role', v_role));
  else
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role, notes = _jt(p, 'notes', 300),
           apartment_id = coalesce(v_apt, apartment_id)
     where id = p_id returning * into r;
    if not found then raise exception 'הדייר לא נמצא'; end if;
    perform _log('admin', a.name, 'resident.update', 'resident', r.id::text, jsonb_build_object('name', v_name, 'role', v_role));
  end if;
  return jsonb_build_object('id', r.id);
end $$;

-- סיסמה זמנית לדייר (מוצגת פעם אחת לוועד)
create or replace function admin_set_resident_password(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; r residents; v_pw text;
begin
  a := _require_admin();
  select * into r from residents where id = p_id;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  if r.email is null then raise exception 'יש להזין קודם אימייל לדייר (הכניסה היא באימייל וסיסמה)'; end if;
  v_pw := 'N12-' || upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
  update residents set password_hash = crypt(v_pw, gen_salt('bf', 10)), registered_at = coalesce(registered_at, now()),
         reset_hash = null, reset_expires = null where id = p_id;
  delete from sessions where resident_id = p_id;
  delete from login_attempts where key = 'em:' || lower(r.email);
  perform _log('admin', a.name, 'resident.set_password', 'resident', p_id::text, jsonb_build_object('name', r.full_name));
  return jsonb_build_object('password', v_pw, 'email', r.email);
end $$;

-- ---------------------------------------------------------------- ספקים
create or replace function admin_suppliers_list()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(to_jsonb(s) || jsonb_build_object(
      'total', coalesce((select sum(e.amount) from expenses e where e.supplier_id = s.id), 0),
      'count', (select count(*) from expenses e where e.supplier_id = s.id),
      'last_date', (select max(e.expense_date) from expenses e where e.supplier_id = s.id))
      order by s.active desc, s.name) from suppliers s), '[]'::jsonb);
end $$;

create or replace function admin_supplier_save(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; s suppliers; v_email text := lower(_jt(p, 'email', 120)); v_phone text := nullif(_norm_phone(p->>'phone'), '');
begin
  a := _require_admin();
  if char_length(coalesce(_jt(p, 'name', 80), '')) < 2 then raise exception 'יש להזין שם ספק'; end if;
  if v_email is not null and not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
  if v_phone is not null and v_phone !~ '^\+?[0-9]{7,14}$' then raise exception 'מספר הטלפון אינו תקין'; end if;
  if p_id is null then
    insert into suppliers(name, category, contact_name, phone, email, notes, active)
    values (_jt(p, 'name', 80), _jt(p, 'category', 60), _jt(p, 'contact_name', 80), v_phone, v_email, _jt(p, 'notes', 500),
            coalesce((p->>'active')::boolean, true)) returning * into s;
  else
    update suppliers set name = _jt(p, 'name', 80), category = _jt(p, 'category', 60), contact_name = _jt(p, 'contact_name', 80),
           phone = v_phone, email = v_email, notes = _jt(p, 'notes', 500), active = coalesce((p->>'active')::boolean, true)
     where id = p_id returning * into s;
    if not found then raise exception 'הספק לא נמצא'; end if;
  end if;
  perform _log('admin', a.name, case when p_id is null then 'supplier.create' else 'supplier.update' end, 'supplier', s.id::text,
               jsonb_build_object('name', s.name));
  return to_jsonb(s);
end $$;

create or replace function admin_supplier_delete(p_id uuid)
returns text language plpgsql volatile security definer set search_path = public as $$
declare a admins; s suppliers;
begin
  a := _require_admin();
  select * into s from suppliers where id = p_id;
  if not found then raise exception 'הספק לא נמצא'; end if;
  if exists (select 1 from expenses where supplier_id = p_id) then
    update suppliers set active = false where id = p_id;
    perform _log('admin', a.name, 'supplier.deactivate', 'supplier', p_id::text, jsonb_build_object('name', s.name));
    return 'deactivated';
  end if;
  delete from suppliers where id = p_id;
  perform _log('admin', a.name, 'supplier.delete', 'supplier', p_id::text, jsonb_build_object('name', s.name));
  return 'deleted';
end $$;

-- ---------------------------------------------------------------- הוצאות
create or replace function _expense_json(e expenses)
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(e) || jsonb_build_object('supplier_name', (select s.name from suppliers s where s.id = e.supplier_id),
                                           'payee_label', coalesce((select s.name from suppliers s where s.id = e.supplier_id), e.payee, ''))
$$;

create or replace function admin_expenses_list(p_from date default null, p_to date default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(_expense_json(e) order by e.expense_date desc, e.created_at desc)
                     from expenses e
                    where (p_from is null or e.expense_date >= p_from) and (p_to is null or e.expense_date <= p_to)), '[]'::jsonb);
end $$;

create or replace function admin_expense_save(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; e expenses; v_amt numeric; v_date date; v_sup uuid := nullif(p->>'supplier_id', '')::uuid;
begin
  a := _require_admin();
  begin v_amt := (p->>'amount')::numeric; v_date := (p->>'expense_date')::date;
  exception when others then raise exception 'יש להזין תאריך וסכום תקינים'; end;
  if v_amt is null or v_amt <= 0 or v_amt > 10000000 then raise exception 'יש להזין סכום חיובי'; end if;
  if v_date is null then raise exception 'יש להזין תאריך'; end if;
  if _jt(p, 'description', 300) is null then raise exception 'יש להזין תיאור להוצאה'; end if;
  if v_sup is not null and not exists (select 1 from suppliers where id = v_sup) then raise exception 'הספק לא נמצא'; end if;
  if p_id is null then
    insert into expenses(expense_date, amount, category, supplier_id, payee, description, method, reference, notes, created_by)
    values (v_date, round(v_amt, 2), coalesce(_jt(p, 'category', 60), 'כללי'), v_sup, _jt(p, 'payee', 80), _jt(p, 'description', 300),
            _jt(p, 'method', 30), _jt(p, 'reference', 60), _jt(p, 'notes', 500), a.name) returning * into e;
  else
    update expenses set expense_date = v_date, amount = round(v_amt, 2), category = coalesce(_jt(p, 'category', 60), 'כללי'),
           supplier_id = v_sup, payee = _jt(p, 'payee', 80), description = _jt(p, 'description', 300), method = _jt(p, 'method', 30),
           reference = _jt(p, 'reference', 60), notes = _jt(p, 'notes', 500)
     where id = p_id returning * into e;
    if not found then raise exception 'ההוצאה לא נמצאה'; end if;
  end if;
  perform _log('admin', a.name, case when p_id is null then 'expense.create' else 'expense.update' end, 'expense', e.id::text,
               jsonb_build_object('amount', e.amount, 'date', e.expense_date, 'category', e.category));
  return _expense_json(e);
end $$;

create or replace function admin_expense_delete(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; e expenses;
begin
  a := _require_admin();
  delete from expenses where id = p_id returning * into e;
  if not found then raise exception 'ההוצאה לא נמצאה'; end if;
  perform _log('admin', a.name, 'expense.delete', 'expense', p_id::text,
               jsonb_build_object('amount', e.amount, 'date', e.expense_date, 'description', e.description));
end $$;

-- ---------------------------------------------------------------- הכנסות וקבלות
create or replace function admin_incomes_list(p_from date default null, p_to date default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(to_jsonb(i) order by i.income_date desc, i.receipt_no desc)
                     from incomes i
                    where (p_from is null or i.income_date >= p_from) and (p_to is null or i.income_date <= p_to)), '[]'::jsonb);
end $$;

create or replace function admin_income_get(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare i incomes;
begin
  perform _require_admin();
  select * into i from incomes where id = p_id;
  if not found then raise exception 'ההכנסה לא נמצאה'; end if;
  return _income_json(i);
end $$;

create or replace function admin_income_save(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; i incomes; ap apartments; r residents; v_amt numeric; v_date date; v_kind text := coalesce(_jt(p, 'kind', 10), 'fee');
  v_periods text[] := '{}'; v_name text; v_email text; v_phone text; x text; v_send boolean;
begin
  a := _require_admin();
  if v_kind not in ('fee','other') then raise exception 'סוג הכנסה לא תקין'; end if;
  begin v_amt := (p->>'amount')::numeric; v_date := (p->>'income_date')::date;
  exception when others then raise exception 'יש להזין תאריך וסכום תקינים'; end;
  if v_amt is null or v_amt <= 0 or v_amt > 10000000 then raise exception 'יש להזין סכום חיובי'; end if;
  if v_date is null then raise exception 'יש להזין תאריך תשלום'; end if;

  if nullif(p->>'apartment_id', '') is not null then
    select * into ap from apartments where id = (p->>'apartment_id')::uuid;
    if not found then raise exception 'הדירה לא נמצאה'; end if;
  end if;
  if nullif(p->>'resident_id', '') is not null then
    select * into r from residents where id = (p->>'resident_id')::uuid;
    if not found then raise exception 'הדייר לא נמצא'; end if;
    if ap.id is null then select * into ap from apartments where id = r.apartment_id; end if;
  end if;

  if v_kind = 'fee' then
    if ap.id is null then raise exception 'בתשלום ועד בית יש לבחור דירה'; end if;
    if jsonb_typeof(p->'periods') = 'array' then
      for x in select jsonb_array_elements_text(p->'periods') loop
        if x !~ '^20[0-9]{2}-(0[1-9]|1[0-2])$' then raise exception 'חודש לא תקין: %', x; end if;
        v_periods := array_append(v_periods, x);
      end loop;
    end if;
    select coalesce(array_agg(distinct y order by y), '{}') into v_periods from unnest(v_periods) y;
    if cardinality(v_periods) = 0 then raise exception 'יש לסמן עבור אילו חודשים התשלום'; end if;
    if cardinality(v_periods) > 36 then raise exception 'ניתן לסמן עד 36 חודשים בתשלום אחד'; end if;
  else
    if _jt(p, 'source', 120) is null then raise exception 'יש לציין את מקור ההכנסה'; end if;
  end if;

  v_name := coalesce(_jt(p, 'payer_name', 80), r.full_name,
                     (select x2.full_name from residents x2 where x2.apartment_id = ap.id
                       order by case x2.role when 'owner' then 0 when 'tenant' then 1 else 2 end, x2.created_at limit 1),
                     case when ap.id is not null then 'דירה ' || ap.number end);
  if v_name is null then raise exception 'יש להזין שם המשלם'; end if;
  v_email := lower(coalesce(_jt(p, 'payer_email', 120), r.email));
  if v_email is not null and not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
  v_phone := nullif(_norm_phone(coalesce(_jt(p, 'payer_phone', 30), r.phone)), '');

  if p_id is null then
    insert into incomes(kind, income_date, amount, apartment_id, apt_number, resident_id, payer_name, payer_email, payer_phone,
                        periods, source, method, reference, notes, created_by)
    values (v_kind, v_date, round(v_amt, 2), ap.id, ap.number, r.id, v_name, v_email, v_phone,
            case when v_kind = 'fee' then v_periods else '{}' end, case when v_kind = 'other' then _jt(p, 'source', 120) end,
            _jt(p, 'method', 30), _jt(p, 'reference', 60), _jt(p, 'notes', 500), a.name)
    returning * into i;
  else
    update incomes set kind = v_kind, income_date = v_date, amount = round(v_amt, 2), apartment_id = ap.id, apt_number = ap.number,
           resident_id = r.id, payer_name = v_name, payer_email = v_email, payer_phone = v_phone,
           periods = case when v_kind = 'fee' then v_periods else '{}' end, source = case when v_kind = 'other' then _jt(p, 'source', 120) end,
           method = _jt(p, 'method', 30), reference = _jt(p, 'reference', 60), notes = _jt(p, 'notes', 500)
     where id = p_id and not voided returning * into i;
    if not found then raise exception 'ההכנסה לא נמצאה או שבוטלה'; end if;
  end if;
  perform _log('admin', a.name, case when p_id is null then 'income.create' else 'income.update' end, 'income', i.id::text,
               jsonb_build_object('receipt_no', i.receipt_no, 'amount', i.amount, 'kind', i.kind, 'apartment', i.apt_number));

  v_send := coalesce((p->>'send_email')::boolean, p_id is null and _setting('receipt_auto_email', '0') = '1');
  if v_send and i.payer_email is not null then
    perform _queue_receipt_mail(i, i.payer_email);
    select * into i from incomes where id = i.id;
  end if;
  return _income_json(i);
end $$;

create or replace function admin_income_void(p_id uuid, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; i incomes;
begin
  a := _require_admin();
  if char_length(btrim(coalesce(p_reason, ''))) < 2 then raise exception 'יש לציין סיבת ביטול'; end if;
  update incomes set voided = true, void_reason = left(btrim(p_reason), 300), voided_at = now()
   where id = p_id and not voided returning * into i;
  if not found then raise exception 'ההכנסה לא נמצאה או שכבר בוטלה'; end if;
  perform _log('admin', a.name, 'income.void', 'income', p_id::text, jsonb_build_object('receipt_no', i.receipt_no, 'reason', i.void_reason));
  return _income_json(i);
end $$;

create or replace function admin_receipt_email(p_id uuid, p_email text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; i incomes; v_email text := lower(nullif(btrim(coalesce(p_email, '')), ''));
begin
  a := _require_admin();
  select * into i from incomes where id = p_id;
  if not found then raise exception 'הקבלה לא נמצאה'; end if;
  v_email := coalesce(v_email, i.payer_email);
  if v_email is null or not _valid_email(v_email) then raise exception 'יש להזין כתובת אימייל תקינה'; end if;
  if _setting('notify_webhook_url') !~ '^https://' then
    raise exception 'שליחת מייל אוטומטית דורשת הגדרת Webhook (הגדרות ← חיווי ליומן גוגל ומיילים)';
  end if;
  if i.payer_email is null then update incomes set payer_email = v_email where id = p_id returning * into i; end if;
  perform _queue_receipt_mail(i, v_email);
  perform _log('admin', a.name, 'receipt.email', 'income', p_id::text, jsonb_build_object('receipt_no', i.receipt_no));
  select * into i from incomes where id = p_id;
  return _income_json(i);
end $$;

-- טבלת ועד בית שנתית: לכל דירה – אילו חודשים שולמו
create or replace function _fee_months(p_apt uuid, p_year int)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_object_agg(m.ym, m.receipt_no), '{}'::jsonb)
    from (select distinct on (y) y as ym, i.receipt_no
            from incomes i, unnest(i.periods) y
           where i.apartment_id = p_apt and i.kind = 'fee' and not i.voided and y like p_year::text || '-%'
           order by y, i.receipt_no) m
$$;

create or replace function admin_fee_matrix(p_year int)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return jsonb_build_object('year', p_year, 'default_fee', nullif(_setting('fee_monthly_default', '0'), '')::numeric,
    'apartments', coalesce((select jsonb_agg(jsonb_build_object(
        'id', a.id, 'number', a.number, 'floor', a.floor, 'occupancy', a.occupancy, 'fee', _apt_fee(a), 'active', a.active,
        'payer', (select r.full_name from residents r where r.apartment_id = a.id
                   order by case r.role when 'owner' then 0 when 'tenant' then 1 else 2 end, r.created_at limit 1),
        'paid', _fee_months(a.id, p_year),
        'collected', coalesce((select sum(i.amount) from incomes i where i.apartment_id = a.id and i.kind = 'fee' and not i.voided
                                 and extract(year from i.income_date) = p_year), 0))
        order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
      from apartments a where a.active or exists (select 1 from incomes i where i.apartment_id = a.id)), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------- דוחות
create or replace function admin_report(p_from date, p_to date)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_inc numeric; v_exp numeric; v_open numeric;
begin
  perform _require_admin();
  if p_from is null or p_to is null or p_to < p_from then raise exception 'טווח תאריכים לא תקין'; end if;
  select coalesce(sum(amount), 0) into v_inc from incomes where not voided and income_date between p_from and p_to;
  select coalesce(sum(amount), 0) into v_exp from expenses where expense_date between p_from and p_to;
  v_open := nullif(_setting('opening_balance', '0'), '')::numeric
            + coalesce((select sum(amount) from incomes where not voided and income_date < p_from), 0)
            - coalesce((select sum(amount) from expenses where expense_date < p_from), 0);
  return jsonb_build_object(
    'from', p_from, 'to', p_to, 'income', v_inc, 'expense', v_exp, 'net', v_inc - v_exp,
    'balance_start', v_open, 'balance_end', v_open + v_inc - v_exp,
    'income_fee', coalesce((select sum(amount) from incomes where not voided and kind = 'fee' and income_date between p_from and p_to), 0),
    'income_other', coalesce((select sum(amount) from incomes where not voided and kind = 'other' and income_date between p_from and p_to), 0),
    'expense_by_category', coalesce((select jsonb_agg(jsonb_build_object('category', c, 'total', t, 'count', n) order by t desc)
        from (select category c, sum(amount) t, count(*) n from expenses where expense_date between p_from and p_to group by category) z), '[]'::jsonb),
    'income_by_source', coalesce((select jsonb_agg(jsonb_build_object('source', c, 'total', t, 'count', n) order by t desc)
        from (select case when kind = 'fee' then 'ועד בית' else coalesce(source, 'אחר') end c, sum(amount) t, count(*) n
                from incomes where not voided and income_date between p_from and p_to group by 1) z), '[]'::jsonb),
    'by_month', coalesce((select jsonb_agg(jsonb_build_object('ym', ym, 'income', inc, 'expense', ex) order by ym)
        from (select to_char(m, 'YYYY-MM') ym,
                     coalesce((select sum(amount) from incomes where not voided and date_trunc('month', income_date) = m), 0) inc,
                     coalesce((select sum(amount) from expenses where date_trunc('month', expense_date) = m), 0) ex
                from generate_series(date_trunc('month', p_from), date_trunc('month', p_to), interval '1 month') m) z), '[]'::jsonb),
    'incomes', coalesce((select jsonb_agg(to_jsonb(i) order by i.income_date, i.receipt_no) from incomes i
                          where not i.voided and i.income_date between p_from and p_to), '[]'::jsonb),
    'expenses', coalesce((select jsonb_agg(_expense_json(e) order by e.expense_date, e.created_at) from expenses e
                          where e.expense_date between p_from and p_to), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------- לוח בקרה מורחב
create or replace function admin_overview()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_today date := today_local(); m_start date; y_start date; v_ym text; v_bal numeric;
begin
  perform _require_admin();
  m_start := date_trunc('month', v_today)::date; y_start := date_trunc('year', v_today)::date; v_ym := to_char(v_today, 'YYYY-MM');
  v_bal := nullif(_setting('opening_balance', '0'), '')::numeric
           + coalesce((select sum(amount) from incomes where not voided), 0) - coalesce((select sum(amount) from expenses), 0);
  return admin_dashboard() || jsonb_build_object(
    'ym', v_ym,
    'balance', v_bal,
    'income_month', coalesce((select sum(amount) from incomes where not voided and date_trunc('month', income_date) = m_start), 0),
    'expense_month', coalesce((select sum(amount) from expenses where date_trunc('month', expense_date) = m_start), 0),
    'income_year', coalesce((select sum(amount) from incomes where not voided and date_trunc('year', income_date) = y_start), 0),
    'expense_year', coalesce((select sum(amount) from expenses where date_trunc('year', expense_date) = y_start), 0),
    'apts_active', (select count(*) from apartments where active),
    'apts_paid_month', (select count(distinct i.apartment_id) from incomes i join apartments a on a.id = i.apartment_id
                         where a.active and i.kind = 'fee' and not i.voided and v_ym = any(i.periods)),
    'owing_month', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'number', a.number, 'fee', _apt_fee(a),
                        'payer', (select r.full_name from residents r where r.apartment_id = a.id
                                   order by case r.role when 'owner' then 0 when 'tenant' then 1 else 2 end, r.created_at limit 1))
                        order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
                      from apartments a where a.active and a.occupancy <> 'vacant'
                       and not exists (select 1 from incomes i where i.apartment_id = a.id and i.kind = 'fee' and not i.voided and v_ym = any(i.periods))), '[]'::jsonb),
    'months', coalesce((select jsonb_agg(jsonb_build_object('ym', to_char(m, 'YYYY-MM'),
                        'income', coalesce((select sum(amount) from incomes where not voided and date_trunc('month', income_date) = m), 0),
                        'expense', coalesce((select sum(amount) from expenses where date_trunc('month', expense_date) = m), 0)) order by m)
                      from generate_series(date_trunc('month', v_today) - interval '11 months', date_trunc('month', v_today), interval '1 month') m), '[]'::jsonb),
    'recent', coalesce((select jsonb_agg(z.j order by z.d desc, z.c desc) from (
                        (select jsonb_build_object('type', 'income', 'id', id, 'date', income_date, 'amount', amount,
                                'label', case when kind = 'fee' then 'ועד בית · דירה ' || coalesce(apt_number, '') else coalesce(source, 'הכנסה') end,
                                'sub', payer_name, 'receipt_no', receipt_no) j, income_date d, created_at c
                           from incomes where not voided order by income_date desc, created_at desc limit 8)
                        union all
                        (select jsonb_build_object('type', 'expense', 'id', e.id, 'date', expense_date, 'amount', amount, 'label', description,
                                'sub', coalesce(s.name, e.payee, e.category)) j, expense_date d, e.created_at c
                           from expenses e left join suppliers s on s.id = e.supplier_id order by expense_date desc, e.created_at desc limit 8)
                       ) z), '[]'::jsonb),
    'tickets_open', (select count(*) from tickets where status in ('open','in_progress')),
    'tickets_new', coalesce((select jsonb_agg(jsonb_build_object('id', id, 'ticket_no', ticket_no, 'subject', subject, 'apt_number', apt_number,
                        'full_name', full_name, 'status', status, 'created_at', created_at) order by created_at desc)
                      from (select * from tickets where status in ('open','in_progress') order by created_at desc limit 6) t), '[]'::jsonb),
    'residents_pending', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'apt', a.number, 'email', r.email,
                        'phone', r.phone, 'role', r.role, 'registered_at', r.registered_at) order by r.registered_at desc)
                      from residents r join apartments a on a.id = r.apartment_id
                     where r.password_hash is not null and not r.verified and not r.blocked), '[]'::jsonb),
    'residents_total', (select count(*) from residents),
    'residents_registered', (select count(*) from residents where password_hash is not null)
  );
end $$;

-- ---------------------------------------------------------------- תקנונים
create or replace function admin_bylaws_list()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(to_jsonb(b) order by b.sort_order, b.created_at) from bylaws b), '[]'::jsonb);
end $$;

create or replace function admin_bylaw_save(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; b bylaws;
begin
  a := _require_admin();
  if char_length(coalesce(_jt(p, 'title', 120), '')) < 2 then raise exception 'יש להזין כותרת לתקנון'; end if;
  if char_length(coalesce(p->>'body', '')) > 30000 then raise exception 'התקנון ארוך מדי'; end if;
  if p_id is null then
    insert into bylaws(title, body, category, sort_order, published, updated_by)
    values (_jt(p, 'title', 120), coalesce(p->>'body', ''), _jt(p, 'category', 60),
            coalesce(nullif(p->>'sort_order', '')::int, (select coalesce(max(sort_order), 0) + 1 from bylaws)),
            coalesce((p->>'published')::boolean, true), a.name) returning * into b;
  else
    update bylaws set title = _jt(p, 'title', 120), body = coalesce(p->>'body', ''), category = _jt(p, 'category', 60),
           sort_order = coalesce(nullif(p->>'sort_order', '')::int, sort_order), published = coalesce((p->>'published')::boolean, true),
           updated_at = now(), updated_by = a.name
     where id = p_id returning * into b;
    if not found then raise exception 'התקנון לא נמצא'; end if;
  end if;
  perform _log('admin', a.name, case when p_id is null then 'bylaw.create' else 'bylaw.update' end, 'bylaw', b.id::text, jsonb_build_object('title', b.title));
  return to_jsonb(b);
end $$;

create or replace function admin_bylaw_delete(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; b bylaws;
begin
  a := _require_admin();
  delete from bylaws where id = p_id returning * into b;
  if not found then raise exception 'התקנון לא נמצא'; end if;
  perform _log('admin', a.name, 'bylaw.delete', 'bylaw', p_id::text, jsonb_build_object('title', b.title));
end $$;

-- ---------------------------------------------------------------- פניות (ניהול)
create or replace function _ticket_json(t tickets, p_full boolean default false)
returns jsonb language sql stable security definer set search_path = public as $$
  select to_jsonb(t)
    || jsonb_build_object('last_at', (select max(m.at) from ticket_messages m where m.ticket_id = t.id),
                          'last_by', (select m.author_type from ticket_messages m where m.ticket_id = t.id order by m.at desc, m.id desc limit 1),
                          'phone', (select r.phone from residents r where r.id = t.resident_id),
                          'email', (select r.email from residents r where r.id = t.resident_id))
    || case when p_full then jsonb_build_object('messages', coalesce((select jsonb_agg(jsonb_build_object('author_type', m.author_type, 'author', m.author,
                                                  'body', m.body, 'at', m.at) order by m.at, m.id) from ticket_messages m where m.ticket_id = t.id), '[]'::jsonb))
            else '{}'::jsonb end
$$;

create or replace function admin_tickets_list(p_status text default null)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((select jsonb_agg(_ticket_json(t) order by (t.status in ('open','in_progress')) desc, t.updated_at desc)
                     from tickets t
                    where p_status is null or p_status = 'all' or t.status = p_status
                       or (p_status = 'active' and t.status in ('open','in_progress'))), '[]'::jsonb);
end $$;

create or replace function admin_ticket_get(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t tickets;
begin
  perform _require_admin();
  select * into t from tickets where id = p_id;
  if not found then raise exception 'הפנייה לא נמצאה'; end if;
  return _ticket_json(t, true);
end $$;

create or replace function admin_ticket_update(p_id uuid, p_reply text default null, p_status text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; t tickets; v_reply text := nullif(btrim(coalesce(p_reply, '')), ''); v_email text;
begin
  a := _require_admin();
  select * into t from tickets where id = p_id for update;
  if not found then raise exception 'הפנייה לא נמצאה'; end if;
  if p_status is not null and p_status not in ('open','in_progress','resolved','closed') then raise exception 'סטטוס לא תקין'; end if;
  if v_reply is not null then
    if char_length(v_reply) > 4000 then raise exception 'התגובה ארוכה מדי'; end if;
    insert into ticket_messages(ticket_id, author_type, author, body) values (p_id, 'admin', a.name, v_reply);
  end if;
  update tickets set status = coalesce(p_status, case when v_reply is not null and status = 'open' then 'in_progress' else status end),
         updated_at = now(),
         resolved_at = case when coalesce(p_status, status) in ('resolved','closed') then coalesce(resolved_at, now()) else null end
   where id = p_id returning * into t;
  perform _log('admin', a.name, 'ticket.update', 'ticket', p_id::text, jsonb_build_object('ticket_no', t.ticket_no, 'status', t.status, 'replied', v_reply is not null));
  select r.email into v_email from residents r where r.id = t.resident_id;
  if v_email is not null and (v_reply is not null or p_status is not null) then
    perform _queue_mail('ticket_update', t.full_name, v_email,
      jsonb_build_object('ticket_no', t.ticket_no, 'subject', t.subject, 'status', t.status, 'reply', v_reply));
  end if;
  return _ticket_json(t, true);
end $$;

-- ---------------------------------------------------------------- פורטל דיירים: הרשמה וכניסה באימייל וסיסמה
create or replace function _resident_session(r residents)
returns text language plpgsql volatile security definer set search_path = public, extensions as $$
declare v_token text := encode(gen_random_bytes(24), 'hex');
begin
  delete from sessions where expires_at < now();
  insert into sessions(token_hash, resident_id, expires_at)
  values (encode(digest(v_token, 'sha256'), 'hex'), r.id, now() + interval '30 days');
  update residents set last_login_at = now() where id = r.id;
  return v_token;
end $$;

create or replace function _weak_password(p text)
returns boolean language sql immutable as $$
  select char_length(coalesce(p, '')) < 8 or char_length(p) > 72
      or p ~ '^(.)\1+$' or lower(p) in ('12345678','123456789','1234567890','password','password1','qwertyui','11111111','87654321','abcdefgh')
$$;

create or replace function resident_signup(p_apartment text, p_name text, p_email text, p_phone text, p_password text,
                                           p_role text default 'owner', p_building_code text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_mode text := _setting('registration_mode', 'open');
  v_apt_txt text := btrim(coalesce(p_apartment, ''));
  v_name text := btrim(coalesce(p_name, ''));
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_phone text := _norm_phone(p_phone);
  v_role text := coalesce(nullif(btrim(coalesce(p_role, '')), ''), 'owner');
  v_key text; v_n int; v_apt apartments; r residents;
begin
  if v_mode = 'off' then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'ההרשמה העצמית אינה פתוחה. פנו לוועד הבית.');
  end if;
  if v_apt_txt !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הדירה אינו תקין');
  end if;
  if char_length(v_name) not between 2 and 60 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין שם מלא (2-60 תווים)');
  end if;
  if not _valid_email(v_email) then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'כתובת האימייל אינה תקינה');
  end if;
  if v_phone !~ '^\+?[0-9]{9,14}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הטלפון אינו תקין');
  end if;
  if v_role not in ('owner','tenant','family') then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש לבחור בעל דירה / שוכר');
  end if;
  if _weak_password(p_password) then
    return jsonb_build_object('ok', false, 'error', 'weak_password', 'message', 'הסיסמה חייבת להכיל לפחות 8 תווים ולא להיות פשוטה מדי');
  end if;

  delete from login_attempts where at < now() - interval '1 day';
  select count(*) into v_n from login_attempts where key = 'reg:*' and at > now() - interval '1 hour';
  if v_n >= 40 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי הרשמות. נסו שוב מאוחר יותר.');
  end if;
  v_key := 'reg:' || lower(v_apt_txt);
  select count(*) into v_n from login_attempts where key = v_key and at > now() - interval '1 hour';
  if v_n >= 8 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי ניסיונות עבור דירה זו. נסו שוב בעוד שעה או פנו לוועד.');
  end if;
  if v_mode = 'code' then
    select count(*) into v_n from login_attempts where key = 'regcode:*' and not ok and at > now() - interval '15 minutes';
    if v_n >= 10 then
      return jsonb_build_object('ok', false, 'error', 'locked', 'message', 'יותר מדי ניסיונות עם קוד בניין שגוי. נסו שוב בעוד 15 דקות.');
    end if;
    if _setting('building_code') = '' or btrim(coalesce(p_building_code, '')) <> _setting('building_code') then
      insert into login_attempts(key, ok) values ('regcode:*', false);
      return jsonb_build_object('ok', false, 'error', 'bad_building_code', 'message', 'קוד הבניין שגוי');
    end if;
  end if;
  insert into login_attempts(key, ok) values ('reg:*', true), (v_key, true);

  if exists (select 1 from residents x where lower(x.email) = v_email and x.password_hash is not null) then
    return jsonb_build_object('ok', false, 'error', 'email_taken',
      'message', 'כתובת האימייל כבר רשומה במערכת. התחברו עם הסיסמה, או השתמשו ב"שכחתי סיסמה".');
  end if;

  select * into v_apt from apartments where lower(number) = lower(v_apt_txt);
  if found and not v_apt.active then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'הדירה אינה פעילה. פנו לוועד הבית.');
  end if;
  if not found then insert into apartments(number) values (v_apt_txt) returning * into v_apt; end if;

  -- דייר שכבר קיים ברשימה (לפי אימייל או טלפון) ועדיין אין לו חשבון – משייכים אליו את החשבון
  select * into r from residents x
   where x.apartment_id = v_apt.id and x.password_hash is null
     and (lower(x.email) = v_email or _norm_phone(x.phone) = v_phone)
   order by (lower(x.email) = v_email) desc nulls last limit 1;
  if found and r.blocked then
    return jsonb_build_object('ok', false, 'error', 'blocked', 'message', 'החשבון נחסם. פנו לוועד הבית.');
  end if;
  if exists (select 1 from residents x where lower(x.email) = v_email and x.id is distinct from r.id) then
    return jsonb_build_object('ok', false, 'error', 'email_taken', 'message', 'כתובת האימייל כבר משויכת לדייר אחר. פנו לוועד הבית.');
  end if;

  if r.id is null then
    select count(*) into v_n from residents where apartment_id = v_apt.id;
    if v_n >= 8 then
      return jsonb_build_object('ok', false, 'error', 'full', 'message', 'כבר נרשמו מספר רב של דיירים לדירה זו. פנו לוועד הבית.');
    end if;
    insert into residents(apartment_id, full_name, phone, email, role, code_hash, password_hash, registered_at)
    values (v_apt.id, v_name, v_phone, v_email, v_role, _hash_code(_gen_code()), crypt(p_password, gen_salt('bf', 10)), now())
    returning * into r;
  else
    -- שיוך חשבון מבטל את האימות הקודם (הוועד מאשר מחדש) – הגנה מפני השתלטות על רשומת דייר
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role,
           code_hash = _hash_code(_gen_code()), code_changed_at = now(),
           password_hash = crypt(p_password, gen_salt('bf', 10)), registered_at = now()
     where id = r.id returning * into r;
    delete from sessions where resident_id = r.id;
  end if;

  perform _log('resident', 'דירה ' || v_apt.number || ' – ' || v_name, 'resident.signup', 'resident', r.id::text,
               jsonb_build_object('apartment', v_apt.number, 'role', v_role, 'mode', v_mode));
  return jsonb_build_object('ok', true, 'token', _resident_session(r));
end $$;

create or replace function resident_login_email(p_email text, p_password text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_key text; v_fails int; v_first timestamptz; r residents;
begin
  if v_email = '' or coalesce(p_password, '') = '' or char_length(v_email) > 120 or char_length(p_password) > 72 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין אימייל וסיסמה');
  end if;
  v_key := 'em:' || v_email;
  delete from login_attempts where at < now() - interval '1 day';
  select count(*), min(at) into v_fails, v_first from login_attempts where key = v_key and not ok and at > now() - interval '15 minutes';
  if v_fails >= 5 then
    return jsonb_build_object('ok', false, 'error', 'locked',
      'message', 'בוצעו יותר מדי ניסיונות כושלים. נסו שוב בעוד ' ||
                 greatest(1, ceil(extract(epoch from (v_first + interval '15 minutes' - now())) / 60))::int || ' דקות.');
  end if;
  select x.* into r from residents x join apartments a on a.id = x.apartment_id
   where lower(x.email) = v_email and x.password_hash is not null and a.active
     and x.password_hash = crypt(p_password, x.password_hash);
  if r.id is null then
    insert into login_attempts(key, ok) values (v_key, false);
    return jsonb_build_object('ok', false, 'error', 'bad_credentials', 'message', 'האימייל או הסיסמה שגויים');
  end if;
  delete from login_attempts where key = v_key;
  return jsonb_build_object('ok', true, 'token', _resident_session(r));
end $$;

create or replace function resident_change_password(p_token text, p_old text, p_new text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; v_hash text;
begin
  r := _need_resident(p_token);
  if r.password_hash is not null and (coalesce(p_old, '') = '' or r.password_hash <> crypt(p_old, r.password_hash)) then
    raise exception 'הסיסמה הנוכחית שגויה';
  end if;
  if _weak_password(p_new) then raise exception 'הסיסמה החדשה חייבת להכיל לפחות 8 תווים ולא להיות פשוטה מדי'; end if;
  if r.email is null then raise exception 'יש להגדיר קודם כתובת אימייל בפרופיל'; end if;
  v_hash := crypt(p_new, gen_salt('bf', 10));
  update residents set password_hash = v_hash, registered_at = coalesce(registered_at, now()) where id = r.id;
  delete from sessions where resident_id = r.id and token_hash <> encode(digest(p_token, 'sha256'), 'hex');
  perform _log('resident', r.full_name, 'resident.password', 'resident', r.id::text, '{}'::jsonb);
  return jsonb_build_object('ok', true);
end $$;

create or replace function resident_update_profile(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; v_name text := _jt(p, 'full_name', 60); v_phone text := _norm_phone(p->>'phone');
  v_email text := lower(_jt(p, 'email', 120));
begin
  r := _need_resident(p_token);
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם מלא'; end if;
  if v_phone !~ '^\+?[0-9]{9,14}$' then raise exception 'מספר הטלפון אינו תקין'; end if;
  if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
  if exists (select 1 from residents x where lower(x.email) = v_email and x.id <> r.id) then raise exception 'כתובת האימייל כבר רשומה לדייר אחר'; end if;
  update residents set full_name = v_name, phone = v_phone, email = v_email where id = r.id;
  return resident_me(p_token);
end $$;

-- שכחתי סיסמה: קוד בן 6 ספרות נשלח למייל (דרך ה-Webhook), בתוקף 30 דקות
create or replace function resident_forgot_password(p_email text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); r residents; v_code text; v_n int;
begin
  if not _valid_email(v_email) then return jsonb_build_object('ok', false, 'message', 'כתובת האימייל אינה תקינה'); end if;
  if _setting('notify_webhook_url') !~ '^https://' then
    return jsonb_build_object('ok', false, 'message', 'שחזור סיסמה במייל אינו זמין כרגע. פנו לוועד הבית לקבלת סיסמה זמנית.');
  end if;
  select count(*) into v_n from login_attempts where key = 'reset:' || v_email and at > now() - interval '1 hour';
  if v_n >= 3 then return jsonb_build_object('ok', false, 'message', 'נשלחו כבר מספר קודים. בדקו את תיבת המייל (גם בספאם) או נסו שוב בעוד שעה.'); end if;
  insert into login_attempts(key, ok) values ('reset:' || v_email, true);
  select * into r from residents where lower(email) = v_email and not blocked;
  if found then
    v_code := _gen_code();
    update residents set reset_hash = crypt(v_code, gen_salt('bf', 8)), reset_expires = now() + interval '30 minutes' where id = r.id;
    perform _queue_mail('password_reset', r.full_name, r.email, jsonb_build_object('code', v_code));
  end if;
  return jsonb_build_object('ok', true, 'message', 'אם האימייל רשום במערכת, נשלח אליו קוד לאיפוס הסיסמה.');
end $$;

create or replace function resident_reset_password(p_email text, p_code text, p_new text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); r residents; v_fails int;
begin
  select count(*) into v_fails from login_attempts where key = 'rst:' || v_email and not ok and at > now() - interval '30 minutes';
  if v_fails >= 5 then return jsonb_build_object('ok', false, 'message', 'יותר מדי ניסיונות. בקשו קוד חדש בעוד חצי שעה.'); end if;
  select * into r from residents where lower(email) = v_email and reset_hash is not null and reset_expires > now()
     and reset_hash = crypt(btrim(coalesce(p_code, '')), reset_hash);
  if not found then
    insert into login_attempts(key, ok) values ('rst:' || v_email, false);
    return jsonb_build_object('ok', false, 'message', 'הקוד שגוי או שפג תוקפו');
  end if;
  if _weak_password(p_new) then return jsonb_build_object('ok', false, 'message', 'הסיסמה חייבת להכיל לפחות 8 תווים ולא להיות פשוטה מדי'); end if;
  update residents set password_hash = crypt(p_new, gen_salt('bf', 10)), reset_hash = null, reset_expires = null,
         registered_at = coalesce(registered_at, now()) where id = r.id returning * into r;
  delete from sessions where resident_id = r.id;
  delete from login_attempts where key in ('em:' || v_email, 'rst:' || v_email);
  perform _log('resident', r.full_name, 'resident.password_reset', 'resident', r.id::text, '{}'::jsonb);
  return jsonb_build_object('ok', true, 'token', _resident_session(r));
end $$;

create or replace function resident_me(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; a apartments;
begin
  r := _need_resident(p_token);
  select * into a from apartments where id = r.apartment_id;
  return jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email, 'role', r.role,
                            'apartment', a.number, 'floor', a.floor, 'blocked', r.blocked, 'verified', r.verified,
                            'has_password', r.password_hash is not null);
end $$;

-- ---------------------------------------------------------------- פורטל דיירים: עמוד אישי
create or replace function resident_home(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; a apartments; v_year int := extract(year from today_local())::int;
begin
  r := _need_resident(p_token);
  select * into a from apartments where id = r.apartment_id;
  return jsonb_build_object(
    'me', resident_me(p_token), 'year', v_year, 'ym', to_char(today_local(), 'YYYY-MM'), 'fee', _apt_fee(a),
    'paid', case when r.verified then _fee_months(a.id, v_year) end,
    'last_receipt', case when r.verified then (select jsonb_build_object('id', i.id, 'receipt_no', i.receipt_no, 'amount', i.amount, 'income_date', i.income_date)
                      from incomes i where i.apartment_id = a.id and not i.voided order by i.income_date desc, i.receipt_no desc limit 1) end,
    'tickets_open', (select count(*) from tickets t where t.apartment_id = a.id and t.status in ('open','in_progress')),
    'tickets_replied', (select count(*) from tickets t where t.apartment_id = a.id and t.status in ('open','in_progress')
                          and (select m.author_type from ticket_messages m where m.ticket_id = t.id order by m.at desc, m.id desc limit 1) = 'admin'),
    'upcoming', coalesce((select jsonb_agg(_booking_json(b) order by b.start_ts) from bookings b
                           where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()), '[]'::jsonb),
    'bylaws_count', (select count(*) from bylaws where published)
  );
end $$;

create or replace function resident_receipts(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; a apartments; v_year int := extract(year from today_local())::int;
begin
  r := _need_resident(p_token);
  select * into a from apartments where id = r.apartment_id;
  if not r.verified then
    return jsonb_build_object('verified', false, 'receipts', '[]'::jsonb);
  end if;
  return jsonb_build_object('verified', true, 'year', v_year, 'fee', _apt_fee(a),
    'paid', _fee_months(a.id, v_year), 'paid_prev', _fee_months(a.id, v_year - 1),
    'receipts', coalesce((select jsonb_agg(_income_json(i) order by i.income_date desc, i.receipt_no desc)
                            from incomes i where i.apartment_id = a.id and not i.voided), '[]'::jsonb));
end $$;

create or replace function resident_bylaws(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _need_resident(p_token);
  return coalesce((select jsonb_agg(jsonb_build_object('id', b.id, 'title', b.title, 'body', b.body, 'category', b.category,
                                                       'updated_at', b.updated_at) order by b.sort_order, b.created_at)
                     from bylaws b where b.published), '[]'::jsonb);
end $$;

create or replace function resident_tickets(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents;
begin
  r := _need_resident(p_token);
  return coalesce((select jsonb_agg(_ticket_json(t, true) - 'phone' - 'email' order by t.updated_at desc)
                     from tickets t where t.apartment_id = r.apartment_id), '[]'::jsonb);
end $$;

create or replace function resident_ticket_create(p_token text, p_category text, p_subject text, p_body text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r residents; a apartments; t tickets; v_sub text := btrim(coalesce(p_subject, '')); v_body text := btrim(coalesce(p_body, ''));
  v_cat text := coalesce(nullif(btrim(coalesce(p_category, '')), ''), 'תקלה'); v_n int;
begin
  r := _need_resident(p_token);
  if r.blocked then raise exception 'החשבון חסום. פנו לוועד הבית.'; end if;
  if char_length(v_sub) not between 3 and 120 then raise exception 'יש להזין נושא לפנייה (3-120 תווים)'; end if;
  if char_length(v_body) not between 5 and 4000 then raise exception 'יש לתאר את הפנייה (לפחות 5 תווים)'; end if;
  if char_length(v_cat) > 40 then raise exception 'קטגוריה לא תקינה'; end if;
  select count(*) into v_n from tickets where resident_id = r.id and created_at > now() - interval '1 day';
  if v_n >= 10 then raise exception 'נפתחו יותר מדי פניות היום. נסו שוב מחר.'; end if;
  select * into a from apartments where id = r.apartment_id;
  insert into tickets(resident_id, apartment_id, apt_number, full_name, category, subject)
  values (r.id, a.id, a.number, r.full_name, v_cat, v_sub) returning * into t;
  insert into ticket_messages(ticket_id, author_type, author, body) values (t.id, 'resident', r.full_name, v_body);
  perform _log('resident', 'דירה ' || a.number || ' – ' || r.full_name, 'ticket.create', 'ticket', t.id::text, jsonb_build_object('ticket_no', t.ticket_no));
  perform _queue_mail('ticket_new', null, null, jsonb_build_object('ticket_no', t.ticket_no, 'subject', v_sub, 'category', v_cat,
            'body', v_body, 'apt_number', a.number, 'full_name', r.full_name, 'phone', r.phone));
  return _ticket_json(t, true) - 'phone' - 'email';
end $$;

create or replace function resident_ticket_reply(p_token text, p_id uuid, p_body text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r residents; t tickets; v_body text := btrim(coalesce(p_body, ''));
begin
  r := _need_resident(p_token);
  select * into t from tickets where id = p_id and apartment_id = r.apartment_id for update;
  if not found then raise exception 'הפנייה לא נמצאה'; end if;
  if char_length(v_body) not between 1 and 4000 then raise exception 'יש להזין תגובה'; end if;
  insert into ticket_messages(ticket_id, author_type, author, body) values (p_id, 'resident', r.full_name, v_body);
  update tickets set updated_at = now(), status = case when status in ('resolved','closed') then 'open' else status end, resolved_at = null
   where id = p_id returning * into t;
  perform _queue_mail('ticket_new', null, null, jsonb_build_object('ticket_no', t.ticket_no, 'subject', t.subject, 'category', t.category,
            'body', v_body, 'apt_number', t.apt_number, 'full_name', r.full_name, 'phone', r.phone, 'is_reply', true));
  return _ticket_json(t, true) - 'phone' - 'email';
end $$;

-- ---------------------------------------------------------------- גיבוי ושחזור כולל הטבלאות החדשות
create or replace function admin_export_backup()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t text; v jsonb := '{}'::jsonb; d jsonb;
begin
  perform _require_admin(true);
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log',
                           'polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates',
                           'suppliers','expenses','incomes','bylaws','tickets','ticket_messages'] loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb) from %I x', t) into d;
    v := v || jsonb_build_object(t, d);
  end loop;
  return jsonb_build_object('format', 'nemal12-backup', 'version', 3, 'exported_at', now(), 'tables', v);
end $$;

create or replace function admin_restore_backup(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; t text; v_tables jsonb; v_counts jsonb := '{}'::jsonb; v_n int;
begin
  a := _require_admin(true);
  if p->>'format' is distinct from 'nemal12-backup' or p ? 'tables' is not true then
    raise exception 'הקובץ אינו קובץ גיבוי תקין של המערכת';
  end if;
  v_tables := p->'tables';
  perform set_config('n12.restore', '1', true);
  delete from sessions; delete from login_attempts;
  delete from ticket_messages; delete from tickets; delete from incomes; delete from expenses; delete from suppliers; delete from bylaws;
  delete from poll_exec_updates; delete from poll_ballot_choices; delete from poll_ballots; delete from poll_participation;
  delete from poll_eligible; delete from poll_options; delete from polls;
  delete from bookings; delete from blocks; delete from recurring_blocks;
  delete from residents; delete from apartments; delete from rules_versions;
  delete from app_settings; delete from facilities; delete from activity_log;
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log',
                           'polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates',
                           'suppliers','expenses','incomes','bylaws','tickets','ticket_messages'] loop
    if v_tables ? t then
      execute format('insert into %I select * from jsonb_populate_recordset(null::%I, $1)', t, t) using v_tables->t;
      get diagnostics v_n = row_count;
      v_counts := v_counts || jsonb_build_object(t, v_n);
    end if;
  end loop;
  perform setval('booking_seq', coalesce((select max(substring(booking_no from '[0-9]+$')::bigint) from bookings), 0) + 1, false);
  perform setval('poll_seq', coalesce((select max(poll_no) from polls), 0) + 1, false);
  perform setval('receipt_seq', coalesce((select max(receipt_no) from incomes), 0) + 1, false);
  perform setval('ticket_seq', coalesce((select max(ticket_no) from tickets), 0) + 1, false);
  perform setval(pg_get_serial_sequence('activity_log', 'id'), coalesce((select max(id) from activity_log), 0) + 1, false);
  perform setval(pg_get_serial_sequence('poll_exec_updates', 'id'), coalesce((select max(id) from poll_exec_updates), 0) + 1, false);
  perform setval(pg_get_serial_sequence('ticket_messages', 'id'), coalesce((select max(id) from ticket_messages), 0) + 1, false);
  insert into app_settings(key, value) values ('building_name','נמל 12'),('announcement',''),('contact_info',''),('voting_enabled','0'),
    ('fee_monthly_default','0'),('opening_balance','0'),('receipt_auto_email','0') on conflict do nothing;
  perform set_config('n12.restore', '0', true);
  perform _log('admin', a.name, 'backup.restore', 'system', null, v_counts);
  return v_counts;
end $$;

-- ---------------------------------------------------------------- הרשאות הרצה (גם לפונקציות החדשות)
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking',
                          'vote_overview','vote_pending_count','vote_get','vote_cast',
                          'resident_signup','resident_login_email','resident_change_password','resident_update_profile',
                          'resident_forgot_password','resident_reset_password','resident_home','resident_receipts','resident_bylaws',
                          'resident_tickets','resident_ticket_create','resident_ticket_reply'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;

-- =============================================================================
--  007 – אלפון דיירים באזור האישי
--  כל דייר מאומת רואה את רשימת הדיירים לפי דירה ועורך את הפרטים של עצמו.
--  דייר שהאימייל שלו שייך למנהל פעיל (ועד הבית) יכול לערוך, להוסיף ולמחוק את כולם.
--  טלפון מוצג לשאר הדיירים רק אם הדייר בחר לשתף אותו (share_phone).
--  הקובץ אידמפוטנטי.
-- =============================================================================

alter table residents add column if not exists share_phone boolean not null default false;

create or replace function _directory_editor(r residents)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce(r.verified, false) and r.email is not null and exists (
    select 1 from admins ad join auth.users u on u.id = ad.user_id
     where ad.active and lower(u.email) = lower(r.email));
$$;

create or replace function resident_directory(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; v_ed boolean;
begin
  r := _need_resident(p_token);
  if not r.verified then
    return jsonb_build_object('verified', false, 'apartments', '[]'::jsonb);
  end if;
  v_ed := _directory_editor(r);
  return jsonb_build_object('verified', true, 'can_edit_all', v_ed, 'me', r.id,
    'apartments', coalesce((
      select jsonb_agg(jsonb_build_object('id', a.id, 'number', a.number, 'floor', a.floor, 'occupancy', a.occupancy,
        'residents', coalesce((
          select jsonb_agg(jsonb_build_object('id', x.id, 'full_name', x.full_name, 'role', x.role, 'mine', x.id = r.id,
                   'phone', case when v_ed or x.id = r.id or x.share_phone then x.phone end,
                   'email', case when v_ed or x.id = r.id then x.email end,
                   'share_phone', x.share_phone, 'has_account', x.password_hash is not null)
                 order by (x.role = 'owner') desc, x.created_at)
            from residents x where x.apartment_id = a.id and not x.blocked), '[]'::jsonb))
        order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 10, '0') else a.number end))
        from apartments a where a.active and not a.is_demo), '[]'::jsonb));
end $$;

create or replace function resident_directory_save(p_token text, p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; t residents; v_ed boolean; ap apartments;
  v_name text := _jt(p, 'full_name', 80);
  v_phone text := nullif(_norm_phone(coalesce(p->>'phone', '')), '');
  v_email text := lower(_jt(p, 'email', 120));
  v_role text := coalesce(_jt(p, 'role', 10), 'owner');
  v_share boolean := coalesce((p->>'share_phone')::boolean, false);
begin
  r := _need_resident(p_token);
  if not r.verified then raise exception 'האלפון זמין לאחר שוועד הבית יאשר את החשבון'; end if;
  v_ed := _directory_editor(r);
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם מלא'; end if;
  if v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$' then raise exception 'מספר הטלפון אינו תקין'; end if;
  if v_role not in ('owner','tenant','family') then raise exception 'סוג דייר לא תקין'; end if;

  if p_id is null then
    if not v_ed then raise exception 'רק ועד הבית יכול להוסיף דיירים'; end if;
    select * into ap from apartments where id = nullif(p->>'apartment_id', '')::uuid;
    if not found then
      if coalesce(_jt(p, 'apartment', 10), '') !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then raise exception 'מספר הדירה אינו תקין'; end if;
      select * into ap from apartments where lower(number) = lower(_jt(p, 'apartment', 10));
      if not found then insert into apartments(number) values (_jt(p, 'apartment', 10)) returning * into ap; end if;
    end if;
    if v_email is not null then
      if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
      if exists (select 1 from residents x where lower(x.email) = v_email) then raise exception 'כתובת האימייל כבר משויכת לדייר אחר'; end if;
    end if;
    insert into residents(apartment_id, full_name, phone, email, role, share_phone, code_hash)
    values (ap.id, v_name, v_phone, v_email, v_role, v_share, _hash_code(_gen_code())) returning * into t;
    perform _log('resident', r.full_name, 'directory.create', 'resident', t.id::text, jsonb_build_object('apartment', ap.number, 'name', v_name));
    return jsonb_build_object('ok', true, 'id', t.id);
  end if;

  select * into t from residents where id = p_id;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  if t.id <> r.id and not v_ed then raise exception 'אפשר לערוך רק את הפרטים שלך'; end if;

  if t.id = r.id then
    -- דייר שעורך את עצמו: האימייל משמש לכניסה ולכן משתנה רק בעמוד הפרופיל
    update residents set full_name = v_name, phone = coalesce(v_phone, phone), share_phone = v_share,
           role = case when v_ed then v_role else role end where id = t.id;
  else
    if v_email is not null then
      if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
      if exists (select 1 from residents x where lower(x.email) = v_email and x.id <> t.id) then raise exception 'כתובת האימייל כבר משויכת לדייר אחר'; end if;
    end if;
    if t.password_hash is not null and v_email is distinct from lower(t.email) then
      raise exception 'לדייר יש חשבון באתר, ולכן את האימייל שלו אפשר לשנות רק בניהול';
    end if;
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role, share_phone = v_share where id = t.id;
  end if;
  perform _log('resident', r.full_name, 'directory.update', 'resident', t.id::text, jsonb_build_object('name', v_name));
  return jsonb_build_object('ok', true, 'id', t.id);
end $$;

create or replace function resident_directory_delete(p_token text, p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r residents; t residents;
begin
  r := _need_resident(p_token);
  if not _directory_editor(r) then raise exception 'רק ועד הבית יכול למחוק דיירים'; end if;
  select * into t from residents where id = p_id;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  if t.id = r.id then raise exception 'אי אפשר למחוק את עצמך'; end if;
  if t.password_hash is not null then raise exception 'לדייר יש חשבון באתר. אפשר למחוק אותו רק בניהול.'; end if;
  delete from residents where id = t.id;
  perform _log('resident', r.full_name, 'directory.delete', 'resident', t.id::text, jsonb_build_object('name', t.full_name));
  return jsonb_build_object('ok', true);
end $$;

-- אכלוס "לא נבחר" (unset) – ברירת המחדל לדירה חדשה
alter table apartments drop constraint if exists apt_occupancy;
alter table apartments add constraint apt_occupancy check (occupancy in ('owner','rented','vacant','unset'));
alter table apartments alter column occupancy set default 'unset';

create or replace function admin_save_apartment(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; ap apartments; v_num text := _jt(p, 'number', 10); v_occ text := coalesce(_jt(p, 'occupancy', 10), 'unset');
  v_fee numeric;
begin
  a := _require_admin();
  if v_num is null then raise exception 'מספר דירה לא תקין'; end if;
  if v_occ not in ('owner','rented','vacant','unset') then raise exception 'סטטוס אכלוס לא תקין'; end if;
  if _jt(p, 'monthly_fee', 12) is not null then
    if _jt(p, 'monthly_fee', 12) !~ '^[0-9]{1,7}(\.[0-9]{1,2})?$' then raise exception 'דמי ועד לא תקינים'; end if;
    v_fee := _jt(p, 'monthly_fee', 12)::numeric;
  end if;
  begin
    if p_id is null then
      insert into apartments (number, notes, active, floor, occupancy, monthly_fee)
      values (v_num, _jt(p, 'notes', 200), coalesce((p->>'active')::boolean, true), _jt(p, 'floor', 10), v_occ, v_fee)
      returning * into ap;
      perform _log('admin', a.name, 'apartment.create', 'apartment', ap.id::text, jsonb_build_object('number', v_num));
    else
      update apartments set number = v_num, notes = _jt(p, 'notes', 200), active = coalesce((p->>'active')::boolean, true),
             floor = _jt(p, 'floor', 10), occupancy = v_occ, monthly_fee = v_fee
       where id = p_id returning * into ap;
      if not found then raise exception 'הדירה לא נמצאה'; end if;
      perform _log('admin', a.name, 'apartment.update', 'apartment', ap.id::text, jsonb_build_object('number', v_num, 'active', ap.active));
    end if;
  exception when unique_violation then
    raise exception 'דירה עם מספר זה כבר קיימת';
  end;
  return to_jsonb(ap);
end $$;

-- ועד הבית (מהאלפון): קביעת אכלוס הדירה
create or replace function resident_directory_set_occupancy(p_token text, p_apartment_id uuid, p_occupancy text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r residents; ap apartments;
begin
  r := _need_resident(p_token);
  if not _directory_editor(r) then raise exception 'רק ועד הבית יכול לעדכן את סוג האכלוס'; end if;
  if p_occupancy not in ('owner','rented','vacant','unset') then raise exception 'סטטוס אכלוס לא תקין'; end if;
  update apartments set occupancy = p_occupancy where id = p_apartment_id returning * into ap;
  if not found then raise exception 'הדירה לא נמצאה'; end if;
  perform _log('resident', r.full_name, 'directory.occupancy', 'apartment', ap.id::text, jsonb_build_object('number', ap.number, 'occupancy', p_occupancy));
  return jsonb_build_object('ok', true);
end $$;

-- -----------------------------------------------------------------------------
--  הרשאות (אותו בלוק כמו בסוף 006, עם פונקציות האלפון)
-- -----------------------------------------------------------------------------
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking',
                          'vote_overview','vote_pending_count','vote_get','vote_cast',
                          'resident_signup','resident_login_email','resident_change_password','resident_update_profile',
                          'resident_forgot_password','resident_reset_password','resident_home','resident_receipts','resident_bylaws',
                          'resident_tickets','resident_ticket_create','resident_ticket_reply',
                          'resident_directory','resident_directory_save','resident_directory_delete','resident_directory_set_occupancy'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;

-- =============================================================================
--  008 – מספר חניה לדירה (טקסט חופשי, למשל "12" או "12, 13" או "B-4")
--  ניתן לעדכון בניהול (עריכת דירה / הוספת דייר) ובאלפון על ידי ועד הבית.
--  הקובץ אידמפוטנטי.
-- =============================================================================

alter table apartments add column if not exists parking text;

create or replace function admin_list_apartments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'number', a.number, 'notes', a.notes, 'active', a.active, 'is_demo', a.is_demo,
      'floor', a.floor, 'parking', a.parking, 'occupancy', a.occupancy, 'monthly_fee', a.monthly_fee, 'fee', _apt_fee(a),
      'bookings_total', (select count(*) from bookings b where b.apartment_id = a.id),
      'bookings_future', (select count(*) from bookings b where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()),
      'residents', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email,
                                  'role', r.role, 'notes', r.notes, 'has_account', r.password_hash is not null, 'registered_at', r.registered_at,
                                  'blocked', r.blocked, 'blocked_reason', r.blocked_reason, 'last_login_at', r.last_login_at, 'is_demo', r.is_demo,
                                  'verified', r.verified, 'verified_at', r.verified_at, 'verified_by', r.verified_by)
                                  order by case r.role when 'owner' then 0 when 'tenant' then 1 else 2 end, r.created_at)
                               from residents r where r.apartment_id = a.id), '[]'::jsonb))
      order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
    from apartments a), '[]'::jsonb);
end $$;

create or replace function admin_save_apartment(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; ap apartments; v_num text := _jt(p, 'number', 10); v_occ text := coalesce(_jt(p, 'occupancy', 10), 'unset');
  v_fee numeric;
begin
  a := _require_admin();
  if v_num is null then raise exception 'מספר דירה לא תקין'; end if;
  if v_occ not in ('owner','rented','vacant','unset') then raise exception 'סטטוס אכלוס לא תקין'; end if;
  if _jt(p, 'monthly_fee', 12) is not null then
    if _jt(p, 'monthly_fee', 12) !~ '^[0-9]{1,7}(\.[0-9]{1,2})?$' then raise exception 'דמי ועד לא תקינים'; end if;
    v_fee := _jt(p, 'monthly_fee', 12)::numeric;
  end if;
  begin
    if p_id is null then
      insert into apartments (number, notes, active, floor, occupancy, monthly_fee, parking)
      values (v_num, _jt(p, 'notes', 200), coalesce((p->>'active')::boolean, true), _jt(p, 'floor', 10), v_occ, v_fee, _jt(p, 'parking', 40))
      returning * into ap;
      perform _log('admin', a.name, 'apartment.create', 'apartment', ap.id::text, jsonb_build_object('number', v_num));
    else
      update apartments set number = v_num, notes = _jt(p, 'notes', 200), active = coalesce((p->>'active')::boolean, true),
             floor = _jt(p, 'floor', 10), occupancy = v_occ, monthly_fee = v_fee, parking = _jt(p, 'parking', 40)
       where id = p_id returning * into ap;
      if not found then raise exception 'הדירה לא נמצאה'; end if;
      perform _log('admin', a.name, 'apartment.update', 'apartment', ap.id::text, jsonb_build_object('number', v_num, 'active', ap.active));
    end if;
  exception when unique_violation then
    raise exception 'דירה עם מספר זה כבר קיימת';
  end;
  return to_jsonb(ap);
end $$;

-- ניהול: עדכון מספר החניה בלבד (מחלון הוספת/עריכת דייר)
create or replace function admin_set_apartment_parking(p_id uuid, p_parking text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; ap apartments;
begin
  a := _require_admin();
  update apartments set parking = nullif(left(btrim(coalesce(p_parking, '')), 40), '') where id = p_id returning * into ap;
  if not found then raise exception 'הדירה לא נמצאה'; end if;
  perform _log('admin', a.name, 'apartment.parking', 'apartment', ap.id::text, jsonb_build_object('number', ap.number, 'parking', ap.parking));
  return jsonb_build_object('ok', true, 'parking', ap.parking);
end $$;

create or replace function resident_directory(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; v_ed boolean;
begin
  r := _need_resident(p_token);
  if not r.verified then
    return jsonb_build_object('verified', false, 'apartments', '[]'::jsonb);
  end if;
  v_ed := _directory_editor(r);
  return jsonb_build_object('verified', true, 'can_edit_all', v_ed, 'me', r.id,
    'apartments', coalesce((
      select jsonb_agg(jsonb_build_object('id', a.id, 'number', a.number, 'floor', a.floor, 'parking', a.parking, 'occupancy', a.occupancy,
        'residents', coalesce((
          select jsonb_agg(jsonb_build_object('id', x.id, 'full_name', x.full_name, 'role', x.role, 'mine', x.id = r.id,
                   'phone', case when v_ed or x.id = r.id or x.share_phone then x.phone end,
                   'email', case when v_ed or x.id = r.id then x.email end,
                   'share_phone', x.share_phone, 'has_account', x.password_hash is not null)
                 order by (x.role = 'owner') desc, x.created_at)
            from residents x where x.apartment_id = a.id and not x.blocked), '[]'::jsonb))
        order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 10, '0') else a.number end))
        from apartments a where a.active and not a.is_demo), '[]'::jsonb));
end $$;

create or replace function resident_directory_save(p_token text, p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; t residents; v_ed boolean; ap apartments;
  v_name text := _jt(p, 'full_name', 80);
  v_phone text := nullif(_norm_phone(coalesce(p->>'phone', '')), '');
  v_email text := lower(_jt(p, 'email', 120));
  v_role text := coalesce(_jt(p, 'role', 10), 'owner');
  v_share boolean := coalesce((p->>'share_phone')::boolean, false);
begin
  r := _need_resident(p_token);
  if not r.verified then raise exception 'רשימת הדיירים זמינה לאחר שוועד הבית יאשר את החשבון'; end if;
  v_ed := _directory_editor(r);
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם מלא'; end if;
  if v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$' then raise exception 'מספר הטלפון אינו תקין'; end if;
  if v_role not in ('owner','tenant','family') then raise exception 'סוג דייר לא תקין'; end if;

  if p_id is null then
    if not v_ed then raise exception 'רק ועד הבית יכול להוסיף דיירים'; end if;
    select * into ap from apartments where id = nullif(p->>'apartment_id', '')::uuid;
    if not found then
      if coalesce(_jt(p, 'apartment', 10), '') !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then raise exception 'מספר הדירה אינו תקין'; end if;
      select * into ap from apartments where lower(number) = lower(_jt(p, 'apartment', 10));
      if not found then insert into apartments(number) values (_jt(p, 'apartment', 10)) returning * into ap; end if;
    end if;
    if v_email is not null then
      if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
      if exists (select 1 from residents x where lower(x.email) = v_email) then raise exception 'כתובת האימייל כבר משויכת לדייר אחר'; end if;
    end if;
    if p ? 'parking' then update apartments set parking = _jt(p, 'parking', 40) where id = ap.id; end if;
    insert into residents(apartment_id, full_name, phone, email, role, share_phone, code_hash)
    values (ap.id, v_name, v_phone, v_email, v_role, v_share, _hash_code(_gen_code())) returning * into t;
    perform _log('resident', r.full_name, 'directory.create', 'resident', t.id::text, jsonb_build_object('apartment', ap.number, 'name', v_name));
    return jsonb_build_object('ok', true, 'id', t.id);
  end if;

  select * into t from residents where id = p_id;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  if t.id <> r.id and not v_ed then raise exception 'אפשר לערוך רק את הפרטים שלך'; end if;

  if t.id = r.id then
    -- דייר שעורך את עצמו: האימייל משמש לכניסה ולכן משתנה רק בעמוד הפרופיל
    update residents set full_name = v_name, phone = coalesce(v_phone, phone), share_phone = v_share,
           role = case when v_ed then v_role else role end where id = t.id;
  else
    if v_email is not null then
      if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
      if exists (select 1 from residents x where lower(x.email) = v_email and x.id <> t.id) then raise exception 'כתובת האימייל כבר משויכת לדייר אחר'; end if;
    end if;
    if t.password_hash is not null and v_email is distinct from lower(t.email) then
      raise exception 'לדייר יש חשבון באתר, ולכן את האימייל שלו אפשר לשנות רק בניהול';
    end if;
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role, share_phone = v_share where id = t.id;
  end if;
  perform _log('resident', r.full_name, 'directory.update', 'resident', t.id::text, jsonb_build_object('name', v_name));
  return jsonb_build_object('ok', true, 'id', t.id);
end $$;

create or replace function resident_directory_set_parking(p_token text, p_apartment_id uuid, p_parking text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare r residents; ap apartments;
begin
  r := _need_resident(p_token);
  if not _directory_editor(r) then raise exception 'רק ועד הבית יכול לעדכן מספר חניה'; end if;
  update apartments set parking = nullif(left(btrim(coalesce(p_parking, '')), 40), '') where id = p_apartment_id returning * into ap;
  if not found then raise exception 'הדירה לא נמצאה'; end if;
  perform _log('resident', r.full_name, 'directory.parking', 'apartment', ap.id::text, jsonb_build_object('number', ap.number, 'parking', ap.parking));
  return jsonb_build_object('ok', true, 'parking', ap.parking);
end $$;

-- הדייר הוא חבר ועד (האימייל שלו של מנהל פעיל) – להצגת קישור לניהול באזור האישי
create or replace function resident_me(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; a apartments;
begin
  r := _need_resident(p_token);
  select * into a from apartments where id = r.apartment_id;
  return jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email, 'role', r.role,
                            'apartment', a.number, 'floor', a.floor, 'parking', a.parking, 'blocked', r.blocked, 'verified', r.verified,
                            'has_password', r.password_hash is not null, 'is_committee', _directory_editor(r));
end $$;

-- הרשמה: דייר שכבר רשום בדירה לפי שם (גם בלי טלפון/אימייל) מקבל את החשבון, ורשומות כפולות נמחקות
create or replace function _norm_name(p text)
returns text language sql immutable set search_path = public as $$
  select btrim(regexp_replace(regexp_replace(lower(coalesce(p, '')), '[-–־''"`׳״.,()]', ' ', 'g'), '\s+', ' ', 'g'));
$$;

create or replace function resident_signup(p_apartment text, p_name text, p_email text, p_phone text, p_password text,
                                           p_role text default 'owner', p_building_code text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_mode text := _setting('registration_mode', 'open');
  v_apt_txt text := btrim(coalesce(p_apartment, ''));
  v_name text := btrim(coalesce(p_name, ''));
  v_email text := lower(btrim(coalesce(p_email, '')));
  v_phone text := _norm_phone(p_phone);
  v_role text := coalesce(nullif(btrim(coalesce(p_role, '')), ''), 'owner');
  v_key text; v_n int; v_apt apartments; r residents; v_dup uuid;
begin
  if v_mode = 'off' then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'ההרשמה העצמית אינה פתוחה. פנו לוועד הבית.');
  end if;
  if v_apt_txt !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הדירה אינו תקין');
  end if;
  if char_length(v_name) not between 2 and 60 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין שם מלא (2-60 תווים)');
  end if;
  if not _valid_email(v_email) then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'כתובת האימייל אינה תקינה');
  end if;
  if v_phone !~ '^\+?[0-9]{9,14}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הטלפון אינו תקין');
  end if;
  if v_role not in ('owner','tenant','family') then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש לבחור בעל דירה / שוכר');
  end if;
  if _weak_password(p_password) then
    return jsonb_build_object('ok', false, 'error', 'weak_password', 'message', 'הסיסמה חייבת להכיל לפחות 8 תווים ולא להיות פשוטה מדי');
  end if;

  delete from login_attempts where at < now() - interval '1 day';
  select count(*) into v_n from login_attempts where key = 'reg:*' and at > now() - interval '1 hour';
  if v_n >= 40 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי הרשמות. נסו שוב מאוחר יותר.');
  end if;
  v_key := 'reg:' || lower(v_apt_txt);
  select count(*) into v_n from login_attempts where key = v_key and at > now() - interval '1 hour';
  if v_n >= 8 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי ניסיונות עבור דירה זו. נסו שוב בעוד שעה או פנו לוועד.');
  end if;
  if v_mode = 'code' then
    select count(*) into v_n from login_attempts where key = 'regcode:*' and not ok and at > now() - interval '15 minutes';
    if v_n >= 10 then
      return jsonb_build_object('ok', false, 'error', 'locked', 'message', 'יותר מדי ניסיונות עם קוד בניין שגוי. נסו שוב בעוד 15 דקות.');
    end if;
    if _setting('building_code') = '' or btrim(coalesce(p_building_code, '')) <> _setting('building_code') then
      insert into login_attempts(key, ok) values ('regcode:*', false);
      return jsonb_build_object('ok', false, 'error', 'bad_building_code', 'message', 'קוד הבניין שגוי');
    end if;
  end if;
  insert into login_attempts(key, ok) values ('reg:*', true), (v_key, true);

  if exists (select 1 from residents x where lower(x.email) = v_email and x.password_hash is not null) then
    return jsonb_build_object('ok', false, 'error', 'email_taken',
      'message', 'כתובת האימייל כבר רשומה במערכת. התחברו עם הסיסמה, או השתמשו ב"שכחתי סיסמה".');
  end if;

  select * into v_apt from apartments where lower(number) = lower(v_apt_txt);
  if found and not v_apt.active then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'הדירה אינה פעילה. פנו לוועד הבית.');
  end if;
  if not found then insert into apartments(number) values (v_apt_txt) returning * into v_apt; end if;

  -- דייר שכבר קיים ברשימה (לפי אימייל או טלפון) ועדיין אין לו חשבון – משייכים אליו את החשבון
  select * into r from residents x
   where x.apartment_id = v_apt.id and x.password_hash is null
     and (lower(x.email) = v_email or _norm_phone(x.phone) = v_phone or _norm_name(x.full_name) = _norm_name(v_name))
   order by (lower(x.email) = v_email) desc nulls last, (_norm_phone(x.phone) = v_phone) desc nulls last, x.created_at limit 1;
  if found and r.blocked then
    return jsonb_build_object('ok', false, 'error', 'blocked', 'message', 'החשבון נחסם. פנו לוועד הבית.');
  end if;
  if exists (select 1 from residents x where lower(x.email) = v_email and x.id is distinct from r.id) then
    return jsonb_build_object('ok', false, 'error', 'email_taken', 'message', 'כתובת האימייל כבר משויכת לדייר אחר. פנו לוועד הבית.');
  end if;

  if r.id is null then
    select count(*) into v_n from residents where apartment_id = v_apt.id;
    if v_n >= 8 then
      return jsonb_build_object('ok', false, 'error', 'full', 'message', 'כבר נרשמו מספר רב של דיירים לדירה זו. פנו לוועד הבית.');
    end if;
    insert into residents(apartment_id, full_name, phone, email, role, code_hash, password_hash, registered_at)
    values (v_apt.id, v_name, v_phone, v_email, v_role, _hash_code(_gen_code()), crypt(p_password, gen_salt('bf', 10)), now())
    returning * into r;
  else
    -- שיוך חשבון מבטל את האימות הקודם (הוועד מאשר מחדש) – הגנה מפני השתלטות על רשומת דייר
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role,
           code_hash = _hash_code(_gen_code()), code_changed_at = now(),
           password_hash = crypt(p_password, gen_salt('bf', 10)), registered_at = now()
     where id = r.id returning * into r;
    delete from sessions where resident_id = r.id;
  end if;

  -- רשומות כפולות של אותו דייר באותה דירה (אותו שם, בלי חשבון) – מעבירים את ההיסטוריה ומוחקים
  for v_dup in select x.id from residents x
                where x.apartment_id = v_apt.id and x.id <> r.id and x.password_hash is null
                  and _norm_name(x.full_name) = _norm_name(v_name)
  loop
    update bookings set resident_id = r.id where resident_id = v_dup;
    update poll_participation set resident_id = r.id where resident_id = v_dup;
    update incomes set resident_id = r.id where resident_id = v_dup;
    update tickets set resident_id = r.id where resident_id = v_dup;
    delete from residents where id = v_dup;
  end loop;

  perform _log('resident', 'דירה ' || v_apt.number || ' – ' || v_name, 'resident.signup', 'resident', r.id::text,
               jsonb_build_object('apartment', v_apt.number, 'role', v_role, 'mode', v_mode));
  return jsonb_build_object('ok', true, 'token', _resident_session(r));
end $$;

-- -----------------------------------------------------------------------------
--  הרשאות
-- -----------------------------------------------------------------------------
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking',
                          'vote_overview','vote_pending_count','vote_get','vote_cast',
                          'resident_signup','resident_login_email','resident_change_password','resident_update_profile',
                          'resident_forgot_password','resident_reset_password','resident_home','resident_receipts','resident_bylaws',
                          'resident_tickets','resident_ticket_create','resident_ticket_reply',
                          'resident_directory','resident_directory_save','resident_directory_delete','resident_directory_set_occupancy','resident_directory_set_parking'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;

-- =============================================================================
--  009 – אימייל לא חובה בהרשמה. דייר בלי אימייל מתחבר עם הטלפון והסיסמה.
--  טלפון של חשבון באתר ייחודי (כדי שהכניסה בטלפון תהיה חד-משמעית).
--  הקובץ אידמפוטנטי.
-- =============================================================================

create or replace function resident_signup(p_apartment text, p_name text, p_email text, p_phone text, p_password text,
                                           p_role text default 'owner', p_building_code text default null)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  v_mode text := _setting('registration_mode', 'open');
  v_apt_txt text := btrim(coalesce(p_apartment, ''));
  v_name text := btrim(coalesce(p_name, ''));
  v_email text := nullif(lower(btrim(coalesce(p_email, ''))), '');
  v_phone text := _norm_phone(p_phone);
  v_role text := coalesce(nullif(btrim(coalesce(p_role, '')), ''), 'owner');
  v_key text; v_n int; v_apt apartments; r residents; v_dup uuid;
begin
  if v_mode = 'off' then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'ההרשמה העצמית אינה פתוחה. פנו לוועד הבית.');
  end if;
  if v_apt_txt !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הדירה אינו תקין');
  end if;
  if char_length(v_name) not between 2 and 60 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין שם מלא (2-60 תווים)');
  end if;
  if v_email is not null and not _valid_email(v_email) then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'כתובת האימייל אינה תקינה');
  end if;
  if v_phone !~ '^\+?[0-9]{9,14}$' then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'מספר הטלפון אינו תקין');
  end if;
  if v_role not in ('owner','tenant','family') then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש לבחור בעל דירה / שוכר');
  end if;
  if _weak_password(p_password) then
    return jsonb_build_object('ok', false, 'error', 'weak_password', 'message', 'הסיסמה חייבת להכיל לפחות 8 תווים ולא להיות פשוטה מדי');
  end if;

  delete from login_attempts where at < now() - interval '1 day';
  select count(*) into v_n from login_attempts where key = 'reg:*' and at > now() - interval '1 hour';
  if v_n >= 40 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי הרשמות. נסו שוב מאוחר יותר.');
  end if;
  v_key := 'reg:' || lower(v_apt_txt);
  select count(*) into v_n from login_attempts where key = v_key and at > now() - interval '1 hour';
  if v_n >= 8 then
    return jsonb_build_object('ok', false, 'error', 'rate', 'message', 'בוצעו יותר מדי ניסיונות עבור דירה זו. נסו שוב בעוד שעה או פנו לוועד.');
  end if;
  if v_mode = 'code' then
    select count(*) into v_n from login_attempts where key = 'regcode:*' and not ok and at > now() - interval '15 minutes';
    if v_n >= 10 then
      return jsonb_build_object('ok', false, 'error', 'locked', 'message', 'יותר מדי ניסיונות עם קוד בניין שגוי. נסו שוב בעוד 15 דקות.');
    end if;
    if _setting('building_code') = '' or btrim(coalesce(p_building_code, '')) <> _setting('building_code') then
      insert into login_attempts(key, ok) values ('regcode:*', false);
      return jsonb_build_object('ok', false, 'error', 'bad_building_code', 'message', 'קוד הבניין שגוי');
    end if;
  end if;
  insert into login_attempts(key, ok) values ('reg:*', true), (v_key, true);

  if exists (select 1 from residents x where _norm_phone(x.phone) = v_phone and x.password_hash is not null) then
    return jsonb_build_object('ok', false, 'error', 'phone_taken',
      'message', 'מספר הטלפון כבר רשום לחשבון באתר. התחברו עם הטלפון והסיסמה, או פנו לוועד הבית.');
  end if;
  if exists (select 1 from residents x where lower(x.email) = v_email and x.password_hash is not null) then
    return jsonb_build_object('ok', false, 'error', 'email_taken',
      'message', 'כתובת האימייל כבר רשומה במערכת. התחברו עם הסיסמה, או השתמשו ב"שכחתי סיסמה".');
  end if;

  select * into v_apt from apartments where lower(number) = lower(v_apt_txt);
  if found and not v_apt.active then
    return jsonb_build_object('ok', false, 'error', 'closed', 'message', 'הדירה אינה פעילה. פנו לוועד הבית.');
  end if;
  if not found then insert into apartments(number) values (v_apt_txt) returning * into v_apt; end if;

  -- דייר שכבר קיים ברשימה (לפי אימייל או טלפון) ועדיין אין לו חשבון – משייכים אליו את החשבון
  select * into r from residents x
   where x.apartment_id = v_apt.id and x.password_hash is null
     and (lower(x.email) = v_email or _norm_phone(x.phone) = v_phone or _norm_name(x.full_name) = _norm_name(v_name))
   order by (lower(x.email) = v_email) desc nulls last, (_norm_phone(x.phone) = v_phone) desc nulls last, x.created_at limit 1;
  if found and r.blocked then
    return jsonb_build_object('ok', false, 'error', 'blocked', 'message', 'החשבון נחסם. פנו לוועד הבית.');
  end if;
  if exists (select 1 from residents x where lower(x.email) = v_email and x.id is distinct from r.id) then
    return jsonb_build_object('ok', false, 'error', 'email_taken', 'message', 'כתובת האימייל כבר משויכת לדייר אחר. פנו לוועד הבית.');
  end if;

  if r.id is null then
    select count(*) into v_n from residents where apartment_id = v_apt.id;
    if v_n >= 8 then
      return jsonb_build_object('ok', false, 'error', 'full', 'message', 'כבר נרשמו מספר רב של דיירים לדירה זו. פנו לוועד הבית.');
    end if;
    insert into residents(apartment_id, full_name, phone, email, role, code_hash, password_hash, registered_at)
    values (v_apt.id, v_name, v_phone, v_email, v_role, _hash_code(_gen_code()), crypt(p_password, gen_salt('bf', 10)), now())
    returning * into r;
  else
    -- שיוך חשבון מבטל את האימות הקודם (הוועד מאשר מחדש) – הגנה מפני השתלטות על רשומת דייר
    update residents set full_name = v_name, phone = v_phone, email = coalesce(v_email, email), role = v_role,
           code_hash = _hash_code(_gen_code()), code_changed_at = now(),
           password_hash = crypt(p_password, gen_salt('bf', 10)), registered_at = now()
     where id = r.id returning * into r;
    delete from sessions where resident_id = r.id;
  end if;

  -- רשומות כפולות של אותו דייר באותה דירה (אותו שם, בלי חשבון) – מעבירים את ההיסטוריה ומוחקים
  for v_dup in select x.id from residents x
                where x.apartment_id = v_apt.id and x.id <> r.id and x.password_hash is null
                  and _norm_name(x.full_name) = _norm_name(v_name)
  loop
    update bookings set resident_id = r.id where resident_id = v_dup;
    update poll_participation set resident_id = r.id where resident_id = v_dup;
    update incomes set resident_id = r.id where resident_id = v_dup;
    update tickets set resident_id = r.id where resident_id = v_dup;
    delete from residents where id = v_dup;
  end loop;

  perform _log('resident', 'דירה ' || v_apt.number || ' – ' || v_name, 'resident.signup', 'resident', r.id::text,
               jsonb_build_object('apartment', v_apt.number, 'role', v_role, 'mode', v_mode));
  return jsonb_build_object('ok', true, 'token', _resident_session(r));
end $$;

create or replace function resident_login_email(p_email text, p_password text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare v_email text := lower(btrim(coalesce(p_email, ''))); v_phone text; v_key text; v_fails int; v_first timestamptz; r residents;
begin
  if v_email = '' or coalesce(p_password, '') = '' or char_length(v_email) > 120 or char_length(p_password) > 72 then
    return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין אימייל או טלפון, וסיסמה');
  end if;
  -- כניסה באימייל, או בטלפון (לדיירים שנרשמו בלי אימייל)
  if position('@' in v_email) = 0 then
    v_phone := _norm_phone(v_email);
    if v_phone !~ '^\+?[0-9]{9,14}$' then
      return jsonb_build_object('ok', false, 'error', 'invalid', 'message', 'יש להזין אימייל או מספר טלפון תקין');
    end if;
    v_key := 'ph:' || v_phone;
  else
    v_key := 'em:' || v_email;
  end if;
  delete from login_attempts where at < now() - interval '1 day';
  select count(*), min(at) into v_fails, v_first from login_attempts where key = v_key and not ok and at > now() - interval '15 minutes';
  if v_fails >= 5 then
    return jsonb_build_object('ok', false, 'error', 'locked',
      'message', 'בוצעו יותר מדי ניסיונות כושלים. נסו שוב בעוד ' ||
                 greatest(1, ceil(extract(epoch from (v_first + interval '15 minutes' - now())) / 60))::int || ' דקות.');
  end if;
  select x.* into r from residents x join apartments a on a.id = x.apartment_id
   where (case when v_phone is null then lower(x.email) = v_email else _norm_phone(x.phone) = v_phone end)
     and x.password_hash is not null and a.active
     and x.password_hash = crypt(p_password, x.password_hash)
   limit 1;
  if r.id is null then
    insert into login_attempts(key, ok) values (v_key, false);
    return jsonb_build_object('ok', false, 'error', 'bad_credentials', 'message', case when v_phone is null then 'האימייל או הסיסמה שגויים' else 'הטלפון או הסיסמה שגויים' end);
  end if;
  delete from login_attempts where key = v_key;
  return jsonb_build_object('ok', true, 'token', _resident_session(r));
end $$;

create or replace function resident_update_profile(p_token text, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; v_name text := _jt(p, 'full_name', 60); v_phone text := _norm_phone(p->>'phone');
  v_email text := nullif(lower(coalesce(_jt(p, 'email', 120), '')), '');
begin
  r := _need_resident(p_token);
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם מלא'; end if;
  if v_phone !~ '^\+?[0-9]{9,14}$' then raise exception 'מספר הטלפון אינו תקין'; end if;
  if v_email is not null and not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
  if exists (select 1 from residents x where _norm_phone(x.phone) = v_phone and x.password_hash is not null and x.id <> r.id) then
    raise exception 'מספר הטלפון כבר רשום לחשבון של דייר אחר';
  end if;
  if exists (select 1 from residents x where lower(x.email) = v_email and x.id <> r.id) then raise exception 'כתובת האימייל כבר רשומה לדייר אחר'; end if;
  update residents set full_name = v_name, phone = v_phone, email = v_email where id = r.id;
  return resident_me(p_token);
end $$;

create or replace function admin_set_resident_password(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; r residents; v_pw text;
begin
  a := _require_admin();
  select * into r from residents where id = p_id;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  if r.email is null and coalesce(_norm_phone(r.phone), '') !~ '^\+?[0-9]{9,14}$' then
    raise exception 'יש להזין קודם אימייל או טלפון לדייר (הכניסה היא באחד מהם עם סיסמה)';
  end if;
  if r.email is null and exists (select 1 from residents x where _norm_phone(x.phone) = _norm_phone(r.phone) and x.password_hash is not null and x.id <> r.id) then
    raise exception 'מספר הטלפון של הדייר כבר משמש לכניסה של דייר אחר. הזינו לו אימייל.';
  end if;
  v_pw := 'N12-' || upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 8));
  update residents set password_hash = crypt(v_pw, gen_salt('bf', 10)), registered_at = coalesce(registered_at, now()),
         reset_hash = null, reset_expires = null where id = p_id;
  delete from sessions where resident_id = p_id;
  delete from login_attempts where key in ('em:' || lower(coalesce(r.email, '')), 'ph:' || coalesce(_norm_phone(r.phone), ''));
  perform _log('admin', a.name, 'resident.set_password', 'resident', p_id::text, jsonb_build_object('name', r.full_name));
  return jsonb_build_object('password', v_pw, 'email', r.email, 'login', coalesce(r.email, r.phone));
end $$;

-- -----------------------------------------------------------------------------
--  הרשאות
-- -----------------------------------------------------------------------------
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking',
                          'vote_overview','vote_pending_count','vote_get','vote_cast',
                          'resident_signup','resident_login_email','resident_change_password','resident_update_profile',
                          'resident_forgot_password','resident_reset_password','resident_home','resident_receipts','resident_bylaws',
                          'resident_tickets','resident_ticket_create','resident_ticket_reply',
                          'resident_directory','resident_directory_save','resident_directory_delete','resident_directory_set_occupancy','resident_directory_set_parking'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;
-- =============================================================================
--  010 – רשימת הדיירים באזור האישי: שם, קומה, מספר חניה, בעלים/שוכר ותמונה.
--  טלפון ואימייל של אחרים, ואכלוס הדירה – רק במסך הניהול. כל דייר עורך את
--  עצמו ואת מי שגר איתו בדירה; ועד הבית עורך את כולם. חניה ותמונה לכל דייר.
--  הקובץ אידמפוטנטי.
-- =============================================================================

alter table residents add column if not exists parking text;
alter table residents add column if not exists photo text;
do $c$ begin
  if not exists (select 1 from pg_constraint where conname = 'residents_photo_chk') then
    alter table residents add constraint residents_photo_chk check (photo is null or (char_length(photo) <= 150000 and photo ~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$'));
  end if;
end $c$;

-- קומות לפי מבנה הבניין: קומה 1 – דירות 1–2, קומות 2–19 – ארבע דירות בכל קומה (75 בקומה 19), קומה 20 – דירות 76–79, קומה 21 – דירות 80–81
update apartments set floor = case when number::int <= 2 then '1' when number::int <= 75 then least((number::int - 3) / 4 + 2, 19)::text
                                   when number::int <= 79 then '20' else '21' end
 where floor is null and number ~ '^[0-9]{1,3}$' and number::int between 1 and 81;

create or replace function _photo_ok(v text) returns text language plpgsql immutable as $$
begin
  v := nullif(btrim(coalesce(v, '')), '');
  if v is not null and (char_length(v) > 150000 or v !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/=]+$') then
    raise exception 'התמונה אינה תקינה או גדולה מדי';
  end if;
  return v;
end $$;

create or replace function resident_directory(p_token text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare r residents; v_ed boolean;
begin
  r := _need_resident(p_token);
  if not r.verified then
    return jsonb_build_object('verified', false, 'apartments', '[]'::jsonb);
  end if;
  v_ed := _directory_editor(r);
  return jsonb_build_object('verified', true, 'can_edit_all', v_ed, 'me', r.id,
    'apartments', coalesce((
      select jsonb_agg(jsonb_build_object('id', a.id, 'number', a.number, 'floor', a.floor,
        'occupancy', case when v_ed then a.occupancy end,
        'residents', coalesce((
          select jsonb_agg(jsonb_build_object('id', x.id, 'full_name', x.full_name, 'role', x.role, 'parking', x.parking, 'photo', x.photo,
                   'mine', x.id = r.id, 'can_edit', v_ed or x.apartment_id = r.apartment_id,
                   'phone', case when x.id = r.id then x.phone end,
                   'email', case when x.id = r.id then x.email end,
                   'has_account', x.password_hash is not null)
                 order by (x.role = 'owner') desc, x.created_at)
            from residents x where x.apartment_id = a.id and not x.blocked), '[]'::jsonb))
        order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 10, '0') else a.number end))
        from apartments a where a.active and not a.is_demo), '[]'::jsonb));
end $$;

create or replace function resident_directory_save(p_token text, p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; t residents; v_ed boolean; ap apartments;
  v_name text := _jt(p, 'full_name', 80);
  v_phone text := nullif(_norm_phone(coalesce(p->>'phone', '')), '');
  v_email text := lower(_jt(p, 'email', 120));
  v_role text := coalesce(_jt(p, 'role', 10), 'owner');
  v_parking text := _jt(p, 'parking', 40);
  v_photo text;
begin
  r := _need_resident(p_token);
  if not r.verified then raise exception 'רשימת הדיירים זמינה לאחר שוועד הבית יאשר את החשבון'; end if;
  v_ed := _directory_editor(r);
  v_photo := _photo_ok(p->>'photo');
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם מלא'; end if;
  if v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$' then raise exception 'מספר הטלפון אינו תקין'; end if;
  if v_role not in ('owner','tenant','family') then raise exception 'סוג דייר לא תקין'; end if;

  if p_id is null then
    if not v_ed then raise exception 'רק ועד הבית יכול להוסיף דיירים'; end if;
    select * into ap from apartments where id = nullif(p->>'apartment_id', '')::uuid;
    if not found then
      if coalesce(_jt(p, 'apartment', 10), '') !~ '^[0-9A-Za-zא-ת][0-9A-Za-zא-ת/-]{0,9}$' then raise exception 'מספר הדירה אינו תקין'; end if;
      select * into ap from apartments where lower(number) = lower(_jt(p, 'apartment', 10));
      if not found then insert into apartments(number) values (_jt(p, 'apartment', 10)) returning * into ap; end if;
    end if;
    if v_email is not null then
      if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
      if exists (select 1 from residents x where lower(x.email) = v_email) then raise exception 'כתובת האימייל כבר משויכת לדייר אחר'; end if;
    end if;
    insert into residents(apartment_id, full_name, phone, email, role, parking, photo, code_hash)
    values (ap.id, v_name, v_phone, v_email, v_role, v_parking, v_photo, _hash_code(_gen_code())) returning * into t;
    perform _log('resident', r.full_name, 'directory.create', 'resident', t.id::text, jsonb_build_object('apartment', ap.number, 'name', v_name));
    return jsonb_build_object('ok', true, 'id', t.id);
  end if;

  select * into t from residents where id = p_id;
  if not found then raise exception 'הדייר לא נמצא'; end if;
  if t.id <> r.id and t.apartment_id is distinct from r.apartment_id and not v_ed then
    raise exception 'אפשר לערוך רק את הפרטים שלך ושל מי שגר איתך בדירה';
  end if;
  -- שדות שלא נשלחו נשארים כמו שהם
  if not (p ? 'parking') then v_parking := t.parking; end if;
  if not (p ? 'photo') then v_photo := t.photo; end if;

  if t.id = r.id then
    -- דייר שעורך את עצמו: האימייל משמש לכניסה ולכן משתנה רק בעמוד הפרופיל
    update residents set full_name = v_name, phone = coalesce(v_phone, phone), parking = v_parking, photo = v_photo,
           role = case when v_ed then v_role else role end where id = t.id;
  elsif not v_ed then
    -- מי שגר איתי בדירה: שם, חניה ותמונה בלבד
    update residents set full_name = v_name, parking = v_parking, photo = v_photo where id = t.id;
  else
    if not (p ? 'email') then v_email := lower(t.email); end if;
    if not (p ? 'phone') then v_phone := t.phone; end if;
    if v_email is not null then
      if not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
      if exists (select 1 from residents x where lower(x.email) = v_email and x.id <> t.id) then raise exception 'כתובת האימייל כבר משויכת לדייר אחר'; end if;
    end if;
    if t.password_hash is not null and v_email is distinct from lower(t.email) then
      raise exception 'לדייר יש חשבון באתר, ולכן את האימייל שלו אפשר לשנות רק בניהול';
    end if;
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role, parking = v_parking, photo = v_photo where id = t.id;
  end if;
  perform _log('resident', r.full_name, 'directory.update', 'resident', t.id::text, jsonb_build_object('name', v_name));
  return jsonb_build_object('ok', true, 'id', t.id);
end $$;

create or replace function admin_list_apartments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'number', a.number, 'notes', a.notes, 'active', a.active, 'is_demo', a.is_demo,
      'floor', a.floor, 'parking', a.parking, 'occupancy', a.occupancy, 'monthly_fee', a.monthly_fee, 'fee', _apt_fee(a),
      'bookings_total', (select count(*) from bookings b where b.apartment_id = a.id),
      'bookings_future', (select count(*) from bookings b where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()),
      'residents', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email,
                                  'role', r.role, 'notes', r.notes, 'parking', r.parking, 'photo', r.photo, 'has_account', r.password_hash is not null, 'registered_at', r.registered_at,
                                  'blocked', r.blocked, 'blocked_reason', r.blocked_reason, 'last_login_at', r.last_login_at, 'is_demo', r.is_demo,
                                  'verified', r.verified, 'verified_at', r.verified_at, 'verified_by', r.verified_by)
                                  order by case r.role when 'owner' then 0 when 'tenant' then 1 else 2 end, r.created_at)
                               from residents r where r.apartment_id = a.id), '[]'::jsonb))
      order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
    from apartments a), '[]'::jsonb);
end $$;

create or replace function admin_save_resident(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; r residents; v_code text; v_name text := _jt(p, 'full_name', 80);
  v_phone text := nullif(_norm_phone(p->>'phone'), ''); v_email text := lower(_jt(p, 'email', 120));
  v_role text := coalesce(_jt(p, 'role', 10), 'owner'); v_apt uuid := nullif(p->>'apartment_id', '')::uuid;
begin
  a := _require_admin();
  if char_length(coalesce(v_name, '')) < 2 then raise exception 'יש להזין שם דייר'; end if;
  if (v_phone is null and _jt(p, 'phone', 30) is not null) or (v_phone is not null and v_phone !~ '^\+?[0-9]{9,14}$') then
    raise exception 'מספר הטלפון אינו תקין';
  end if;
  if v_email is not null and not _valid_email(v_email) then raise exception 'כתובת האימייל אינה תקינה'; end if;
  if v_role not in ('owner','tenant','family') then raise exception 'סוג דייר לא תקין'; end if;
  if v_email is not null and exists (select 1 from residents x where lower(x.email) = v_email and x.id is distinct from p_id) then
    raise exception 'כתובת האימייל כבר משויכת לדייר אחר';
  end if;
  if p_id is null then
    if not exists (select 1 from apartments where id = v_apt) then raise exception 'יש לבחור דירה'; end if;
    v_code := _gen_code();
    insert into residents (apartment_id, full_name, phone, email, role, notes, parking, code_hash)
    values (v_apt, v_name, v_phone, v_email, v_role, _jt(p, 'notes', 300), _jt(p, 'parking', 40), _hash_code(v_code))
    returning * into r;
    perform _log('admin', a.name, 'resident.create', 'resident', r.id::text, jsonb_build_object('name', v_name, 'role', v_role));
  else
    update residents set full_name = v_name, phone = v_phone, email = v_email, role = v_role, notes = _jt(p, 'notes', 300),
           parking = case when p ? 'parking' then _jt(p, 'parking', 40) else parking end,
           apartment_id = coalesce(v_apt, apartment_id)
     where id = p_id returning * into r;
    if not found then raise exception 'הדייר לא נמצא'; end if;
    perform _log('admin', a.name, 'resident.update', 'resident', r.id::text, jsonb_build_object('name', v_name, 'role', v_role));
  end if;
  return jsonb_build_object('id', r.id);
end $$;

do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f'
       and (p.proname in ('get_public_config','get_rules','get_calendar','resident_login','resident_logout','resident_me',
                          'resident_my_bookings','resident_register','resident_create_booking','resident_update_booking','resident_cancel_booking',
                          'vote_overview','vote_pending_count','vote_get','vote_cast',
                          'resident_signup','resident_login_email','resident_change_password','resident_update_profile',
                          'resident_forgot_password','resident_reset_password','resident_home','resident_receipts','resident_bylaws',
                          'resident_tickets','resident_ticket_create','resident_ticket_reply',
                          'resident_directory','resident_directory_save','resident_directory_delete','resident_directory_set_occupancy','resident_directory_set_parking'))
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;

  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.prokind = 'f' and (p.proname like 'admin\_%' or p.proname = 'is_admin')
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;
