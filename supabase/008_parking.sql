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
