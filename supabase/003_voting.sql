-- =============================================================================
--  003 — מודול הצבעות דיירים (BETA)
--  בטוח להרצה חוזרת. לא משנה ולא מוחק נתוני הזמנות קיימים.
--  מופיע גם בסוף schema.sql (להתקנה חדשה); להתקנות קיימות: מדביקים ב-SQL Editor ומריצים.
--
--  עקרונות:
--   * כל הגישה דרך פונקציות RPC מאובטחות; הטבלאות סגורות (RLS + ללא הרשאות).
--   * קול אחד לדירה: מפתח ראשי (poll_id, apartment_id) בטבלת ההשתתפות + נעילת ייעוץ + אינדקסים ייחודיים בקלפיות.
--   * בהצבעה חשאית: רישום ההשתתפות (איזו דירה הצביעה) נפרד מתוכן הקלפי, והקלפי אינו נושא דירה/שעה/שם.
--   * תוצאות מחושבות תמיד מהקלפיות שהתקבלו בפועל; לאחר הסגירה אין אפשרות לשנות קלפיות או תוצאה.
-- =============================================================================

-- ---------------------------------------------------------------- גיבוי אוטומטי לפני השינוי (פעם אחת)
-- עותק של כל הטבלאות הקיימות בסכמה backup_pre_voting. אפשר למחוק אותה כשבטוח שהכול תקין: drop schema backup_pre_voting cascade;
do $$
declare t text;
begin
  if not exists (select 1 from information_schema.schemata where schema_name = 'backup_pre_voting') then
    create schema backup_pre_voting;
    foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log','admins'] loop
      execute format('create table backup_pre_voting.%I as table public.%I', t, t);
    end loop;
    revoke all on schema backup_pre_voting from anon, authenticated;
  end if;
end $$;

-- ---------------------------------------------------------------- אימות דיירים (שיוך לדירה מאומת)
alter table residents add column if not exists verified    boolean not null default false;
alter table residents add column if not exists verified_at timestamptz;
alter table residents add column if not exists verified_by text;

insert into app_settings(key, value) values ('voting_enabled', '0') on conflict (key) do nothing;

create sequence if not exists poll_seq;

-- מפתח פנימי ליצירת מזהה קלפי (HMAC). אינו נחשף באף API.
create table if not exists vote_secret (
  id     int primary key default 1 check (id = 1),
  secret text not null
);

-- ---------------------------------------------------------------- טבלאות
create table if not exists polls (
  id                  uuid primary key default gen_random_uuid(),
  poll_no             bigint not null unique default nextval('poll_seq'),
  title               text not null,
  description         text not null default '',
  background          text not null default '',
  category            text not null default 'general',
  poll_type           text not null default 'yes_no',
  status              text not null default 'draft',
  opens_at            timestamptz,
  closes_at           timestamptz,
  original_closes_at  timestamptz,
  extended_count      int  not null default 0,
  total_expense       numeric(12,2),
  cost_per_apt        numeric(12,2),
  secret              boolean not null default false,
  min_participation_pct int not null default 0,
  majority_rule       text not null default 'simple',
  majority_custom_pct numeric(5,2),
  majority_basis      text not null default 'valid',
  allow_abstain       boolean not null default true,
  allow_change        boolean not null default false,
  results_reveal      text not null default 'after_end',
  require_final       boolean not null default false,
  eligible_all        boolean not null default true,
  attachments         jsonb not null default '[]'::jsonb,
  outcome             text,
  decided_at          timestamptz,
  closed_how          text,
  close_reason        text,
  cancel_reason       text,
  created_by          text,
  created_at          timestamptz not null default now(),
  published_at        timestamptz,
  published_by        text,
  exec_status         text not null default 'todo',
  exec_note           text,
  exec_est_date       date,
  exec_docs           jsonb not null default '[]'::jsonb,
  exec_updated_at     timestamptz,
  constraint polls_category check (category in ('general','maintenance','finance','vendor','rules','meeting','other')),
  constraint polls_type check (poll_type in ('yes_no','single','multi','survey','vendor','date')),
  constraint polls_status check (status in ('draft','published','closed','cancelled')),
  constraint polls_rule check (majority_rule in ('simple','all_eligible','two_thirds','three_quarters','unanimous','custom')),
  constraint polls_basis check (majority_basis in ('valid','cast','eligible')),
  constraint polls_reveal check (results_reveal in ('after_end','live')),
  constraint polls_minpct check (min_participation_pct between 0 and 100),
  constraint polls_custom check (majority_rule <> 'custom' or (majority_custom_pct is not null and majority_custom_pct > 0 and majority_custom_pct <= 100)),
  constraint polls_exec check (exec_status in ('todo','in_progress','waiting_vendor','done','superseded')),
  constraint polls_outcome check (outcome is null or outcome in ('approved','rejected','no_majority','no_quorum','tie','survey_done','cancelled')),
  constraint polls_dates check (status = 'draft' or (opens_at is not null and closes_at is not null and closes_at > opens_at))
);
create index if not exists polls_status_idx on polls(status, closes_at);

create table if not exists poll_options (
  id       uuid primary key default gen_random_uuid(),
  poll_id  uuid not null references polls(id) on delete cascade,
  position int  not null,
  label    text not null,
  details  text,
  price    numeric(12,2),
  url      text,
  role     text not null default 'other',
  constraint poll_options_role check (role in ('yes','no','abstain','other')),
  unique (poll_id, position)
);

create table if not exists poll_eligible (
  poll_id      uuid not null references polls(id) on delete cascade,
  apartment_id uuid not null references apartments(id) on delete cascade,
  primary key (poll_id, apartment_id)
);

-- רישום השתתפות: איזו דירה הצביעה (ללא תוכן ההצבעה). מפתח ראשי = קול אחד לדירה.
create table if not exists poll_participation (
  poll_id      uuid not null references polls(id) on delete cascade,
  apartment_id uuid not null references apartments(id) on delete restrict,
  resident_id  uuid references residents(id) on delete set null,
  voted_at     timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  primary key (poll_id, apartment_id)
);

-- קלפיות: בהצבעה חשאית apartment_id ריק, ואין שעה ואין זיהוי.
create table if not exists poll_ballots (
  id           uuid primary key default gen_random_uuid(),
  poll_id      uuid not null references polls(id) on delete cascade,
  ballot_ref   text not null,
  apartment_id uuid references apartments(id) on delete restrict,
  unique (poll_id, ballot_ref)
);
create unique index if not exists poll_ballots_apt_uq on poll_ballots(poll_id, apartment_id) where apartment_id is not null;

create table if not exists poll_ballot_choices (
  ballot_id uuid not null references poll_ballots(id) on delete cascade,
  option_id uuid not null references poll_options(id) on delete cascade,
  primary key (ballot_id, option_id)
);

create table if not exists poll_exec_updates (
  id      bigserial primary key,
  poll_id uuid not null references polls(id) on delete cascade,
  at      timestamptz not null default now(),
  status  text not null,
  note    text,
  by_name text
);
create index if not exists poll_exec_poll_idx on poll_exec_updates(poll_id, at);

do $$ declare t text; begin
  foreach t in array array['vote_secret','polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates'] loop
    execute format('alter table %I enable row level security', t);
    execute format('revoke all on table %I from anon, authenticated', t);
  end loop;
  revoke all on sequence poll_seq from anon, authenticated;
  revoke all on sequence poll_exec_updates_id_seq from anon, authenticated;
end $$;

-- ---------------------------------------------------------------- פונקציות עזר
create or replace function _voting_enabled()
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((select value from app_settings where key = 'voting_enabled'), '0') = '1'
$$;

create or replace function _vote_key()
returns text language plpgsql volatile security definer set search_path = public, extensions as $$
declare s text;
begin
  select secret into s from vote_secret where id = 1;
  if s is null then
    insert into vote_secret(id, secret) values (1, encode(gen_random_bytes(32), 'hex')) on conflict (id) do nothing;
    select secret into s from vote_secret where id = 1;
  end if;
  return s;
end $$;

create or replace function _ballot_ref(p_poll uuid, p_apt uuid, p_stable boolean)
returns text language plpgsql volatile security definer set search_path = public, extensions as $$
begin
  if p_stable then
    return encode(hmac(p_poll::text || ':' || p_apt::text, _vote_key(), 'sha256'), 'hex');
  end if;
  return encode(gen_random_bytes(16), 'hex');   -- אין קישור בין הדירה לקלפי
end $$;

create or replace function _local_ts(p text)
returns timestamptz language plpgsql immutable as $$
begin
  if p is null or btrim(p) = '' then return null; end if;
  if p !~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}' then raise exception 'פורמט תאריך/שעה לא תקין'; end if;
  return (replace(left(btrim(p), 16), ' ', 'T')::timestamp) at time zone 'Asia/Jerusalem';
end $$;

create or replace function _poll_phase(p polls)
returns text language sql stable as $$
  select case
    when p.status = 'draft' then 'draft'
    when p.status = 'cancelled' then 'cancelled'
    when p.status = 'closed' then 'closed'
    when now() < p.opens_at then 'scheduled'
    when now() < p.closes_at then 'active'
    else 'ended' end
$$;

create or replace function _poll_editable(p polls)
returns boolean language sql stable as $$
  select p.status = 'draft' or (p.status = 'published' and p.opens_at > now())
$$;

create or replace function _poll_voting_open(p_poll uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from polls where id = p_poll and status = 'published' and now() >= opens_at and now() < closes_at)
$$;

create or replace function _meets(p_rule text, p_custom numeric, p_cnt bigint, p_basis bigint)
returns boolean language sql immutable as $$
  select p_basis > 0 and case p_rule
    when 'simple'         then p_cnt * 2 > p_basis
    when 'all_eligible'   then p_cnt * 2 > p_basis
    when 'two_thirds'     then p_cnt * 3 >= p_basis * 2
    when 'three_quarters' then p_cnt * 4 >= p_basis * 3
    when 'unanimous'      then p_cnt = p_basis
    when 'custom'         then p_cnt * 100 >= p_basis * coalesce(p_custom, 100)
    else false end
$$;

-- ---------------------------------------------------------------- טריגרים: אכיפה ברמת המסד
create or replace function _polls_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if current_setting('n12.restore', true) = '1' then return coalesce(new, old); end if;
  if tg_op = 'DELETE' then
    if old.status <> 'draft' then raise exception 'לא ניתן למחוק הצבעה שנפתחה – אפשר לבטל אותה (היא נשמרת בארכיון)'; end if;
    return old;
  end if;
  if old.status in ('closed','cancelled') and
     (new.status, new.outcome, new.opens_at, new.closes_at, new.decided_at)
       is distinct from (old.status, old.outcome, old.opens_at, old.closes_at, old.decided_at) then
    raise exception 'לא ניתן לשנות הצבעה שהסתיימה או בוטלה';
  end if;
  if not (old.status = 'draft' or (old.status = 'published' and old.opens_at > now())) then
    if (new.title, new.description, new.background, new.category, new.poll_type, new.opens_at, new.total_expense, new.cost_per_apt,
        new.secret, new.min_participation_pct, new.majority_rule, new.majority_custom_pct, new.majority_basis,
        new.allow_abstain, new.allow_change, new.results_reveal, new.require_final, new.eligible_all, new.attachments, new.poll_no)
       is distinct from
       (old.title, old.description, old.background, old.category, old.poll_type, old.opens_at, old.total_expense, old.cost_per_apt,
        old.secret, old.min_participation_pct, old.majority_rule, old.majority_custom_pct, old.majority_basis,
        old.allow_abstain, old.allow_change, old.results_reveal, old.require_final, old.eligible_all, old.attachments, old.poll_no) then
      raise exception 'לא ניתן לשנות שאלה, אפשרויות, זכאות או כללי רוב לאחר פתיחת ההצבעה. יש לבטל ולפתוח הצבעה חדשה (שכפול).';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists polls_guard on polls;
create trigger polls_guard before update or delete on polls for each row execute function _polls_guard();

create or replace function _poll_children_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_poll uuid; p polls;
begin
  if tg_op = 'DELETE' then v_poll := old.poll_id; else v_poll := new.poll_id; end if;
  if current_setting('n12.restore', true) = '1' then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  select * into p from polls where id = v_poll;
  if found and not _poll_editable(p) then
    raise exception 'לא ניתן לשנות אפשרויות או זכאות לאחר פתיחת ההצבעה';
  end if;
  if tg_op = 'DELETE' then return old; else return new; end if;   -- אם ההצבעה נמחקת (טיוטה) – מחיקה מדורגת
end $$;
drop trigger if exists poll_options_guard on poll_options;
create trigger poll_options_guard before insert or update or delete on poll_options for each row execute function _poll_children_guard();
drop trigger if exists poll_eligible_guard on poll_eligible;
create trigger poll_eligible_guard before insert or update or delete on poll_eligible for each row execute function _poll_children_guard();

create or replace function _poll_vote_guard()
returns trigger language plpgsql security definer set search_path = public as $$
declare v_poll uuid; v_ballot uuid;
begin
  if current_setting('n12.restore', true) = '1' then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if tg_table_name = 'poll_ballot_choices' then
    if tg_op = 'DELETE' then v_ballot := old.ballot_id; else v_ballot := new.ballot_id; end if;
    select poll_id into v_poll from poll_ballots where id = v_ballot;
  else
    if tg_op = 'DELETE' then v_poll := old.poll_id; else v_poll := new.poll_id; end if;
  end if;
  -- מחיקה מדורגת של טיוטה (ההצבעה כבר נמחקה) – מותרת
  if v_poll is null or not exists (select 1 from polls where id = v_poll) then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if not _poll_voting_open(v_poll) then
    raise exception 'ההצבעה סגורה – לא ניתן להוסיף או לשנות קולות';
  end if;
  if tg_op = 'UPDATE' and tg_table_name = 'poll_participation' then
    if new.apartment_id is distinct from old.apartment_id or new.poll_id is distinct from old.poll_id then
      raise exception 'לא ניתן לשנות את הדירה של קול שנקלט';
    end if;
  end if;
  if tg_op = 'DELETE' then return old; else return new; end if;
end $$;
drop trigger if exists poll_participation_guard on poll_participation;
create trigger poll_participation_guard before insert or update or delete on poll_participation for each row execute function _poll_vote_guard();
drop trigger if exists poll_ballots_guard on poll_ballots;
create trigger poll_ballots_guard before insert or update or delete on poll_ballots for each row execute function _poll_vote_guard();
drop trigger if exists poll_choices_guard on poll_ballot_choices;
create trigger poll_choices_guard before insert or update or delete on poll_ballot_choices for each row execute function _poll_vote_guard();

-- מניעת מחיקת דירה שהשתתפה בהצבעה (אפשר להשבית אותה)
create or replace function _apartment_vote_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if current_setting('n12.restore', true) = '1' then return old; end if;
  if exists (select 1 from poll_participation where apartment_id = old.id)
     or exists (select 1 from poll_eligible e join polls p on p.id = e.poll_id where e.apartment_id = old.id and p.status <> 'draft') then
    raise exception 'לא ניתן למחוק דירה שהוגדרה כזכאית או השתתפה בהצבעה. אפשר להשבית אותה במקום.';
  end if;
  return old;
end $$;
drop trigger if exists apartments_vote_guard on apartments;
create trigger apartments_vote_guard before delete on apartments for each row execute function _apartment_vote_guard();

-- אימות דייר: רק מנהל מאמת. דייר שנוצר ע"י מנהל מאומת אוטומטית; הרשמה עצמית – לא.
-- החלפת קוד ע"י הדייר עצמו (שחזור קוד) מבטלת את האימות עד לאישור מחדש. שינוי דירה אינו אפשרי לדייר.
create or replace function _residents_verify_guard()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if current_setting('n12.restore', true) = '1' then return new; end if;
  if tg_op = 'INSERT' then
    if is_admin() then
      new.verified := true; new.verified_at := now(); new.verified_by := _admin_label();
    else
      new.verified := false; new.verified_at := null; new.verified_by := null;
    end if;
    return new;
  end if;
  if not is_admin() then
    new.apartment_id := old.apartment_id;
    new.verified_at := old.verified_at; new.verified_by := old.verified_by;
    if new.code_hash is distinct from old.code_hash then
      new.verified := false; new.verified_at := null; new.verified_by := null;
    else
      new.verified := old.verified;
    end if;
  end if;
  return new;
end $$;
drop trigger if exists residents_verify_guard on residents;
create trigger residents_verify_guard before insert or update on residents for each row execute function _residents_verify_guard();

-- ---------------------------------------------------------------- חישוב תוצאות
create or replace function _poll_tally(p polls)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_elig int; v_voted int; v_counts jsonb;
begin
  select count(*) into v_elig  from poll_eligible where poll_id = p.id;
  select count(*) into v_voted from poll_participation where poll_id = p.id;
  select coalesce(jsonb_object_agg(o.id::text, coalesce(c.n, 0)), '{}'::jsonb) into v_counts
    from poll_options o
    left join (select bc.option_id, count(*) n
                 from poll_ballot_choices bc join poll_ballots b on b.id = bc.ballot_id
                where b.poll_id = p.id group by bc.option_id) c on c.option_id = o.id
   where o.poll_id = p.id;
  return jsonb_build_object('eligible', v_elig, 'voted', v_voted, 'counts', v_counts);
end $$;

-- הערכת תוצאה לפי הכללים שהוגדרו. outcome: approved|rejected|no_majority|no_quorum|tie|survey_done
create or replace function _poll_eval(p polls, t jsonb)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare
  v_elig bigint := (t->>'eligible')::bigint; v_voted bigint := (t->>'voted')::bigint;
  v_quorum boolean; v_basis bigint; v_out text; v_win uuid; v_wlabel text; v_lead bigint := 0; v_top int := 0;
  v_yes bigint := 0; v_no bigint := 0; v_valid bigint := 0; o record; v_cnt bigint; v_rule text;
begin
  v_quorum := v_voted * 100 >= v_elig * p.min_participation_pct;
  if p.poll_type in ('multi','survey') then
    return jsonb_build_object('outcome', 'survey_done', 'quorum_met', v_quorum, 'majority_met', null, 'basis', null, 'lead', null);
  end if;
  for o in select * from poll_options where poll_id = p.id order by position loop
    v_cnt := coalesce((t->'counts'->>o.id::text)::bigint, 0);
    if o.role = 'yes' then v_yes := v_cnt; elsif o.role = 'no' then v_no := v_cnt; end if;
    if o.role <> 'abstain' then
      v_valid := v_valid + v_cnt;
      if v_cnt > v_lead then v_lead := v_cnt; v_win := o.id; v_wlabel := o.label; v_top := 1;
      elsif v_cnt = v_lead then v_top := v_top + 1; end if;
    end if;
  end loop;
  v_basis := case when p.majority_rule = 'all_eligible' then v_elig
                  else case p.majority_basis when 'eligible' then v_elig when 'cast' then v_voted else v_valid end end;
  v_rule := p.majority_rule;
  if p.poll_type = 'yes_no' then v_lead := v_yes; end if;

  if not v_quorum then
    v_out := 'no_quorum';
  elsif p.poll_type = 'yes_no' then
    if v_yes = v_no and v_yes > 0 then v_out := 'tie';
    elsif v_yes > v_no then v_out := case when _meets(v_rule, p.majority_custom_pct, v_yes, v_basis) then 'approved' else 'no_majority' end;
    elsif v_no > v_yes then v_out := 'rejected';
    else v_out := 'no_majority'; end if;
    select id, label into v_win, v_wlabel from poll_options where poll_id = p.id and role = case when v_out = 'rejected' then 'no' else 'yes' end;
    if v_out not in ('approved','rejected') then v_win := null; v_wlabel := null; end if;
  else
    if v_lead = 0 then v_out := 'no_majority';
    elsif v_top > 1 then v_out := 'tie'; v_win := null; v_wlabel := null;
    elsif _meets(v_rule, p.majority_custom_pct, v_lead, v_basis) then v_out := 'approved';
    else v_out := 'no_majority'; v_win := null; v_wlabel := null; end if;
  end if;
  if v_out not in ('approved','rejected') then v_win := null; v_wlabel := null; end if;
  return jsonb_build_object('outcome', v_out, 'quorum_met', v_quorum, 'basis', v_basis, 'lead', v_lead,
                            'majority_met', case when p.poll_type = 'yes_no' then _meets(v_rule, p.majority_custom_pct, v_yes, v_basis)
                                                 else _meets(v_rule, p.majority_custom_pct, v_lead, v_basis) end,
                            'winner_id', v_win, 'winner_label', v_wlabel);
end $$;

create or replace function _poll_rule_text(p polls)
returns text language sql immutable as $$
  select case
    when p.poll_type in ('multi','survey') then 'סקר לא מחייב – אין החלטה ואין דרישת רוב'
    else (case p.majority_rule
            when 'simple' then 'רוב רגיל (יותר מ-50%)'
            when 'all_eligible' then 'רוב מכלל הדירות הזכאיות (יותר מ-50% מכל הדירות הזכאיות)'
            when 'two_thirds' then 'רוב של שני שלישים (לפחות 66.7%)'
            when 'three_quarters' then 'רוב של 75% לפחות'
            when 'unanimous' then 'פה אחד (100%)'
            else 'רוב של ' || trim(trailing '.' from trim(trailing '0' from p.majority_custom_pct::text)) || '% לפחות' end)
         || (case when p.majority_rule = 'all_eligible' then ''
                  else (case p.majority_basis
                          when 'valid' then ', מתוך ההצבעות התקפות (נמנעים אינם נספרים בבסיס החישוב)'
                          when 'cast' then ', מתוך כלל הדירות שהצביעו (נמנעים נספרים בבסיס החישוב)'
                          else ', מתוך כלל הדירות הזכאיות (דירה שלא הצביעה נספרת כבסיס חישוב)' end) end)
  end
$$;

-- סיום הצבעה: חישוב ושמירת תוצאה סופית. נקרא רק מפונקציות פנימיות.
create or replace function _poll_finalize(p_id uuid, p_how text, p_actor text)
returns void language plpgsql volatile security definer set search_path = public as $$
declare p polls; t jsonb; ev jsonb; v_at timestamptz;
begin
  select * into p from polls where id = p_id for update;
  if not found or p.status <> 'published' then return; end if;
  t := _poll_tally(p); ev := _poll_eval(p, t);
  v_at := case when p_how = 'auto' then p.closes_at else now() end;
  update polls set status = 'closed', outcome = ev->>'outcome', decided_at = v_at, closed_how = p_how where id = p.id;
  perform _log(case when p_actor = 'system' then 'system' else 'admin' end, p_actor,
               case p_how when 'auto' then 'poll.auto_close' when 'finalized' then 'poll.finalize' else 'poll.close' end,
               'poll', p.id::text, jsonb_build_object('title', p.title, 'outcome', ev->>'outcome', 'eligible', t->>'eligible', 'voted', t->>'voted'));
end $$;

create or replace function _poll_sync()
returns void language plpgsql volatile security definer set search_path = public as $$
declare x uuid;
begin
  for x in select id from polls where status = 'published' and closes_at <= now() and not require_final order by closes_at for update skip locked loop
    perform _poll_finalize(x, 'auto', 'system');
  end loop;
end $$;

-- ---------------------------------------------------------------- בניית תצוגת הצבעה (לדייר / למנהל)
create or replace function _outcome_label(p_out text)
returns text language sql immutable as $$
  select case p_out
    when 'approved' then 'ההצעה אושרה' when 'rejected' then 'ההצעה נדחתה'
    when 'no_majority' then 'לא הושג הרוב הנדרש' when 'no_quorum' then 'לא הושג אחוז ההשתתפות המינימלי'
    when 'tie' then 'תיקו' when 'survey_done' then 'סקר הסתיים'
    when 'pending_final' then 'ממתין לאימות סופי של הוועד' when 'cancelled' then 'ההצבעה בוטלה' else null end
$$;

create or replace function _poll_view(p polls, p_apt uuid, p_admin boolean, p_full boolean)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  ph text := _poll_phase(p); t jsonb := _poll_tally(p); ev jsonb; v_show boolean; v_out text;
  v_voted bigint := (t->>'voted')::bigint; v_elig bigint := (t->>'eligible')::bigint;
  v_opts jsonb; v_my jsonb := jsonb_build_object('voted', false, 'option_ids', null); v_ids jsonb; v_has boolean;
  v_exec jsonb; v_ref text;
begin
  v_show := p.status <> 'cancelled' and (ph in ('ended','closed') or (ph = 'active' and p.results_reveal = 'live'));
  if p.status <> 'cancelled' and ph in ('ended','closed') then ev := _poll_eval(p, t); end if;
  v_out := case when p.status = 'cancelled' then 'cancelled'
                when p.status = 'closed' then p.outcome
                when ph = 'ended' then 'pending_final' end;

  if p_full or v_show then
    select coalesce(jsonb_agg(
             jsonb_build_object('id', o.id, 'label', o.label, 'details', o.details, 'price', o.price, 'url', o.url, 'role', o.role)
             || case when v_show then jsonb_build_object(
                  'count', coalesce((t->'counts'->>o.id::text)::int, 0),
                  'pct', case when v_voted > 0 then round(coalesce((t->'counts'->>o.id::text)::numeric, 0) * 100 / v_voted, 1) else 0 end,
                  'is_winner', ev is not null and (ev->>'winner_id') = o.id::text)
                else '{}'::jsonb end
             order by o.position), '[]'::jsonb)
      into v_opts from poll_options o where o.poll_id = p.id;
  else
    v_opts := '[]'::jsonb;
  end if;

  if p_apt is not null then
    select exists (select 1 from poll_participation where poll_id = p.id and apartment_id = p_apt) into v_has;
    if v_has then
      if not p.secret then
        select jsonb_agg(bc.option_id) into v_ids from poll_ballots b join poll_ballot_choices bc on bc.ballot_id = b.id
         where b.poll_id = p.id and b.apartment_id = p_apt;
      elsif p.allow_change then
        v_ref := _ballot_ref(p.id, p_apt, true);
        select jsonb_agg(bc.option_id) into v_ids from poll_ballots b join poll_ballot_choices bc on bc.ballot_id = b.id
         where b.poll_id = p.id and b.ballot_ref = v_ref;
      end if;
      v_my := jsonb_build_object('voted', true, 'option_ids', v_ids);
    end if;
  end if;

  v_exec := jsonb_build_object('status', p.exec_status, 'note', p.exec_note, 'est_date', p.exec_est_date, 'docs', p.exec_docs, 'updated_at', p.exec_updated_at);
  if p_full then
    v_exec := v_exec || jsonb_build_object('updates', coalesce((select jsonb_agg(jsonb_build_object('at', u.at, 'status', u.status, 'note', u.note) order by u.at desc)
                                                                  from poll_exec_updates u where u.poll_id = p.id), '[]'::jsonb));
  end if;

  return jsonb_build_object(
    'id', p.id, 'no', p.poll_no, 'title', p.title, 'description', p.description, 'category', p.category, 'type', p.poll_type,
    'status', p.status, 'phase', ph, 'server_now', now(),
    'opens_at', p.opens_at, 'closes_at', p.closes_at, 'original_closes_at', p.original_closes_at, 'extended_count', p.extended_count,
    'secret', p.secret, 'allow_change', p.allow_change, 'allow_abstain', p.allow_abstain, 'results_reveal', p.results_reveal,
    'min_pct', p.min_participation_pct, 'majority_rule', p.majority_rule, 'majority_basis', p.majority_basis,
    'majority_custom_pct', p.majority_custom_pct, 'rule_text', _poll_rule_text(p), 'require_final', p.require_final,
    'total_expense', p.total_expense, 'cost_per_apt', p.cost_per_apt,
    'eligible_n', v_elig, 'voted_n', v_voted,
    'participation_pct', case when v_elig > 0 then round(v_voted * 100.0 / v_elig, 1) else 0 end,
    'my', v_my, 'results_visible', v_show,
    'outcome', v_out, 'outcome_label', _outcome_label(v_out),
    'quorum_met', case when ev is not null then (ev->>'quorum_met')::boolean end,
    'majority_met', case when ev is not null then (ev->>'majority_met')::boolean end,
    'basis_n', case when ev is not null then (ev->>'basis')::bigint end,
    'winner_label', case when v_out in ('approved','rejected') then ev->>'winner_label' end,
    'provisional_outcome', case when p_admin and ph = 'ended' then ev->>'outcome' end,
    'decided_at', p.decided_at, 'closed_how', p.closed_how, 'close_reason', p.close_reason, 'cancel_reason', p.cancel_reason,
    'published_at', p.published_at, 'created_at', p.created_at,
    'is_decision', p.poll_type not in ('multi','survey'),
    'exec', v_exec,
    'options', v_opts
  ) || case when p_full then jsonb_build_object('background', p.background, 'attachments', p.attachments)
            else '{}'::jsonb end;
end $$;

-- ---------------------------------------------------------------- API לדיירים
create or replace function vote_overview(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; v jsonb;
begin
  r := _need_resident(p_token);
  if not _voting_enabled() then return jsonb_build_object('enabled', false); end if;
  if not r.verified then return jsonb_build_object('enabled', true, 'verified', false); end if;
  perform _poll_sync();
  with c as (
    select _poll_view(p, r.apartment_id, false, false) as card, _poll_phase(p) as ph,
           exists (select 1 from poll_participation x where x.poll_id = p.id and x.apartment_id = r.apartment_id) as voted,
           p.closes_at as closes, coalesce(p.decided_at, p.closes_at) as decided, p.outcome as outc, p.poll_type as typ
      from polls p
     where p.status <> 'draft' and exists (select 1 from poll_eligible e where e.poll_id = p.id and e.apartment_id = r.apartment_id)
  )
  select jsonb_build_object(
    'enabled', true, 'verified', true, 'apartment', (select number from apartments where id = r.apartment_id),
    'pending', count(*) filter (where ph = 'active' and not voted),
    'open',      coalesce(jsonb_agg(card order by voted, closes)       filter (where ph = 'active'), '[]'::jsonb),
    'mine',      coalesce(jsonb_agg(card order by closes desc)         filter (where voted), '[]'::jsonb),
    'history',   coalesce(jsonb_agg(card order by decided desc)        filter (where ph in ('closed','cancelled','ended')), '[]'::jsonb),
    'decisions', coalesce(jsonb_agg(card order by decided desc)        filter (where outc = 'approved' and typ not in ('multi','survey')), '[]'::jsonb))
    into v from c;
  return v;
end $$;

create or replace function vote_pending_count(p_token text)
returns int language plpgsql stable security definer set search_path = public, extensions as $$
declare r residents;
begin
  r := _session_resident(p_token);
  if r.id is null or not r.verified or not _voting_enabled() then return 0; end if;
  return (select count(*) from polls p
           where p.status = 'published' and now() >= p.opens_at and now() < p.closes_at
             and exists (select 1 from poll_eligible e where e.poll_id = p.id and e.apartment_id = r.apartment_id)
             and not exists (select 1 from poll_participation x where x.poll_id = p.id and x.apartment_id = r.apartment_id));
end $$;

create or replace function vote_get(p_token text, p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare r residents; p polls;
begin
  r := _need_resident(p_token);
  if not _voting_enabled() then raise exception 'מודול ההצבעות אינו פעיל כרגע'; end if;
  if not r.verified then raise exception 'החשבון שלך טרם אומת על ידי ועד הבית'; end if;
  perform _poll_sync();
  select * into p from polls where id = p_id;
  if not found or p.status = 'draft' or not exists (select 1 from poll_eligible where poll_id = p.id and apartment_id = r.apartment_id) then
    raise exception 'ההצבעה לא נמצאה או שדירתכם אינה זכאית להשתתף בה';
  end if;
  return _poll_view(p, r.apartment_id, false, true) || jsonb_build_object('apartment', (select number from apartments where id = r.apartment_id));
end $$;

create or replace function vote_cast(p_token text, p_poll uuid, p_options jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare
  r residents; p polls; v_ids uuid[]; v_n int; v_abst int; v_ph text; v_apt text; v_bid uuid; v_changed boolean := false;
  v_ref text; pt poll_participation; v_has boolean;
begin
  r := _need_resident(p_token);
  if not _voting_enabled() then raise exception 'מודול ההצבעות אינו פעיל כרגע'; end if;
  if not r.verified then raise exception 'החשבון שלך טרם אומת על ידי ועד הבית ולכן אינו מורשה להצביע'; end if;
  perform _poll_sync();
  select * into p from polls where id = p_poll;
  if not found or p.status = 'draft' then raise exception 'ההצבעה לא נמצאה'; end if;
  if not exists (select 1 from poll_eligible where poll_id = p.id and apartment_id = r.apartment_id) then
    raise exception 'דירתכם אינה ברשימת הדירות הזכאיות להצבעה זו';
  end if;
  v_ph := _poll_phase(p);
  if v_ph = 'cancelled' then raise exception 'ההצבעה בוטלה'; end if;
  if v_ph = 'scheduled' then raise exception 'ההצבעה טרם נפתחה'; end if;
  if v_ph in ('ended','closed') then raise exception 'ההצבעה הסתיימה ולא ניתן להצביע'; end if;

  if p_options is null or jsonb_typeof(p_options) <> 'array' or jsonb_array_length(p_options) = 0 or jsonb_array_length(p_options) > 40 then
    raise exception 'יש לבחור אפשרות להצבעה';
  end if;
  if exists (select 1 from jsonb_array_elements_text(p_options) x
              where x !~ '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') then
    raise exception 'בחירה לא תקינה';
  end if;
  select array_agg(distinct x::uuid) into v_ids from jsonb_array_elements_text(p_options) x;
  select count(*) into v_n from poll_options where poll_id = p.id and id = any (v_ids);
  if v_n <> cardinality(v_ids) then raise exception 'הבחירה אינה שייכת להצבעה זו'; end if;
  select count(*) into v_abst from poll_options where poll_id = p.id and id = any (v_ids) and role = 'abstain';
  if p.poll_type = 'multi' then
    if v_abst > 0 and cardinality(v_ids) > 1 then raise exception 'לא ניתן לשלב "נמנע" עם אפשרויות אחרות'; end if;
  elsif cardinality(v_ids) <> 1 then
    raise exception 'יש לבחור אפשרות אחת בלבד';
  end if;

  -- מניעת הצבעות במקביל מאותה דירה
  perform pg_advisory_xact_lock(hashtextextended(p.id::text || ':' || r.apartment_id::text, 0));
  select * into pt from poll_participation where poll_id = p.id and apartment_id = r.apartment_id;
  v_has := found;
  if v_has and not p.allow_change then
    raise exception 'דירתכם כבר השתתפה בהצבעה';
  end if;

  v_ref := _ballot_ref(p.id, r.apartment_id, p.allow_change);
  begin
    if v_has then
      if p.secret then
        select id into v_bid from poll_ballots where poll_id = p.id and ballot_ref = v_ref;
      else
        select id into v_bid from poll_ballots where poll_id = p.id and apartment_id = r.apartment_id;
      end if;
      if v_bid is null then raise exception 'לא ניתן לעדכן את ההצבעה (שגיאת שלמות)'; end if;
      delete from poll_ballot_choices where ballot_id = v_bid;
      update poll_participation set updated_at = now(), resident_id = r.id where poll_id = p.id and apartment_id = r.apartment_id;
      v_changed := true;
    else
      insert into poll_participation(poll_id, apartment_id, resident_id) values (p.id, r.apartment_id, r.id);
      insert into poll_ballots(poll_id, ballot_ref, apartment_id)
      values (p.id, v_ref, case when p.secret then null else r.apartment_id end) returning id into v_bid;
    end if;
    insert into poll_ballot_choices(ballot_id, option_id) select v_bid, unnest(v_ids);
  exception when unique_violation then
    raise exception 'דירתכם כבר השתתפה בהצבעה';
  end;

  select number into v_apt from apartments where id = r.apartment_id;
  perform _log('resident', 'דירה ' || v_apt, case when v_changed then 'vote.change' else 'vote.cast' end, 'poll', p.id::text,
               jsonb_build_object('title', p.title, 'apartment', v_apt));      -- ללא תוכן הבחירה
  return jsonb_build_object('ok', true, 'apartment', v_apt, 'changed', v_changed,
                            'view', _poll_view(p, r.apartment_id, false, true));
end $$;

-- ---------------------------------------------------------------- API למנהלים
create or replace function admin_set_voting_enabled(p_enabled boolean)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins;
begin
  a := _require_admin();
  insert into app_settings(key, value) values ('voting_enabled', case when p_enabled then '1' else '0' end)
  on conflict (key) do update set value = excluded.value;
  perform _log('admin', a.name, case when p_enabled then 'voting.enable' else 'voting.disable' end, 'settings', null, '{}'::jsonb);
end $$;

create or replace function admin_set_resident_verified(p_id uuid, p_verified boolean)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; r residents; v_apt text;
begin
  a := _require_admin();
  select * into r from residents where id = p_id;
  if not found then raise exception 'דייר לא נמצא'; end if;
  update residents set verified = p_verified, verified_at = case when p_verified then now() end,
                       verified_by = case when p_verified then a.name end where id = p_id;
  select number into v_apt from apartments where id = r.apartment_id;
  perform _log('admin', a.name, case when p_verified then 'resident.verify' else 'resident.unverify' end, 'resident', p_id::text,
               jsonb_build_object('name', r.full_name, 'apartment', v_apt));
end $$;

create or replace function admin_verify_all_residents()
returns int language plpgsql volatile security definer set search_path = public as $$
declare a admins; n int;
begin
  a := _require_admin(true);
  update residents set verified = true, verified_at = now(), verified_by = a.name where not verified and not is_demo;
  get diagnostics n = row_count;
  perform _log('admin', a.name, 'resident.verify_all', 'resident', null, jsonb_build_object('count', n));
  return n;
end $$;

create or replace function admin_poll_save(p_id uuid, p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare
  a admins; v polls; v_id uuid; v_title text; v_type text; v_cat text; v_rule text; v_basis text; v_reveal text;
  v_opens timestamptz; v_closes timestamptz; v_exp numeric; v_cost numeric; v_secret boolean; v_min int; v_custom numeric;
  v_abst boolean; v_chg boolean; v_final boolean; v_all boolean; v_att jsonb := '[]'::jsonb; o jsonb; v_pos int := 0; v_labels text[] := '{}';
  v_lbl text; x jsonb; v_url text; v_elig jsonb;
begin
  a := _require_admin();
  if p_id is not null then
    select * into v from polls where id = p_id for update;
    if not found then raise exception 'הצבעה לא נמצאה'; end if;
    if not _poll_editable(v) then raise exception 'לא ניתן לערוך הצבעה שנפתחה. אפשר לבטל ולשכפל להצבעה חדשה.'; end if;
  end if;

  v_title := btrim(coalesce(p->>'title', ''));
  if char_length(v_title) not between 3 and 140 then raise exception 'כותרת ההצבעה חייבת להיות באורך 3-140 תווים'; end if;
  if char_length(coalesce(p->>'description', '')) > 2000 then raise exception 'התיאור הקצר ארוך מדי (עד 2000 תווים)'; end if;
  if char_length(coalesce(p->>'background', '')) > 10000 then raise exception 'הרקע המפורט ארוך מדי'; end if;
  v_type := coalesce(p->>'poll_type', 'yes_no');
  v_cat := coalesce(p->>'category', 'general');
  v_rule := coalesce(p->>'majority_rule', 'simple');
  v_basis := coalesce(p->>'majority_basis', 'valid');
  v_reveal := coalesce(p->>'results_reveal', 'after_end');
  if v_type not in ('yes_no','single','multi','survey','vendor','date') then raise exception 'סוג הצבעה לא מוכר'; end if;
  if v_cat not in ('general','maintenance','finance','vendor','rules','meeting','other') then raise exception 'קטגוריה לא מוכרת'; end if;
  if v_rule not in ('simple','all_eligible','two_thirds','three_quarters','unanimous','custom') then raise exception 'כלל רוב לא מוכר'; end if;
  if v_basis not in ('valid','cast','eligible') then raise exception 'בסיס חישוב לא מוכר'; end if;
  if v_reveal not in ('after_end','live') then raise exception 'הגדרת חשיפת תוצאות לא מוכרת'; end if;
  v_opens  := _local_ts(p->>'opens_at');
  v_closes := _local_ts(p->>'closes_at');
  if coalesce(p->>'total_expense', '') !~ '^(\d{1,10}(\.\d{1,2})?)?$' or coalesce(p->>'cost_per_apt', '') !~ '^(\d{1,10}(\.\d{1,2})?)?$' then
    raise exception 'סכום לא תקין'; end if;
  v_exp := nullif(p->>'total_expense', '')::numeric; v_cost := nullif(p->>'cost_per_apt', '')::numeric;
  v_secret := coalesce((p->>'secret')::boolean, false);
  if coalesce(p->>'min_participation_pct', '0') !~ '^\d{1,3}$' or coalesce(p->>'min_participation_pct', '0')::int > 100 then
    raise exception 'אחוז השתתפות מינימלי חייב להיות בין 0 ל-100'; end if;
  v_min := coalesce(p->>'min_participation_pct', '0')::int;
  if v_rule = 'custom' then
    if coalesce(p->>'majority_custom_pct', '') !~ '^\d{1,3}(\.\d{1,2})?$' or (p->>'majority_custom_pct')::numeric not between 1 and 100 then
      raise exception 'אחוז הרוב המותאם חייב להיות בין 1 ל-100'; end if;
    v_custom := (p->>'majority_custom_pct')::numeric;
  end if;
  v_abst := coalesce((p->>'allow_abstain')::boolean, true);
  v_chg := coalesce((p->>'allow_change')::boolean, false);
  v_final := coalesce((p->>'require_final')::boolean, false);
  v_all := coalesce(p->'eligible' = '"all"'::jsonb, true);
  if v_type in ('multi','survey') then v_rule := 'simple'; v_basis := 'valid'; end if;
  if v_closes is not null and v_opens is not null and v_closes <= v_opens then raise exception 'מועד הסיום חייב להיות אחרי מועד הפתיחה'; end if;

  if jsonb_typeof(coalesce(p->'attachments', '[]'::jsonb)) <> 'array' or jsonb_array_length(coalesce(p->'attachments', '[]'::jsonb)) > 12 then
    raise exception 'ניתן לצרף עד 12 קישורים'; end if;
  for x in select * from jsonb_array_elements(coalesce(p->'attachments', '[]'::jsonb)) loop
    v_url := btrim(coalesce(x->>'url', ''));
    if v_url = '' then continue; end if;
    if (v_url !~* '^https?://[^\s<>\"'']+$' or char_length(v_url) > 500 or char_length(v_url) < 10) then raise exception 'קישור לא תקין: %', left(v_url, 60); end if;
    v_att := v_att || jsonb_build_array(jsonb_build_object('title', left(btrim(coalesce(nullif(x->>'title', ''), v_url)), 100), 'url', v_url));
  end loop;

  -- אפשרויות
  if v_type <> 'yes_no' then
    if jsonb_typeof(coalesce(p->'options', '[]'::jsonb)) <> 'array' then raise exception 'אפשרויות לא תקינות'; end if;
    for o in select * from jsonb_array_elements(coalesce(p->'options', '[]'::jsonb)) loop
      v_lbl := btrim(coalesce(o->>'label', ''));
      if v_lbl = '' then continue; end if;
      if char_length(v_lbl) > 150 then raise exception 'שם אפשרות ארוך מדי'; end if;
      if lower(v_lbl) = any (v_labels) then raise exception 'אפשרויות כפולות: %', v_lbl; end if;
      v_labels := v_labels || lower(v_lbl);
    end loop;
    if cardinality(v_labels) < 2 then raise exception 'יש להגדיר לפחות שתי אפשרויות'; end if;
    if cardinality(v_labels) > 20 then raise exception 'ניתן להגדיר עד 20 אפשרויות'; end if;
  end if;

  if p_id is null then
    insert into polls(title, description, background, category, poll_type, opens_at, closes_at, total_expense, cost_per_apt, secret,
                      min_participation_pct, majority_rule, majority_custom_pct, majority_basis, allow_abstain, allow_change, results_reveal,
                      require_final, eligible_all, attachments, created_by)
    values (v_title, btrim(coalesce(p->>'description', '')), btrim(coalesce(p->>'background', '')), v_cat, v_type, v_opens, v_closes, v_exp, v_cost, v_secret,
            v_min, v_rule, v_custom, v_basis, v_abst, v_chg, v_reveal, v_final, v_all, v_att, a.name)
    returning id into v_id;
  else
    v_id := p_id;
    update polls set title = v_title, description = btrim(coalesce(p->>'description', '')), background = btrim(coalesce(p->>'background', '')),
           category = v_cat, poll_type = v_type, opens_at = v_opens, closes_at = v_closes, total_expense = v_exp, cost_per_apt = v_cost,
           secret = v_secret, min_participation_pct = v_min, majority_rule = v_rule, majority_custom_pct = v_custom, majority_basis = v_basis,
           allow_abstain = v_abst, allow_change = v_chg, results_reveal = v_reveal, require_final = v_final, eligible_all = v_all, attachments = v_att
     where id = v_id;
    delete from poll_options where poll_id = v_id;
    delete from poll_eligible where poll_id = v_id;
  end if;

  if v_type = 'yes_no' then
    insert into poll_options(poll_id, position, label, role) values (v_id, 1, 'בעד', 'yes'), (v_id, 2, 'נגד', 'no');
    v_pos := 2;
  else
    for o in select * from jsonb_array_elements(p->'options') loop
      v_lbl := btrim(coalesce(o->>'label', ''));
      if v_lbl = '' then continue; end if;
      v_pos := v_pos + 1;
      v_url := btrim(coalesce(o->>'url', ''));
      if v_url <> '' and (v_url !~* '^https?://[^\s<>\"'']+$' or char_length(v_url) > 500 or char_length(v_url) < 10) then raise exception 'קישור לא תקין באפשרות: %', v_lbl; end if;
      if coalesce(o->>'price', '') !~ '^(\d{1,10}(\.\d{1,2})?)?$' then raise exception 'מחיר לא תקין באפשרות: %', v_lbl; end if;
      insert into poll_options(poll_id, position, label, details, price, url)
      values (v_id, v_pos, v_lbl, left(nullif(btrim(coalesce(o->>'details', '')), ''), 600), nullif(o->>'price', '')::numeric, nullif(v_url, ''));
    end loop;
  end if;
  if v_abst then insert into poll_options(poll_id, position, label, role) values (v_id, v_pos + 1, 'נמנע', 'abstain'); end if;

  v_elig := coalesce(p->'eligible', '"all"'::jsonb);
  if v_all then
    insert into poll_eligible(poll_id, apartment_id) select v_id, id from apartments where active and not is_demo;
  else
    if jsonb_typeof(v_elig) <> 'array' then raise exception 'רשימת הדירות הזכאיות אינה תקינה'; end if;
    insert into poll_eligible(poll_id, apartment_id)
    select v_id, ap.id from apartments ap where ap.active and ap.id::text in (select jsonb_array_elements_text(v_elig));
  end if;

  perform _log('admin', a.name, case when p_id is null then 'poll.create' else 'poll.update' end, 'poll', v_id::text, jsonb_build_object('title', v_title));
  return admin_poll_get(v_id);
end $$;

create or replace function admin_poll_publish(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_n int; v_e int;
begin
  a := _require_admin();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'draft' and not (p.status = 'published' and p.opens_at > now()) then raise exception 'ההצבעה כבר פורסמה'; end if;
  if p.closes_at is null then raise exception 'יש להגדיר מועד סיום'; end if;
  if p.opens_at is null or p.opens_at < now() then p.opens_at := now(); end if;
  if p.closes_at < p.opens_at + interval '10 minutes' then raise exception 'מועד הסיום חייב להיות לפחות 10 דקות אחרי הפתיחה (ובעתיד)'; end if;
  select count(*) into v_n from poll_options where poll_id = p.id and role <> 'abstain';
  if v_n < 2 then raise exception 'יש להגדיר לפחות שתי אפשרויות'; end if;
  if p.eligible_all and p.status = 'draft' then
    delete from poll_eligible where poll_id = p.id;
    insert into poll_eligible(poll_id, apartment_id) select p.id, id from apartments where active and not is_demo;
  end if;
  select count(*) into v_e from poll_eligible where poll_id = p.id;
  if v_e < 1 then raise exception 'יש לבחור לפחות דירה אחת זכאית'; end if;
  update polls set status = 'published', opens_at = p.opens_at, original_closes_at = coalesce(original_closes_at, p.closes_at),
         published_at = coalesce(published_at, now()), published_by = a.name where id = p.id;
  perform _log('admin', a.name, 'poll.publish', 'poll', p.id::text,
               jsonb_build_object('title', p.title, 'opens_at', p.opens_at, 'closes_at', p.closes_at, 'eligible', v_e, 'secret', p.secret));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_duplicate(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_id uuid;
begin
  a := _require_admin();
  select * into p from polls where id = p_id;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  insert into polls(title, description, background, category, poll_type, total_expense, cost_per_apt, secret, min_participation_pct,
                    majority_rule, majority_custom_pct, majority_basis, allow_abstain, allow_change, results_reveal, require_final,
                    eligible_all, attachments, created_by)
  values ('העתק – ' || left(p.title, 125), p.description, p.background, p.category, p.poll_type, p.total_expense, p.cost_per_apt, p.secret,
          p.min_participation_pct, p.majority_rule, p.majority_custom_pct, p.majority_basis, p.allow_abstain, p.allow_change,
          p.results_reveal, p.require_final, p.eligible_all, p.attachments, a.name) returning id into v_id;
  insert into poll_options(poll_id, position, label, details, price, url, role)
    select v_id, position, label, details, price, url, role from poll_options where poll_id = p.id;
  insert into poll_eligible(poll_id, apartment_id) select v_id, e.apartment_id from poll_eligible e join apartments ap on ap.id = e.apartment_id where e.poll_id = p.id and ap.active;
  perform _log('admin', a.name, 'poll.duplicate', 'poll', v_id::text, jsonb_build_object('from', p.id, 'title', p.title));
  return admin_poll_get(v_id);
end $$;

create or replace function admin_poll_delete_draft(p_id uuid)
returns void language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  select * into p from polls where id = p_id;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'draft' then raise exception 'ניתן למחוק טיוטה בלבד. הצבעה שנפתחה מבטלים ואינה נמחקת.'; end if;
  delete from polls where id = p_id;
  perform _log('admin', a.name, 'poll.delete_draft', 'poll', p_id::text, jsonb_build_object('title', p.title));
end $$;

create or replace function admin_poll_extend(p_id uuid, p_closes_at text, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_new timestamptz := _local_ts(p_closes_at);
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' or now() >= p.closes_at then raise exception 'ניתן להאריך רק הצבעה שעדיין פתוחה או מתוזמנת'; end if;
  if v_new is null or v_new <= p.closes_at then raise exception 'המועד החדש חייב להיות מאוחר מהמועד הנוכחי'; end if;
  if v_new > p.closes_at + interval '30 days' then raise exception 'ניתן להאריך עד 30 יום בכל פעם'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'יש לציין סיבה להארכה'; end if;
  update polls set closes_at = v_new, extended_count = extended_count + 1 where id = p.id;
  perform _log('admin', a.name, 'poll.extend', 'poll', p.id::text,
               jsonb_build_object('title', p.title, 'from', p.closes_at, 'to', v_new, 'reason', left(p_reason, 300)));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_close(p_id uuid, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' or now() < p.opens_at then raise exception 'ניתן לסגור רק הצבעה פעילה'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'יש לציין סיבה לסגירה מוקדמת'; end if;
  update polls set closes_at = least(closes_at, now()), close_reason = left(btrim(p_reason), 500), closed_how = 'early' where id = p.id;
  if not p.require_final then perform _poll_finalize(p.id, 'early', a.name); end if;
  perform _log('admin', a.name, 'poll.close_early', 'poll', p.id::text, jsonb_build_object('title', p.title, 'reason', left(p_reason, 300)));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_finalize(p_id uuid, p_note text default null)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' or now() < p.closes_at then raise exception 'ניתן לאשר סופית רק הצבעה שהסתיימה וממתינה לאימות'; end if;
  if p_note is not null and btrim(p_note) <> '' then update polls set close_reason = left(btrim(p_note), 500) where id = p.id; end if;
  perform _poll_finalize(p.id, 'finalized', a.name);
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_cancel(p_id uuid, p_reason text)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls;
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'published' then raise exception 'ניתן לבטל רק הצבעה שפורסמה וטרם נסגרה (טיוטה אפשר למחוק)'; end if;
  if char_length(btrim(coalesce(p_reason, ''))) < 5 then raise exception 'יש לציין הסבר לדיירים על הביטול'; end if;
  update polls set status = 'cancelled', outcome = 'cancelled', decided_at = now(), cancel_reason = left(btrim(p_reason), 500) where id = p.id;
  perform _log('admin', a.name, 'poll.cancel', 'poll', p.id::text, jsonb_build_object('title', p.title, 'reason', left(p_reason, 300)));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_set_exec(p_id uuid, p_status text, p_note text, p_est_date text default null, p_docs jsonb default '[]'::jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; p polls; v_docs jsonb := '[]'::jsonb; x jsonb; v_url text; v_date date;
begin
  a := _require_admin();
  select * into p from polls where id = p_id for update;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  if p.status <> 'closed' or p.outcome <> 'approved' then raise exception 'ניתן לעדכן ביצוע רק להחלטה שאושרה'; end if;
  if p_status not in ('todo','in_progress','waiting_vendor','done','superseded') then raise exception 'סטטוס ביצוע לא מוכר'; end if;
  if p_est_date is not null and btrim(p_est_date) <> '' then
    if p_est_date !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'תאריך לא תקין'; end if;
    v_date := p_est_date::date;
  end if;
  if char_length(coalesce(p_note, '')) > 1000 then raise exception 'ההערה ארוכה מדי'; end if;
  for x in select * from jsonb_array_elements(coalesce(p_docs, '[]'::jsonb)) loop
    v_url := btrim(coalesce(x->>'url', ''));
    if v_url = '' then continue; end if;
    if (v_url !~* '^https?://[^\s<>\"'']+$' or char_length(v_url) > 500 or char_length(v_url) < 10) then raise exception 'קישור לא תקין'; end if;
    v_docs := v_docs || jsonb_build_array(jsonb_build_object('title', left(btrim(coalesce(nullif(x->>'title', ''), v_url)), 100), 'url', v_url));
  end loop;
  update polls set exec_status = p_status, exec_note = nullif(btrim(coalesce(p_note, '')), ''), exec_est_date = v_date,
         exec_docs = v_docs, exec_updated_at = now() where id = p.id;
  insert into poll_exec_updates(poll_id, status, note, by_name) values (p.id, p_status, nullif(btrim(coalesce(p_note, '')), ''), a.name);
  perform _log('admin', a.name, 'poll.exec', 'poll', p.id::text, jsonb_build_object('title', p.title, 'status', p_status));
  return admin_poll_get(p.id);
end $$;

create or replace function admin_poll_get(p_id uuid)
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins; p polls; v_ph text; v_apts jsonb; v_ids jsonb; v_show_choice boolean; v_log jsonb;
begin
  a := _require_admin();
  perform _poll_sync();
  select * into p from polls where id = p_id;
  if not found then raise exception 'הצבעה לא נמצאה'; end if;
  v_ph := _poll_phase(p);
  v_show_choice := not p.secret and p.status <> 'cancelled' and v_ph in ('ended','closed');
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', ap.id, 'number', ap.number,
           'voted', pt.apartment_id is not null, 'voted_at', pt.voted_at,
           'verified_residents', (select count(*) from residents r where r.apartment_id = ap.id and r.verified),
           'choice', case when v_show_choice then (select string_agg(o.label, ', ' order by o.position)
                                                     from poll_ballots b join poll_ballot_choices bc on bc.ballot_id = b.id
                                                     join poll_options o on o.id = bc.option_id
                                                    where b.poll_id = p.id and b.apartment_id = ap.id) end)
           order by (case when ap.number ~ '^[0-9]+$' then lpad(ap.number, 6, '0') else ap.number end)), '[]'::jsonb)
    into v_apts
    from poll_eligible e join apartments ap on ap.id = e.apartment_id
    left join poll_participation pt on pt.poll_id = p.id and pt.apartment_id = ap.id
   where e.poll_id = p.id;
  select coalesce(jsonb_agg(e.apartment_id), '[]'::jsonb) into v_ids from poll_eligible e where e.poll_id = p.id;
  select coalesce(jsonb_agg(jsonb_build_object('at', l.at, 'actor', l.actor, 'action', l.action, 'details', l.details - 'title') order by l.at desc), '[]'::jsonb)
    into v_log from activity_log l where l.entity = 'poll' and l.entity_id = p.id::text and l.action not in ('vote.cast','vote.change');
  return _poll_view(p, null, true, true) || jsonb_build_object(
    'apartments', v_apts, 'eligible_ids', v_ids, 'eligible_all', p.eligible_all, 'log', v_log,
    'unverified_residents', (select count(*) from residents where not verified),
    'editable', _poll_editable(p));
end $$;

create or replace function admin_poll_list()
returns jsonb language plpgsql volatile security definer set search_path = public, extensions as $$
declare a admins;
begin
  a := _require_admin();
  perform _poll_sync();
  return coalesce((select jsonb_agg(_poll_view(p, null, true, false) order by p.created_at desc) from polls p), '[]'::jsonb);
end $$;

create or replace function admin_poll_dashboard()
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; v jsonb;
begin
  a := _require_admin();
  perform _poll_sync();
  select jsonb_build_object(
    'enabled', _voting_enabled(),
    'active',    count(*) filter (where _poll_phase(p) = 'active'),
    'scheduled', count(*) filter (where _poll_phase(p) = 'scheduled'),
    'drafts',    count(*) filter (where p.status = 'draft'),
    'pending_final', count(*) filter (where _poll_phase(p) = 'ended'),
    'finished',  count(*) filter (where p.status = 'closed'),
    'no_majority', count(*) filter (where p.outcome in ('no_majority','no_quorum','tie')),
    'approved_open', count(*) filter (where p.outcome = 'approved' and p.exec_status in ('todo','in_progress','waiting_vendor')),
    'avg_participation', (select round(avg(case when e.n > 0 then pt.n * 100.0 / e.n end), 1)
                            from polls x
                            join lateral (select count(*) n from poll_eligible where poll_id = x.id) e on true
                            join lateral (select count(*) n from poll_participation where poll_id = x.id) pt on true
                           where x.status = 'closed'),
    'unverified_residents', (select count(*) from residents where not verified),
    'verified_residents', (select count(*) from residents where verified)
  ) into v from polls p;
  return v;
end $$;

-- ---------------------------------------------------------------- הרחבות לפונקציות קיימות
create or replace function get_public_config()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  return jsonb_build_object(
    'tz', 'Asia/Jerusalem',
    'today', to_char(today_local(), 'YYYY-MM-DD'),
    'building_name', (select value from app_settings where key = 'building_name'),
    'announcement',  (select value from app_settings where key = 'announcement'),
    'contact_info',  (select value from app_settings where key = 'contact_info'),
    'registration_mode', coalesce((select value from app_settings where key = 'registration_mode'), 'open'),
    'voting_enabled', _voting_enabled(),
    'rules_version', (select max(version) from rules_versions),
    'facilities', coalesce((select jsonb_agg(to_jsonb(f) - 'created_at' order by f.sort_order, f.name)
                              from facilities f where f.active), '[]'::jsonb)
  );
end $$;

create or replace function admin_list_apartments()
returns jsonb language plpgsql stable security definer set search_path = public as $$
begin
  perform _require_admin();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'number', a.number, 'notes', a.notes, 'active', a.active, 'is_demo', a.is_demo,
      'bookings_total', (select count(*) from bookings b where b.apartment_id = a.id),
      'bookings_future', (select count(*) from bookings b where b.apartment_id = a.id and b.status in ('pending','approved') and b.end_ts > now()),
      'residents', coalesce((select jsonb_agg(jsonb_build_object('id', r.id, 'full_name', r.full_name, 'phone', r.phone, 'email', r.email,
                                  'blocked', r.blocked, 'blocked_reason', r.blocked_reason, 'last_login_at', r.last_login_at, 'is_demo', r.is_demo,
                                  'verified', r.verified, 'verified_at', r.verified_at, 'verified_by', r.verified_by)
                                  order by r.created_at)
                               from residents r where r.apartment_id = a.id), '[]'::jsonb))
      order by (case when a.number ~ '^[0-9]+$' then lpad(a.number, 6, '0') else a.number end))
    from apartments a), '[]'::jsonb);
end $$;

-- גיבוי ושחזור כולל את נתוני ההצבעות (מפתח ה-HMAC הפנימי אינו נכלל בגיבוי)
create or replace function admin_export_backup()
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare t text; v jsonb := '{}'::jsonb; d jsonb;
begin
  perform _require_admin(true);
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log',
                           'polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates'] loop
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb) from %I x', t) into d;
    v := v || jsonb_build_object(t, d);
  end loop;
  return jsonb_build_object('format', 'nemal12-backup', 'version', 2, 'exported_at', now(), 'tables', v);
end $$;

create or replace function admin_restore_backup(p jsonb)
returns jsonb language plpgsql volatile security definer set search_path = public as $$
declare a admins; t text; v_tables jsonb; v_counts jsonb := '{}'::jsonb; v_n int;
begin
  a := _require_admin(true);
  if p->>'format' is distinct from 'nemal12-backup' or p ? 'tables' is not true then
    raise exception 'הקובץ אינו קובץ גיבוי תקין של המערכת';
  end if;
  v_tables := p->'tables';
  perform set_config('n12.restore', '1', true);
  delete from sessions; delete from login_attempts;
  delete from poll_exec_updates; delete from poll_ballot_choices; delete from poll_ballots; delete from poll_participation;
  delete from poll_eligible; delete from poll_options; delete from polls;
  delete from bookings; delete from blocks; delete from recurring_blocks;
  delete from residents; delete from apartments; delete from rules_versions;
  delete from app_settings; delete from facilities; delete from activity_log;
  foreach t in array array['facilities','app_settings','rules_versions','apartments','residents','blocks','recurring_blocks','bookings','activity_log',
                           'polls','poll_options','poll_eligible','poll_participation','poll_ballots','poll_ballot_choices','poll_exec_updates'] loop
    if v_tables ? t then
      execute format('insert into %I select * from jsonb_populate_recordset(null::%I, $1)', t, t) using v_tables->t;
      get diagnostics v_n = row_count;
      v_counts := v_counts || jsonb_build_object(t, v_n);
    end if;
  end loop;
  perform setval('booking_seq', coalesce((select max(substring(booking_no from '[0-9]+$')::bigint) from bookings), 0) + 1, false);
  perform setval('poll_seq', coalesce((select max(poll_no) from polls), 0) + 1, false);
  perform setval(pg_get_serial_sequence('activity_log', 'id'), coalesce((select max(id) from activity_log), 0) + 1, false);
  perform setval(pg_get_serial_sequence('poll_exec_updates', 'id'), coalesce((select max(id) from poll_exec_updates), 0) + 1, false);
  insert into app_settings(key, value) values ('building_name','נמל 12'),('announcement',''),('contact_info',''),('voting_enabled','0') on conflict do nothing;
  perform set_config('n12.restore', '0', true);
  perform _log('admin', a.name, 'backup.restore', 'system', null, v_counts);
  return v_counts;
end $$;

-- ---------------------------------------------------------------- הרשאות הרצה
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
                          'vote_overview','vote_pending_count','vote_get','vote_cast'))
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
