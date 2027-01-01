-- Campaign / Hot lead priority for bulk upload and caller queues.
-- Safe to re-run. Included at the end of migration.sql.

alter table leads add column if not exists is_campaign_lead boolean not null default false;
alter table leads add column if not exists priority_level int not null default 0;
alter table leads add column if not exists lead_source text;

do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'public' and table_name = 'leads' and column_name = 'source'
  ) then
    update leads
    set lead_source = coalesce(nullif(lead_source, ''), source, 'import')
    where lead_source is null;
  else
    update leads
    set lead_source = coalesce(nullif(lead_source, ''), 'import')
    where lead_source is null;
  end if;
end
$$;

create index if not exists leads_priority_level_idx
  on leads (priority_level desc, id);
create index if not exists leads_campaign_queue_idx
  on leads (assigned_to, priority_level desc, id)
  where is_campaign_lead = true;

drop function if exists get_caller_queue();

create or replace function get_caller_queue()
returns table (
  id bigint,
  name text,
  phone text,
  product text,
  status text,
  follow_up date,
  remarks text,
  lead_type text,
  queue_rank int,
  is_campaign_lead boolean,
  priority_level int
)
language plpgsql
stable
security invoker
set search_path = public
as $$
declare
  uid uuid := auth.uid();
  today date := ist_today();
begin
  if uid is null or not is_active() then
    raise exception 'Not allowed';
  end if;
  return query
  select q.id, q.name, q.phone, q.product, q.status, q.follow_up, q.remarks, q.lead_type, q.queue_rank, q.is_campaign_lead, q.priority_level
  from (
    select l.id, l.name, l.phone, l.product, l.status, l.follow_up, l.remarks,
      coalesce(l.is_campaign_lead, false) as is_campaign_lead,
      coalesce(l.priority_level, 0) as priority_level,
      case
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then 'Follow-up'
        when coalesce(l.is_campaign_lead, false)
          and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call')
          and (l.last_called is null or (timezone('Asia/Kolkata', l.last_called))::date < today) then 'Campaign'
        when l.status in ('No Answer','Busy') and l.last_called is not null
          and (timezone('Asia/Kolkata', l.last_called))::date = today - 1 then 'Not Attending'
        when l.status = 'New' then 'Fresh'
        else null
      end as lead_type,
      case
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call')
          and coalesce(l.is_campaign_lead, false) then 0
        when l.follow_up = today and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call') then 1
        when coalesce(l.is_campaign_lead, false)
          and l.status not in ('Closed - Sold','Closed - Not Interested','Wrong Number','Do Not Call')
          and (l.last_called is null or (timezone('Asia/Kolkata', l.last_called))::date < today) then 2
        when l.status in ('No Answer','Busy') and l.last_called is not null
          and (timezone('Asia/Kolkata', l.last_called))::date = today - 1 then 3
        when l.status = 'New' then 4
        else 9
      end as queue_rank
    from leads l
    where l.assigned_to = uid
  ) q
  where q.lead_type is not null
  order by q.queue_rank, q.priority_level desc, q.follow_up nulls last, q.id;
end
$$;

drop function if exists import_pool_leads(jsonb);
drop function if exists import_pool_leads(jsonb, boolean);
drop function if exists import_pool_leads(jsonb, boolean, boolean, boolean);

create or replace function import_pool_leads(
  p_rows jsonb,
  p_update boolean default false,
  p_campaign boolean default false,
  p_keep_duplicates boolean default false
)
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
  kept int := 0;
  invalid int := 0;
  inserted_ids bigint[] := '{}';
  kept_ids bigint[] := '{}';
  seen text[] := '{}';
  campaign_on boolean := coalesce(p_campaign, false);
  keep_dups boolean := campaign_on and coalesce(p_keep_duplicates, false);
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
      if keep_dups then
        update leads
        set
          is_campaign_lead = true,
          priority_level = greatest(coalesce(priority_level, 0), 100),
          lead_source = 'Campaign'
        where id = v_keep;
        kept := kept + 1;
        kept_ids := kept_ids || v_keep;
      elsif p_update then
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
      insert into leads (
        name, phone, phone_normalized, place, product, assigned_to, status, source,
        is_reclaimed, is_campaign_lead, priority_level, lead_source
      )
      values (
        v_name, v_phone, v_phone, v_place, v_product, null, 'New',
        case when campaign_on then 'Campaign' else 'import' end,
        false, campaign_on, case when campaign_on then 100 else 0 end,
        case when campaign_on then 'Campaign' else 'import' end
      )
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
    'kept', kept,
    'invalid', invalid,
    'ids', to_jsonb(inserted_ids),
    'kept_ids', to_jsonb(kept_ids)
  );
end
$$;

revoke execute on function get_caller_queue() from public, anon;
revoke execute on function import_pool_leads(jsonb, boolean, boolean, boolean) from public, anon;
grant execute on function get_caller_queue() to authenticated, service_role;
grant execute on function import_pool_leads(jsonb, boolean, boolean, boolean) to authenticated, service_role;

notify pgrst, 'reload schema';
