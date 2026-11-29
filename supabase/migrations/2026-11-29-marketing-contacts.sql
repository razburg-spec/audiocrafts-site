-- Run once in the Supabase SQL editor (also included in schema.sql).
-- Mailing list for email updates: confirmed users who ticked "Email me about new plugins..."
-- (stored in auth user metadata as marketing_opt_in / marketing_opt_in_at). Admins only.
create or replace function public.admin_marketing_contacts()
returns table (email text, opted_in_at timestamptz, created_at timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not is_admin() then raise exception 'not_admin'; end if;
  return query
  select u.email::text, nullif(u.raw_user_meta_data->>'marketing_opt_in_at', '')::timestamptz, u.created_at
  from auth.users u
  where u.email_confirmed_at is not null
    and (u.raw_user_meta_data->>'marketing_opt_in') = 'true'
  order by u.created_at;
end $$;

revoke all on function public.admin_marketing_contacts() from public, anon;
grant execute on function public.admin_marketing_contacts() to authenticated;
