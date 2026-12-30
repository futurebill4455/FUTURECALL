-- Health Insurance Quick Premium Estimator tables.
-- Safe to run more than once. Does not drop existing CRM data.
-- Large Batch CSV/JSON dumps are imported separately; they are not stored in this file.
-- Always run health_rates_v2.sql after this file.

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
