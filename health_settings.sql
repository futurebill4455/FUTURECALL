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

notify pgrst, 'reload schema';
