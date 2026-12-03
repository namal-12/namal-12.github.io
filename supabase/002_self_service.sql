-- =============================================================================
--  002 — הרשמה עצמית של דיירים + חיווי אוטומטי ליומן גוגל (Webhook)
--  בטוח להרצה חוזרת. מופיע גם בסוף schema.sql (להתקנה חדשה),
--  והוא קובץ העדכון להתקנות קיימות: מדביקים ב-SQL Editor ומריצים.
-- =============================================================================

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

-- ---------------------------------------------------------------- הרשאות לפונקציות החדשות
do $$
declare fn record;
begin
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in ('_send_webhook','_queue_booking_notification','resident_register','get_public_config','admin_update_app_settings')
  loop
    execute format('revoke all on function %s from public, anon, authenticated', fn.sig);
  end loop;
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname in ('resident_register','get_public_config')
  loop
    execute format('grant execute on function %s to anon, authenticated', fn.sig);
  end loop;
  for fn in
    select p.oid::regprocedure as sig from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public' and p.proname = 'admin_update_app_settings'
  loop
    execute format('grant execute on function %s to authenticated', fn.sig);
  end loop;
end $$;
