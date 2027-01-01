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
