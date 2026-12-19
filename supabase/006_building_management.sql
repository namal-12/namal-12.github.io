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
