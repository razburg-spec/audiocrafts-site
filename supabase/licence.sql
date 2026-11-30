-- Signed licences (run after schema.sql and paddle.sql; also appended to schema.sql).
--
-- The plugin no longer trusts an unsigned {"ok":true}. It posts its activation token to
-- https://audiocrafts.razburg.com/api/licence (functions/api/licence.js), which calls
-- licence_claims below and, when the computer is still activated, returns a licence signed
-- with an Ed25519 key that only Cloudflare holds (secret LICENCE_SIGNING_KEY).
--
-- licence_claims also does what activation_check did (last_seen, version, OS for the
-- admin dashboard), so old plugin builds and new ones are counted the same way.

-- Works before paddle.sql too: until then no product needs a subscription.
alter table public.products add column if not exists needs_subscription boolean not null default false;
do $$ begin
  if to_regprocedure('public.has_pro(uuid)') is null then
    execute 'create function public.has_pro(p_user uuid) returns boolean language sql stable as $f$ select false $f$';
    execute 'revoke all on function public.has_pro(uuid) from public, anon, authenticated';
  end if;
end $$;

create table if not exists public.licence_events (
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  user_id uuid,
  product_slug text,
  machine_id text,
  country text,
  ok boolean not null
);
create index if not exists licence_events_user_at on public.licence_events (user_id, at desc);
alter table public.licence_events enable row level security;   -- no policies: only security definer functions touch it

create or replace function public.licence_claims(p_token text, p_machine text, p_product text,
                                                 p_version text default null, p_os text default null,
                                                 p_country text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_user uuid;
  v_slug text;
  v_email text;
  v_recent int;
begin
  if p_token is null or length(p_token) < 32 or p_machine is null or length(p_machine) > 64 then
    return jsonb_build_object('ok', false);
  end if;

  update activations
  set last_seen = now(),
      app_version = coalesce(case when p_version ~ '^\d+\.\d+\.\d+$' then p_version end, app_version),
      os = coalesce(case when p_os in ('mac', 'windows') then p_os end, os)
  where token = p_token and machine_id = p_machine and product_slug = p_product
  returning user_id, product_slug into v_user, v_slug;

  -- Throttle: one account asking for licences hundreds of times a day is a shared or abused account.
  if v_user is not null then
    select count(*) into v_recent from licence_events where user_id = v_user and at > now() - interval '1 hour';
    if v_recent > 200 then
      return jsonb_build_object('ok', false, 'throttled', true);
    end if;
  end if;

  insert into licence_events (user_id, product_slug, machine_id, country, ok)
  values (v_user, coalesce(v_slug, left(p_product, 40)), left(p_machine, 64), left(p_country, 2), v_user is not null);

  if v_user is null then return jsonb_build_object('ok', false); end if;

  select email into v_email from auth.users where id = v_user;
  if exists (select 1 from products where slug = v_slug and needs_subscription) then
    if not public.has_pro(v_user) then
      return jsonb_build_object('ok', true, 'subscription', false);
    end if;
    return jsonb_build_object('ok', true, 'product', v_slug, 'user', v_user, 'email', v_email, 'tier', 'pro');
  end if;
  return jsonb_build_object('ok', true, 'product', v_slug, 'user', v_user, 'email', v_email, 'tier', 'free');
end $$;

revoke all on function public.licence_claims(text, text, text, text, text, text) from public;
grant execute on function public.licence_claims(text, text, text, text, text, text) to anon, authenticated;

-- Accounts that look shared: many different computers or countries asking for licences in
-- the last 7 days (each user may activate 2 computers per plugin). Admins only.
create or replace function public.admin_licence_anomalies()
returns table (email text, computers bigint, countries bigint, requests bigint, last_at timestamptz)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not is_admin() then raise exception 'not_admin'; end if;
  return query
    select u.email::text, count(distinct e.machine_id), count(distinct e.country), count(*), max(e.at)
    from licence_events e join auth.users u on u.id = e.user_id
    where e.at > now() - interval '7 days' and e.ok
    group by u.email
    having count(distinct e.machine_id) > 4 or count(distinct e.country) > 2
    order by count(distinct e.machine_id) desc
    limit 100;
end $$;
revoke all on function public.admin_licence_anomalies() from public, anon;
grant execute on function public.admin_licence_anomalies() to authenticated;

-- Keep the event log small: 90 days is plenty for spotting shared accounts.
delete from public.licence_events where at < now() - interval '90 days';
