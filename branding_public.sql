-- Public branding for the login screen. Safe to re-run.
-- Returns only the company name and logo URL. Other settings stay private.

create or replace function get_public_branding()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select jsonb_build_object(
    'company_name', coalesce(nullif(trim(company_name), ''), 'Future Shield'),
    'company_logo_url', coalesce(company_logo_url, '')
  )
  from crm_settings
  where id = 1;
$$;

revoke all on function get_public_branding() from public;
grant execute on function get_public_branding() to anon, authenticated, service_role;

notify pgrst, 'reload schema';
