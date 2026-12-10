-- 004: בקשה בהתראה קצרה – אפשרות (כבויה כברירת מחדל) להזמין פחות מ-min_advance_hours מראש, תמיד באישור ידני של הוועד
alter table facilities add column if not exists allow_short_notice boolean not null default false;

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
