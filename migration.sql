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

drop function if exists record_idle_warning();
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

-- =============================================================================
-- QUP: Quarterly Target & Incentive Slabs. Safe to re-run. No drops of tables.
-- =============================================================================

alter table crm_settings add column if not exists qup_q1_start_month int not null default 1;
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'crm_settings_qup_q1_start_month_check'
      and conrelid = 'public.crm_settings'::regclass
  ) then
    alter table crm_settings
      add constraint crm_settings_qup_q1_start_month_check
      check (qup_q1_start_month in (1, 4));
  end if;
end
$$;

alter table leads add column if not exists sold_at timestamptz;
update leads
  set sold_at = coalesce(last_called, created_at, now())
  where status = 'Closed - Sold' and sold_at is null;
create index if not exists leads_assigned_sold_at_idx
  on leads (assigned_to, sold_at)
  where status = 'Closed - Sold';

create table if not exists qup_quarter_targets (
  user_id uuid not null references profiles(id) on delete cascade,
  year int not null check (year between 2020 and 2100),
  quarter int not null check (quarter between 1 and 4),
  quarterly_target numeric(14,2) not null default 0 check (quarterly_target >= 0),
  override boolean not null default false,
  updated_at timestamptz not null default now(),
  updated_by uuid references profiles(id) on delete set null,
  primary key (user_id, year, quarter)
);
create index if not exists qup_quarter_targets_period_idx
  on qup_quarter_targets (year, quarter);
create index if not exists qup_quarter_targets_updated_by_idx
  on qup_quarter_targets (updated_by);

create table if not exists qup_slabs (
  id bigint generated always as identity primary key,
  year int not null check (year between 2020 and 2100),
  quarter int not null check (quarter between 1 and 4),
  threshold_percent numeric(8,2) not null check (threshold_percent > 0),
  incentive_percent numeric(8,2) not null check (incentive_percent >= 0),
  label text not null,
  sort_order int not null default 0,
  unique (year, quarter, threshold_percent)
);
create index if not exists qup_slabs_period_idx on qup_slabs (year, quarter, threshold_percent);

create table if not exists qup_audit (
  id bigint generated always as identity primary key,
  actor uuid references profiles(id) on delete set null,
  kind text not null,
  year int,
  quarter int,
  user_id uuid references profiles(id) on delete set null,
  detail jsonb not null default '{}'::jsonb,
  at timestamptz not null default now()
);
create index if not exists qup_audit_period_idx on qup_audit (year, quarter, at desc);
create index if not exists qup_audit_user_idx on qup_audit (user_id, at desc);
create index if not exists qup_audit_actor_idx on qup_audit (actor);

alter table qup_quarter_targets enable row level security;
alter table qup_slabs enable row level security;
alter table qup_audit enable row level security;

drop policy if exists qup_targets_read on qup_quarter_targets;
create policy qup_targets_read on qup_quarter_targets
  for select to authenticated
  using ((select is_admin()) or (user_id = (select auth.uid()) and (select is_active())));

drop policy if exists qup_targets_admin on qup_quarter_targets;
create policy qup_targets_admin on qup_quarter_targets
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists qup_slabs_read on qup_slabs;
create policy qup_slabs_read on qup_slabs
  for select to authenticated
  using ((select is_active()));

drop policy if exists qup_slabs_admin on qup_slabs;
create policy qup_slabs_admin on qup_slabs
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists qup_audit_admin_read on qup_audit;
create policy qup_audit_admin_read on qup_audit
  for select to authenticated
  using ((select is_admin()));

drop policy if exists qup_audit_admin_insert on qup_audit;
create policy qup_audit_admin_insert on qup_audit
  for insert to authenticated
  with check ((select is_admin()));

grant select, insert, update, delete on table qup_quarter_targets to authenticated;
grant select, insert, update, delete on table qup_slabs to authenticated;
grant select, insert on table qup_audit to authenticated;
grant usage, select on all sequences in schema public to authenticated;

grant select, insert, update, delete on table qup_quarter_targets to service_role;
grant select, insert, update, delete on table qup_slabs to service_role;
grant select, insert, update, delete on table qup_audit to service_role;
grant usage, select on all sequences in schema public to service_role;

create or replace function qup_q1_start_month()
returns int
language sql
stable
security invoker
set search_path = public
as $$
  select case
    when coalesce((select qup_q1_start_month from crm_settings where id = 1), 1) = 4 then 4
    else 1
  end
$$;

create or replace function qup_month_starts(p_year int, p_quarter int)
returns date[]
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  start_month int;
  months date[] := '{}';
  i int;
  abs_month int;
  y int;
  m int;
begin
  if p_year is null or p_quarter is null or p_quarter < 1 or p_quarter > 4 then
    raise exception 'Choose a valid quarter';
  end if;
  start_month := qup_q1_start_month() + ((p_quarter - 1) * 3);
  for i in 0..2 loop
    abs_month := start_month + i;
    y := p_year + ((abs_month - 1) / 12);
    m := ((abs_month - 1) % 12) + 1;
    months := months || make_date(y, m, 1);
  end loop;
  return months;
end
$$;

create or replace function qup_current_period()
returns table(year int, quarter int)
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  today date := ist_today();
  start_month int := qup_q1_start_month();
  shifted int;
begin
  shifted := extract(month from today)::int - start_month;
  if shifted < 0 then
    year := extract(year from today)::int - 1;
    shifted := shifted + 12;
  else
    year := extract(year from today)::int;
  end if;
  quarter := (shifted / 3) + 1;
  return next;
end
$$;

create or replace function qup_default_slabs()
returns table(threshold_percent numeric, incentive_percent numeric, label text, sort_order int)
language sql
immutable
as $$
  values
    (100::numeric, 5::numeric, '100%', 1),
    (120::numeric, 8::numeric, '120%', 2),
    (140::numeric, 12::numeric, '140%', 3)
$$;

drop function if exists log_call(bigint, text, date, numeric, text, time, text, text);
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
    last_called = now(),
    sold_at = case
      when p_status = 'Closed - Sold' and lead_row.status is distinct from 'Closed - Sold' then now()
      when p_status = 'Closed - Sold' then coalesce(lead_row.sold_at, now())
      else null
    end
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

create or replace function get_qup(p_user uuid, p_year int, p_quarter int)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  months date[];
  month_rows jsonb := '[]'::jsonb;
  slab_rows jsonb := '[]'::jsonb;
  m date;
  monthly_target numeric := 0;
  monthly_achieved numeric := 0;
  quarterly_target numeric := 0;
  quarterly_achieved numeric := 0;
  month_sum numeric := 0;
  override_target boolean := false;
  stored_quarter numeric := 0;
  achievement numeric := 0;
  active_threshold numeric := null;
  active_incentive numeric := 0;
  estimated numeric := 0;
  current_month date := date_trunc('month', ist_today())::date;
  this_month_target numeric := 0;
  this_month_achieved numeric := 0;
  slab record;
  slabs_found boolean := false;
  fallback_year int;
  fallback_quarter int;
begin
  if auth.uid() is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if p_user is null then
    raise exception 'Choose a telecaller';
  end if;
  if not is_admin() and p_user is distinct from auth.uid() then
    raise exception 'Not allowed';
  end if;

  months := qup_month_starts(p_year, p_quarter);
  if not is_admin() then
    if months[3] < date_trunc('month', timezone('Asia/Kolkata', coalesce((select joined_at from profiles where id = p_user), now())))::date then
      raise exception 'This quarter is before your joining month';
    end if;
  end if;

  foreach m in array months loop
    monthly_target := 0;
    select coalesce(target_premium, 0) into monthly_target
    from caller_targets
    where user_id = p_user and period_month = m;
    if not found then monthly_target := 0; end if;

    select coalesce(sum(premium), 0) into monthly_achieved
    from leads
    where assigned_to = p_user
      and status = 'Closed - Sold'
      and (timezone('Asia/Kolkata', coalesce(sold_at, last_called, created_at)))::date >= m
      and (timezone('Asia/Kolkata', coalesce(sold_at, last_called, created_at)))::date < (m + interval '1 month')::date;

    month_sum := month_sum + monthly_target;
    quarterly_achieved := quarterly_achieved + monthly_achieved;
    if m = current_month then
      this_month_target := monthly_target;
      this_month_achieved := monthly_achieved;
    end if;

    month_rows := month_rows || jsonb_build_array(jsonb_build_object(
      'period_month', m,
      'target', monthly_target,
      'achieved', monthly_achieved,
      'gap', greatest(0, monthly_target - monthly_achieved)
    ));
  end loop;

  select t.quarterly_target, t.override into stored_quarter, override_target
  from qup_quarter_targets t
  where t.user_id = p_user and t.year = p_year and t.quarter = p_quarter;
  if found and override_target then
    quarterly_target := stored_quarter;
  else
    quarterly_target := month_sum;
    override_target := false;
  end if;

  if quarterly_target > 0 then
    achievement := round((quarterly_achieved / quarterly_target) * 100, 2);
  else
    achievement := 0;
  end if;

  select exists(
    select 1 from qup_slabs s where s.year = p_year and s.quarter = p_quarter
  ) into slabs_found;

  if slabs_found then
    for slab in
      select threshold_percent, incentive_percent, label, sort_order
      from qup_slabs
      where year = p_year and quarter = p_quarter
      order by threshold_percent, sort_order
    loop
      if quarterly_target > 0 and achievement >= slab.threshold_percent then
        active_threshold := slab.threshold_percent;
        active_incentive := slab.incentive_percent;
      end if;
      slab_rows := slab_rows || jsonb_build_array(jsonb_build_object(
        'threshold_percent', slab.threshold_percent,
        'incentive_percent', slab.incentive_percent,
        'label', slab.label,
        'payout', round(quarterly_achieved * (slab.incentive_percent / 100), 2),
        'unlock_amount', case
          when quarterly_target > 0 then round(quarterly_target * (slab.threshold_percent / 100), 2)
          else 0
        end,
        'amount_needed', case
          when quarterly_target > 0 then greatest(0, round(quarterly_target * (slab.threshold_percent / 100) - quarterly_achieved, 2))
          else 0
        end
      ));
    end loop;
  else
    select s.year, s.quarter into fallback_year, fallback_quarter
    from qup_slabs s
    where (s.year < p_year) or (s.year = p_year and s.quarter < p_quarter)
    order by s.year desc, s.quarter desc
    limit 1;

    if fallback_year is not null then
      for slab in
        select threshold_percent, incentive_percent, label, sort_order
        from qup_slabs
        where year = fallback_year and quarter = fallback_quarter
        order by threshold_percent, sort_order
      loop
        if quarterly_target > 0 and achievement >= slab.threshold_percent then
          active_threshold := slab.threshold_percent;
          active_incentive := slab.incentive_percent;
        end if;
        slab_rows := slab_rows || jsonb_build_array(jsonb_build_object(
          'threshold_percent', slab.threshold_percent,
          'incentive_percent', slab.incentive_percent,
          'label', slab.label,
          'payout', round(quarterly_achieved * (slab.incentive_percent / 100), 2),
          'unlock_amount', case
            when quarterly_target > 0 then round(quarterly_target * (slab.threshold_percent / 100), 2)
            else 0
          end,
          'amount_needed', case
            when quarterly_target > 0 then greatest(0, round(quarterly_target * (slab.threshold_percent / 100) - quarterly_achieved, 2))
            else 0
          end
        ));
      end loop;
    else
      for slab in select * from qup_default_slabs() loop
        if quarterly_target > 0 and achievement >= slab.threshold_percent then
          active_threshold := slab.threshold_percent;
          active_incentive := slab.incentive_percent;
        end if;
        slab_rows := slab_rows || jsonb_build_array(jsonb_build_object(
          'threshold_percent', slab.threshold_percent,
          'incentive_percent', slab.incentive_percent,
          'label', slab.label,
          'payout', round(quarterly_achieved * (slab.incentive_percent / 100), 2),
          'unlock_amount', case
            when quarterly_target > 0 then round(quarterly_target * (slab.threshold_percent / 100), 2)
            else 0
          end,
          'amount_needed', case
            when quarterly_target > 0 then greatest(0, round(quarterly_target * (slab.threshold_percent / 100) - quarterly_achieved, 2))
            else 0
          end
        ));
      end loop;
    end if;
  end if;

  if active_threshold is not null then
    estimated := round(quarterly_achieved * (active_incentive / 100), 2);
  end if;

  if current_month < months[1] or current_month > months[3] then
    this_month_target := (month_rows->0->>'target')::numeric;
    this_month_achieved := (month_rows->0->>'achieved')::numeric;
    current_month := months[1];
  end if;

  return jsonb_build_object(
    'user_id', p_user,
    'year', p_year,
    'quarter', p_quarter,
    'q1_start_month', qup_q1_start_month(),
    'months', month_rows,
    'current_month', current_month,
    'monthly_target', this_month_target,
    'monthly_achieved', this_month_achieved,
    'monthly_gap', greatest(0, this_month_target - this_month_achieved),
    'quarterly_target', quarterly_target,
    'quarterly_achieved', quarterly_achieved,
    'quarterly_gap', greatest(0, quarterly_target - quarterly_achieved),
    'quarterly_override', override_target,
    'month_sum', month_sum,
    'achievement_percent', achievement,
    'active_threshold', active_threshold,
    'active_incentive_percent', active_incentive,
    'estimated_incentive', estimated,
    'slabs', slab_rows,
    'slabs_persisted', slabs_found
  );
end
$$;

create or replace function save_qup_targets(
  p_user uuid,
  p_year int,
  p_quarter int,
  p_month_targets numeric[],
  p_quarterly_target numeric,
  p_override boolean
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  months date[];
  i int;
  month_sum numeric := 0;
  target_value numeric;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_user is null then
    raise exception 'Choose a telecaller';
  end if;
  if not exists (select 1 from profiles where id = p_user and role = 'caller') then
    raise exception 'Choose a telecaller';
  end if;
  months := qup_month_starts(p_year, p_quarter);
  if p_month_targets is null or array_length(p_month_targets, 1) is distinct from 3 then
    raise exception 'Enter three monthly targets';
  end if;

  for i in 1..3 loop
    target_value := coalesce(p_month_targets[i], 0);
    if target_value < 0 then
      raise exception 'Targets cannot be negative';
    end if;
    month_sum := month_sum + target_value;
    insert into caller_targets (user_id, period_month, target_calls, target_sold, target_premium)
    values (p_user, months[i], 0, 0, target_value)
    on conflict (user_id, period_month) do update
      set target_premium = excluded.target_premium;
  end loop;

  if coalesce(p_override, false) then
    if coalesce(p_quarterly_target, 0) < 0 then
      raise exception 'Targets cannot be negative';
    end if;
    target_value := coalesce(p_quarterly_target, 0);
  else
    target_value := month_sum;
  end if;

  insert into qup_quarter_targets (user_id, year, quarter, quarterly_target, override, updated_at, updated_by)
  values (p_user, p_year, p_quarter, target_value, coalesce(p_override, false), now(), auth.uid())
  on conflict (user_id, year, quarter) do update
    set quarterly_target = excluded.quarterly_target,
        override = excluded.override,
        updated_at = now(),
        updated_by = auth.uid();

  insert into qup_audit (actor, kind, year, quarter, user_id, detail)
  values (
    auth.uid(), 'targets', p_year, p_quarter, p_user,
    jsonb_build_object(
      'month_targets', to_jsonb(p_month_targets),
      'quarterly_target', target_value,
      'override', coalesce(p_override, false)
    )
  );

  return get_qup(p_user, p_year, p_quarter);
end
$$;

create or replace function save_qup_slabs(p_year int, p_quarter int, p_slabs jsonb)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  item jsonb;
  threshold numeric;
  incentive numeric;
  slab_label text;
  seen numeric[] := '{}';
  idx int := 0;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_year is null or p_quarter is null or p_quarter < 1 or p_quarter > 4 then
    raise exception 'Choose a valid quarter';
  end if;
  if p_slabs is null or jsonb_typeof(p_slabs) <> 'array' or jsonb_array_length(p_slabs) < 1 then
    raise exception 'Add at least one incentive slab';
  end if;

  delete from qup_slabs where year = p_year and quarter = p_quarter;

  for item in select value from jsonb_array_elements(p_slabs)
  loop
    idx := idx + 1;
    threshold := coalesce((item->>'threshold_percent')::numeric, 0);
    incentive := coalesce((item->>'incentive_percent')::numeric, 0);
    slab_label := coalesce(nullif(trim(item->>'label'), ''), threshold::text || '%');
    if threshold <= 0 then
      raise exception 'Slab threshold must be greater than 0';
    end if;
    if incentive < 0 then
      raise exception 'Incentive percent cannot be negative';
    end if;
    if threshold = any(seen) then
      raise exception 'Each slab threshold must be unique';
    end if;
    seen := seen || threshold;
    insert into qup_slabs (year, quarter, threshold_percent, incentive_percent, label, sort_order)
    values (p_year, p_quarter, threshold, incentive, slab_label, idx);
  end loop;

  insert into qup_audit (actor, kind, year, quarter, detail)
  values (auth.uid(), 'slabs', p_year, p_quarter, jsonb_build_object('slabs', p_slabs));

  return jsonb_build_object('year', p_year, 'quarter', p_quarter, 'saved', idx);
end
$$;

create or replace function save_qup_calendar(p_q1_start_month int)
returns int
language plpgsql
security invoker
set search_path = public
as $$
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_q1_start_month not in (1, 4) then
    raise exception 'Q1 must start in January or April';
  end if;
  update crm_settings
    set qup_q1_start_month = p_q1_start_month, updated_at = now()
    where id = 1;
  insert into qup_audit (actor, kind, detail)
  values (auth.uid(), 'calendar', jsonb_build_object('q1_start_month', p_q1_start_month));
  return p_q1_start_month;
end
$$;

revoke execute on function qup_q1_start_month() from public, anon;
revoke execute on function qup_month_starts(int, int) from public, anon;
revoke execute on function qup_current_period() from public, anon;
revoke execute on function qup_default_slabs() from public, anon;
revoke execute on function get_qup(uuid, int, int) from public, anon;
revoke execute on function save_qup_targets(uuid, int, int, numeric[], numeric, boolean) from public, anon;
revoke execute on function save_qup_slabs(int, int, jsonb) from public, anon;
revoke execute on function save_qup_calendar(int) from public, anon;

grant execute on function qup_q1_start_month() to authenticated;
grant execute on function qup_month_starts(int, int) to authenticated;
grant execute on function qup_current_period() to authenticated;
grant execute on function qup_default_slabs() to authenticated;
grant execute on function get_qup(uuid, int, int) to authenticated;
grant execute on function save_qup_targets(uuid, int, int, numeric[], numeric, boolean) to authenticated;
grant execute on function save_qup_slabs(int, int, jsonb) to authenticated;
grant execute on function save_qup_calendar(int) to authenticated;

grant execute on function get_qup(uuid, int, int) to service_role;
grant execute on function save_qup_targets(uuid, int, int, numeric[], numeric, boolean) to service_role;
grant execute on function save_qup_slabs(int, int, jsonb) to service_role;
grant execute on function save_qup_calendar(int) to service_role;

insert into qup_slabs (year, quarter, threshold_percent, incentive_percent, label, sort_order)
select p.year, p.quarter, d.threshold_percent, d.incentive_percent, d.label, d.sort_order
from qup_current_period() p
cross join qup_default_slabs() d
on conflict (year, quarter, threshold_percent) do nothing;

-- =============================================================================
-- Telecaller panel: presence, ownership lock, queue, profile, joined month.
-- =============================================================================

alter table profiles add column if not exists joined_at timestamptz not null default now();
alter table profiles add column if not exists photo_url text;
update profiles p
set joined_at = src.joined
from (
  select p2.id,
    least(
      p2.joined_at,
      coalesce((select min(a.login_at) from attendance a where a.user_id = p2.id), p2.joined_at),
      coalesce((select min(c.at) from calls c where c.caller = p2.id), p2.joined_at)
    ) as joined
  from profiles p2
) src
where p.id = src.id
  and src.joined < p.joined_at;

alter table attendance add column if not exists working_seconds int not null default 0;
alter table attendance add column if not exists presence text not null default 'offline';

create table if not exists caller_presence (
  user_id uuid primary key references profiles(id) on delete cascade,
  work_date date not null,
  online boolean not null default false,
  last_active_at timestamptz not null default now(),
  working_seconds int not null default 0,
  tick_at timestamptz not null default now()
);

alter table caller_presence enable row level security;

drop policy if exists presence_own on caller_presence;
create policy presence_own on caller_presence
  for all to authenticated
  using (user_id = (select auth.uid()) and (select is_active()))
  with check (user_id = (select auth.uid()) and (select is_active()));

drop policy if exists presence_admin on caller_presence;
create policy presence_admin on caller_presence
  for select to authenticated
  using ((select is_admin()));

grant select, insert, update, delete on table caller_presence to authenticated;
grant select, insert, update, delete on table caller_presence to service_role;

create or replace function lock_profile_username()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null and not is_admin() then
    if new.username is distinct from old.username then
      raise exception 'Username cannot be changed';
    end if;
    if new.joined_at is distinct from old.joined_at then
      raise exception 'Joining date cannot be changed';
    end if;
    if new.role is distinct from old.role then
      raise exception 'Role cannot be changed';
    end if;
    if new.active is distinct from old.active then
      raise exception 'Account status cannot be changed';
    end if;
    if new.full_name is distinct from old.full_name then
      raise exception 'Name cannot be changed from the telecaller profile';
    end if;
    if new.phone is distinct from old.phone then
      raise exception 'Phone cannot be changed from the telecaller profile';
    end if;
  end if;
  return new;
end
$$;

drop trigger if exists profiles_lock_username on profiles;
create trigger profiles_lock_username
before update on profiles
for each row
execute function lock_profile_username();

create or replace function lock_lead_owner()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  if tg_op = 'INSERT' and not is_admin() then
    new.assigned_to := auth.uid();
  end if;
  if tg_op = 'UPDATE' and not is_admin() and new.assigned_to is distinct from old.assigned_to then
    raise exception 'Lead ownership is locked to the assigned telecaller';
  end if;
  if tg_op = 'UPDATE' and not is_admin() and old.assigned_to is distinct from auth.uid() then
    raise exception 'Not your lead';
  end if;
  return new;
end
$$;

drop trigger if exists leads_lock_owner on leads;
create trigger leads_lock_owner
before insert or update on leads
for each row
execute function lock_lead_owner();

drop policy if exists p_self_update on profiles;
create policy p_self_update on profiles
  for update to authenticated
  using (id = (select auth.uid()) and (select is_active()))
  with check (id = (select auth.uid()) and (select is_active()));

create or replace function add_reference_lead(p_name text, p_phone text, p_product text)
returns leads
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec leads%rowtype;
  phone text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if length(phone) = 12 and phone like '91%' then phone := substr(phone, 3); end if;
  if phone !~ '^\d{10}$' then
    raise exception 'Enter a valid 10-digit phone number';
  end if;
  if phone_is_dnc(phone) then
    raise exception 'This phone number is on the Do Not Call list';
  end if;
  insert into leads (name, phone, product, assigned_to, status, source)
  values (nullif(trim(p_name), ''), phone, nullif(trim(p_product), ''), uid, 'New', 'reference')
  returning * into rec;
  return rec;
end
$$;

create or replace function get_caller_queue()
returns table (
  id bigint,
  name text,
  phone text,
  product text,
  status text,
  follow_up date,
  remarks text,
  lead_type text,
  queue_rank int
)
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  today date := ist_today();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  return query
  select q.id, q.name, q.phone, q.product, q.status, q.follow_up, q.remarks, q.lead_type, q.queue_rank
  from (
    select l.id, l.name, l.phone, l.product, l.status, l.follow_up, l.remarks,
      case
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then 'Follow-up'
        when l.status in ('No Answer','Busy') and l.last_called is not null
          and (timezone('Asia/Kolkata', l.last_called))::date = today - 1 then 'Not Attending'
        when l.status = 'New' then 'Fresh'
        else null
      end as lead_type,
      case
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then 1
        when l.status in ('No Answer','Busy') and l.last_called is not null
          and (timezone('Asia/Kolkata', l.last_called))::date = today - 1 then 2
        when l.status = 'New' then 3
        else 9
      end as queue_rank
    from leads l
    where l.assigned_to = uid
  ) q
  where q.lead_type is not null
  order by q.queue_rank, q.follow_up nulls last, q.id;
end
$$;

create or replace function heartbeat_presence(p_active boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  timeout_min int := 15;
  rec caller_presence%rowtype;
  elapsed int := 0;
  today date := ist_today();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  select coalesce(idle_timeout_min, 15) into timeout_min from crm_settings where id = 1;

  insert into caller_presence (user_id, work_date, online, last_active_at, working_seconds, tick_at)
  values (uid, today, true, now(), 0, now())
  on conflict (user_id) do nothing;

  select * into rec from caller_presence where user_id = uid for update;
  if rec.work_date is distinct from today then
    rec.work_date := today;
    rec.working_seconds := 0;
    rec.online := true;
    rec.tick_at := now();
    rec.last_active_at := now();
  end if;

  if rec.online and rec.tick_at is not null then
    elapsed := greatest(0, floor(extract(epoch from (now() - rec.tick_at)))::int);
    if rec.last_active_at < now() - make_interval(mins => timeout_min) then
      elapsed := 0;
      rec.online := false;
    elsif elapsed > timeout_min * 60 then
      elapsed := timeout_min * 60;
    end if;
  end if;

  if rec.online then
    rec.working_seconds := rec.working_seconds + elapsed;
  end if;

  if p_active then
    rec.online := true;
    rec.last_active_at := now();
  else
    rec.online := false;
  end if;

  rec.tick_at := now();
  rec.work_date := today;

  update caller_presence set
    work_date = rec.work_date,
    online = rec.online,
    last_active_at = rec.last_active_at,
    working_seconds = rec.working_seconds,
    tick_at = rec.tick_at
  where user_id = uid;

  update attendance
    set working_seconds = rec.working_seconds,
        presence = case when rec.online then 'online' else 'offline' end,
        last_active_at = rec.last_active_at
    where user_id = uid and work_date = today;

  return jsonb_build_object(
    'online', rec.online,
    'working_seconds', rec.working_seconds,
    'idle_timeout_min', timeout_min,
    'last_active_at', rec.last_active_at
  );
end
$$;

create or replace function update_own_profile(p_photo_url text)
returns profiles
language plpgsql
security invoker
set search_path = public
as $$
declare
  rec profiles%rowtype;
begin
  if auth.uid() is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  update profiles
    set photo_url = nullif(trim(p_photo_url), '')
    where id = auth.uid()
    returning * into rec;
  return rec;
end
$$;

revoke execute on function add_reference_lead(text, text, text) from public, anon;
revoke execute on function get_caller_queue() from public, anon;
revoke execute on function heartbeat_presence(boolean) from public, anon;
revoke execute on function update_own_profile(text) from public, anon;
grant execute on function add_reference_lead(text, text, text) to authenticated;
grant execute on function get_caller_queue() to authenticated;
grant execute on function heartbeat_presence(boolean) to authenticated;
grant execute on function update_own_profile(text) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('avatars', 'avatars', true, 1048576, array['image/jpeg','image/png','image/webp'])
on conflict (id) do nothing;

drop policy if exists avatars_read on storage.objects;
create policy avatars_read on storage.objects
  for select to public
  using (bucket_id = 'avatars');

drop policy if exists avatars_insert on storage.objects;
create policy avatars_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists avatars_update on storage.objects;
create policy avatars_update on storage.objects
  for update to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop policy if exists avatars_delete on storage.objects;
create policy avatars_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'avatars' and (storage.foldername(name))[1] = (select auth.uid())::text);

drop function if exists log_call(bigint, text, date, numeric, text, time, text, text);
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
    'New','No Answer','Busy','Connected','Interested','Follow Up',
    'Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call'
  ];
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if p_status is null or not (p_status = any(allowed)) then
    raise exception 'Choose a valid outcome';
  end if;
  if p_status in ('Follow Up', 'Interested') and p_follow is null then
    raise exception 'Choose a follow-up date';
  end if;
  if not is_admin() and nullif(trim(coalesce(p_remarks, '')), '') is null then
    raise exception 'Enter a note describing what the customer said';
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
    last_called = now(),
    last_activity_at = now(),
    sold_at = case
      when p_status = 'Closed - Sold' and lead_row.status is distinct from 'Closed - Sold' then now()
      when p_status = 'Closed - Sold' then coalesce(lead_row.sold_at, now())
      else null
    end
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

do $$
begin
  begin
    execute 'drop trigger if exists profiles_lock_username on profiles';
    execute 'create trigger profiles_lock_username before update on profiles for each row execute function lock_profile_username()';
  exception when others then
    execute 'drop trigger if exists profiles_lock_username on profiles';
    execute 'create trigger profiles_lock_username before update on profiles for each row execute procedure lock_profile_username()';
  end;
  begin
    execute 'drop trigger if exists leads_lock_owner on leads';
    execute 'create trigger leads_lock_owner before insert or update on leads for each row execute function lock_lead_owner()';
  exception when others then
    execute 'drop trigger if exists leads_lock_owner on leads';
    execute 'create trigger leads_lock_owner before insert or update on leads for each row execute procedure lock_lead_owner()';
  end;
end
$$;

-- =============================================================================
-- Bulk lead pool, assignment, and unattended recycle.
-- =============================================================================

alter table leads alter column place drop not null;
alter table leads alter column product drop not null;
alter table leads add column if not exists assigned_at timestamptz;
alter table leads add column if not exists is_reclaimed boolean not null default false;
alter table leads add column if not exists last_assigned_to uuid references profiles(id) on delete set null;
alter table leads add column if not exists last_activity_at timestamptz;
alter table leads add column if not exists reclaimed_at timestamptz;

alter table crm_settings add column if not exists unattended_recycle_days int not null default 3;
alter table crm_settings drop constraint if exists crm_settings_unattended_recycle_days_check;
alter table crm_settings add constraint crm_settings_unattended_recycle_days_check
  check (unattended_recycle_days between 3 and 5);

alter table leads disable trigger leads_lock_owner;
update leads
set assigned_at = coalesce(assigned_at, created_at, now())
where assigned_to is not null and assigned_at is null;

update leads
set last_activity_at = coalesce(last_activity_at, last_called, created_at, now())
where last_activity_at is null;
alter table leads enable trigger leads_lock_owner;

create index if not exists leads_unassigned_pool_idx
  on leads (created_at desc)
  where assigned_to is null;
create index if not exists leads_assigned_at_idx
  on leads (assigned_to, assigned_at)
  where assigned_to is not null;

create or replace function stamp_lead_assignment()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'INSERT' then
    if new.assigned_to is not null then
      new.assigned_at := coalesce(new.assigned_at, now());
    end if;
    new.last_activity_at := coalesce(new.last_activity_at, now());
    return new;
  end if;
  if new.assigned_to is distinct from old.assigned_to then
    if new.assigned_to is not null then
      new.assigned_at := now();
      new.is_reclaimed := false;
      if new.status = 'Unassigned' then
        new.status := 'New';
      end if;
    else
      new.last_assigned_to := old.assigned_to;
      new.assigned_at := null;
    end if;
  end if;
  if new.last_called is distinct from old.last_called then
    new.last_activity_at := now();
  end if;
  return new;
end
$$;

drop trigger if exists leads_stamp_assignment on leads;
create trigger leads_stamp_assignment
before insert or update on leads
for each row
execute function stamp_lead_assignment();

create or replace function lead_is_protected_from_recycle(p_lead leads)
returns boolean
language sql
stable
as $$
  select
    p_lead.last_called is not null
    or p_lead.follow_up is not null
    or nullif(trim(coalesce(p_lead.remarks, '')), '') is not null
    or p_lead.status not in ('New', 'Unassigned')
    or exists (select 1 from calls c where c.lead_id = p_lead.id)
$$;

create or replace function recycle_unattended_leads()
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  recycle_days int := 3;
  recycled int := 0;
begin
  if auth.uid() is not null and not is_admin() then
    raise exception 'Admin only';
  end if;
  select coalesce(unattended_recycle_days, 3) into recycle_days from crm_settings where id = 1;

  update leads l
  set
    last_assigned_to = l.assigned_to,
    assigned_to = null,
    assigned_at = null,
    status = 'Unassigned',
    is_reclaimed = true,
    reclaimed_at = now()
  where l.assigned_to is not null
    and coalesce(l.assigned_at, l.created_at) < now() - make_interval(days => recycle_days)
    and not lead_is_protected_from_recycle(l);

  get diagnostics recycled = row_count;
  return recycled;
end
$$;

create or replace function assign_leads(p_ids bigint[], p_user uuid)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  updated int := 0;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_user is null or not exists (select 1 from profiles where id = p_user and role = 'caller' and active) then
    raise exception 'Choose an active telecaller';
  end if;
  if p_ids is null or array_length(p_ids, 1) is null then
    raise exception 'Select at least one lead';
  end if;
  update leads
  set assigned_to = p_user
  where id = any(p_ids);
  get diagnostics updated = row_count;
  return updated;
end
$$;

create or replace function reclaim_leads(p_ids bigint[])
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  updated int := 0;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_ids is null or array_length(p_ids, 1) is null then
    raise exception 'Select at least one lead';
  end if;
  update leads
  set
    last_assigned_to = assigned_to,
    assigned_to = null,
    assigned_at = null,
    status = case when status in ('Closed - Sold', 'Do Not Call') then status else 'Unassigned' end,
    is_reclaimed = true,
    reclaimed_at = now()
  where id = any(p_ids)
    and assigned_to is not null
    and status not in ('Closed - Sold', 'Do Not Call');
  get diagnostics updated = row_count;
  return updated;
end
$$;

create or replace function import_pool_leads(p_rows jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  item jsonb;
  v_name text;
  v_phone text;
  v_place text;
  v_product text;
  v_id bigint;
  inserted int := 0;
  duplicates int := 0;
  invalid int := 0;
  inserted_ids bigint[] := '{}';
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'No rows to import';
  end if;

  for item in select value from jsonb_array_elements(p_rows)
  loop
    v_name := nullif(trim(coalesce(item->>'name', '')), '');
    v_phone := regexp_replace(coalesce(item->>'phone', ''), '\D', '', 'g');
    if length(v_phone) = 12 and v_phone like '91%' then
      v_phone := substr(v_phone, 3);
    end if;
    if length(v_phone) = 11 and v_phone like '0%' then
      v_phone := substr(v_phone, 2);
    end if;
    v_place := nullif(trim(coalesce(item->>'place', '')), '');
    v_product := nullif(trim(coalesce(item->>'product', '')), '');

    if v_name is null or v_phone !~ '^\d{10}$' then
      invalid := invalid + 1;
      continue;
    end if;
    if phone_is_dnc(v_phone) or exists (select 1 from leads where phone = v_phone) then
      duplicates := duplicates + 1;
      continue;
    end if;

    begin
      insert into leads (name, phone, place, product, assigned_to, status, source, is_reclaimed)
      values (v_name, v_phone, v_place, v_product, null, 'New', 'import', false)
      returning id into v_id;
      inserted := inserted + 1;
      inserted_ids := inserted_ids || v_id;
    exception when unique_violation then
      duplicates := duplicates + 1;
    end;
  end loop;

  return jsonb_build_object(
    'inserted', inserted,
    'duplicates', duplicates,
    'invalid', invalid,
    'ids', to_jsonb(inserted_ids)
  );
end
$$;

revoke execute on function stamp_lead_assignment() from public, anon, authenticated;
revoke execute on function lead_is_protected_from_recycle(leads) from public, anon, authenticated;
revoke execute on function recycle_unattended_leads() from public, anon;
revoke execute on function assign_leads(bigint[], uuid) from public, anon;
revoke execute on function reclaim_leads(bigint[]) from public, anon;
revoke execute on function import_pool_leads(jsonb) from public, anon;
grant execute on function recycle_unattended_leads() to authenticated;
grant execute on function assign_leads(bigint[], uuid) to authenticated;
grant execute on function reclaim_leads(bigint[]) to authenticated;
grant execute on function import_pool_leads(jsonb) to authenticated;
grant execute on function recycle_unattended_leads() to service_role;
grant execute on function assign_leads(bigint[], uuid) to service_role;
grant execute on function reclaim_leads(bigint[]) to service_role;
grant execute on function import_pool_leads(jsonb) to service_role;

do $$
begin
  begin
    execute 'drop trigger if exists leads_stamp_assignment on leads';
    execute 'create trigger leads_stamp_assignment before insert or update on leads for each row execute function stamp_lead_assignment()';
  exception when others then
    execute 'drop trigger if exists leads_stamp_assignment on leads';
    execute 'create trigger leads_stamp_assignment before insert or update on leads for each row execute procedure stamp_lead_assignment()';
  end;
  begin
    create extension if not exists pg_cron;
    perform cron.unschedule(jobid) from cron.job where jobname = 'recycle-unattended-leads';
    perform cron.schedule('recycle-unattended-leads', '15 * * * *', 'select public.recycle_unattended_leads()');
  exception when others then
    null;
  end;
end
$$;

-- =============================================================================
-- QVP aliases, break allowance, weekly staff reports.
-- Existing qup_* tables and RPCs stay in place so saved targets keep working.
-- =============================================================================

alter table crm_settings add column if not exists allowed_break_minutes int not null default 90;
alter table crm_settings drop constraint if exists crm_settings_allowed_break_minutes_check;
alter table crm_settings add constraint crm_settings_allowed_break_minutes_check
  check (allowed_break_minutes between 15 and 240);

alter table profiles add column if not exists allowed_break_minutes int;
alter table profiles drop constraint if exists profiles_allowed_break_minutes_check;
alter table profiles add constraint profiles_allowed_break_minutes_check
  check (allowed_break_minutes is null or allowed_break_minutes between 15 and 240);

alter table caller_presence add column if not exists on_break boolean not null default false;
alter table caller_presence add column if not exists break_started_at timestamptz;
alter table caller_presence add column if not exists break_seconds int not null default 0;
alter table caller_presence add column if not exists break_warned boolean not null default false;

alter table attendance add column if not exists break_seconds int not null default 0;
alter table attendance add column if not exists excess_break_seconds int not null default 0;
alter table attendance add column if not exists break_limit_hit boolean not null default false;

create table if not exists break_sessions (
  id bigint generated always as identity primary key,
  user_id uuid not null references profiles(id) on delete cascade,
  work_date date not null,
  started_at timestamptz not null default now(),
  ended_at timestamptz,
  duration_seconds int not null default 0
);
create index if not exists break_sessions_user_date_idx on break_sessions (user_id, work_date desc);
create index if not exists break_sessions_open_idx on break_sessions (user_id) where ended_at is null;

alter table break_sessions enable row level security;
drop policy if exists break_sessions_own on break_sessions;
create policy break_sessions_own on break_sessions
  for select to authenticated
  using (user_id = (select auth.uid()) and (select is_active()));
drop policy if exists break_sessions_admin on break_sessions;
create policy break_sessions_admin on break_sessions
  for select to authenticated
  using ((select is_admin()));

grant select on table break_sessions to authenticated;
grant select, insert, update, delete on table break_sessions to service_role;

create or replace function allowed_break_for(p_user uuid)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select allowed_break_minutes from profiles where id = p_user),
    (select allowed_break_minutes from crm_settings where id = 1),
    90
  );
$$;

create or replace function sync_break_attendance(p_user uuid, p_break_seconds int)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  allowed int := allowed_break_for(p_user);
  excess int := greatest(0, p_break_seconds - allowed * 60);
begin
  update attendance
    set break_seconds = p_break_seconds,
        excess_break_seconds = excess,
        break_limit_hit = excess > 0
    where user_id = p_user and work_date = ist_today();
end
$$;

create or replace function heartbeat_presence(p_active boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  timeout_min int := 15;
  rec caller_presence%rowtype;
  elapsed int := 0;
  today date := ist_today();
  allowed int := 90;
  excess int := 0;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  select coalesce(idle_timeout_min, 15) into timeout_min from crm_settings where id = 1;
  allowed := allowed_break_for(uid);

  insert into caller_presence (user_id, work_date, online, last_active_at, working_seconds, tick_at)
  values (uid, today, true, now(), 0, now())
  on conflict (user_id) do nothing;

  select * into rec from caller_presence where user_id = uid for update;
  if rec.work_date is distinct from today then
    rec.work_date := today;
    rec.working_seconds := 0;
    rec.break_seconds := 0;
    rec.break_warned := false;
    rec.on_break := false;
    rec.break_started_at := null;
    rec.online := true;
    rec.tick_at := now();
    rec.last_active_at := now();
  end if;

  if rec.tick_at is not null then
    elapsed := greatest(0, floor(extract(epoch from (now() - rec.tick_at)))::int);
  end if;

  if rec.on_break then
    rec.break_seconds := rec.break_seconds + elapsed;
    rec.online := false;
  elsif rec.online then
    if rec.last_active_at < now() - make_interval(mins => timeout_min) then
      elapsed := 0;
      rec.online := false;
    elsif elapsed > timeout_min * 60 then
      elapsed := timeout_min * 60;
    end if;
    rec.working_seconds := rec.working_seconds + elapsed;
  end if;

  if rec.on_break then
    rec.online := false;
  elsif p_active then
    rec.online := true;
    rec.last_active_at := now();
  else
    rec.online := false;
  end if;

  rec.tick_at := now();
  rec.work_date := today;
  excess := greatest(0, rec.break_seconds - allowed * 60);

  if excess > 0 and not rec.break_warned then
    insert into activity_logs (user_id, kind, detail)
    values (uid, 'break_overtime', 'Break exceeded allowance by ' || excess || ' seconds');
    rec.break_warned := true;
  end if;

  update caller_presence set
    work_date = rec.work_date,
    online = rec.online,
    last_active_at = rec.last_active_at,
    working_seconds = rec.working_seconds,
    tick_at = rec.tick_at,
    on_break = rec.on_break,
    break_started_at = rec.break_started_at,
    break_seconds = rec.break_seconds,
    break_warned = rec.break_warned
  where user_id = uid;

  update attendance
    set working_seconds = rec.working_seconds,
        presence = case when rec.online then 'online' else 'offline' end,
        last_active_at = rec.last_active_at
    where user_id = uid and work_date = today;
  perform sync_break_attendance(uid, rec.break_seconds);

  return jsonb_build_object(
    'online', rec.online,
    'working_seconds', rec.working_seconds,
    'idle_timeout_min', timeout_min,
    'last_active_at', rec.last_active_at,
    'on_break', rec.on_break,
    'break_started_at', rec.break_started_at,
    'break_seconds', rec.break_seconds,
    'allowed_break_minutes', allowed,
    'remaining_break_seconds', greatest(0, allowed * 60 - rec.break_seconds),
    'excess_break_seconds', excess
  );
end
$$;

create or replace function start_break()
returns jsonb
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
  perform heartbeat_presence(false);
  update caller_presence
    set on_break = true,
        break_started_at = coalesce(break_started_at, now()),
        online = false,
        tick_at = now()
    where user_id = uid;
  if not exists (select 1 from break_sessions where user_id = uid and ended_at is null) then
    insert into break_sessions (user_id, work_date, started_at)
    values (uid, ist_today(), now());
  end if;
  insert into activity_logs (user_id, kind, detail)
  values (uid, 'break_start', 'Break started');
  return heartbeat_presence(false);
end
$$;

create or replace function end_break()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  started timestamptz;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  perform heartbeat_presence(false);
  select break_started_at into started from caller_presence where user_id = uid;
  update break_sessions
    set ended_at = now(),
        duration_seconds = greatest(0, floor(extract(epoch from (now() - started_at)))::int)
    where user_id = uid and ended_at is null;
  update caller_presence
    set on_break = false,
        break_started_at = null,
        online = true,
        last_active_at = now(),
        tick_at = now()
    where user_id = uid;
  insert into activity_logs (user_id, kind, detail)
  values (uid, 'break_end', 'Break ended');
  return heartbeat_presence(true);
end
$$;

create or replace function get_qvp(p_user uuid, p_year int, p_quarter int)
returns jsonb
language sql
stable
security invoker
set search_path = public
as $$
  select get_qup(p_user, p_year, p_quarter);
$$;

create or replace function save_qvp_targets(
  p_user uuid, p_year int, p_quarter int, p_month_targets numeric[], p_quarterly_target numeric, p_override boolean
)
returns jsonb
language sql
security invoker
set search_path = public
as $$
  select save_qup_targets(p_user, p_year, p_quarter, p_month_targets, p_quarterly_target, p_override);
$$;

create or replace function save_qvp_slabs(p_year int, p_quarter int, p_slabs jsonb)
returns jsonb
language sql
security invoker
set search_path = public
as $$
  select save_qup_slabs(p_year, p_quarter, p_slabs);
$$;

create or replace function save_qvp_calendar(p_q1_start_month int)
returns int
language sql
security invoker
set search_path = public
as $$
  select save_qup_calendar(p_q1_start_month);
$$;

create or replace function get_qvp_achievers(p_year int, p_quarter int)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  rec record;
  payload jsonb;
  rows jsonb := '[]'::jsonb;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  for rec in
    select id, username, full_name, photo_url
    from profiles
    where role = 'caller'
    order by coalesce(full_name, username)
  loop
    payload := get_qup(rec.id, p_year, p_quarter);
    if payload->>'active_threshold' is not null then
      rows := rows || jsonb_build_array(jsonb_build_object(
        'user_id', rec.id,
        'name', coalesce(nullif(rec.full_name, ''), rec.username),
        'username', rec.username,
        'photo_url', rec.photo_url,
        'achievement_percent', payload->'achievement_percent',
        'active_threshold', payload->'active_threshold',
        'active_incentive_percent', payload->'active_incentive_percent',
        'estimated_incentive', payload->'estimated_incentive',
        'quarterly_achieved', payload->'quarterly_achieved',
        'quarterly_target', payload->'quarterly_target'
      ));
    end if;
  end loop;
  return jsonb_build_object('year', p_year, 'quarter', p_quarter, 'count', jsonb_array_length(rows), 'rows', rows);
end
$$;

create or replace function get_staff_report(p_from date, p_to date, p_user uuid default null)
returns jsonb
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  rec record;
  rows jsonb := '[]'::jsonb;
  calls_taken int;
  converted int;
  interested int;
  not_interested int;
  work_secs int;
  break_secs int;
  excess_secs int;
  warnings int;
begin
  if auth.uid() is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if not is_admin() and (p_user is null or p_user is distinct from auth.uid()) then
    raise exception 'Not allowed';
  end if;
  if p_from is null or p_to is null or p_to < p_from then
    raise exception 'Choose a valid date range';
  end if;

  for rec in
    select id, username, full_name, photo_url
    from profiles
    where role = 'caller'
      and (p_user is null or id = p_user)
    order by coalesce(full_name, username)
  loop
    select count(*) into calls_taken
    from calls c
    where c.caller = rec.id
      and (timezone('Asia/Kolkata', c.at))::date between p_from and p_to;

    select
      count(*) filter (where c.status = 'Closed - Sold'),
      count(*) filter (where c.status = 'Interested'),
      count(*) filter (where c.status = 'Closed - Not Interested')
    into converted, interested, not_interested
    from calls c
    where c.caller = rec.id
      and (timezone('Asia/Kolkata', c.at))::date between p_from and p_to;

    select
      coalesce(sum(a.working_seconds), 0),
      coalesce(sum(a.break_seconds), 0),
      coalesce(sum(a.excess_break_seconds), 0),
      count(*) filter (where a.break_limit_hit)
    into work_secs, break_secs, excess_secs, warnings
    from attendance a
    where a.user_id = rec.id
      and a.work_date between p_from and p_to;

    rows := rows || jsonb_build_array(jsonb_build_object(
      'user_id', rec.id,
      'name', coalesce(nullif(rec.full_name, ''), rec.username),
      'username', rec.username,
      'photo_url', rec.photo_url,
      'working_seconds', work_secs,
      'calls', calls_taken,
      'break_seconds', break_secs,
      'excess_break_seconds', excess_secs,
      'break_warnings', warnings,
      'converted', converted,
      'interested', interested,
      'not_interested', not_interested
    ));
  end loop;

  return jsonb_build_object('from', p_from, 'to', p_to, 'rows', rows);
end
$$;

revoke execute on function allowed_break_for(uuid) from public, anon;
revoke execute on function sync_break_attendance(uuid, int) from public, anon, authenticated;
revoke execute on function heartbeat_presence(boolean) from public, anon;
revoke execute on function start_break() from public, anon;
revoke execute on function end_break() from public, anon;
revoke execute on function get_qvp(uuid, int, int) from public, anon;
revoke execute on function save_qvp_targets(uuid, int, int, numeric[], numeric, boolean) from public, anon;
revoke execute on function save_qvp_slabs(int, int, jsonb) from public, anon;
revoke execute on function save_qvp_calendar(int) from public, anon;
revoke execute on function get_qvp_achievers(int, int) from public, anon;
revoke execute on function get_staff_report(date, date, uuid) from public, anon;

grant execute on function allowed_break_for(uuid) to authenticated;
grant execute on function heartbeat_presence(boolean) to authenticated;
grant execute on function start_break() to authenticated;
grant execute on function end_break() to authenticated;
grant execute on function get_qvp(uuid, int, int) to authenticated;
grant execute on function save_qvp_targets(uuid, int, int, numeric[], numeric, boolean) to authenticated;
grant execute on function save_qvp_slabs(int, int, jsonb) to authenticated;
grant execute on function save_qvp_calendar(int) to authenticated;
grant execute on function get_qvp_achievers(int, int) to authenticated;
grant execute on function get_staff_report(date, date, uuid) to authenticated;

grant execute on function heartbeat_presence(boolean) to service_role;
grant execute on function start_break() to service_role;
grant execute on function end_break() to service_role;
grant execute on function get_qvp(uuid, int, int) to service_role;
grant execute on function get_qvp_achievers(int, int) to service_role;
grant execute on function get_staff_report(date, date, uuid) to service_role;

-- Future Shield: branding, lock codes, assignment cursor, idle strikes, manager alerts
alter table profiles add column if not exists employee_code text;
alter table leads add column if not exists created_by uuid references profiles(id);
alter table leads add column if not exists owner_lock_code text;
alter table leads add column if not exists assignment_batch int;
alter table leads add column if not exists pool_serial int;
alter table crm_settings add column if not exists company_logo_url text;
alter table crm_settings add column if not exists last_assigned_index int not null default 0;
alter table crm_settings add column if not exists last_assignment_batch int not null default 0;
alter table attendance add column if not exists idle_strike_count int not null default 0;
alter table caller_presence add column if not exists idle_strike_count int not null default 0;

create unique index if not exists profiles_employee_code_uidx
  on profiles (employee_code)
  where employee_code is not null;
create index if not exists leads_pool_serial_idx on leads (pool_serial);
create index if not exists leads_owner_lock_code_idx on leads (owner_lock_code);

update crm_settings
set company_name = 'Future Shield'
where id = 1
  and (company_name is null or company_name ilike '%workflow%' or company_name ilike '%work flow%');

update profiles
set employee_code = 'EMP-' || upper(regexp_replace(coalesce(username, 'STAFF'), '[^a-zA-Z0-9]', '', 'g'))
where employee_code is null;

alter table leads disable trigger leads_lock_owner;
with ordered as (
  select id, row_number() over (order by created_at, id) as serial
  from leads
  where pool_serial is null
)
update leads l
set pool_serial = ordered.serial + coalesce((select max(pool_serial) from leads), 0)
from ordered
where l.id = ordered.id;
alter table leads enable trigger leads_lock_owner;

update crm_settings
set last_assigned_index = greatest(
  coalesce(last_assigned_index, 0),
  coalesce((select max(pool_serial) from leads where assigned_to is not null), 0)
)
where id = 1;

create table if not exists manager_alerts (
  id bigint generated always as identity primary key,
  user_id uuid not null references profiles(id) on delete cascade,
  work_date date not null,
  strike_count int not null,
  title text not null,
  detail text not null,
  break_seconds int not null default 0,
  working_seconds int not null default 0,
  idle_warnings int not null default 0,
  acknowledged boolean not null default false,
  created_at timestamptz not null default now()
);
create index if not exists manager_alerts_created_idx on manager_alerts (created_at desc);
create index if not exists manager_alerts_open_idx on manager_alerts (acknowledged, created_at desc);

alter table manager_alerts enable row level security;

drop policy if exists manager_alerts_admin on manager_alerts;
create policy manager_alerts_admin on manager_alerts
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists manager_alerts_own on manager_alerts;
create policy manager_alerts_own on manager_alerts
  for select to authenticated
  using (user_id = (select auth.uid()) and (select is_active()));

grant select, insert, update, delete on table manager_alerts to authenticated;
grant select, insert, update, delete on table manager_alerts to service_role;
grant usage, select on sequence manager_alerts_id_seq to authenticated;
grant usage, select on sequence manager_alerts_id_seq to service_role;

create or replace function employee_lock_prefix(p_user uuid)
returns text
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  code text;
  uname text;
begin
  select employee_code, username into code, uname from profiles where id = p_user;
  if code is null or trim(code) = '' then
    code := 'EMP-' || upper(regexp_replace(coalesce(uname, 'STAFF'), '[^a-zA-Z0-9]', '', 'g'));
  end if;
  if code !~* '^EMP-' then
    code := 'EMP-' || upper(regexp_replace(code, '[^a-zA-Z0-9]', '', 'g'));
  end if;
  return upper(code);
end
$$;

create or replace function make_owner_lock_code(p_user uuid, p_batch int)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select employee_lock_prefix(p_user) || '-B' || lpad(greatest(coalesce(p_batch, 1), 1)::text, 2, '0');
$$;

create or replace function stamp_lead_assignment()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  batch int := 1;
begin
  if new.pool_serial is null then
    select coalesce(max(pool_serial), 0) + 1 into new.pool_serial from leads;
  end if;
  if tg_op = 'INSERT' then
    if new.assigned_to is not null then
      new.assigned_at := coalesce(new.assigned_at, now());
      select coalesce(last_assignment_batch, 0) into batch from crm_settings where id = 1;
      if batch < 1 then batch := 1; end if;
      new.assignment_batch := coalesce(new.assignment_batch, batch);
      new.owner_lock_code := coalesce(new.owner_lock_code, make_owner_lock_code(new.assigned_to, new.assignment_batch));
    end if;
    new.last_activity_at := coalesce(new.last_activity_at, now());
    return new;
  end if;
  if new.assigned_to is distinct from old.assigned_to then
    if new.assigned_to is not null then
      new.assigned_at := now();
      new.is_reclaimed := false;
      if new.status = 'Unassigned' then
        new.status := 'New';
      end if;
      select coalesce(last_assignment_batch, 0) into batch from crm_settings where id = 1;
      if batch < 1 then batch := 1; end if;
      new.assignment_batch := batch;
      new.owner_lock_code := make_owner_lock_code(new.assigned_to, batch);
    else
      new.last_assigned_to := old.assigned_to;
      new.assigned_at := null;
      new.owner_lock_code := null;
      new.assignment_batch := null;
    end if;
  end if;
  if new.last_called is distinct from old.last_called then
    new.last_activity_at := now();
  end if;
  return new;
end
$$;

create or replace function lock_lead_owner()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  if not exists (select 1 from profiles where id = auth.uid()) then
    return new;
  end if;
  if tg_op = 'INSERT' and not is_admin() then
    new.assigned_to := auth.uid();
    new.created_by := coalesce(new.created_by, auth.uid());
  end if;
  if tg_op = 'UPDATE' and not is_admin() and new.assigned_to is distinct from old.assigned_to then
    raise exception 'Lead ownership is locked to the assigned telecaller';
  end if;
  if tg_op = 'UPDATE' and not is_admin() and new.owner_lock_code is distinct from old.owner_lock_code then
    raise exception 'Lead lock code cannot be changed';
  end if;
  if tg_op = 'UPDATE' and not is_admin() and old.assigned_to is distinct from auth.uid() then
    raise exception 'Not your lead';
  end if;
  return new;
end
$$;

alter table leads disable trigger leads_lock_owner;
update leads
set assignment_batch = coalesce(assignment_batch, 1),
    owner_lock_code = make_owner_lock_code(assigned_to, coalesce(assignment_batch, 1))
where assigned_to is not null
  and owner_lock_code is null;
alter table leads enable trigger leads_lock_owner;

create or replace function add_reference_lead(p_name text, p_phone text, p_product text)
returns leads
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec leads%rowtype;
  phone text := regexp_replace(coalesce(p_phone, ''), '\D', '', 'g');
  batch int := 1;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if length(phone) = 12 and phone like '91%' then phone := substr(phone, 3); end if;
  if phone !~ '^\d{10}$' then
    raise exception 'Enter a valid 10-digit phone number';
  end if;
  if phone_is_dnc(phone) then
    raise exception 'This phone number is on the Do Not Call list';
  end if;
  select coalesce(last_assignment_batch, 0) into batch from crm_settings where id = 1;
  if batch < 1 then batch := 1; end if;
  insert into leads (name, phone, product, assigned_to, status, source, created_by, assignment_batch, owner_lock_code)
  values (nullif(trim(p_name), ''), phone, nullif(trim(p_product), ''), uid, 'New', 'reference', uid, batch, make_owner_lock_code(uid, batch))
  returning * into rec;
  return rec;
end
$$;

create or replace function assign_leads(p_ids bigint[], p_user uuid)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  updated int := 0;
  batch int := 1;
  max_serial int := 0;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_user is null or not exists (select 1 from profiles where id = p_user and role = 'caller' and active) then
    raise exception 'Choose an active telecaller';
  end if;
  if p_ids is null or array_length(p_ids, 1) is null then
    raise exception 'Select at least one lead';
  end if;
  update crm_settings
  set last_assignment_batch = coalesce(last_assignment_batch, 0) + 1
  where id = 1
  returning last_assignment_batch into batch;

  update leads
  set assigned_to = p_user
  where id = any(p_ids);
  get diagnostics updated = row_count;

  select coalesce(max(pool_serial), 0) into max_serial from leads where id = any(p_ids);
  update crm_settings
  set last_assigned_index = greatest(coalesce(last_assigned_index, 0), max_serial)
  where id = 1;

  return updated;
end
$$;

create or replace function assign_next_leads(p_count int, p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  ids bigint[];
  assigned int := 0;
  start_serial int;
  end_serial int;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_count is null or p_count < 1 then
    raise exception 'Enter how many leads to assign';
  end if;
  select array_agg(id order by pool_serial, id), min(pool_serial), max(pool_serial)
    into ids, start_serial, end_serial
  from (
    select id, pool_serial
    from leads
    where assigned_to is null
    order by pool_serial nulls last, id
    limit p_count
  ) next_pool;
  if ids is null or array_length(ids, 1) is null then
    raise exception 'No unassigned leads remaining';
  end if;
  assigned := assign_leads(ids, p_user);
  return jsonb_build_object(
    'assigned', assigned,
    'from', start_serial,
    'to', end_serial,
    'ids', to_jsonb(ids)
  );
end
$$;

create or replace function assign_pool_range(p_from int, p_to int, p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  ids bigint[];
  assigned int := 0;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_from is null or p_to is null or p_from < 1 or p_to < p_from then
    raise exception 'Enter a valid From and To serial';
  end if;
  select array_agg(id order by pool_serial, id)
    into ids
  from leads
  where assigned_to is null
    and pool_serial between p_from and p_to;
  if ids is null or array_length(ids, 1) is null then
    raise exception 'No remaining unassigned leads in that serial range';
  end if;
  assigned := assign_leads(ids, p_user);
  return jsonb_build_object(
    'assigned', assigned,
    'from', p_from,
    'to', p_to,
    'ids', to_jsonb(ids)
  );
end
$$;

create or replace function reclaim_leads(p_ids bigint[])
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  updated int := 0;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_ids is null or array_length(p_ids, 1) is null then
    raise exception 'Select at least one lead';
  end if;
  update leads
  set
    last_assigned_to = assigned_to,
    assigned_to = null,
    assigned_at = null,
    owner_lock_code = null,
    assignment_batch = null,
    status = case when status in ('Closed - Sold', 'Do Not Call') then status else 'Unassigned' end,
    is_reclaimed = true,
    reclaimed_at = now()
  where id = any(p_ids)
    and assigned_to is not null
    and status not in ('Closed - Sold', 'Do Not Call');
  get diagnostics updated = row_count;
  return updated;
end
$$;

drop function if exists record_idle_warning();
create function record_idle_warning()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec attendance%rowtype;
  strike int := 1;
  uname text;
  fname text;
  summary text;
  brk int := 0;
  work int := 0;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;

  insert into attendance (user_id, work_date, login_at, last_active_at, status, auto_approved, idle_warnings, idle_strike_count)
  values (uid, ist_today(), now(), now(), 'Present', false, 1, 1)
  on conflict (user_id, work_date) do update
    set idle_warnings = attendance.idle_warnings + 1,
        idle_strike_count = attendance.idle_strike_count + 1,
        last_active_at = now()
  returning * into rec;

  strike := rec.idle_strike_count;
  brk := coalesce(rec.break_seconds, 0);
  work := coalesce(rec.working_seconds, 0);

  update caller_presence
  set idle_strike_count = strike,
      online = false
  where user_id = uid;

  insert into activity_logs (user_id, kind, detail)
  values (uid, 'idle_warning', 'Strike ' || strike || ' · inactive during working hours');

  if strike = 3 then
    select username, full_name into uname, fname from profiles where id = uid;
    summary := coalesce(nullif(trim(fname), ''), uname, 'Telecaller')
      || ' reached strike 3 (3rd time during working hours). Idle warnings today: '
      || rec.idle_warnings
      || '. Working time: ' || work || 's. Break time: ' || brk || 's.';
    insert into manager_alerts (user_id, work_date, strike_count, title, detail, break_seconds, working_seconds, idle_warnings)
    values (uid, ist_today(), strike, 'Automatic Report Sent to Manager', summary, brk, work, rec.idle_warnings);
    insert into activity_logs (user_id, kind, detail)
    values (uid, 'manager_alert', 'Automatic Report Sent to Manager · ' || summary);
  end if;

  return jsonb_build_object(
    'strike', strike,
    'idle_warnings', rec.idle_warnings,
    'idle_strike_count', rec.idle_strike_count,
    'break_seconds', brk,
    'working_seconds', work,
    'manager_alert', strike = 3
  );
end
$$;

create or replace function ack_manager_alert(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  update manager_alerts set acknowledged = true where id = p_id;
end
$$;

create or replace function save_company_logo(p_url text)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  update crm_settings
  set company_logo_url = nullif(trim(p_url), ''),
      updated_at = now()
  where id = 1;
  return p_url;
end
$$;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('branding', 'branding', true, 2097152, array['image/jpeg','image/png','image/webp','image/svg+xml'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists branding_read on storage.objects;
create policy branding_read on storage.objects
  for select
  using (bucket_id = 'branding');

drop policy if exists branding_insert on storage.objects;
create policy branding_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'branding' and (select is_admin()));

drop policy if exists branding_update on storage.objects;
create policy branding_update on storage.objects
  for update to authenticated
  using (bucket_id = 'branding' and (select is_admin()))
  with check (bucket_id = 'branding' and (select is_admin()));

drop policy if exists branding_delete on storage.objects;
create policy branding_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'branding' and (select is_admin()));

revoke execute on function employee_lock_prefix(uuid) from public, anon, authenticated;
revoke execute on function make_owner_lock_code(uuid, int) from public, anon, authenticated;
revoke execute on function assign_next_leads(int, uuid) from public, anon;
revoke execute on function assign_pool_range(int, int, uuid) from public, anon;
revoke execute on function record_idle_warning() from public, anon;
revoke execute on function ack_manager_alert(bigint) from public, anon;
revoke execute on function save_company_logo(text) from public, anon;
grant execute on function assign_next_leads(int, uuid) to authenticated;
grant execute on function assign_pool_range(int, int, uuid) to authenticated;
grant execute on function record_idle_warning() to authenticated;
grant execute on function ack_manager_alert(bigint) to authenticated;
grant execute on function save_company_logo(text) to authenticated;
grant execute on function assign_next_leads(int, uuid) to service_role;
grant execute on function assign_pool_range(int, int, uuid) to service_role;
grant execute on function record_idle_warning() to service_role;
grant execute on function ack_manager_alert(bigint) to service_role;
grant execute on function save_company_logo(text) to service_role;

-- =============================================================================
-- Smart Follow-Up Reminders. Safe to re-run. Uses existing follow_up / follow_up_time.
-- =============================================================================

alter table leads add column if not exists reminder_dismissed_at timestamptz;
alter table leads add column if not exists snoozed_until timestamptz;
alter table leads add column if not exists reminder_acknowledged_at timestamptz;
alter table leads add column if not exists reminder_slot text;
alter table profiles add column if not exists reminder_sound boolean not null default true;
alter table profiles add column if not exists reminder_browser_notify boolean not null default false;

create index if not exists leads_followup_reminder_due_idx
  on leads (assigned_to, follow_up, follow_up_time)
  where follow_up is not null;

create or replace function followup_slot_key(p_lead bigint, p_date date, p_time time)
returns text
language sql
immutable
as $$
  select p_lead::text || '|' || coalesce(p_date::text, '') || '|' || coalesce(to_char(p_time, 'HH24:MI'), 'default')
$$;

create or replace function reset_followup_reminder_state()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if new.follow_up is distinct from old.follow_up
     or new.follow_up_time is distinct from old.follow_up_time then
    new.reminder_dismissed_at := null;
    new.snoozed_until := null;
    new.reminder_acknowledged_at := null;
    new.reminder_slot := null;
  end if;
  return new;
end
$$;

drop trigger if exists leads_reset_followup_reminder on leads;
create trigger leads_reset_followup_reminder
before update of follow_up, follow_up_time on leads
for each row
execute function reset_followup_reminder_state();

create or replace function set_followup_reminder(
  p_lead bigint,
  p_action text,
  p_snooze_minutes int default null,
  p_follow date default null,
  p_follow_time time default null
)
returns leads
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec leads%rowtype;
  slot text;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  select * into rec from leads where id = p_lead;
  if not found then
    raise exception 'Lead not found';
  end if;
  if not is_admin() and rec.assigned_to is distinct from uid then
    raise exception 'Not your lead';
  end if;
  slot := followup_slot_key(rec.id, rec.follow_up, rec.follow_up_time);

  if p_action = 'snooze' then
    if p_snooze_minutes is null or p_snooze_minutes not in (5, 15, 30, 60) then
      raise exception 'Choose a valid snooze time';
    end if;
    update leads set
      reminder_slot = slot,
      snoozed_until = now() + make_interval(mins => p_snooze_minutes),
      reminder_dismissed_at = null
    where id = p_lead
    returning * into rec;
  elsif p_action = 'dismiss' then
    update leads set
      reminder_slot = slot,
      reminder_dismissed_at = now()
    where id = p_lead
    returning * into rec;
  elsif p_action = 'ack' then
    update leads set
      reminder_slot = slot,
      reminder_acknowledged_at = now(),
      snoozed_until = null
    where id = p_lead
    returning * into rec;
  elsif p_action = 'complete' then
    update leads set
      reminder_acknowledged_at = now(),
      reminder_slot = slot,
      snoozed_until = null,
      follow_up = null,
      follow_up_time = null,
      status = case when status = 'Follow Up' then 'Connected' else status end,
      last_activity_at = now()
    where id = p_lead
    returning * into rec;
  elsif p_action = 'reschedule' then
    if p_follow is null then
      raise exception 'Choose a follow-up date';
    end if;
    update leads set
      follow_up = p_follow,
      follow_up_time = p_follow_time,
      status = case when status in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then status else 'Follow Up' end,
      last_activity_at = now()
    where id = p_lead
    returning * into rec;
  else
    raise exception 'Unknown reminder action';
  end if;
  return rec;
end
$$;

create or replace function save_reminder_prefs(p_sound boolean, p_browser boolean)
returns profiles
language plpgsql
security invoker
set search_path = public
as $$
declare
  rec profiles%rowtype;
begin
  if auth.uid() is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  update profiles
    set reminder_sound = coalesce(p_sound, true),
        reminder_browser_notify = coalesce(p_browser, false)
    where id = auth.uid()
    returning * into rec;
  return rec;
end
$$;

revoke execute on function followup_slot_key(bigint, date, time) from public, anon;
revoke execute on function set_followup_reminder(bigint, text, int, date, time) from public, anon;
revoke execute on function save_reminder_prefs(boolean, boolean) from public, anon;
grant execute on function followup_slot_key(bigint, date, time) to authenticated;
grant execute on function set_followup_reminder(bigint, text, int, date, time) to authenticated;
grant execute on function save_reminder_prefs(boolean, boolean) to authenticated;
grant execute on function set_followup_reminder(bigint, text, int, date, time) to service_role;
grant execute on function save_reminder_prefs(boolean, boolean) to service_role;

do $$
begin
  alter publication supabase_realtime add table leads;
exception
  when duplicate_object then null;
  when undefined_object then null;
end
$$;

notify pgrst, 'reload schema';
-- Health Insurance Quick Premium Estimator tables.
-- Safe to run more than once. Does not drop existing CRM data.
-- Large Batch CSV/JSON dumps are imported separately; they are not stored in this file.

create table if not exists health_rate_batches (
  batch_id text primary key,
  source_path text,
  imported_at timestamptz not null default now(),
  is_verified boolean not null default false,
  notes text
);

create table if not exists health_premium_rates (
  id bigint generated always as identity primary key,
  batch_id text not null references health_rate_batches(batch_id),
  is_verified boolean not null default false,
  insurer text not null,
  plan_name text not null,
  plan_code text not null default 'NOT_FOUND',
  uin_number text,
  policy_type text not null,
  family_composition text not null,
  sum_insured_label text not null,
  sum_insured_inr numeric,
  eldest_age_band text not null,
  zone text not null,
  base_premium_label text not null,
  base_premium_inr numeric,
  effective_from text,
  document_version text,
  source_url text,
  unique (
    batch_id, insurer, plan_name, plan_code, policy_type,
    family_composition, sum_insured_label, eldest_age_band, zone
  )
);

create table if not exists health_rider_rates (
  id bigint generated always as identity primary key,
  batch_id text not null references health_rate_batches(batch_id),
  is_verified boolean not null default false,
  insurer text not null,
  plan_name text not null,
  uin_number text,
  rider_name text not null,
  pricing_type text,
  rate_value text not null,
  eligibility_notes text,
  source_url text,
  unique (batch_id, insurer, plan_name, rider_name, uin_number)
);

create table if not exists health_rate_rules (
  id bigint generated always as identity primary key,
  batch_id text not null references health_rate_batches(batch_id),
  is_verified boolean not null default false,
  insurer text not null,
  plan_name text not null,
  rule_type text not null,
  rule_text text not null,
  source_url text,
  unique (batch_id, insurer, plan_name, rule_type)
);

create index if not exists health_premium_lookup_idx
  on health_premium_rates (plan_name, zone, sum_insured_label, family_composition, policy_type);
create index if not exists health_premium_batch_idx
  on health_premium_rates (batch_id, plan_name);
create index if not exists health_rider_plan_idx
  on health_rider_rates (plan_name, batch_id);
create index if not exists health_rules_plan_idx
  on health_rate_rules (plan_name, rule_type, batch_id);

alter table health_rate_batches enable row level security;
alter table health_premium_rates enable row level security;
alter table health_rider_rates enable row level security;
alter table health_rate_rules enable row level security;

drop policy if exists health_batches_read on health_rate_batches;
create policy health_batches_read on health_rate_batches
  for select to authenticated
  using ((select is_active()));

drop policy if exists health_batches_admin on health_rate_batches;
create policy health_batches_admin on health_rate_batches
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists health_premium_read on health_premium_rates;
create policy health_premium_read on health_premium_rates
  for select to authenticated
  using ((select is_active()));

drop policy if exists health_premium_admin on health_premium_rates;
create policy health_premium_admin on health_premium_rates
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists health_rider_read on health_rider_rates;
create policy health_rider_read on health_rider_rates
  for select to authenticated
  using ((select is_active()));

drop policy if exists health_rider_admin on health_rider_rates;
create policy health_rider_admin on health_rider_rates
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

drop policy if exists health_rules_read on health_rate_rules;
create policy health_rules_read on health_rate_rules
  for select to authenticated
  using ((select is_active()));

drop policy if exists health_rules_admin on health_rate_rules;
create policy health_rules_admin on health_rate_rules
  for all to authenticated
  using ((select is_admin()))
  with check ((select is_admin()));

grant select on table health_rate_batches to authenticated;
grant select on table health_premium_rates to authenticated;
grant select on table health_rider_rates to authenticated;
grant select on table health_rate_rules to authenticated;
grant insert, update, delete on table health_rate_batches to authenticated;
grant insert, update, delete on table health_premium_rates to authenticated;
grant insert, update, delete on table health_rider_rates to authenticated;
grant insert, update, delete on table health_rate_rules to authenticated;
grant usage, select on all sequences in schema public to authenticated;

grant select, insert, update, delete on table health_rate_batches to service_role;
grant select, insert, update, delete on table health_premium_rates to service_role;
grant select, insert, update, delete on table health_rider_rates to service_role;
grant select, insert, update, delete on table health_rate_rules to service_role;
grant usage, select on all sequences in schema public to service_role;

create or replace function health_rate_catalog()
returns table (
  batch_id text,
  is_verified boolean,
  insurer text,
  plan_name text,
  uin_number text,
  source_url text,
  document_version text
)
language sql
stable
security invoker
set search_path = public
as $$
  select distinct on (r.plan_name)
    r.batch_id, r.is_verified, r.insurer, r.plan_name, r.uin_number, r.source_url, r.document_version
  from health_premium_rates r
  join health_rate_batches b on b.batch_id = r.batch_id
  where (select is_active())
  order by r.plan_name, r.batch_id desc, r.is_verified desc;
$$;

create or replace function health_rate_si_options()
returns table (sum_insured_label text)
language sql
stable
security invoker
set search_path = public
as $$
  select sum_insured_label
  from (
    select distinct sum_insured_label
    from health_premium_rates
    where (select is_active())
  ) s
  order by
    case
      when sum_insured_label ~ '^[0-9]+$' then sum_insured_label::numeric
      when sum_insured_label = 'UNLIMITED' then 1e15
      else 1e16
    end;
$$;

create or replace function health_rate_lookup(
  p_plan_name text,
  p_zone text,
  p_sum_insured_label text
)
returns setof health_premium_rates
language sql
stable
security invoker
set search_path = public
as $$
  select *
  from health_premium_rates
  where (select is_active())
    and plan_name = p_plan_name
    and (
      p_plan_name ilike '%Activ Health Platinum%'
      or (zone = p_zone and sum_insured_label = p_sum_insured_label)
    );
$$;

create or replace function upsert_health_rate_batch(
  p_batch_id text,
  p_is_verified boolean,
  p_notes text,
  p_premium jsonb,
  p_riders jsonb,
  p_rules jsonb
)
returns jsonb
language plpgsql
security invoker
set search_path = public
as $$
declare
  premium_n int := 0;
  rider_n int := 0;
  rule_n int := 0;
begin
  if current_user <> 'service_role' and not (select is_admin()) then
    raise exception 'Not allowed';
  end if;
  if p_batch_id is null or length(trim(p_batch_id)) = 0 then
    raise exception 'batch_id is required';
  end if;

  insert into health_rate_batches (batch_id, source_path, imported_at, is_verified, notes)
  values (p_batch_id, 'data/health-rates/' || p_batch_id, now(), coalesce(p_is_verified, false), p_notes)
  on conflict (batch_id) do update
    set imported_at = now(),
        is_verified = excluded.is_verified,
        notes = coalesce(excluded.notes, health_rate_batches.notes);

  if p_premium is not null then
    insert into health_premium_rates (
      batch_id, is_verified, insurer, plan_name, plan_code, uin_number, policy_type,
      family_composition, sum_insured_label, sum_insured_inr, eldest_age_band, zone,
      base_premium_label, base_premium_inr, effective_from, document_version, source_url
    )
    select
      p_batch_id,
      coalesce(p_is_verified, false),
      x.insurer,
      x.plan_name,
      coalesce(nullif(x.plan_code, ''), 'NOT_FOUND'),
      x.uin_number,
      x.policy_type,
      x.family_composition,
      x.sum_insured_label,
      x.sum_insured_inr,
      x.eldest_age_band,
      x.zone,
      x.base_premium_label,
      x.base_premium_inr,
      x.effective_from,
      x.document_version,
      x.source_url
    from jsonb_to_recordset(p_premium) as x(
      insurer text, plan_name text, plan_code text, uin_number text, policy_type text,
      family_composition text, sum_insured_label text, sum_insured_inr numeric,
      eldest_age_band text, zone text, base_premium_label text, base_premium_inr numeric,
      effective_from text, document_version text, source_url text
    )
    on conflict (
      batch_id, insurer, plan_name, plan_code, policy_type,
      family_composition, sum_insured_label, eldest_age_band, zone
    ) do update set
      is_verified = excluded.is_verified,
      uin_number = excluded.uin_number,
      sum_insured_inr = excluded.sum_insured_inr,
      base_premium_label = excluded.base_premium_label,
      base_premium_inr = excluded.base_premium_inr,
      effective_from = excluded.effective_from,
      document_version = excluded.document_version,
      source_url = excluded.source_url;
    get diagnostics premium_n = row_count;
  end if;

  if p_riders is not null then
    insert into health_rider_rates (
      batch_id, is_verified, insurer, plan_name, uin_number, rider_name,
      pricing_type, rate_value, eligibility_notes, source_url
    )
    select
      p_batch_id, coalesce(p_is_verified, false), x.insurer, x.plan_name, x.uin_number,
      x.rider_name, x.pricing_type, x.rate_value, x.eligibility_notes, x.source_url
    from jsonb_to_recordset(p_riders) as x(
      insurer text, plan_name text, uin_number text, rider_name text,
      pricing_type text, rate_value text, eligibility_notes text, source_url text
    )
    on conflict (batch_id, insurer, plan_name, rider_name, uin_number) do update set
      is_verified = excluded.is_verified,
      pricing_type = excluded.pricing_type,
      rate_value = excluded.rate_value,
      eligibility_notes = excluded.eligibility_notes,
      source_url = excluded.source_url;
    get diagnostics rider_n = row_count;
  end if;

  if p_rules is not null then
    insert into health_rate_rules (
      batch_id, is_verified, insurer, plan_name, rule_type, rule_text, source_url
    )
    select
      p_batch_id, coalesce(p_is_verified, false), x.insurer, x.plan_name,
      x.rule_type, x.rule_text, x.source_url
    from jsonb_to_recordset(p_rules) as x(
      insurer text, plan_name text, rule_type text, rule_text text, source_url text
    )
    on conflict (batch_id, insurer, plan_name, rule_type) do update set
      is_verified = excluded.is_verified,
      rule_text = excluded.rule_text,
      source_url = excluded.source_url;
    get diagnostics rule_n = row_count;
  end if;

  return jsonb_build_object(
    'batch_id', p_batch_id,
    'premium_rows', premium_n,
    'rider_rows', rider_n,
    'rule_rows', rule_n
  );
end
$$;

revoke all on function health_rate_catalog() from public, anon;
revoke all on function health_rate_si_options() from public, anon;
revoke all on function health_rate_lookup(text, text, text) from public, anon;
revoke all on function upsert_health_rate_batch(text, boolean, text, jsonb, jsonb, jsonb) from public, anon;
grant execute on function health_rate_catalog() to authenticated, service_role;
grant execute on function health_rate_si_options() to authenticated, service_role;
grant execute on function health_rate_lookup(text, text, text) to authenticated, service_role;
grant execute on function upsert_health_rate_batch(text, boolean, text, jsonb, jsonb, jsonb) to authenticated, service_role;

notify pgrst, 'reload schema';

-- =============================================================================
-- Work rules: login window, minimum call task, conditional auto-logout,
-- persisted work/idle timers, and audit fixes. Safe to re-run.
-- Requires the earlier sections of migration.sql.
-- =============================================================================

-- Admin and Manager accounts (any letter case) are exempt from every shift rule.
-- All RLS policies and admin RPCs go through is_admin().
create or replace function is_manager_role(p_role text)
returns boolean
language sql
immutable
as $$
  select lower(btrim(coalesce(p_role, ''))) in ('admin', 'manager');
$$;
grant execute on function is_manager_role(text) to authenticated, service_role;

create or replace function is_admin()
returns boolean
language sql
security definer
set search_path = public
as $$
  select exists(select 1 from profiles where id = auth.uid() and is_manager_role(role) and active)
$$;
grant execute on function is_admin() to authenticated, service_role;

alter table crm_settings add column if not exists min_calls_required int not null default 50;
alter table crm_settings drop constraint if exists crm_settings_min_calls_required_check;
alter table crm_settings add constraint crm_settings_min_calls_required_check
  check (min_calls_required between 0 and 10000);

alter table caller_presence add column if not exists last_break_ended_at timestamptz;
alter table work_sessions add column if not exists started_at timestamptz;
alter table work_sessions add column if not exists ended_at timestamptz;
alter table work_sessions add column if not exists end_reason text;
alter table work_sessions add column if not exists idle_paused_at timestamptz;
alter table work_sessions add column if not exists completed_calls int not null default 0;
alter table work_sessions add column if not exists min_calls_required int;
alter table work_sessions add column if not exists active_seconds int not null default 0;
alter table work_sessions add column if not exists break_seconds int not null default 0;
alter table work_sessions add column if not exists override_at timestamptz;
alter table work_sessions add column if not exists override_by uuid references profiles(id) on delete set null;
alter table work_sessions add column if not exists override_reason text;
create index if not exists work_sessions_override_by_idx on work_sessions (override_by);
create index if not exists work_sessions_date_idx on work_sessions (work_date);

-- Telecallers change attendance, presence, and work sessions only through RPCs.
drop policy if exists attendance_own_write on attendance;
drop policy if exists attendance_own_update on attendance;
drop policy if exists presence_own on caller_presence;
create policy presence_own on caller_presence
  for select to authenticated
  using (user_id = (select auth.uid()) and (select is_active()));
drop policy if exists work_sessions_own on work_sessions;
create policy work_sessions_own on work_sessions
  for select to authenticated
  using (user_id = (select auth.uid()) and (select is_active()));

-- Callers can see their own calls even after a lead is reassigned.
drop policy if exists c_read on calls;
create policy c_read on calls
  for select to authenticated
  using ((select is_admin()) or ((select is_active()) and (
    caller = (select auth.uid())
    or exists (select 1 from leads l where l.id = calls.lead_id and l.assigned_to = (select auth.uid()))
  )));

-- Let a user be deleted without losing lead and call history.
do $$
declare
  fk record;
begin
  for fk in
    select c.conrelid::regclass as tbl, c.conname, a.attname
    from pg_constraint c
    join pg_attribute a on a.attrelid = c.conrelid and a.attnum = c.conkey[1]
    where c.contype = 'f'
      and c.confrelid = 'public.profiles'::regclass
      and c.confdeltype in ('a', 'r')
      and array_length(c.conkey, 1) = 1
      and not a.attnotnull
      and c.conrelid in ('public.leads'::regclass, 'public.calls'::regclass)
  loop
    execute format('alter table %s drop constraint %I', fk.tbl, fk.conname);
    execute format('alter table %s add constraint %I foreign key (%I) references profiles(id) on delete set null', fk.tbl, fk.conname, fk.attname);
  end loop;
end
$$;

create or replace function lock_profile_username()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is not null and not is_admin() then
    if new.username is distinct from old.username then
      raise exception 'Username cannot be changed';
    end if;
    if new.joined_at is distinct from old.joined_at then
      raise exception 'Joining date cannot be changed';
    end if;
    if new.role is distinct from old.role then
      raise exception 'Role cannot be changed';
    end if;
    if new.active is distinct from old.active then
      raise exception 'Account status cannot be changed';
    end if;
    if new.full_name is distinct from old.full_name then
      raise exception 'Name cannot be changed from the telecaller profile';
    end if;
    if new.phone is distinct from old.phone then
      raise exception 'Phone cannot be changed from the telecaller profile';
    end if;
    if new.allowed_break_minutes is distinct from old.allowed_break_minutes then
      raise exception 'Break allowance can only be changed by a manager';
    end if;
    if new.employee_code is distinct from old.employee_code then
      raise exception 'Employee code can only be changed by a manager';
    end if;
  end if;
  return new;
end
$$;

-- Keep the first login's status for the day.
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
  dow int := extract(dow from local_day)::int;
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

  if is_admin() then
    approved := true;
  elsif not (dow = any(settings.working_days)) then
    approved := false;
    note := 'Logged in outside working days';
  elsif local_ts > local_day + settings.shift_end then
    new_status := 'Late';
    approved := false;
    note := 'Logged in after shift end';
  elsif local_ts > local_day + settings.shift_start + make_interval(mins => settings.grace_min) then
    new_status := 'Late';
    approved := false;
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
          when a.login_at is not null or a.status in ('Approved','Half Day','Absent') then a.status
          else excluded.status
        end,
        auto_approved = case
          when a.login_at is not null or a.status in ('Approved','Half Day','Absent') then a.auto_approved
          else excluded.auto_approved
        end,
        notes = coalesce(a.notes, excluded.notes)
  returning * into rec;

  insert into activity_logs (user_id, kind, detail)
  values (uid, 'login', rec.status);

  return rec;
end
$$;

create or replace function calls_on_day(p_user uuid, p_day date)
returns int
language sql
stable
security definer
set search_path = public
as $$
  select count(*)::int from calls c
  where c.caller = p_user
    and c.at >= (p_day::timestamp at time zone 'Asia/Kolkata')
    and c.at < ((p_day + 1)::timestamp at time zone 'Asia/Kolkata');
$$;

-- Recount from real calls so the counter cannot be inflated.
create or replace function bump_attendance_calls()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  n int;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  n := calls_on_day(uid, ist_today());
  insert into attendance (user_id, work_date, login_at, last_active_at, status, auto_approved, calls_made)
  values (uid, ist_today(), now(), now(), 'Present', false, n)
  on conflict (user_id, work_date) do update
    set calls_made = n,
        last_active_at = now();
end
$$;

-- Single source of truth for login, calling, and end-of-shift decisions.
create or replace function work_policy_for(p_user uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  s crm_settings%rowtype;
  w work_sessions%rowtype;
  v_role text;
  local_ts timestamp := ist_now();
  today date := local_ts::date;
  start_ts timestamp;
  open_ts timestamp;
  end_ts timestamp;
  next_ts timestamp;
  is_day boolean;
  enforced boolean;
  done int;
  need int;
  phase text;
  started boolean;
  pending boolean := false;
  allowed boolean := true;
  can_call boolean := true;
  reason text := 'ok';
  exempt boolean;
  i int;
begin
  select role into v_role from profiles where id = p_user;
  select * into s from crm_settings where id = 1;
  select * into w from work_sessions where user_id = p_user and work_date = today;

  start_ts := today + coalesce(s.shift_start, '09:30'::time);
  end_ts := today + coalesce(s.shift_end, '18:30'::time);
  open_ts := start_ts - interval '5 minutes';
  is_day := extract(dow from today)::int = any(coalesce(s.working_days, '{1,2,3,4,5,6}'::int[]));
  exempt := is_manager_role(v_role);
  enforced := coalesce(s.enforce_calling_hours, true) and not exempt;
  need := case when exempt then 0 else coalesce(s.min_calls_required, 0) end;
  done := calls_on_day(p_user, today);
  started := w.started_at is not null;

  phase := case
    when not is_day then 'off_day'
    when local_ts < open_ts then 'too_early'
    when local_ts < start_ts then 'pre_shift'
    when local_ts < end_ts then 'in_shift'
    else 'after_shift'
  end;

  for i in 0..7 loop
    if extract(dow from today + i)::int = any(coalesce(s.working_days, '{1,2,3,4,5,6}'::int[]))
       and ((today + i) + coalesce(s.shift_start, '09:30'::time) - interval '5 minutes') > local_ts then
      next_ts := (today + i) + coalesce(s.shift_start, '09:30'::time) - interval '5 minutes';
      exit;
    end if;
  end loop;

  if exempt then
    reason := 'exempt';
  elsif not enforced then
    reason := 'disabled';
  else
    pending := phase = 'after_shift' and started and done < need and w.override_at is null;
    allowed := phase in ('pre_shift', 'in_shift') or pending;
    can_call := phase = 'in_shift' or pending;
    reason := case when pending then 'task_pending' when allowed then 'ok' else phase end;
  end if;

  return jsonb_build_object(
    'server_now', now(),
    'exempt', exempt,
    'work_date', today,
    'phase', phase,
    'enforced', enforced,
    'allowed', allowed,
    'can_call', can_call,
    'reason', reason,
    'login_opens_at', open_ts at time zone 'Asia/Kolkata',
    'shift_starts_at', start_ts at time zone 'Asia/Kolkata',
    'shift_ends_at', end_ts at time zone 'Asia/Kolkata',
    'next_login_at', next_ts at time zone 'Asia/Kolkata',
    'completed_calls', done,
    'min_calls_required', need,
    'remaining_calls', greatest(0, need - done),
    'task_pending', pending,
    'should_logout', enforced and phase = 'after_shift' and not pending,
    'started_at', w.started_at,
    'ended_at', w.ended_at,
    'end_reason', w.end_reason,
    'session_open', started and w.ended_at is null,
    'idle_paused_at', w.idle_paused_at,
    'override_at', w.override_at,
    'override_reason', w.override_reason
  );
end
$$;

create or replace function get_work_state()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  return work_policy_for(auth.uid());
end
$$;

create or replace function in_calling_hours()
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if is_admin() then
    return true;
  end if;
  return coalesce((work_policy_for(auth.uid())->>'can_call')::boolean, false);
end
$$;

create or replace function heartbeat_presence(p_active boolean default true)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  timeout_min int := 15;
  rec caller_presence%rowtype;
  w work_sessions%rowtype;
  elapsed int := 0;
  today date := ist_today();
  allowed int := 90;
  excess int := 0;
  working boolean;
  counting boolean;
  day_end timestamptz;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    return jsonb_build_object('online', true, 'working_seconds', 0, 'on_break', false,
      'break_seconds', 0, 'excess_break_seconds', 0, 'idle_strike_count', 0, 'work', work_policy_for(uid));
  end if;
  select coalesce(idle_timeout_min, 15) into timeout_min from crm_settings where id = 1;
  timeout_min := coalesce(timeout_min, 15);
  allowed := allowed_break_for(uid);

  insert into caller_presence (user_id, work_date, online, last_active_at, working_seconds, tick_at)
  values (uid, today, false, now(), 0, now())
  on conflict (user_id) do nothing;

  select * into rec from caller_presence where user_id = uid for update;
  if rec.work_date is distinct from today then
    day_end := (rec.work_date + 1)::timestamp at time zone 'Asia/Kolkata';
    update break_sessions
      set ended_at = greatest(started_at, least(now(), day_end)),
          duration_seconds = greatest(0, floor(extract(epoch from (least(now(), day_end) - started_at)))::int)
      where user_id = uid and ended_at is null;
    update work_sessions
      set ended_at = greatest(started_at, least(rec.tick_at, day_end)),
          end_reason = 'day_rollover',
          idle_paused_at = null,
          completed_calls = calls_on_day(uid, work_date),
          active_seconds = rec.working_seconds,
          break_seconds = rec.break_seconds,
          updated_at = now()
      where user_id = uid and work_date < today and started_at is not null and ended_at is null;
    rec.work_date := today;
    rec.working_seconds := 0;
    rec.break_seconds := 0;
    rec.break_warned := false;
    rec.on_break := false;
    rec.break_started_at := null;
    rec.idle_strike_count := 0;
    rec.online := false;
    rec.tick_at := now();
    rec.last_active_at := now();
  end if;

  select * into w from work_sessions where user_id = uid and work_date = today;
  working := w.started_at is not null and w.ended_at is null and w.idle_paused_at is null;

  if rec.tick_at is not null then
    elapsed := greatest(0, floor(extract(epoch from (now() - rec.tick_at)))::int);
  end if;

  counting := rec.on_break or (rec.online and working);
  if rec.on_break then
    rec.break_seconds := rec.break_seconds + elapsed;
    rec.online := false;
  elsif rec.online and working then
    -- Clients beat every 30s (60s in background tabs). Longer gaps mean the app was closed.
    rec.working_seconds := rec.working_seconds + least(elapsed, 150);
  end if;

  if rec.on_break or not working then
    rec.online := false;
  elsif p_active then
    rec.online := true;
    rec.last_active_at := now();
  else
    rec.online := false;
  end if;

  -- Carry the fractional second forward while counting.
  if counting and (rec.on_break or rec.online) and elapsed <= 150 then
    rec.tick_at := rec.tick_at + make_interval(secs => elapsed);
  else
    rec.tick_at := now();
  end if;
  rec.work_date := today;
  excess := greatest(0, rec.break_seconds - allowed * 60);

  if excess > 0 and not rec.break_warned then
    insert into activity_logs (user_id, kind, detail)
    values (uid, 'break_overtime', 'Break exceeded allowance by ' || excess || ' seconds');
    rec.break_warned := true;
  end if;

  update caller_presence set
    work_date = rec.work_date,
    online = rec.online,
    last_active_at = rec.last_active_at,
    working_seconds = rec.working_seconds,
    tick_at = rec.tick_at,
    on_break = rec.on_break,
    break_started_at = rec.break_started_at,
    break_seconds = rec.break_seconds,
    break_warned = rec.break_warned,
    idle_strike_count = rec.idle_strike_count
  where user_id = uid;

  update attendance
    set working_seconds = rec.working_seconds,
        presence = case when rec.online then 'online' else 'offline' end,
        last_active_at = rec.last_active_at
    where user_id = uid and work_date = today;
  perform sync_break_attendance(uid, rec.break_seconds);

  return jsonb_build_object(
    'online', rec.online,
    'working_seconds', rec.working_seconds,
    'idle_timeout_min', timeout_min,
    'last_active_at', rec.last_active_at,
    'on_break', rec.on_break,
    'break_started_at', rec.break_started_at,
    'break_seconds', rec.break_seconds,
    'allowed_break_minutes', allowed,
    'remaining_break_seconds', greatest(0, allowed * 60 - rec.break_seconds),
    'excess_break_seconds', excess,
    'idle_strike_count', rec.idle_strike_count,
    'work', work_policy_for(uid)
  );
end
$$;

create or replace function start_work_session()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  pol jsonb;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    return jsonb_build_object('online', true, 'working_seconds', 0, 'on_break', false,
      'break_seconds', 0, 'excess_break_seconds', 0, 'idle_strike_count', 0, 'work', work_policy_for(uid));
  end if;
  perform heartbeat_presence(false);
  pol := work_policy_for(uid);
  if not (pol->>'allowed')::boolean then
    raise exception 'Work can start only during the allowed shift window';
  end if;
  insert into work_sessions as w (user_id, work_date, started_at, min_calls_required, updated_at)
  values (uid, ist_today(), now(), (pol->>'min_calls_required')::int, now())
  on conflict (user_id, work_date) do update
    set started_at = coalesce(w.started_at, now()),
        ended_at = null,
        end_reason = null,
        idle_paused_at = null,
        paused = false,
        updated_at = now();
  update caller_presence set tick_at = now(), online = false where user_id = uid and not on_break;
  insert into activity_logs (user_id, kind, detail) values (uid, 'work_start', 'Started work');
  return heartbeat_presence(true);
end
$$;

create or replace function start_break()
returns jsonb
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
  if is_admin() then
    return jsonb_build_object('online', true, 'working_seconds', 0, 'on_break', false,
      'break_seconds', 0, 'excess_break_seconds', 0, 'idle_strike_count', 0, 'work', work_policy_for(uid));
  end if;
  perform heartbeat_presence(false);
  if not exists (select 1 from work_sessions where user_id = uid and work_date = ist_today() and started_at is not null and ended_at is null) then
    raise exception 'Start work before taking a break';
  end if;
  if exists (select 1 from caller_presence where user_id = uid and on_break) then
    return heartbeat_presence(false);
  end if;
  update work_sessions set idle_paused_at = null, paused = true, updated_at = now()
    where user_id = uid and work_date = ist_today();
  update caller_presence
    set on_break = true, break_started_at = now(), online = false, tick_at = now()
    where user_id = uid;
  if not exists (select 1 from break_sessions where user_id = uid and ended_at is null) then
    insert into break_sessions (user_id, work_date, started_at) values (uid, ist_today(), now());
  end if;
  insert into activity_logs (user_id, kind, detail) values (uid, 'break_start', 'Break started');
  return heartbeat_presence(false);
end
$$;

create or replace function end_break()
returns jsonb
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
  if is_admin() then
    return jsonb_build_object('online', true, 'working_seconds', 0, 'on_break', false,
      'break_seconds', 0, 'excess_break_seconds', 0, 'idle_strike_count', 0, 'work', work_policy_for(uid));
  end if;
  perform heartbeat_presence(false);
  if not exists (select 1 from caller_presence where user_id = uid and on_break) then
    return heartbeat_presence(true);
  end if;
  update break_sessions
    set ended_at = now(),
        duration_seconds = greatest(0, floor(extract(epoch from (now() - started_at)))::int)
    where user_id = uid and ended_at is null;
  update caller_presence
    set on_break = false, break_started_at = null, last_break_ended_at = now(), online = false, last_active_at = now(), tick_at = now()
    where user_id = uid;
  update work_sessions set paused = false, idle_paused_at = null, updated_at = now()
    where user_id = uid and work_date = ist_today();
  insert into activity_logs (user_id, kind, detail) values (uid, 'break_end', 'Break ended');
  return heartbeat_presence(true);
end
$$;

create or replace function record_idle_warning()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec attendance%rowtype;
  w work_sessions%rowtype;
  pol jsonb;
  strike int := 0;
  uname text;
  fname text;
  summary text;
  brk int := 0;
  work int := 0;
  counted boolean := false;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    return jsonb_build_object('strike', 0, 'counted', false, 'idle_warnings', 0, 'idle_strike_count', 0,
      'break_seconds', 0, 'working_seconds', 0, 'manager_alert', false);
  end if;

  -- Settle active time up to this moment before pausing.
  perform heartbeat_presence(false);
  select * into w from work_sessions where user_id = uid and work_date = ist_today() for update;
  select * into rec from attendance where user_id = uid and work_date = ist_today();
  pol := work_policy_for(uid);

  if w.started_at is not null and w.ended_at is null and w.idle_paused_at is null
     and not exists (select 1 from caller_presence where user_id = uid and on_break) then
    update work_sessions set idle_paused_at = now(), paused = true, updated_at = now()
      where user_id = uid and work_date = ist_today();

    if pol->>'phase' = 'in_shift' then
      counted := true;
      insert into attendance (user_id, work_date, login_at, last_active_at, status, auto_approved, idle_warnings, idle_strike_count)
      values (uid, ist_today(), now(), now(), 'Present', false, 1, 1)
      on conflict (user_id, work_date) do update
        set idle_warnings = attendance.idle_warnings + 1,
            idle_strike_count = attendance.idle_strike_count + 1,
            last_active_at = now()
      returning * into rec;
      update caller_presence set idle_strike_count = rec.idle_strike_count, online = false where user_id = uid;
      insert into activity_logs (user_id, kind, detail)
      values (uid, 'idle_warning', 'Strike ' || rec.idle_strike_count || ' · inactive during working hours');
    end if;
  end if;

  strike := coalesce(rec.idle_strike_count, 0);
  brk := coalesce(rec.break_seconds, 0);
  work := coalesce(rec.working_seconds, 0);

  if counted and strike = 3 then
    select username, full_name into uname, fname from profiles where id = uid;
    summary := coalesce(nullif(trim(fname), ''), uname, 'Telecaller')
      || ' reached strike 3 (3rd time during working hours). Idle warnings today: '
      || rec.idle_warnings
      || '. Working time: ' || work || 's. Break time: ' || brk || 's.';
    insert into manager_alerts (user_id, work_date, strike_count, title, detail, break_seconds, working_seconds, idle_warnings)
    values (uid, ist_today(), strike, 'Automatic Report Sent to Manager', summary, brk, work, rec.idle_warnings);
    insert into activity_logs (user_id, kind, detail)
    values (uid, 'manager_alert', 'Automatic Report Sent to Manager · ' || summary);
  end if;

  return jsonb_build_object(
    'strike', strike,
    'counted', counted,
    'idle_warnings', coalesce(rec.idle_warnings, 0),
    'idle_strike_count', strike,
    'break_seconds', brk,
    'working_seconds', work,
    'manager_alert', counted and strike = 3
  );
end
$$;

create or replace function resume_work_session()
returns jsonb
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
  if is_admin() then
    return jsonb_build_object('online', true, 'working_seconds', 0, 'on_break', false,
      'break_seconds', 0, 'excess_break_seconds', 0, 'idle_strike_count', 0, 'work', work_policy_for(uid));
  end if;
  perform heartbeat_presence(false);
  update work_sessions set idle_paused_at = null, paused = false, updated_at = now()
    where user_id = uid and work_date = ist_today() and idle_paused_at is not null;
  if found then
    update caller_presence set tick_at = now(), online = false where user_id = uid and not on_break;
    insert into activity_logs (user_id, kind, detail) values (uid, 'resume', 'Resumed working');
  end if;
  return heartbeat_presence(true);
end
$$;

create or replace function end_work_session(p_reason text default 'manual')
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  pol jsonb;
  rec caller_presence%rowtype;
  why text;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    if p_reason = 'auto' then
      return jsonb_build_object('ended', false, 'end_reason', 'exempt');
    end if;
    perform mark_logout_attendance();
    return jsonb_build_object('ended', true, 'end_reason', 'manual');
  end if;
  perform heartbeat_presence(false);
  pol := work_policy_for(uid);
  if (pol->>'task_pending')::boolean then
    raise exception 'Minimum task pending: % more calls required', pol->>'remaining_calls';
  end if;

  why := case
    when p_reason = 'auto' and pol->>'override_at' is not null then 'manager_override'
    when p_reason = 'auto' then 'auto_logout'
    else 'manual'
  end;

  update break_sessions
    set ended_at = now(),
        duration_seconds = greatest(0, floor(extract(epoch from (now() - started_at)))::int)
    where user_id = uid and ended_at is null;
  update caller_presence
    set on_break = false, break_started_at = null, online = false, tick_at = now()
    where user_id = uid
    returning * into rec;

  update work_sessions
    set ended_at = now(),
        end_reason = why,
        idle_paused_at = null,
        paused = false,
        completed_calls = (pol->>'completed_calls')::int,
        min_calls_required = (pol->>'min_calls_required')::int,
        active_seconds = rec.working_seconds,
        break_seconds = rec.break_seconds,
        updated_at = now()
    where user_id = uid and work_date = ist_today() and started_at is not null and ended_at is null;

  update attendance
    set logout_at = now(), last_active_at = now(), presence = 'offline',
        calls_made = (pol->>'completed_calls')::int
    where user_id = uid and work_date = ist_today();

  insert into activity_logs (user_id, kind, detail)
  values (uid, case when why = 'manual' then 'logout' else 'auto_logout' end,
    why || ' · calls ' || (pol->>'completed_calls') || '/' || (pol->>'min_calls_required')
    || ' · active ' || rec.working_seconds || 's · break ' || rec.break_seconds || 's');

  return jsonb_build_object('ended', true, 'end_reason', why);
end
$$;

create or replace function override_min_task(p_user uuid, p_reason text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  note text := coalesce(nullif(trim(p_reason), ''), 'Released by manager');
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if not exists (select 1 from profiles where id = p_user and not is_manager_role(role)) then
    raise exception 'Choose a telecaller';
  end if;
  insert into work_sessions as w (user_id, work_date, override_at, override_by, override_reason, updated_at)
  values (p_user, ist_today(), now(), auth.uid(), note, now())
  on conflict (user_id, work_date) do update
    set override_at = now(), override_by = auth.uid(), override_reason = note, updated_at = now();
  insert into activity_logs (user_id, kind, detail)
  values (p_user, 'task_override', 'Minimum task overridden by ' || auth.uid()::text || ': ' || note);
  return work_policy_for(p_user);
end
$$;

create or replace function get_team_work_state()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  return coalesce((
    select jsonb_agg(work_policy_for(p.id) || jsonb_build_object('user_id', p.id) order by coalesce(p.full_name, p.username))
    from profiles p
    where not is_manager_role(p.role) and p.active
  ), '[]'::jsonb);
end
$$;

create or replace function make_owner_lock_code(p_user uuid, p_batch int)
returns text
language sql
stable
security definer
set search_path = public
as $$
  select employee_lock_prefix(p_user) || '-B'
    || lpad(greatest(coalesce(p_batch, 1), 1)::text, greatest(2, length(greatest(coalesce(p_batch, 1), 1)::text)), '0');
$$;

create or replace function record_export(p_kind text, p_detail text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  insert into activity_logs (user_id, kind, detail)
  values (auth.uid(), 'export', left(coalesce(p_kind, 'csv') || coalesce(': ' || p_detail, ''), 300));
end
$$;

-- Keep the acknowledgement written by the "complete" action.
create or replace function reset_followup_reminder_state()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if new.follow_up is distinct from old.follow_up
     or new.follow_up_time is distinct from old.follow_up_time then
    new.reminder_dismissed_at := null;
    new.snoozed_until := null;
    if not (new.follow_up is null and new.reminder_acknowledged_at is not null
            and new.reminder_acknowledged_at is distinct from old.reminder_acknowledged_at) then
      new.reminder_acknowledged_at := null;
      new.reminder_slot := null;
    end if;
  end if;
  return new;
end
$$;

-- Evaluate the QVP joining month in IST.
do $$
declare
  def text;
  fixed text;
begin
  if to_regprocedure('public.get_qup(uuid,int,int)') is not null then
    def := pg_get_functiondef('public.get_qup(uuid,int,int)'::regprocedure);
    fixed := replace(def,
      'date_trunc(''month'', coalesce((select joined_at from profiles where id = p_user), now()))::date',
      'date_trunc(''month'', timezone(''Asia/Kolkata'', coalesce((select joined_at from profiles where id = p_user), now())))::date');
    if fixed <> def then execute fixed; end if;
  end if;
  -- Only Activ Health Platinum is a placeholder; ReAssure/Aspire Platinum+ need filtering.
  if to_regprocedure('public.health_rate_lookup(text,text,text)') is not null then
    def := pg_get_functiondef('public.health_rate_lookup(text,text,text)'::regprocedure);
    fixed := replace(def, 'ilike ''%Platinum%''', 'ilike ''%Activ Health Platinum%''');
    if fixed <> def then execute fixed; end if;
  end if;
end
$$;

revoke execute on function calls_on_day(uuid, date) from public, anon, authenticated;
revoke execute on function work_policy_for(uuid) from public, anon, authenticated;
revoke execute on function get_work_state() from public, anon;
revoke execute on function start_work_session() from public, anon;
revoke execute on function resume_work_session() from public, anon;
revoke execute on function end_work_session(text) from public, anon;
revoke execute on function override_min_task(uuid, text) from public, anon;
revoke execute on function get_team_work_state() from public, anon;
grant execute on function get_work_state() to authenticated;
grant execute on function start_work_session() to authenticated;
grant execute on function resume_work_session() to authenticated;
grant execute on function end_work_session(text) to authenticated;
grant execute on function override_min_task(uuid, text) to authenticated;
grant execute on function get_team_work_state() to authenticated;
grant execute on function calls_on_day(uuid, date) to service_role;
grant execute on function work_policy_for(uuid) to service_role;

notify pgrst, 'reload schema';


-- =============================================================================
-- Health rates v2: multi-batch bundle (Batches 1-6), plan catalog, batched lookup.
-- Requires health_rates.sql. Safe to re-run. Existing rows are kept.
-- =============================================================================

alter table health_rate_batches add column if not exists meta jsonb not null default '{}'::jsonb;

-- variant > 0 keeps source rows that share a natural key but carry different values.
alter table health_premium_rates add column if not exists variant int not null default 0;
alter table health_rider_rates add column if not exists variant int not null default 0;

do $$
declare c record;
begin
  for c in
    select conrelid::regclass as tbl, conname
    from pg_constraint
    where contype = 'u'
      and conrelid in ('public.health_premium_rates'::regclass, 'public.health_rider_rates'::regclass)
      and pg_get_constraintdef(oid) not like '%variant%'
  loop
    execute format('alter table %s drop constraint %I', c.tbl, c.conname);
  end loop;
end
$$;
create unique index if not exists health_premium_key_v2 on health_premium_rates
  (batch_id, insurer, plan_name, plan_code, policy_type, family_composition, sum_insured_label, eldest_age_band, zone, variant);
create unique index if not exists health_rider_key_v2 on health_rider_rates
  (batch_id, insurer, plan_name, rider_name, uin_number, variant);
create index if not exists health_premium_slice_idx on health_premium_rates (batch_id, insurer, plan_name, zone, sum_insured_label);

update health_premium_rates set sum_insured_label = 'UNLIMITED', sum_insured_inr = null
  where lower(sum_insured_label) = 'unlimited' and sum_insured_label <> 'UNLIMITED';

-- One row per plan, written by the importer after all rate rows are in.
create table if not exists health_plan_catalog (
  batch_id text not null references health_rate_batches(batch_id) on delete cascade,
  insurer text not null,
  plan_name text not null,
  uin_number text,
  source_url text,
  document_version text,
  row_count int not null default 0,
  is_placeholder boolean not null default false,
  zones text[] not null default '{}',
  sum_insured text[] not null default '{}',
  compositions text[] not null default '{}',
  age_bands text[] not null default '{}',
  gst_basis text not null default 'NOT_FOUND',
  pricing_mode text not null default 'chart',
  plan_kind text not null default 'base',
  kerala_zones text[] not null default '{}',
  caveats text[] not null default '{}',
  primary key (batch_id, insurer, plan_name)
);
alter table health_plan_catalog enable row level security;
drop policy if exists health_catalog_read on health_plan_catalog;
create policy health_catalog_read on health_plan_catalog
  for select to authenticated using ((select is_active()));
grant select on table health_plan_catalog to authenticated;
grant select, insert, update, delete on table health_plan_catalog to service_role;

create or replace function health_batch_no(p text)
returns int language sql immutable set search_path = public as $$
  select coalesce(nullif(substring(p from '\d+'), '')::int, 0)
$$;

-- Latest batch for each insurer + plan.
create or replace function health_rate_catalog()
returns table (batch_id text, is_verified boolean, insurer text, plan_name text, uin_number text, source_url text, document_version text)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
begin
  if not is_active() then return; end if;
  if exists (select 1 from health_plan_catalog) then
    return query
      select distinct on (c.insurer, c.plan_name)
        c.batch_id, b.is_verified, c.insurer, c.plan_name, c.uin_number, c.source_url, c.document_version
      from health_plan_catalog c join health_rate_batches b on b.batch_id = c.batch_id
      order by c.insurer, c.plan_name, health_batch_no(c.batch_id) desc;
  else
    return query
      select distinct on (r.insurer, r.plan_name)
        r.batch_id, r.is_verified, r.insurer, r.plan_name, r.uin_number, r.source_url, r.document_version
      from health_premium_rates r
      order by r.insurer, r.plan_name, health_batch_no(r.batch_id) desc;
  end if;
end
$$;

create or replace function health_rate_si_options()
returns table (sum_insured_label text)
language plpgsql stable security invoker set search_path = public as $$
#variable_conflict use_column
begin
  if not is_active() then return; end if;
  if exists (select 1 from health_plan_catalog) then
    return query
      select s.v from (select distinct unnest(c.sum_insured) as v from health_plan_catalog c where c.pricing_mode <> 'quote') s
      where s.v <> 'NOT_FOUND'
      order by case when s.v ~ '^[0-9]+(\.[0-9]+)?$' then s.v::numeric when s.v = 'UNLIMITED' then 1e15 else 1e16 end;
  else
    return query
      select s.v from (select distinct r.sum_insured_label as v from health_premium_rates r) s
      where s.v <> 'NOT_FOUND'
      order by case when s.v ~ '^[0-9]+(\.[0-9]+)?$' then s.v::numeric when s.v = 'UNLIMITED' then 1e15 else 1e16 end;
  end if;
end
$$;

-- Single-plan lookup. Placeholder plans return their row whatever zone or cover is asked.
create or replace function health_rate_lookup(p_plan_name text, p_zone text, p_sum_insured_label text)
returns setof health_premium_rates
language sql stable security invoker set search_path = public as $$
  select r.*
  from health_premium_rates r
  where (select is_active())
    and r.plan_name = p_plan_name
    and (
      (r.base_premium_label = 'NOT_FOUND' and r.sum_insured_label = 'NOT_FOUND')
      or ((p_zone is null or r.zone = p_zone)
          and r.sum_insured_label = case when upper(p_sum_insured_label) = 'UNLIMITED' then 'UNLIMITED' else p_sum_insured_label end)
    );
$$;

-- Many slices in one call. Returns one jsonb value, so the 1000-row API cap does not apply.
-- p_slices: [{"b":batch,"i":insurer,"p":plan,"z":zone,"s":sum_insured}]
create or replace function health_rate_slices(p_slices jsonb)
returns jsonb
language sql stable security invoker set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_array(r.batch_id, r.insurer, r.plan_name, r.zone, r.sum_insured_label,
    r.policy_type, r.family_composition, r.eldest_age_band, r.base_premium_label)), '[]'::jsonb)
  from jsonb_to_recordset(p_slices) as q(b text, i text, p text, z text, s text)
  join health_premium_rates r
    on r.batch_id = q.b and r.insurer = q.i and r.plan_name = q.p and r.zone = q.z and r.sum_insured_label = q.s
  where (select is_active());
$$;

create or replace function upsert_health_rate_batch(
  p_batch_id text, p_is_verified boolean, p_notes text, p_premium jsonb, p_riders jsonb, p_rules jsonb
)
returns jsonb
language plpgsql security invoker set search_path = public as $$
declare
  premium_n int := 0;
  rider_n int := 0;
  rule_n int := 0;
begin
  if current_user <> 'service_role' and not (select is_admin()) then
    raise exception 'Not allowed';
  end if;
  if p_batch_id is null or length(trim(p_batch_id)) = 0 then
    raise exception 'batch_id is required';
  end if;

  insert into health_rate_batches (batch_id, source_path, imported_at, is_verified, notes)
  values (p_batch_id, 'data/health-rates/' || p_batch_id, now(), coalesce(p_is_verified, false), p_notes)
  on conflict (batch_id) do update set
    imported_at = excluded.imported_at,
    is_verified = excluded.is_verified,
    notes = coalesce(excluded.notes, health_rate_batches.notes);

  if p_premium is not null then
    insert into health_premium_rates (
      batch_id, is_verified, insurer, plan_name, plan_code, uin_number, policy_type,
      family_composition, sum_insured_label, sum_insured_inr, eldest_age_band, zone,
      base_premium_label, base_premium_inr, effective_from, document_version, source_url, variant
    )
    select p_batch_id, coalesce(p_is_verified, false), x.insurer, x.plan_name, coalesce(nullif(x.plan_code, ''), 'NOT_FOUND'),
      x.uin_number, x.policy_type, x.family_composition, x.sum_insured_label, x.sum_insured_inr, x.eldest_age_band, x.zone,
      x.base_premium_label, x.base_premium_inr, x.effective_from, x.document_version, x.source_url, coalesce(x.variant, 0)
    from jsonb_to_recordset(p_premium) as x(
      insurer text, plan_name text, plan_code text, uin_number text, policy_type text,
      family_composition text, sum_insured_label text, sum_insured_inr numeric, eldest_age_band text, zone text,
      base_premium_label text, base_premium_inr numeric, effective_from text, document_version text, source_url text, variant int
    )
    on conflict (batch_id, insurer, plan_name, plan_code, policy_type, family_composition, sum_insured_label, eldest_age_band, zone, variant)
    do update set
      is_verified = excluded.is_verified, uin_number = excluded.uin_number, sum_insured_inr = excluded.sum_insured_inr,
      base_premium_label = excluded.base_premium_label, base_premium_inr = excluded.base_premium_inr,
      effective_from = excluded.effective_from, document_version = excluded.document_version, source_url = excluded.source_url;
    get diagnostics premium_n = row_count;
  end if;

  if p_riders is not null then
    insert into health_rider_rates (batch_id, is_verified, insurer, plan_name, uin_number, rider_name, pricing_type, rate_value, eligibility_notes, source_url, variant)
    select p_batch_id, coalesce(p_is_verified, false), x.insurer, x.plan_name, x.uin_number, x.rider_name,
      x.pricing_type, x.rate_value, x.eligibility_notes, x.source_url, coalesce(x.variant, 0)
    from jsonb_to_recordset(p_riders) as x(
      insurer text, plan_name text, uin_number text, rider_name text,
      pricing_type text, rate_value text, eligibility_notes text, source_url text, variant int
    )
    on conflict (batch_id, insurer, plan_name, rider_name, uin_number, variant) do update set
      is_verified = excluded.is_verified, pricing_type = excluded.pricing_type, rate_value = excluded.rate_value,
      eligibility_notes = excluded.eligibility_notes, source_url = excluded.source_url;
    get diagnostics rider_n = row_count;
  end if;

  if p_rules is not null then
    insert into health_rate_rules (batch_id, is_verified, insurer, plan_name, rule_type, rule_text, source_url)
    select p_batch_id, coalesce(p_is_verified, false), x.insurer, x.plan_name, x.rule_type, x.rule_text, x.source_url
    from jsonb_to_recordset(p_rules) as x(insurer text, plan_name text, rule_type text, rule_text text, source_url text)
    on conflict (batch_id, insurer, plan_name, rule_type) do update set
      is_verified = excluded.is_verified, rule_text = excluded.rule_text, source_url = excluded.source_url;
    get diagnostics rule_n = row_count;
  end if;

  return jsonb_build_object('batch_id', p_batch_id, 'premium_rows', premium_n, 'rider_rows', rider_n, 'rule_rows', rule_n);
end
$$;

revoke execute on function health_rate_slices(jsonb) from public, anon;
revoke execute on function health_batch_no(text) from public, anon;
grant execute on function health_rate_slices(jsonb) to authenticated, service_role;
grant execute on function health_batch_no(text) to authenticated, service_role;

notify pgrst, 'reload schema';


-- =============================================================================
-- Health estimator settings: insurer/plan visibility and share-card branding.
-- Requires is_admin() and is_active() from setup.sql. Safe to re-run.
-- =============================================================================

create table if not exists health_estimator_settings (
  id int primary key default 1 check (id = 1),
  agency_name text not null default '' check (length(agency_name) <= 80),
  agency_phone text not null default '' check (length(agency_phone) <= 30),
  show_agent_name boolean not null default false,
  show_agent_phone boolean not null default false,
  disabled_insurers text[] not null default '{}',
  disabled_plans text[] not null default '{}',
  updated_at timestamptz not null default now(),
  updated_by uuid references profiles(id) on delete set null
);
create index if not exists health_estimator_settings_by_idx on health_estimator_settings (updated_by);
insert into health_estimator_settings (id) values (1) on conflict (id) do nothing;

alter table health_estimator_settings enable row level security;
drop policy if exists health_settings_read on health_estimator_settings;
create policy health_settings_read on health_estimator_settings
  for select to authenticated using ((select is_active()));
drop policy if exists health_settings_admin on health_estimator_settings;
create policy health_settings_admin on health_estimator_settings
  for update to authenticated using ((select is_admin())) with check ((select is_admin()));
revoke all on table health_estimator_settings from anon;
grant select, update on table health_estimator_settings to authenticated;
grant select, insert, update, delete on table health_estimator_settings to service_role;

-- Applies one admin change atomically. p_kind: 'insurer', 'plan', or 'branding'.
create or replace function save_health_settings(p_kind text, p_keys text[] default '{}', p_enabled boolean default true, p_branding jsonb default null)
returns health_estimator_settings
language plpgsql security invoker set search_path = public as $$
declare r health_estimator_settings;
begin
  if not (select is_admin()) then raise exception 'Not allowed'; end if;
  p_keys := coalesce(p_keys, '{}');
  if p_kind = 'insurer' then
    update health_estimator_settings set
      disabled_insurers = array(select k from unnest(disabled_insurers) k where k <> all (p_keys)) || case when p_enabled then '{}'::text[] else p_keys end,
      updated_at = now(), updated_by = auth.uid()
    where id = 1 returning * into r;
  elsif p_kind = 'plan' then
    update health_estimator_settings set
      disabled_plans = array(select k from unnest(disabled_plans) k where k <> all (p_keys)) || case when p_enabled then '{}'::text[] else p_keys end,
      updated_at = now(), updated_by = auth.uid()
    where id = 1 returning * into r;
  elsif p_kind = 'branding' then
    update health_estimator_settings set
      agency_name = btrim(coalesce(p_branding->>'agency_name', '')),
      agency_phone = btrim(coalesce(p_branding->>'agency_phone', '')),
      show_agent_name = coalesce((p_branding->>'show_agent_name')::boolean, false),
      show_agent_phone = coalesce((p_branding->>'show_agent_phone')::boolean, false),
      updated_at = now(), updated_by = auth.uid()
    where id = 1 returning * into r;
  else
    raise exception 'Unknown setting %', p_kind;
  end if;
  if r.id is null then raise exception 'Health settings row is missing'; end if;
  return r;
end
$$;
revoke execute on function save_health_settings(text, text[], boolean, jsonb) from public, anon;
grant execute on function save_health_settings(text, text[], boolean, jsonb) to authenticated, service_role;

do $$
begin
  alter publication supabase_realtime add table health_estimator_settings;
exception
  when duplicate_object then null;
  when undefined_object then null;
end
$$;

-- Public branding for the login screen (branding_public.sql).
create or replace function get_public_branding()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'company_name', coalesce(nullif(trim(company_name), ''), 'Future Shield'),
    'company_logo_url', coalesce(company_logo_url, '')
  )
  from crm_settings
  where id = 1;
$$;

revoke all on function get_public_branding() from public;
grant execute on function get_public_branding() to anon, authenticated, service_role;

-- Phone normalization and duplicate lead cleanup (phone_dedupe.sql).
create or replace function normalize_phone(raw text)
returns text
language plpgsql
immutable
as $$
declare
  d text := regexp_replace(coalesce(raw, ''), '\D', '', 'g');
begin
  if d = '' then
    return '';
  end if;
  if length(d) = 12 and d like '91%' then
    d := substr(d, 3);
  end if;
  if length(d) = 11 and d like '0%' then
    d := substr(d, 2);
  end if;
  if length(d) > 10 then
    d := right(d, 10);
  end if;
  if length(d) = 12 and d like '91%' then
    d := substr(d, 3);
  end if;
  if length(d) = 11 and d like '0%' then
    d := substr(d, 2);
  end if;
  return d;
end
$$;

alter table leads add column if not exists phone_normalized text;

create or replace function leads_set_phone_normalized()
returns trigger
language plpgsql
as $$
begin
  new.phone_normalized := normalize_phone(new.phone);
  return new;
end
$$;

drop trigger if exists leads_phone_normalized_trg on leads;
do $$
begin
  begin
    execute 'create trigger leads_phone_normalized_trg before insert or update of phone on leads for each row execute function leads_set_phone_normalized()';
  exception when undefined_function or syntax_error then
    execute 'create trigger leads_phone_normalized_trg before insert or update of phone on leads for each row execute procedure leads_set_phone_normalized()';
  end;
end
$$;

update leads
set phone_normalized = normalize_phone(phone)
where phone_normalized is distinct from normalize_phone(phone);

create index if not exists leads_phone_normalized_idx
  on leads (phone_normalized);

do $$
begin
  if not exists (
    select 1
    from leads
    where phone_normalized ~ '^\d{10}$'
    group by phone_normalized
    having count(*) > 1
  ) then
    execute 'create unique index if not exists leads_phone_normalized_uidx on leads (phone_normalized) where phone_normalized ~ ''^\d{10}$''';
  end if;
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
    select 1 from dnc_phones
    where phone = p_phone
       or normalize_phone(phone) = normalize_phone(p_phone)
  ) or exists (
    select 1 from leads
    where status = 'Do Not Call'
      and (
        phone = p_phone
        or phone_normalized = normalize_phone(p_phone)
        or normalize_phone(phone) = normalize_phone(p_phone)
      )
  )
$$;

create or replace function lead_has_work_history(p_lead leads)
returns boolean
language sql
stable
as $$
  select
    exists (select 1 from calls c where c.lead_id = p_lead.id)
    or coalesce(p_lead.status, 'New') not in ('New', 'Unassigned')
    or nullif(trim(coalesce(p_lead.remarks, '')), '') is not null
    or p_lead.follow_up is not null
    or p_lead.last_called is not null
    or coalesce(p_lead.premium, 0) > 0
$$;

create or replace function pick_duplicate_keeper(p_phone text)
returns bigint
language sql
stable
security definer
set search_path = public
as $$
  select l.id
  from leads l
  where coalesce(l.phone_normalized, normalize_phone(l.phone)) = p_phone
  order by
    lead_has_work_history(l) desc,
    coalesce(l.last_activity_at, l.last_called, l.created_at) desc nulls last,
    l.id asc
  limit 1
$$;

drop function if exists import_pool_leads(jsonb);

create or replace function import_pool_leads(p_rows jsonb, p_update boolean default false)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  item jsonb;
  v_name text;
  v_phone text;
  v_raw text;
  v_place text;
  v_product text;
  v_id bigint;
  v_keep bigint;
  inserted int := 0;
  updated int := 0;
  duplicates int := 0;
  invalid int := 0;
  inserted_ids bigint[] := '{}';
  seen text[] := '{}';
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'No rows to import';
  end if;

  for item in select value from jsonb_array_elements(p_rows)
  loop
    v_name := nullif(trim(coalesce(item->>'name', '')), '');
    v_raw := coalesce(item->>'phone', '');
    v_phone := normalize_phone(v_raw);
    v_place := nullif(trim(coalesce(item->>'place', '')), '');
    v_product := nullif(trim(coalesce(item->>'product', '')), '');

    if v_name is null or v_phone !~ '^\d{10}$' then
      invalid := invalid + 1;
      continue;
    end if;
    if v_phone = any (seen) then
      duplicates := duplicates + 1;
      continue;
    end if;
    seen := seen || v_phone;

    if phone_is_dnc(v_phone) then
      duplicates := duplicates + 1;
      continue;
    end if;

    v_keep := pick_duplicate_keeper(v_phone);

    if v_keep is not null then
      if p_update then
        update leads
        set
          name = coalesce(v_name, name),
          place = coalesce(v_place, place),
          product = coalesce(v_product, product)
        where id = v_keep;
        updated := updated + 1;
      else
        duplicates := duplicates + 1;
      end if;
      continue;
    end if;

    begin
      insert into leads (name, phone, phone_normalized, place, product, assigned_to, status, source, is_reclaimed)
      values (v_name, v_phone, v_phone, v_place, v_product, null, 'New', 'import', false)
      returning id into v_id;
      inserted := inserted + 1;
      inserted_ids := inserted_ids || v_id;
    exception when unique_violation then
      duplicates := duplicates + 1;
    end;
  end loop;

  return jsonb_build_object(
    'inserted', inserted,
    'updated', updated,
    'duplicates', duplicates,
    'invalid', invalid,
    'ids', to_jsonb(inserted_ids)
  );
end
$$;

create or replace function add_reference_lead(p_name text, p_phone text, p_product text)
returns leads
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec leads%rowtype;
  phone text := normalize_phone(p_phone);
  batch int := 1;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if phone !~ '^\d{10}$' then
    raise exception 'Enter a valid 10-digit phone number';
  end if;
  if phone_is_dnc(phone) then
    raise exception 'This phone number is on the Do Not Call list';
  end if;
  if exists (
    select 1 from leads
    where coalesce(phone_normalized, normalize_phone(leads.phone)) = phone
  ) then
    raise exception 'This phone number already exists';
  end if;
  select coalesce(last_assignment_batch, 0) into batch from crm_settings where id = 1;
  if batch < 1 then batch := 1; end if;
  insert into leads (name, phone, phone_normalized, product, assigned_to, status, source, created_by, assignment_batch, owner_lock_code)
  values (nullif(trim(p_name), ''), phone, phone, nullif(trim(p_product), ''), uid, 'New', 'reference', uid, batch, make_owner_lock_code(uid, batch))
  returning * into rec;
  return rec;
end
$$;

create or replace function preview_duplicate_leads()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  groups int := 0;
  extra int := 0;
  samples jsonb := '[]'::jsonb;
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;

  with keyed as (
    select
      l.id,
      l.name,
      l.phone,
      l.status,
      coalesce(nullif(l.phone_normalized, ''), normalize_phone(l.phone)) as phone_key,
      lead_has_work_history(l) as has_history,
      coalesce(l.last_activity_at, l.last_called, l.created_at) as touched_at
    from leads l
    where coalesce(nullif(l.phone_normalized, ''), normalize_phone(l.phone)) ~ '^\d{10}$'
  ),
  ranked as (
    select
      keyed.*,
      row_number() over (
        partition by phone_key
        order by has_history desc, touched_at desc nulls last, id asc
      ) as rn,
      count(*) over (partition by phone_key) as grp_count
    from keyed
  ),
  dups as (
    select phone_key, max(grp_count) as grp_count,
      min(id) filter (where rn = 1) as keep_id,
      min(name) filter (where rn = 1) as keep_name,
      min(phone) filter (where rn = 1) as keep_phone,
      array_agg(id order by id) filter (where rn > 1) as remove_ids
    from ranked
    where grp_count > 1
    group by phone_key
  )
  select
    coalesce(count(*), 0),
    coalesce(sum(grp_count - 1), 0),
    coalesce((
      select jsonb_agg(jsonb_build_object(
        'phone', phone_key,
        'keep_id', keep_id,
        'keep_name', keep_name,
        'keep_phone', keep_phone,
        'remove_ids', to_jsonb(remove_ids),
        'count', grp_count
      ) order by phone_key)
      from (select * from dups order by phone_key limit 25) s
    ), '[]'::jsonb)
  into groups, extra, samples
  from dups;

  return jsonb_build_object(
    'groups', groups,
    'extra_rows', extra,
    'samples', samples
  );
end
$$;

drop function if exists remove_duplicate_leads();

create or replace function remove_duplicate_leads(p_limit int default 80)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  rec record;
  loser bigint;
  removed int := 0;
  moved_calls int := 0;
  chunk int := 0;
  cap int := greatest(1, least(coalesce(p_limit, 80), 200));
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;

  for rec in
    with keyed as (
      select
        l.id,
        coalesce(nullif(l.phone_normalized, ''), normalize_phone(l.phone)) as phone_key,
        lead_has_work_history(l) as has_history,
        coalesce(l.last_activity_at, l.last_called, l.created_at) as touched_at
      from leads l
      where coalesce(nullif(l.phone_normalized, ''), normalize_phone(l.phone)) ~ '^\d{10}$'
    ),
    ranked as (
      select
        keyed.*,
        row_number() over (
          partition by phone_key
          order by has_history desc, touched_at desc nulls last, id asc
        ) as rn,
        count(*) over (partition by phone_key) as grp_count
      from keyed
    )
    select
      phone_key,
      min(id) filter (where rn = 1) as keep_id,
      array_agg(id) filter (where rn > 1) as remove_ids
    from ranked
    where grp_count > 1
    group by phone_key
  loop
    foreach loser in array rec.remove_ids
    loop
      exit when removed >= cap;
      update calls set lead_id = rec.keep_id where lead_id = loser;
      get diagnostics chunk = row_count;
      moved_calls := moved_calls + chunk;

      update dnc_phones set lead_id = rec.keep_id where lead_id = loser;
      update work_sessions set current_lead_id = rec.keep_id where current_lead_id = loser;

      delete from leads where id = loser;
      removed := removed + 1;
    end loop;
    exit when removed >= cap;
  end loop;

  if not exists (
    select 1
    from leads
    where phone_normalized ~ '^\d{10}$'
    group by phone_normalized
    having count(*) > 1
  ) then
    execute 'create unique index if not exists leads_phone_normalized_uidx on leads (phone_normalized) where phone_normalized ~ ''^\d{10}$''';
  end if;

  return jsonb_build_object(
    'removed', removed,
    'moved_calls', moved_calls
  );
end
$$;

revoke execute on function normalize_phone(text) from public, anon;
revoke execute on function lead_has_work_history(leads) from public, anon, authenticated;
revoke execute on function pick_duplicate_keeper(text) from public, anon, authenticated;
revoke execute on function import_pool_leads(jsonb, boolean) from public, anon;
revoke execute on function preview_duplicate_leads() from public, anon;
revoke execute on function remove_duplicate_leads(int) from public, anon;
revoke execute on function add_reference_lead(text, text, text) from public, anon;
revoke execute on function phone_is_dnc(text) from public, anon;

grant execute on function normalize_phone(text) to authenticated, service_role;
grant execute on function import_pool_leads(jsonb, boolean) to authenticated, service_role;
grant execute on function preview_duplicate_leads() to authenticated, service_role;
grant execute on function remove_duplicate_leads(int) to authenticated, service_role;
grant execute on function add_reference_lead(text, text, text) to authenticated, service_role;
grant execute on function phone_is_dnc(text) to authenticated, service_role;

-- Internal chat + call duration tracking (chat_calls.sql).
-- Internal chat + call duration tracking.
-- Safe to re-run. Included at the end of migration.sql.

create table if not exists messages (
  id bigint generated always as identity primary key,
  sender_id uuid not null references profiles(id) on delete cascade,
  receiver_id uuid references profiles(id) on delete cascade,
  sender_role text not null,
  message text not null,
  is_broadcast boolean not null default false,
  is_read boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists message_reads (
  message_id bigint not null references messages(id) on delete cascade,
  user_id uuid not null references profiles(id) on delete cascade,
  read_at timestamptz not null default now(),
  primary key (message_id, user_id)
);

create index if not exists messages_receiver_created_idx
  on messages (receiver_id, created_at desc);
create index if not exists messages_sender_created_idx
  on messages (sender_id, created_at desc);
create index if not exists messages_unread_idx
  on messages (receiver_id, is_read)
  where is_read = false;
create index if not exists messages_broadcast_created_idx
  on messages (created_at desc)
  where is_broadcast = true;
create index if not exists message_reads_user_idx
  on message_reads (user_id, message_id);

alter table messages enable row level security;
alter table message_reads enable row level security;

drop policy if exists messages_select on messages;
create policy messages_select on messages
  for select to authenticated
  using (
    (select is_active())
    and (
      (select is_admin())
      or sender_id = (select auth.uid())
      or receiver_id = (select auth.uid())
      or is_broadcast = true
    )
  );

drop policy if exists messages_insert on messages;
create policy messages_insert on messages
  for insert to authenticated
  with check (
    (select is_active())
    and sender_id = (select auth.uid())
    and (
      (
        (select is_admin())
        and is_broadcast = true
        and receiver_id is null
      )
      or (
        (select is_admin())
        and is_broadcast = false
        and receiver_id is not null
      )
      or (
        not (select is_admin())
        and is_broadcast = false
        and receiver_id is not null
      )
    )
  );

drop policy if exists messages_update on messages;
create policy messages_update on messages
  for update to authenticated
  using (
    (select is_active())
    and receiver_id = (select auth.uid())
  )
  with check (
    (select is_active())
    and receiver_id = (select auth.uid())
  );

drop policy if exists message_reads_select on message_reads;
create policy message_reads_select on message_reads
  for select to authenticated
  using (
    (select is_active())
    and (
      user_id = (select auth.uid())
      or (select is_admin())
    )
  );

drop policy if exists message_reads_insert on message_reads;
create policy message_reads_insert on message_reads
  for insert to authenticated
  with check (
    (select is_active())
    and user_id = (select auth.uid())
  );

grant select, insert, update on table messages to authenticated;
grant select, insert, update, delete on table messages to service_role;
grant select, insert on table message_reads to authenticated;
grant select, insert, update, delete on table message_reads to service_role;

do $$
begin
  alter publication supabase_realtime add table messages;
exception
  when duplicate_object then null;
  when undefined_object then null;
end
$$;

do $$
begin
  alter publication supabase_realtime add table message_reads;
exception
  when duplicate_object then null;
  when undefined_object then null;
end
$$;

alter table messages replica identity full;
alter table message_reads replica identity full;

create or replace function touch_chat_presence()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null or not is_active() then
    return;
  end if;
  insert into caller_presence (user_id, work_date, online, last_active_at, working_seconds, tick_at)
  values (uid, (now() at time zone 'Asia/Kolkata')::date, false, now(), 0, now())
  on conflict (user_id) do update
    set last_active_at = now();
end
$$;

create or replace function chat_directory()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  result jsonb;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id,
    'name', coalesce(nullif(p.full_name, ''), p.username, 'User'),
    'role', p.role,
    'online', cp.last_active_at > now() - interval '3 minutes',
    'unread', (
      select count(*) from messages m
      where m.receiver_id = uid
        and m.sender_id = p.id
        and m.is_read = false
        and m.is_broadcast = false
    )
  ) order by p.full_name, p.username), '[]'::jsonb)
  into result
  from profiles p
  left join caller_presence cp on cp.user_id = p.id
  where p.active
    and p.id <> uid
    and (
      (is_admin() and lower(btrim(p.role)) = 'caller')
      or (not is_admin() and lower(btrim(p.role)) in ('admin', 'manager'))
    );

  return result;
end
$$;

drop function if exists send_chat_message(text, uuid, boolean);
drop function if exists send_chat_message(text, uuid, boolean, uuid[]);
drop function if exists send_chat_message(boolean, text, uuid, uuid[]);

create or replace function send_chat_message(
  p_message text,
  p_receiver uuid default null,
  p_broadcast boolean default false,
  p_receivers uuid[] default null
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  role_name text;
  body text := nullif(trim(coalesce(p_message, '')), '');
  rec record;
  target uuid;
  targets uuid[];
  inserted int := 0;
  first_id bigint;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if body is null then
    raise exception 'Enter a message';
  end if;
  if length(body) > 2000 then
    raise exception 'Message is too long';
  end if;

  select lower(btrim(role)) into role_name from profiles where id = uid;

  if p_broadcast then
    if not is_admin() then
      raise exception 'Only managers can broadcast';
    end if;
    insert into messages (sender_id, receiver_id, sender_role, message, is_broadcast, is_read)
    values (uid, null, role_name, body, true, false)
    returning id into first_id;
    return jsonb_build_object('inserted', 1, 'id', first_id, 'is_broadcast', true);
  end if;

  if is_admin() then
    targets := coalesce(p_receivers, '{}'::uuid[]);
    if p_receiver is not null and not (p_receiver = any(targets)) then
      targets := array_append(targets, p_receiver);
    end if;
    if coalesce(array_length(targets, 1), 0) = 0 then
      raise exception 'Choose a telecaller';
    end if;
    foreach target in array targets
    loop
      if not exists (
        select 1 from profiles
        where id = target and active and lower(btrim(role)) = 'caller'
      ) then
        raise exception 'Choose a telecaller';
      end if;
      insert into messages (sender_id, receiver_id, sender_role, message, is_broadcast, is_read)
      values (uid, target, role_name, body, false, false)
      returning id into first_id;
      inserted := inserted + 1;
    end loop;
    return jsonb_build_object('inserted', inserted, 'id', first_id, 'is_broadcast', false);
  end if;

  for rec in
    select id from profiles
    where active and lower(btrim(role)) in ('admin', 'manager')
  loop
    insert into messages (sender_id, receiver_id, sender_role, message, is_broadcast, is_read)
    values (uid, rec.id, role_name, body, false, false)
    returning id into first_id;
    inserted := inserted + 1;
  end loop;
  if inserted = 0 then
    raise exception 'No manager is available to receive this message';
  end if;
  return jsonb_build_object('inserted', inserted, 'id', first_id, 'is_broadcast', false);
end
$$;

create or replace function mark_chat_read(p_sender uuid default null)
returns int
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  n int := 0;
  extra int := 0;
begin
  if uid is null or not is_active() then
    return 0;
  end if;

  update messages
  set is_read = true
  where receiver_id = uid
    and is_read = false
    and (p_sender is null or sender_id = p_sender);
  get diagnostics n = row_count;

  if p_sender is null then
    insert into message_reads (message_id, user_id)
    select m.id, uid
    from messages m
    where m.is_broadcast = true
      and m.receiver_id is null
      and m.sender_id <> uid
      and not exists (
        select 1 from message_reads r
        where r.message_id = m.id and r.user_id = uid
      )
    on conflict do nothing;
    get diagnostics extra = row_count;
    n := n + extra;
  end if;

  return n;
end
$$;

alter table calls add column if not exists call_started_at timestamptz;
alter table calls add column if not exists call_ended_at timestamptz;
alter table calls add column if not exists duration_seconds int not null default 0;
alter table calls add column if not exists call_status text;
alter table calls add column if not exists remark text;

update calls
set
  call_status = coalesce(call_status, status),
  remark = coalesce(remark, remarks),
  call_ended_at = coalesce(call_ended_at, at)
where call_status is null or remark is null or call_ended_at is null;

create index if not exists calls_caller_at_idx
  on calls (caller, at desc);
create index if not exists calls_status_at_idx
  on calls (status, at desc);

drop function if exists log_call(bigint, text, date, numeric, text, time, text, text);

create or replace function log_call(
  p_lead bigint,
  p_status text,
  p_follow date,
  p_premium numeric,
  p_remarks text,
  p_follow_time time default null,
  p_plan text default null,
  p_skip_reason text default null,
  p_call_started_at timestamptz default null,
  p_call_ended_at timestamptz default null,
  p_duration_seconds int default null
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  lead_row leads%rowtype;
  started timestamptz := p_call_started_at;
  ended timestamptz := coalesce(p_call_ended_at, now());
  duration int := p_duration_seconds;
  allowed text[] := array[
    'New','No Answer','Busy','Switched Off','Connected','Interested','Follow Up',
    'Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call'
  ];
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if p_status is null or not (p_status = any(allowed)) then
    raise exception 'Choose a valid outcome';
  end if;
  if p_status in ('Follow Up', 'Interested') and p_follow is null then
    raise exception 'Choose a follow-up date';
  end if;
  if not is_admin() and nullif(trim(coalesce(p_remarks, '')), '') is null then
    raise exception 'Enter a note describing what the customer said';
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

  if started is not null and ended < started then
    ended := started;
  end if;
  if duration is null then
    duration := case
      when started is null then 0
      else greatest(0, floor(extract(epoch from (ended - started)))::int)
    end;
  end if;
  duration := greatest(0, coalesce(duration, 0));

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
    last_called = now(),
    last_activity_at = now(),
    sold_at = case
      when p_status = 'Closed - Sold' and lead_row.status is distinct from 'Closed - Sold' then now()
      when p_status = 'Closed - Sold' then coalesce(lead_row.sold_at, now())
      else null
    end
  where id = p_lead
    and assigned_to = uid;

  if not found then
    raise exception 'Not your lead';
  end if;

  insert into calls (
    lead_id, caller, status, remarks, follow_up_time, plan_name, skip_reason,
    call_started_at, call_ended_at, duration_seconds, call_status, remark
  )
  values (
    p_lead, uid, p_status, p_remarks, p_follow_time, p_plan, p_skip_reason,
    started, ended, duration, p_status, p_remarks
  );

  if p_status = 'Do Not Call' then
    insert into dnc_phones (phone, lead_id, reason)
    values (lead_row.phone, p_lead, coalesce(nullif(p_remarks, ''), 'Do Not Call'))
    on conflict (phone) do update
      set lead_id = excluded.lead_id,
          reason = excluded.reason;
  end if;
end
$$;

revoke execute on function touch_chat_presence() from public, anon;
revoke execute on function chat_directory() from public, anon;
revoke execute on function send_chat_message(text, uuid, boolean, uuid[]) from public, anon;
revoke execute on function mark_chat_read(uuid) from public, anon;
revoke execute on function log_call(bigint, text, date, numeric, text, time, text, text, timestamptz, timestamptz, int) from public, anon;

grant execute on function touch_chat_presence() to authenticated, service_role;
grant execute on function chat_directory() to authenticated, service_role;
grant execute on function send_chat_message(text, uuid, boolean, uuid[]) to authenticated, service_role;
grant execute on function mark_chat_read(uuid) to authenticated, service_role;
grant execute on function log_call(bigint, text, date, numeric, text, time, text, text, timestamptz, timestamptz, int) to authenticated, service_role;

notify pgrst, 'reload schema';

-- Campaign / Hot lead priority (campaign_leads.sql).
-- Campaign / Hot lead priority for bulk upload and caller queues.
-- Safe to re-run. Included at the end of migration.sql.

alter table leads add column if not exists is_campaign_lead boolean not null default false;
alter table leads add column if not exists priority_level int not null default 0;
alter table leads add column if not exists lead_source text;

do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'leads' and column_name = 'source'
  ) then
    update leads
    set lead_source = coalesce(nullif(lead_source, ''), source, 'import')
    where lead_source is null;
  else
    update leads
    set lead_source = coalesce(nullif(lead_source, ''), 'import')
    where lead_source is null;
  end if;
end
$$;

create index if not exists leads_priority_level_idx
  on leads (priority_level desc, id);
create index if not exists leads_campaign_queue_idx
  on leads (assigned_to, priority_level desc, id)
  where is_campaign_lead = true;

drop function if exists get_caller_queue();

create or replace function get_caller_queue()
returns table (
  id bigint,
  name text,
  phone text,
  product text,
  status text,
  follow_up date,
  remarks text,
  lead_type text,
  queue_rank int,
  is_campaign_lead boolean,
  priority_level int
)
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  today date := ist_today();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  return query
  select q.id, q.name, q.phone, q.product, q.status, q.follow_up, q.remarks, q.lead_type, q.queue_rank, q.is_campaign_lead, q.priority_level
  from (
    select l.id, l.name, l.phone, l.product, l.status, l.follow_up, l.remarks,
      coalesce(l.is_campaign_lead, false) as is_campaign_lead,
      coalesce(l.priority_level, 0) as priority_level,
      case
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then 'Follow-up'
        when coalesce(l.is_campaign_lead, false)
          and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call')
          and (l.last_called is null or (timezone('Asia/Kolkata', l.last_called))::date < today) then 'Campaign'
        when l.status in ('No Answer','Busy') and l.last_called is not null
          and (timezone('Asia/Kolkata', l.last_called))::date = today - 1 then 'Not Attending'
        when l.status = 'New' then 'Fresh'
        else null
      end as lead_type,
      case
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call')
          and coalesce(l.is_campaign_lead, false) then 0
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then 1
        when coalesce(l.is_campaign_lead, false)
          and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call')
          and (l.last_called is null or (timezone('Asia/Kolkata', l.last_called))::date < today) then 2
        when l.status in ('No Answer','Busy') and l.last_called is not null
          and (timezone('Asia/Kolkata', l.last_called))::date = today - 1 then 3
        when l.status = 'New' then 4
        else 9
      end as queue_rank
    from leads l
    where l.assigned_to = uid
  ) q
  where q.lead_type is not null
  order by q.queue_rank, q.priority_level desc, q.follow_up nulls last, q.id;
end
$$;

drop function if exists import_pool_leads(jsonb);
drop function if exists import_pool_leads(jsonb, boolean);
drop function if exists import_pool_leads(jsonb, boolean, boolean, boolean);

create or replace function import_pool_leads(
  p_rows jsonb,
  p_update boolean default false,
  p_campaign boolean default false,
  p_keep_duplicates boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  item jsonb;
  v_name text;
  v_phone text;
  v_raw text;
  v_place text;
  v_product text;
  v_id bigint;
  v_keep bigint;
  inserted int := 0;
  updated int := 0;
  duplicates int := 0;
  kept int := 0;
  invalid int := 0;
  inserted_ids bigint[] := '{}';
  kept_ids bigint[] := '{}';
  seen text[] := '{}';
  campaign_on boolean := coalesce(p_campaign, false);
  keep_dups boolean := campaign_on and coalesce(p_keep_duplicates, false);
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Admin only';
  end if;
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'No rows to import';
  end if;

  for item in select value from jsonb_array_elements(p_rows)
  loop
    v_name := nullif(trim(coalesce(item->>'name', '')), '');
    v_raw := coalesce(item->>'phone', '');
    v_phone := normalize_phone(v_raw);
    v_place := nullif(trim(coalesce(item->>'place', '')), '');
    v_product := nullif(trim(coalesce(item->>'product', '')), '');

    if v_name is null or v_phone !~ '^\d{10}$' then
      invalid := invalid + 1;
      continue;
    end if;
    if v_phone = any (seen) then
      duplicates := duplicates + 1;
      continue;
    end if;
    seen := seen || v_phone;

    if phone_is_dnc(v_phone) then
      duplicates := duplicates + 1;
      continue;
    end if;

    v_keep := pick_duplicate_keeper(v_phone);

    if v_keep is not null then
      if keep_dups then
        update leads
        set
          is_campaign_lead = true,
          priority_level = greatest(coalesce(priority_level, 0), 100),
          lead_source = 'Campaign'
        where id = v_keep;
        kept := kept + 1;
        kept_ids := kept_ids || v_keep;
      elsif p_update then
        update leads
        set
          name = coalesce(v_name, name),
          place = coalesce(v_place, place),
          product = coalesce(v_product, product)
        where id = v_keep;
        updated := updated + 1;
      else
        duplicates := duplicates + 1;
      end if;
      continue;
    end if;

    begin
      insert into leads (
        name, phone, phone_normalized, place, product, assigned_to, status, source,
        is_reclaimed, is_campaign_lead, priority_level, lead_source
      )
      values (
        v_name, v_phone, v_phone, v_place, v_product, null, 'New',
        case when campaign_on then 'Campaign' else 'import' end,
        false, campaign_on, case when campaign_on then 100 else 0 end,
        case when campaign_on then 'Campaign' else 'import' end
      )
      returning id into v_id;
      inserted := inserted + 1;
      inserted_ids := inserted_ids || v_id;
    exception when unique_violation then
      duplicates := duplicates + 1;
    end;
  end loop;

  return jsonb_build_object(
    'inserted', inserted,
    'updated', updated,
    'duplicates', duplicates,
    'kept', kept,
    'invalid', invalid,
    'ids', to_jsonb(inserted_ids),
    'kept_ids', to_jsonb(kept_ids)
  );
end
$$;

revoke execute on function get_caller_queue() from public, anon;
revoke execute on function import_pool_leads(jsonb, boolean, boolean, boolean) from public, anon;
grant execute on function get_caller_queue() to authenticated, service_role;
grant execute on function import_pool_leads(jsonb, boolean, boolean, boolean) to authenticated, service_role;

-- Break-mode persistence helpers. Safe to re-run.
-- Break start/end already live on caller_presence and break_sessions (Asia/Kolkata work_date).

alter table caller_presence add column if not exists last_break_ended_at timestamptz;

create or replace function end_break()
returns jsonb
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
  if is_admin() then
    return jsonb_build_object('online', true, 'working_seconds', 0, 'on_break', false,
      'break_seconds', 0, 'excess_break_seconds', 0, 'idle_strike_count', 0, 'work', work_policy_for(uid));
  end if;
  perform heartbeat_presence(false);
  if not exists (select 1 from caller_presence where user_id = uid and on_break) then
    return heartbeat_presence(true);
  end if;
  update break_sessions
    set ended_at = now(),
        duration_seconds = greatest(0, floor(extract(epoch from (now() - started_at)))::int)
    where user_id = uid and ended_at is null;
  update caller_presence
    set on_break = false, break_started_at = null, last_break_ended_at = now(),
        online = false, last_active_at = now(), tick_at = now()
    where user_id = uid;
  update work_sessions set paused = false, idle_paused_at = null, updated_at = now()
    where user_id = uid and work_date = ist_today();
  insert into activity_logs (user_id, kind, detail) values (uid, 'break_end', 'Break ended');
  return heartbeat_presence(true);
end
$$;

create or replace function record_idle_warning()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec attendance%rowtype;
  w work_sessions%rowtype;
  pol jsonb;
  strike int := 0;
  uname text;
  fname text;
  summary text;
  brk int := 0;
  work int := 0;
  counted boolean := false;
  ended timestamptz;
  idle_min int := 15;
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    return jsonb_build_object('strike', 0, 'counted', false, 'idle_warnings', 0, 'idle_strike_count', 0,
      'break_seconds', 0, 'working_seconds', 0, 'manager_alert', false);
  end if;

  perform heartbeat_presence(false);
  select * into w from work_sessions where user_id = uid and work_date = ist_today() for update;
  select * into rec from attendance where user_id = uid and work_date = ist_today();
  pol := work_policy_for(uid);
  select last_break_ended_at into ended from caller_presence where user_id = uid;
  select greatest(1, coalesce(idle_timeout_min, 15)) into idle_min from crm_settings where id = 1;

  -- Never count a strike while on break, or before the idle window after resume.
  if w.started_at is not null and w.ended_at is null and w.idle_paused_at is null
     and not exists (select 1 from caller_presence where user_id = uid and on_break)
     and (ended is null or ended <= now() - make_interval(mins => idle_min)) then
    update work_sessions set idle_paused_at = now(), paused = true, updated_at = now()
      where user_id = uid and work_date = ist_today();

    if pol->>'phase' = 'in_shift' then
      counted := true;
      insert into attendance (user_id, work_date, login_at, last_active_at, status, auto_approved, idle_warnings, idle_strike_count)
      values (uid, ist_today(), now(), now(), 'Present', false, 1, 1)
      on conflict (user_id, work_date) do update
        set idle_warnings = attendance.idle_warnings + 1,
            idle_strike_count = attendance.idle_strike_count + 1,
            last_active_at = now()
      returning * into rec;
      update caller_presence set idle_strike_count = rec.idle_strike_count, online = false where user_id = uid;
      insert into activity_logs (user_id, kind, detail)
      values (uid, 'idle_warning', 'Strike ' || rec.idle_strike_count || ' · inactive during working hours');
    end if;
  end if;

  strike := coalesce(rec.idle_strike_count, 0);
  brk := coalesce(rec.break_seconds, 0);
  work := coalesce(rec.working_seconds, 0);

  if counted and strike = 3 then
    select username, full_name into uname, fname from profiles where id = uid;
    summary := coalesce(nullif(trim(fname), ''), uname, 'Telecaller')
      || ' reached strike 3 (3rd time during working hours). Idle warnings today: '
      || rec.idle_warnings
      || '. Working time: ' || work || 's. Break time: ' || brk || 's.';
    insert into manager_alerts (user_id, work_date, strike_count, title, detail, break_seconds, working_seconds, idle_warnings)
    values (uid, ist_today(), strike, 'Automatic Report Sent to Manager', summary, brk, work, rec.idle_warnings);
    insert into activity_logs (user_id, kind, detail)
    values (uid, 'manager_alert', 'Automatic Report Sent to Manager · ' || summary);
  end if;

  return jsonb_build_object(
    'strike', strike,
    'counted', counted,
    'idle_warnings', coalesce(rec.idle_warnings, 0),
    'idle_strike_count', strike,
    'break_seconds', brk,
    'working_seconds', work,
    'manager_alert', counted and strike = 3
  );
end
$$;

revoke execute on function end_break() from public, anon;
revoke execute on function record_idle_warning() from public, anon;
grant execute on function end_break() to authenticated, service_role;
grant execute on function record_idle_warning() to authenticated, service_role;

notify pgrst, 'reload schema';

-- Strike history and same-day re-login lock
-- Strike history, daily/monthly counts, and telecaller same-day re-login lock.
-- Safe to run more than once. Does not change Admin/Manager 24/7 access.

create table if not exists strike_events (
  id bigint generated always as identity primary key,
  user_id uuid not null references profiles(id) on delete cascade,
  work_date date not null,
  month_key text not null,
  daily_count int not null check (daily_count >= 0),
  monthly_count int not null check (monthly_count >= 0),
  reason text not null default 'Inactive during working hours',
  created_at timestamptz not null default now()
);
create index if not exists strike_events_user_date_idx on strike_events (user_id, work_date desc, created_at desc);
create index if not exists strike_events_month_idx on strike_events (user_id, month_key);

create table if not exists caller_day_locks (
  user_id uuid not null references profiles(id) on delete cascade,
  work_date date not null,
  locked_at timestamptz not null default now(),
  unlocked_at timestamptz,
  unlocked_by uuid references profiles(id) on delete set null,
  primary key (user_id, work_date)
);
create index if not exists caller_day_locks_date_idx on caller_day_locks (work_date, unlocked_at);

alter table strike_events enable row level security;
alter table caller_day_locks enable row level security;

drop policy if exists strike_events_read on strike_events;
create policy strike_events_read on strike_events
  for select to authenticated
  using ((select is_admin()) or ((select is_active()) and user_id = (select auth.uid())));

drop policy if exists caller_day_locks_read on caller_day_locks;
create policy caller_day_locks_read on caller_day_locks
  for select to authenticated
  using ((select is_admin()) or ((select is_active()) and user_id = (select auth.uid())));

grant select on strike_events to authenticated;
grant select on caller_day_locks to authenticated;
revoke all on strike_events from anon, public;
revoke all on caller_day_locks from anon, public;

create or replace function log_strike_event()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  new_count int;
  old_count int;
  month_total int;
begin
  new_count := coalesce(new.idle_strike_count, 0);
  old_count := case when tg_op = 'INSERT' then 0 else coalesce(old.idle_strike_count, 0) end;
  if new_count <= old_count then
    return new;
  end if;
  select coalesce(sum(idle_strike_count), 0) into month_total
  from attendance
  where user_id = new.user_id
    and work_date >= date_trunc('month', new.work_date::timestamp)::date
    and work_date < (date_trunc('month', new.work_date::timestamp) + interval '1 month')::date;
  insert into strike_events (user_id, work_date, month_key, daily_count, monthly_count, reason, created_at)
  values (
    new.user_id,
    new.work_date,
    to_char(new.work_date, 'YYYY-MM'),
    new_count,
    month_total,
    'Strike ' || new_count || ' · inactive during working hours',
    now()
  );
  return new;
end
$$;

drop trigger if exists attendance_strike_event on attendance;
create trigger attendance_strike_event
after insert or update of idle_strike_count on attendance
for each row execute function log_strike_event();

insert into strike_events (user_id, work_date, month_key, daily_count, monthly_count, reason, created_at)
select
  a.user_id,
  a.work_date,
  to_char(a.work_date, 'YYYY-MM'),
  g.n,
  (
    select coalesce(sum(a2.idle_strike_count), 0)
    from attendance a2
    where a2.user_id = a.user_id
      and a2.work_date >= date_trunc('month', a.work_date::timestamp)::date
      and a2.work_date <= a.work_date
  ),
  'Strike ' || g.n || ' · inactive during working hours',
  coalesce(a.last_active_at, a.login_at, now())
from attendance a
cross join lateral generate_series(1, greatest(coalesce(a.idle_strike_count, 0), 0)) as g(n)
where coalesce(a.idle_strike_count, 0) > 0
  and not exists (
    select 1 from strike_events e
    where e.user_id = a.user_id and e.work_date = a.work_date and e.daily_count = g.n
  );

create or replace function lock_caller_day()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  today date := ist_today();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    return jsonb_build_object('locked', false, 'exempt', true);
  end if;
  insert into caller_day_locks (user_id, work_date, locked_at, unlocked_at, unlocked_by)
  values (uid, today, now(), null, null)
  on conflict (user_id, work_date) do update
    set locked_at = now(), unlocked_at = null, unlocked_by = null;
  return jsonb_build_object('locked', true, 'work_date', today);
end
$$;

create or replace function caller_day_lock_status()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  rec caller_day_locks%rowtype;
begin
  if uid is null then
    raise exception 'Not allowed';
  end if;
  if is_admin() then
    return jsonb_build_object('locked', false, 'exempt', true);
  end if;
  select * into rec from caller_day_locks where user_id = uid and work_date = ist_today();
  return jsonb_build_object(
    'locked', rec.user_id is not null and rec.unlocked_at is null,
    'work_date', ist_today(),
    'locked_at', rec.locked_at,
    'unlocked_at', rec.unlocked_at
  );
end
$$;

create or replace function unlock_caller_day(p_user uuid)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not is_admin() then
    raise exception 'Not allowed';
  end if;
  if p_user is null then
    raise exception 'Telecaller is required';
  end if;
  insert into caller_day_locks (user_id, work_date, locked_at, unlocked_at, unlocked_by)
  values (p_user, ist_today(), now(), now(), auth.uid())
  on conflict (user_id, work_date) do update
    set unlocked_at = now(), unlocked_by = auth.uid();
  return jsonb_build_object('locked', false, 'user_id', p_user, 'work_date', ist_today());
end
$$;

revoke execute on function log_strike_event() from public, anon, authenticated;
revoke execute on function lock_caller_day() from public, anon;
revoke execute on function caller_day_lock_status() from public, anon;
revoke execute on function unlock_caller_day(uuid) from public, anon;
grant execute on function lock_caller_day() to authenticated, service_role;
grant execute on function caller_day_lock_status() to authenticated, service_role;
grant execute on function unlock_caller_day(uuid) to authenticated, service_role;

notify pgrst, 'reload schema';
