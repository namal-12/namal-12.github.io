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
