-- =============================================================================
--  הסרת נתוני הדוגמה (דירות 901–906, הדיירים וההזמנות שלהן)
--  בטוח להרצה: נוגע רק ברשומות שסומנו is_demo.
--  (אפשר גם דרך הממשק: ניהול ← גיבוי ← "הסר נתוני דוגמה")
-- =============================================================================
delete from bookings   where is_demo;
delete from residents  where is_demo;
delete from apartments a where a.is_demo and not exists (select 1 from bookings b where b.apartment_id = a.id);
delete from blocks     where created_by = 'דוגמה';
update app_settings set value = '' where key = 'announcement' and value like '%נתוני דוגמה%';
