-- =============================================================================
--  יצירת המנהל הראשי (פעם אחת בלבד)
--
--  לפני ההרצה:
--   1. ב-Supabase: Authentication ← Users ← Add user ← Create new user
--      הזינו אימייל וסיסמה חזקה, וסמנו  "Auto Confirm User".
--   2. החליפו למטה את האימייל ואת השם, והריצו ב-SQL Editor.
-- =============================================================================
insert into admins (user_id, name, role)
select id, 'ועד הבית', 'owner'
from auth.users
where lower(email) = lower('PUT-YOUR-EMAIL@example.com');

-- אימות: אמורה להיות שורה אחת
select a.name, a.role, u.email from admins a join auth.users u on u.id = a.user_id;
