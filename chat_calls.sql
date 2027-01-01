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
