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
