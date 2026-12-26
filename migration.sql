-- Incremental migration for existing Telecalling CRM databases.
-- Safe to run more than once. Does not drop tables, columns, or existing data.
-- Back up the database before running this file.

-- Optional lead fields used by the upgraded UI
alter table leads add column if not exists source text;
alter table leads add column if not exists next_action text;

-- Profile fields for user management
alter table profiles add column if not exists full_name text;
alter table profiles add column if not exists phone text;

-- Faster lead lists, caller queues, and call history as data grows
create index if not exists leads_assigned_status_follow_idx
  on leads (assigned_to, status, follow_up);
create index if not exists leads_follow_up_idx
  on leads (follow_up);
create index if not exists leads_status_idx
  on leads (status);
create index if not exists calls_lead_at_idx
  on calls (lead_id, at desc);
create index if not exists calls_caller_at_idx
  on calls (caller, at desc);

-- Active teammates can read usernames for call history and assignment labels.
drop policy if exists p_team_read on profiles;
create policy p_team_read on profiles
  for select
  to authenticated
  using ((select is_active()));

-- Callers may add a lead only when Admin allows it and the lead is assigned to themselves.
-- The helper is created later in this file; the policy is replaced again at the end.
drop policy if exists l_caller_insert on leads;
create policy l_caller_insert on leads
  for insert
  to authenticated
  with check (
    (select is_active())
    and assigned_to = (select auth.uid())
  );

-- Working hours and inactivity settings (single row)
create table if not exists crm_settings (
  id int primary key default 1 check (id = 1),
  shift_start time not null default '09:30',
  shift_end time not null default '18:30',
  working_days int[] not null default '{1,2,3,4,5,6}',
  idle_timeout_min int not null default 15 check (idle_timeout_min between 1 and 180),
  grace_min int not null default 15 check (grace_min between 0 and 180),
  idle_sound boolean not null default true,
  updated_at timestamptz not null default now()
);
insert into crm_settings (id) values (1) on conflict (id) do nothing;

-- Daily attendance
create table if not exists attendance (
  id bigint generated always as identity primary key,
  user_id uuid not null references profiles(id) on delete cascade,
  work_date date not null,
  login_at timestamptz,
  logout_at timestamptz,
  last_active_at timestamptz,
  status text not null default 'Present'
    check (status in ('Present','Late','Half Day','Absent','Approved')),
  auto_approved boolean not null default false,
  idle_warnings int not null default 0,
  calls_made int not null default 0,
  notes text,
  unique (user_id, work_date)
);
create index if not exists attendance_work_date_idx on attendance (work_date, user_id);
create index if not exists attendance_user_date_idx on attendance (user_id, work_date desc);

-- Idle / login activity trail for the admin panel
create table if not exists activity_logs (
  id bigint generated always as identity primary key,
  user_id uuid references profiles(id) on delete cascade,
  kind text not null,
  detail text,
  at timestamptz not null default now()
);
create index if not exists activity_logs_user_at_idx on activity_logs (user_id, at desc);
create index if not exists activity_logs_kind_at_idx on activity_logs (kind, at desc);

alter table crm_settings enable row level security;
alter table attendance enable row level security;
alter table activity_logs enable row level security;

drop policy if exists settings_read on crm_settings;
create policy settings_read on crm_settings
  for select to authenticated
  using ((select is_active()));

drop policy if exists settings_admin on crm_settings;
create policy settings_admin on crm_settings
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists attendance_own_read on attendance;
create policy attendance_own_read on attendance
  for select to authenticated
  using ((select is_admin()) or (user_id = (select auth.uid()) and (select is_active())));

drop policy if exists attendance_own_write on attendance;
create policy attendance_own_write on attendance
  for insert to authenticated
  with check (user_id = (select auth.uid()) and (select is_active()));

drop policy if exists attendance_own_update on attendance;
create policy attendance_own_update on attendance
  for update to authenticated
  using (user_id = (select auth.uid()) and (select is_active()))
  with check (user_id = (select auth.uid()) and (select is_active()));

drop policy if exists attendance_admin on attendance;
create policy attendance_admin on attendance
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists activity_own_read on activity_logs;
create policy activity_own_read on activity_logs
  for select to authenticated
  using ((select is_admin()) or (user_id = (select auth.uid()) and (select is_active())));

drop policy if exists activity_own_insert on activity_logs;
create policy activity_own_insert on activity_logs
  for insert to authenticated
  with check (user_id = (select auth.uid()) and (select is_active()));

drop policy if exists activity_admin on activity_logs;
create policy activity_admin on activity_logs
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

-- New projects do not auto-expose tables or functions to the Data API
grant select, insert, update, delete on table profiles to authenticated;
grant select, insert, update, delete on table leads to authenticated;
grant select, insert, update, delete on table calls to authenticated;
grant select, insert, update, delete on table crm_settings to authenticated;
grant select, insert, update, delete on table attendance to authenticated;
grant select, insert, update, delete on table activity_logs to authenticated;
grant usage, select on all sequences in schema public to authenticated;
grant execute on function is_admin() to authenticated;
grant execute on function is_active() to authenticated;
-- log_call execute grant is applied after the function is recreated later in this file.

-- Edge Functions use the secret/service role key through the Data API
grant select, insert, update, delete on table profiles to service_role;
grant select, insert, update, delete on table leads to service_role;
grant select, insert, update, delete on table calls to service_role;
grant select, insert, update, delete on table crm_settings to service_role;
grant select, insert, update, delete on table attendance to service_role;
grant select, insert, update, delete on table activity_logs to service_role;
grant usage, select on all sequences in schema public to service_role;

create or replace function ist_now()
returns timestamp
language sql
stable
as $$
  select now() at time zone 'Asia/Kolkata'
$$;

create or replace function ist_today()
returns date
language sql
stable
as $$
  select (now() at time zone 'Asia/Kolkata')::date
$$;

create or replace function mark_login_attendance()
returns attendance
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  settings crm_settings%rowtype;
  rec attendance%rowtype;
  local_ts timestamp := ist_now();
  local_day date := local_ts::date;
  local_time time := local_ts::time;
  dow int := extract(dow from local_day)::int;
  grace_until time;
  new_status text := 'Present';
  approved boolean := true;
  note text := null;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;

  select * into settings from crm_settings where id = 1;
  if not found then
    insert into crm_settings (id) values (1);
    select * into settings from crm_settings where id = 1;
  end if;

  grace_until := settings.shift_start + make_interval(mins => settings.grace_min);

  if not (dow = any(settings.working_days)) then
    new_status := 'Present';
    approved := false;
    note := 'Logged in outside working days';
  elsif local_time < settings.shift_start then
    new_status := 'Present';
    approved := true;
  elsif local_time <= grace_until and local_time <= settings.shift_end then
    new_status := 'Present';
    approved := true;
  elsif local_time <= settings.shift_end then
    new_status := 'Late';
    approved := false;
  else
    new_status := 'Late';
    approved := false;
    note := 'Logged in after shift end';
  end if;

  insert into attendance as a (
    user_id, work_date, login_at, last_active_at, status, auto_approved, notes
  ) values (
    uid, local_day, now(), now(), new_status, approved, note
  )
  on conflict (user_id, work_date) do update
    set login_at = coalesce(a.login_at, excluded.login_at),
        last_active_at = now(),
        logout_at = null,
        status = case
          when a.status in ('Approved','Half Day','Absent') then a.status
          else excluded.status
        end,
        auto_approved = case
          when a.status in ('Approved','Half Day','Absent') then a.auto_approved
          else excluded.auto_approved
        end,
        notes = coalesce(a.notes, excluded.notes)
  returning * into rec;

  insert into activity_logs (user_id, kind, detail)
  values (uid, 'login', new_status);

  return rec;
end
$$;

create or replace function touch_attendance()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  update attendance
    set last_active_at = now()
    where user_id = uid and work_date = ist_today();
end
$$;

create or replace function mark_logout_attendance()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then
    raise exception 'Not allowed';
  end if;
  update attendance
    set logout_at = now(), last_active_at = now()
    where user_id = uid and work_date = ist_today();
  insert into activity_logs (user_id, kind, detail)
  values (uid, 'logout', 'User logged out');
end
$$;

create or replace function record_idle_warning()
returns attendance
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec attendance%rowtype;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;

  insert into attendance (user_id, work_date, login_at, last_active_at, status, auto_approved, idle_warnings)
  values (uid, ist_today(), now(), now(), 'Present', false, 1)
  on conflict (user_id, work_date) do update
    set idle_warnings = attendance.idle_warnings + 1,
        last_active_at = now()
  returning * into rec;

  insert into activity_logs (user_id, kind, detail)
  values (uid, 'idle_warning', 'Inactive during working hours');

  return rec;
end
$$;

create or replace function bump_attendance_calls()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  insert into attendance (user_id, work_date, login_at, last_active_at, status, auto_approved, calls_made)
  values (uid, ist_today(), now(), now(), 'Present', false, 1)
  on conflict (user_id, work_date) do update
    set calls_made = attendance.calls_made + 1,
        last_active_at = now();
end
$$;

revoke execute on function mark_login_attendance() from public, anon;
revoke execute on function touch_attendance() from public, anon;
revoke execute on function mark_logout_attendance() from public, anon;
revoke execute on function record_idle_warning() from public, anon;
revoke execute on function bump_attendance_calls() from public, anon;
grant execute on function mark_login_attendance() to authenticated;
grant execute on function touch_attendance() to authenticated;
grant execute on function mark_logout_attendance() to authenticated;
grant execute on function record_idle_warning() to authenticated;
grant execute on function bump_attendance_calls() to authenticated;
grant execute on function ist_now() to authenticated;
grant execute on function ist_today() to authenticated;

-- =============================================================================
-- Phase 1: additive schema and security. Safe to re-run. No drops of tables/columns.
-- =============================================================================

alter table leads add column if not exists follow_up_time time;
alter table leads add column if not exists plan_name text;
alter table leads add column if not exists lost_reason text;
alter table leads add column if not exists skip_reason text;

alter table calls add column if not exists follow_up_time time;
alter table calls add column if not exists plan_name text;
alter table calls add column if not exists skip_reason text;

alter table crm_settings add column if not exists allow_caller_add_leads boolean not null default false;
alter table crm_settings add column if not exists company_name text not null default 'FUTURE SHIELD WORK FLOW';
alter table crm_settings add column if not exists official_number text not null default '8714928028';
alter table crm_settings add column if not exists enforce_calling_hours boolean not null default true;

create table if not exists wa_templates (
  id bigint generated always as identity primary key,
  slug text not null,
  lang text not null check (lang in ('en', 'ml')),
  title text not null,
  body text not null,
  sort_order int not null default 0,
  unique (slug, lang)
);

create table if not exists insurance_plans (
  id bigint generated always as identity primary key,
  name text not null unique,
  plan_link text,
  brochure_link text,
  active boolean not null default true
);

create table if not exists caller_targets (
  user_id uuid not null references profiles(id) on delete cascade,
  period_month date not null,
  target_calls int not null default 0 check (target_calls >= 0),
  target_sold int not null default 0 check (target_sold >= 0),
  target_premium numeric not null default 0 check (target_premium >= 0),
  primary key (user_id, period_month)
);

create table if not exists work_sessions (
  user_id uuid not null references profiles(id) on delete cascade,
  work_date date not null,
  current_lead_id bigint references leads(id) on delete set null,
  paused boolean not null default false,
  skipped_ids bigint[] not null default '{}',
  updated_at timestamptz not null default now(),
  primary key (user_id, work_date)
);

create table if not exists dnc_phones (
  phone text primary key,
  lead_id bigint references leads(id) on delete set null,
  reason text,
  created_at timestamptz not null default now()
);

create index if not exists leads_assigned_follow_time_idx
  on leads (assigned_to, follow_up, follow_up_time);
create index if not exists dnc_phones_lead_idx on dnc_phones (lead_id);
create index if not exists caller_targets_month_idx on caller_targets (period_month);

alter table wa_templates enable row level security;
alter table insurance_plans enable row level security;
alter table caller_targets enable row level security;
alter table work_sessions enable row level security;
alter table dnc_phones enable row level security;

create or replace function caller_may_add_leads()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce((select allow_caller_add_leads from crm_settings where id = 1), false)
$$;

create or replace function in_calling_hours()
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  settings crm_settings%rowtype;
  local_ts timestamp := ist_now();
  dow int := extract(dow from local_ts::date)::int;
begin
  select * into settings from crm_settings where id = 1;
  if not found then
    return true;
  end if;
  if not coalesce(settings.enforce_calling_hours, true) then
    return true;
  end if;
  if not (dow = any(settings.working_days)) then
    return false;
  end if;
  return local_ts::time >= settings.shift_start and local_ts::time <= settings.shift_end;
end
$$;

create or replace function phone_is_dnc(p_phone text)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1 from dnc_phones where phone = p_phone
  ) or exists (
    select 1 from leads where phone = p_phone and status = 'Do Not Call'
  )
$$;

drop policy if exists l_own on leads;
create policy l_own on leads
  for select
  to authenticated
  using (assigned_to = (select auth.uid()) and (select is_active()));

drop policy if exists l_caller_insert on leads;
create policy l_caller_insert on leads
  for insert
  to authenticated
  with check (
    (select is_active())
    and assigned_to = (select auth.uid())
    and (select caller_may_add_leads())
    and not (select phone_is_dnc(phone))
  );

drop policy if exists wa_templates_read on wa_templates;
create policy wa_templates_read on wa_templates
  for select to authenticated
  using ((select is_active()));

drop policy if exists wa_templates_admin on wa_templates;
create policy wa_templates_admin on wa_templates
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists plans_read on insurance_plans;
create policy plans_read on insurance_plans
  for select to authenticated
  using ((select is_active()));

drop policy if exists plans_admin on insurance_plans;
create policy plans_admin on insurance_plans
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists targets_own_read on caller_targets;
create policy targets_own_read on caller_targets
  for select to authenticated
  using ((select is_admin()) or (user_id = (select auth.uid()) and (select is_active())));

drop policy if exists targets_admin on caller_targets;
create policy targets_admin on caller_targets
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists work_sessions_own on work_sessions;
create policy work_sessions_own on work_sessions
  for all to authenticated
  using (user_id = (select auth.uid()) and (select is_active()))
  with check (user_id = (select auth.uid()) and (select is_active()));

drop policy if exists work_sessions_admin on work_sessions;
create policy work_sessions_admin on work_sessions
  for select to authenticated
  using ((select is_admin()));

drop policy if exists dnc_admin on dnc_phones;
create policy dnc_admin on dnc_phones
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists dnc_read on dnc_phones;
create policy dnc_read on dnc_phones
  for select to authenticated
  using ((select is_active()));

grant select, insert, update, delete on table wa_templates to authenticated;
grant select, insert, update, delete on table insurance_plans to authenticated;
grant select, insert, update, delete on table caller_targets to authenticated;
grant select, insert, update, delete on table work_sessions to authenticated;
grant select, insert, update, delete on table dnc_phones to authenticated;
grant usage, select on all sequences in schema public to authenticated;

grant select, insert, update, delete on table wa_templates to service_role;
grant select, insert, update, delete on table insurance_plans to service_role;
grant select, insert, update, delete on table caller_targets to service_role;
grant select, insert, update, delete on table work_sessions to service_role;
grant select, insert, update, delete on table dnc_phones to service_role;
grant usage, select on all sequences in schema public to service_role;

revoke execute on function caller_may_add_leads() from public, anon;
revoke execute on function in_calling_hours() from public, anon;
revoke execute on function phone_is_dnc(text) from public, anon;
grant execute on function caller_may_add_leads() to authenticated;
grant execute on function in_calling_hours() to authenticated;
grant execute on function phone_is_dnc(text) to authenticated;

-- Keep the original 5-argument log_call callable. Extra args are optional.
drop function if exists log_call(bigint, text, date, numeric, text, time, text, text);
drop function if exists log_call(bigint, text, date, numeric, text);

create function log_call(
  p_lead bigint,
  p_status text,
  p_follow date,
  p_premium numeric,
  p_remarks text,
  p_follow_time time default null,
  p_plan text default null,
  p_skip_reason text default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  lead_row leads%rowtype;
  allowed text[] := array[
    'New','No Answer','Busy','Interested','Follow Up',
    'Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call'
  ];
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if p_status is null or not (p_status = any(allowed)) then
    raise exception 'Choose a valid outcome';
  end if;
  if p_status = 'Follow Up' and p_follow is null then
    raise exception 'Choose a follow-up date';
  end if;
  if p_status = 'Closed - Sold' and coalesce(p_premium, 0) < 0 then
    raise exception 'Premium cannot be negative';
  end if;

  select * into lead_row from leads where id = p_lead;
  if not found then
    raise exception 'Not your lead';
  end if;
  if lead_row.assigned_to is distinct from uid then
    raise exception 'Not your lead';
  end if;
  if lead_row.status = 'Do Not Call' then
    raise exception 'Do Not Call leads cannot be called again';
  end if;
  if not is_admin() and not in_calling_hours() then
    raise exception 'Calling is allowed only during working hours';
  end if;

  update leads set
    status = p_status,
    follow_up = p_follow,
    follow_up_time = p_follow_time,
    premium = coalesce(p_premium, 0),
    remarks = p_remarks,
    plan_name = coalesce(nullif(p_plan, ''), plan_name),
    skip_reason = p_skip_reason,
    lost_reason = case
      when p_status in ('Closed - Not Interested', 'Wrong Number', 'Do Not Call') then coalesce(nullif(p_remarks, ''), lost_reason)
      else lost_reason
    end,
    last_called = now()
  where id = p_lead
    and assigned_to = uid;

  if not found then
    raise exception 'Not your lead';
  end if;

  insert into calls (lead_id, caller, status, remarks, follow_up_time, plan_name, skip_reason)
  values (p_lead, uid, p_status, p_remarks, p_follow_time, p_plan, p_skip_reason);

  if p_status = 'Do Not Call' then
    insert into dnc_phones (phone, lead_id, reason)
    values (lead_row.phone, p_lead, coalesce(nullif(p_remarks, ''), 'Do Not Call'))
    on conflict (phone) do update
      set lead_id = excluded.lead_id,
          reason = excluded.reason;
  end if;
end
$$;

revoke execute on function log_call(bigint, text, date, numeric, text, time, text, text) from public, anon;
grant execute on function log_call(bigint, text, date, numeric, text, time, text, text) to authenticated;
grant execute on function log_call(bigint, text, date, numeric, text, time, text, text) to service_role;

create or replace function audit_lead_assignment()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' and new.assigned_to is not null then
    insert into activity_logs (user_id, kind, detail)
    values (auth.uid(), 'assignment', 'Lead ' || new.id || ' assigned to ' || new.assigned_to::text);
  end if;
  if tg_op = 'UPDATE' and new.assigned_to is distinct from old.assigned_to then
    insert into activity_logs (user_id, kind, detail)
    values (
      auth.uid(),
      'assignment',
      'Lead ' || new.id || ' assigned from ' || coalesce(old.assigned_to::text, 'none') || ' to ' || coalesce(new.assigned_to::text, 'none')
    );
  end if;
  if tg_op = 'UPDATE' and new.status is distinct from old.status then
    insert into activity_logs (user_id, kind, detail)
    values (auth.uid(), 'status_change', 'Lead ' || new.id || ' changed from ' || old.status || ' to ' || new.status);
  end if;
  if new.status = 'Do Not Call' then
    insert into dnc_phones (phone, lead_id, reason)
    values (new.phone, new.id, coalesce(new.remarks, 'Do Not Call'))
    on conflict (phone) do update
      set lead_id = excluded.lead_id,
          reason = excluded.reason;
  end if;
  return new;
end
$$;

drop trigger if exists leads_audit_assignment on leads;
create trigger leads_audit_assignment
after insert or update of assigned_to, status, phone
on leads
for each row
execute function audit_lead_assignment();

create or replace function record_export(p_kind text, p_detail text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  insert into activity_logs (user_id, kind, detail)
  values (auth.uid(), 'export', coalesce(p_kind, 'csv') || coalesce(': ' || p_detail, ''));
end
$$;

revoke execute on function record_export(text, text) from public, anon;
grant execute on function record_export(text, text) to authenticated;

create or replace function reject_dnc_phone()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if phone_is_dnc(new.phone) and (tg_op = 'INSERT' or new.phone is distinct from old.phone) then
    raise exception 'This phone number is on the Do Not Call list';
  end if;
  return new;
end
$$;

drop trigger if exists leads_reject_dnc on leads;
create trigger leads_reject_dnc
before insert or update of phone
on leads
for each row
execute function reject_dnc_phone();

insert into dnc_phones (phone, lead_id, reason)
select phone, id, coalesce(remarks, 'Do Not Call')
from leads
where status = 'Do Not Call'
on conflict (phone) do nothing;

insert into wa_templates (slug, lang, title, body, sort_order) values
  ('intro_after_call', 'en', 'Intro after call', 'Hello {customer_name}, this is {caller_name} from {company_name}. I just called you. For any insurance queries, contact us at {official_number}.', 1),
  ('intro_after_call', 'ml', 'Intro after call', 'നമസ്കാരം {customer_name}, ഞാൻ {company_name}-ൽ നിന്ന് {caller_name}. ഇപ്പോൾ വിളിച്ചിരുന്നു. {plan_name} പ്ലാനിൻ്റെ വിവരങ്ങൾ: {plan_link}. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 1),
  ('plan_details', 'en', 'Plan details', 'Hello {customer_name}, here are the {plan_name} plan details: {plan_link}. For any insurance queries, contact us at {official_number}.', 2),
  ('plan_details', 'ml', 'Plan details', 'നമസ്കാരം {customer_name}, {plan_name} പ്ലാനിൻ്റെ വിവരങ്ങൾ: {plan_link}. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 2),
  ('brochure_link', 'en', 'Brochure link', 'Hello {customer_name}, please see the brochure here: {plan_link}. For any insurance queries, contact us at {official_number}.', 3),
  ('brochure_link', 'ml', 'Brochure link', 'നമസ്കാരം {customer_name}, ബ്രോഷർ ഇവിടെ കാണാം: {plan_link}. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 3),
  ('documents_needed', 'en', 'Documents needed', 'Hello {customer_name}, please share the documents needed for {plan_name}. For any insurance queries, contact us at {official_number}.', 4),
  ('documents_needed', 'ml', 'Documents needed', 'നമസ്കാരം {customer_name}, {plan_name} എടുക്കാൻ ആവശ്യമായ രേഖകൾ അയച്ചുതരാമോ? ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 4),
  ('premium_reminder', 'en', 'Premium reminder', 'Hello {customer_name}, this is a reminder about the premium for {plan_name}. For any insurance queries, contact us at {official_number}.', 5),
  ('premium_reminder', 'ml', 'Premium reminder', 'നമസ്കാരം {customer_name}, {plan_name} പ്രീമിയത്തെക്കുറിച്ചുള്ള ഓർമ്മപ്പെടുത്തലാണ്. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 5),
  ('followup_reminder', 'en', 'Follow-up reminder', 'Hello {customer_name}, this is a reminder about our follow-up on {followup_date}. For any insurance queries, contact us at {official_number}.', 6),
  ('followup_reminder', 'ml', 'Follow-up reminder', 'നമസ്കാരം {customer_name}, {followup_date}-ലെ ഫോളോ-അപ്പിനെക്കുറിച്ചുള്ള ഓർമ്മപ്പെടുത്തലാണ്. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 6),
  ('missed_call', 'en', 'Missed call', 'Hello {customer_name}, I tried calling you from {company_name}. Please call back when convenient. For any insurance queries, contact us at {official_number}.', 7),
  ('missed_call', 'ml', 'Missed call', 'നമസ്കാരം {customer_name}, {company_name}-ൽ നിന്ന് വിളിച്ചിരുന്നു. സൗകര്യമുള്ളപ്പോൾ തിരികെ വിളിക്കാം. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 7),
  ('thank_you', 'en', 'Thank you', 'Hello {customer_name}, thank you for your time today. For any insurance queries, contact us at {official_number}.', 8),
  ('thank_you', 'ml', 'Thank you', 'നമസ്കാരം {customer_name}, ഇന്ന് സമയം ചെലവഴിച്ചതിന് നന്ദി. ഇൻഷുറൻസ് സംബന്ധമായ ആവശ്യങ്ങൾക്ക് {official_number} എന്ന നമ്പറിൽ ബന്ധപ്പെടാം.', 8)
on conflict (slug, lang) do nothing;

-- PostgreSQL 14+ uses EXECUTE FUNCTION; older projects used EXECUTE PROCEDURE.
-- If the trigger statements above fail, they are recreated below for PROCEDURE syntax.
do $$
begin
  begin
    execute 'drop trigger if exists leads_audit_assignment on leads';
    execute 'create trigger leads_audit_assignment after insert or update of assigned_to, status, phone on leads for each row execute function audit_lead_assignment()';
  exception when others then
    execute 'drop trigger if exists leads_audit_assignment on leads';
    execute 'create trigger leads_audit_assignment after insert or update of assigned_to, status, phone on leads for each row execute procedure audit_lead_assignment()';
  end;
  begin
    execute 'drop trigger if exists leads_reject_dnc on leads';
    execute 'create trigger leads_reject_dnc before insert or update of phone on leads for each row execute function reject_dnc_phone()';
  exception when others then
    execute 'drop trigger if exists leads_reject_dnc on leads';
    execute 'create trigger leads_reject_dnc before insert or update of phone on leads for each row execute procedure reject_dnc_phone()';
  end;
end
$$;
