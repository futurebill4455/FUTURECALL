-- Phone normalization and duplicate lead cleanup.
-- Safe to re-run. Included at the end of migration.sql.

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

notify pgrst, 'reload schema';
