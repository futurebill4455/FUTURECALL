-- Incremental migration for existing Telecalling CRM databases.
-- Safe to run more than once. Does not drop tables or replace log_call / existing RLS.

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

-- Callers may add a lead only when it is assigned to themselves.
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

-- New tables may not be auto-exposed on newer projects
grant select, insert, update, delete on table crm_settings to authenticated;
grant select, insert, update, delete on table attendance to authenticated;
grant select, insert, update, delete on table activity_logs to authenticated;
grant usage, select on all sequences in schema public to authenticated;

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
