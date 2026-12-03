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
  max_advance_days          int not null default 90,
  min_advance_hours         int not null default 24,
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
  E'הנני מתחייב להציב בתוך המועדון שולחן מעבר לדלת הראשית של המועדון כדי למנוע יציאה אל הלובי וכן להציב שני שולחנות לאורך הווטרינה כדי למנוע יציאה לגינה דרכה.',
  E'הנני מתחייב להגיש רק כיבוד שהובא למועדון והוכן מראש ידוע לי כי חל איסור על בישול או צליה מכל סוג שהוא בתחומי החדר או מחוצה לו למעט מיחם לשתייה חמה.',
  E'ידוע לי כי המועדון הוא אזור ללא עישון. המעשנים ייעשו זאת מחוץ למועדון.',
  E'ידוע לי כי אין לתלות על קירות המועדון מאומה כולל לא בדבק דו צדדי או מסמרים (לצורך תליית קישוטים ישנם ווים בפינות חדר הדיירים ורק באמצעותם מותר לתלות בסיום יש לאסוף את הקישוטים ולקחת אתכם) וכן אסור להפעיל פירוטכניקה משום סוג בחדר או בסביבתו.',
  E'הנני מתחייב להחזיר בסיום האירוע אך לא יאוחר מהבוקר שלמחרת את המפתח ולסייר במקום עם חבר הועד למסירת החדר לידיו מחדש.',
  E'עם סיום האירוע ולאחר צאת האורחים הנני מתחייב לוודא סגירת חלונות, דלתות, ברזים, תאורה ומזגן ולפנות את האשפה מחוץ לחדר דיירים.',
  E'הנני מצהיר כי בדקתי היטב את החדר ואת הציוד עוד לפני שקיבלתי את המפתח ומצאתי אותו ראוי לשימוש ולקיום האירוע שלי למעט ליקויים כמפורט בסעיפים 15,16 להלן ומתחייב להחזיר את החדר בדיוק כפי שקיבלתי אותו בבוקר שלמחרת האירוע.',
  E'יש לנקות ולשטוף את החדר דיירים והשירותים בסיום השימוש כולל המטבחון!',
  E'ידוע לי והנני מתחייב לשמור על רמת רעש סבירה ומקובלת ולסיים את האירוע עד השעה 23:00 ביום חול או במוצ"ש, או עד שעה לפני כניסת שבת.',
  E'עלות הזמנת חדר הדיירים ליום: 50 ₪ באמצע שבוע, ו-150 ₪ בסוף שבוע (שישי החל מכניסת שבת ועד שבת / ערב חג).',
  E'ידוע לי כי ביטוח הבניין אינו מכסה ביטוח התקהלות ואני מתחייב לדאוג לכך באופן עצמאי.',
  E'ניקיון המקום:\n• שלמות המבנה.\n• זכוכיות ויטרינות\n• דלתות כולל מנגנוני נעילה\n• קירות ותקרה ללא כתמי צבע\n• רצפות שלמות שטופות כולל מרפסות צמודות\n• לוח חשמל, שקעים ומנורות\n• אסלה, מכסה פח ומברשת לניקיון האסלה.\n• כיור וברז לנטילת ידיים\n• שיש כיור וברז במטבח\n• 52 כסאות פלסטיק כתר\n• 5 שולחנות מתקפלים פלסטיק\n• שלט להפעלת המזגן\n• מקרר\n• קומקום'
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
    if v_start < now() + make_interval(hours => f.min_advance_hours) then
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
  v_name text; v_phone text; v_type text; v_notes text; v_status text; v_full boolean;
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

  v_status := case when f.require_approval then 'pending' else 'approved' end;
  v_full := f.booking_mode in ('full_day','both') and p_start = f.open_min and p_end = f.close_min;

  begin
    insert into bookings (facility_id, apartment_id, resident_id, apt_number, full_name, phone,
        event_date, start_min, end_min, start_ts, end_ts, block_range, full_day,
        event_type, guests, notes, status, rules_version, rules_accepted_at,
        payment_status, payment_amount, deposit_amount, deposit_status, created_by,
        decided_at, decided_by)
    values (f.id, a.id, r.id, a.number, v_name, v_phone,
        p_date, p_start, p_end, local_ts(p_date, p_start), local_ts(p_date, p_end),
        tstzrange(local_ts(p_date, p_start), local_ts(p_date, p_end) + make_interval(mins => f.buffer_min), '[)'),
        v_full, v_type, p_guests, v_notes, v_status, p_rules_version, now(),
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
               jsonb_build_object('booking_no', b.booking_no, 'date', p_date, 'start', _fmt_min(p_start), 'end', _fmt_min(p_end), 'status', v_status));
  return jsonb_build_object('ok', true, 'booking', _booking_json(b));
end $$;

create or replace function resident_update_booking(
  p_token text, p_id uuid, p_date date, p_start int, p_end int,
  p_event_type text, p_guests int, p_notes text, p_full_name text, p_phone text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  r residents; f facilities; b bookings; v_fid uuid;
  v_name text; v_phone text; v_type text; v_notes text; v_status text; v_changed boolean; v_full boolean;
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
  v_status := case when v_changed and f.require_approval then 'pending' else b.status end;
  v_full := f.booking_mode in ('full_day','both') and p_start = f.open_min and p_end = f.close_min;

  begin
    update bookings set
        event_date = p_date, start_min = p_start, end_min = p_end,
        start_ts = local_ts(p_date, p_start), end_ts = local_ts(p_date, p_end),
        block_range = tstzrange(local_ts(p_date, p_start), local_ts(p_date, p_end) + make_interval(mins => f.buffer_min), '[)'),
        full_day = v_full, event_type = v_type, guests = p_guests, notes = v_notes,
        full_name = v_name, phone = v_phone, status = v_status,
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
  perform _validate_fields(v_name, v_phone, v_type, v_notes);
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
