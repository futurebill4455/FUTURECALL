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
