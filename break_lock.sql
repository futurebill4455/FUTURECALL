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
