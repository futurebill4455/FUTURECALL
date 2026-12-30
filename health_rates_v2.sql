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
