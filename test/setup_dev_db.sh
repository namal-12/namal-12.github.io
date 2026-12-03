#!/bin/bash
# יוצר מסד בדיקות n12ui עם נתוני דוגמה ומנהל ראשי (admin@nemal12.test / test1234) – לבדיקות מקומיות בלבד
set -e
cd "$(dirname "$0")/.."
runuser -u postgres -- psql -q -c "drop database if exists n12ui" -c "create database n12ui" 2>/dev/null
for f in test/stub_supabase.sql supabase/schema.sql supabase/seed_demo.sql; do runuser -u postgres -- psql -q -v ON_ERROR_STOP=1 -d n12ui -f $f >/dev/null; done
runuser -u postgres -- psql -q -d n12ui -c "insert into auth.users(id,email) values ('aaaaaaaa-0000-0000-0000-000000000001','admin@nemal12.test'); insert into admins(user_id,name,role) values ('aaaaaaaa-0000-0000-0000-000000000001','מנהל בדיקה','owner');"
runuser -u postgres -- psql -q -d n12ui -c "update facilities set booking_mode='both'"
echo "db ready"
