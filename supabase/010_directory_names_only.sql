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
