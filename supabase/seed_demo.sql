-- =============================================================================
--  נתוני דוגמה לבדיקת המערכת  (להרצה אחרי schema.sql, ב-SQL Editor של Supabase)
--
--  דירות 901–906, כל הדיירים עם הקוד האישי  123456
--  ההזמנות מחושבות יחסית להיום, כך שתמיד יופיעו בחודש הנוכחי/הבא בלוח.
--
--  להסרה מלאה:  supabase/remove_demo.sql  (או כפתור "הסר נתוני דוגמה" בלשונית "גיבוי" בממשק הניהול)
-- =============================================================================
do $$
declare
  f facilities; v_apt uuid; v_res uuid; i int;
  v_names text[] := array['דנה כהן','יוסי לוי','מיכל אברהם','אורי פרידמן','רונית שחר','אילן גולן'];
  v_ids uuid[] := '{}'; v_rids uuid[] := '{}';
  v_today date := today_local();

begin
  select * into f from facilities order by sort_order, created_at limit 1;

  for i in 1..6 loop
    insert into apartments (number, is_demo) values ((900 + i)::text, true)
      on conflict (number) do update set is_demo = apartments.is_demo
      returning id into v_apt;
    insert into residents (apartment_id, full_name, phone, code_hash, is_demo)
      values (v_apt, v_names[i], '05000000' || lpad(i::text, 2, '0'), extensions.crypt('123456', extensions.gen_salt('bf', 8)), true)
      returning id into v_res;
    v_ids := v_ids || v_apt; v_rids := v_rids || v_res;
  end loop;

  -- עוזר פנימי להכנסת הזמנה
  create temporary table if not exists _demo_b (i int, off int, s int, e int, typ text, g int, st text) on commit drop;
  insert into _demo_b values
    (1,  5, 600,  840, 'יום הולדת',        20, 'approved'),
    (2,  9, 1080, 1260,'ערב משפחתי',       25, 'approved'),
    (3, 13, 600,  780, 'מפגש שכנים',       12, 'pending'),
    (4, 16, 480, 1380, 'אירוע יום שלם',    35, 'approved'),
    (5, 21, 960, 1140, 'חגיגת סיום לימודים',18,'pending'),
    (6, 27, 600,  780, 'יום הולדת',        14, 'approved'),
    (1, -9, 600,  780, 'בר מצווה',         30, 'approved'),
    (2,-20, 1080, 1200,'מסיבת פרידה',      10, 'cancelled'),
    (3,-33, 660,  840, 'יום הולדת',        16, 'approved');

  insert into bookings (facility_id, apartment_id, resident_id, apt_number, full_name, phone, event_date,
                        start_min, end_min, start_ts, end_ts, block_range, full_day, event_type, guests, status,
                        rules_version, rules_accepted_at, decided_at, decided_by, cancelled_at, cancelled_by, is_demo, created_at)
  select f.id, v_ids[b.i], v_rids[b.i], (900 + b.i)::text, v_names[b.i], '05000000' || lpad(b.i::text, 2, '0'),
         v_today + b.off, b.s, b.e,
         local_ts(v_today + b.off, b.s), local_ts(v_today + b.off, b.e),
         tstzrange(local_ts(v_today + b.off, b.s), local_ts(v_today + b.off, b.e) + make_interval(mins => f.buffer_min), '[)'),
         (b.s = f.open_min and b.e = f.close_min), b.typ, b.g, b.st,
         (select max(version) from rules_versions), now() - interval '40 days',
         case when b.st in ('approved') then now() - interval '39 days' end, case when b.st = 'approved' then 'דוגמה' end,
         case when b.st = 'cancelled' then now() - interval '25 days' end, case when b.st = 'cancelled' then 'resident' end,
         true, now() - interval '40 days'
    from _demo_b b;

  insert into blocks (facility_id, date_from, date_to, start_min, end_min, start_ts, end_ts, reason, created_by)
  values (f.id, v_today + 35, v_today + 36, null, null, local_ts(v_today + 35, 0), local_ts(v_today + 36, 1440), 'עבודות תחזוקה (דוגמה)', 'דוגמה');

  insert into app_settings (key, value) values ('announcement', 'ברוכים הבאים למערכת הזמנת חדר הדיירים של נמל 12 (נתוני דוגמה)')
    on conflict (key) do update set value = excluded.value where app_settings.value = '';
end $$;
