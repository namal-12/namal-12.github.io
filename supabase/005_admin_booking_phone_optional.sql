-- 005: טלפון אינו חובה בהזמנה שנוצרת ע"י הוועד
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
