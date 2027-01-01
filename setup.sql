create table profiles(id uuid primary key references auth.users on delete cascade,
  username text, role text not null default 'caller' check(role in('admin','caller')), active boolean not null default false,
  reminder_sound boolean not null default true, reminder_browser_notify boolean not null default false);
create table leads(id bigint generated always as identity primary key, name text, phone text not null unique,
  phone_normalized text,
  place text, product text, assigned_to uuid references profiles on delete set null, status text not null default 'New',
  follow_up date, follow_up_time time, premium numeric default 0, remarks text, last_called timestamptz, created_at timestamptz default now(),
  reminder_dismissed_at timestamptz, snoozed_until timestamptz, reminder_acknowledged_at timestamptz, reminder_slot text,
  assigned_at timestamptz, is_reclaimed boolean not null default false, last_assigned_to uuid references profiles on delete set null,
  last_activity_at timestamptz, reclaimed_at timestamptz, created_by uuid references profiles on delete set null,
  owner_lock_code text, assignment_batch int, pool_serial int,
  is_campaign_lead boolean not null default false, priority_level int not null default 0, lead_source text);
create table calls(id bigint generated always as identity primary key, lead_id bigint references leads on delete cascade,
  caller uuid references profiles on delete set null, status text, remarks text, at timestamptz default now(),
  call_started_at timestamptz, call_ended_at timestamptz, duration_seconds int not null default 0,
  call_status text, remark text);

create function new_user() returns trigger language plpgsql security definer set search_path=public as $$
begin insert into profiles(id,username) values(new.id,split_part(new.email,'@',1)); return new; end $$;
create trigger on_user after insert on auth.users for each row execute function new_user();

create function is_admin() returns boolean language sql security definer set search_path=public as
$$ select exists(select 1 from profiles where id=auth.uid() and lower(btrim(role)) in('admin','manager') and active) $$;
create function is_active() returns boolean language sql security definer set search_path=public as
$$ select exists(select 1 from profiles where id=auth.uid() and active) $$;

alter table profiles enable row level security;
alter table leads enable row level security;
alter table calls enable row level security;
create policy p_read on profiles for select using(id=auth.uid() or is_admin());
create policy p_admin on profiles for update using(is_admin());
create policy l_admin on leads for all using(is_admin()) with check(is_admin());
create policy l_own on leads for select using(assigned_to=auth.uid() and is_active());
create policy c_read on calls for select using(is_admin() or (is_active() and
  exists(select 1 from leads l where l.id=lead_id and l.assigned_to=auth.uid())));

-- After this file, run migration.sql (it includes work_rules.sql, branding_public.sql, phone_dedupe.sql, chat_calls.sql, campaign_leads.sql, break_lock.sql, and supabase/strike_logout.sql), which also creates the Health Insurance Quick Premium Estimator tables and health settings.

create function log_call(p_lead bigint,p_status text,p_follow date,p_premium numeric,p_remarks text)
returns void language plpgsql security definer set search_path=public as $$
begin
  if not is_active() then raise exception 'Not allowed'; end if;
  update leads set status=p_status, follow_up=p_follow, premium=coalesce(p_premium,0), remarks=p_remarks, last_called=now()
    where id=p_lead and assigned_to=auth.uid();
  if not found then raise exception 'Not your lead'; end if;
  insert into calls(lead_id,caller,status,remarks) values(p_lead,auth.uid(),p_status,p_remarks);
end $$;
