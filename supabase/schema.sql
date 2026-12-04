-- Raz Burg AudioCrafts accounts: products, installer downloads, claims, plugin activations.
-- Run once in the Supabase SQL editor (Project > SQL Editor > New query > paste > Run).
-- Safe to re-run: every statement is idempotent.

-- ── Tables ───────────────────────────────────────────────────────────────

create table if not exists public.products (
  slug        text primary key,
  name        text not null,
  tagline     text,
  needs_ilok  boolean not null default false,  -- unused since 2026-11-18 (iLok dropped); kept so old rows load
  available   boolean not null default true,   -- false hides it from My plugins
  sort        int not null default 0
);

create table if not exists public.downloads (
  id            bigint generated always as identity primary key,
  product_slug  text not null references public.products(slug) on delete cascade,
  platform      text not null check (platform in ('mac', 'windows')),
  formats       text not null,                 -- e.g. 'AAX · VST3 · AU'
  version       text not null,
  min_os        text,                          -- e.g. 'macOS 11+ · Apple Silicon & Intel'
  storage_path  text,                          -- path in the private 'installers' bucket: '<product_slug>/<file>'
  public_url    text,                          -- site path served through the /files/* gate, e.g. '/files/convert/x.dmg'
  note          text,                          -- short note shown under the download
  size_bytes    bigint,
  published     boolean not null default true,
  created_at    timestamptz not null default now(),
  check (storage_path is not null or public_url is not null)
);

-- A user's plugins. One row per user per product.
create table if not exists public.claims (
  user_id          uuid not null references auth.users(id) on delete cascade,
  product_slug     text not null references public.products(slug),
  claimed_at       timestamptz not null default now(),
  primary key (user_id, product_slug)
);

-- iLok was dropped on 2026-11-18 in favour of our own activation (below).
alter table public.claims drop column if exists license_code_id;
drop table if exists public.license_codes;

-- Plugins that need activation: the plugin opens /account/#activate=..., the user
-- approves it while signed in, and the plugin collects a token for that computer.
alter table public.products add column if not exists needs_activation boolean not null default false;

-- One row per activated computer. At most 2 per user per plugin (see activation_approve).
create table if not exists public.activations (
  id            bigint generated always as identity primary key,
  user_id       uuid not null references auth.users(id) on delete cascade,
  product_slug  text not null references public.products(slug),
  machine_id    text not null,                 -- hashed device id sent by the plugin (never the raw id)
  machine_name  text not null default '',      -- e.g. 'Studio Mac', shown in My plugins
  token         text not null unique,          -- secret the plugin keeps; never readable through the API
  created_at    timestamptz not null default now(),
  last_seen     timestamptz not null default now(),
  unique (user_id, product_slug, machine_id)
);

-- Short-lived hand-over from the browser to the plugin, keyed by a random nonce
-- that only the plugin (and the URL it opened) knows. Never readable directly.
create table if not exists public.activation_requests (
  nonce          text primary key,
  activation_id  bigint not null references public.activations(id) on delete cascade,
  created_at     timestamptz not null default now()
);

-- ── Row level security ───────────────────────────────────────────────────

alter table public.products      enable row level security;
alter table public.downloads     enable row level security;
alter table public.claims        enable row level security;
alter table public.activations   enable row level security;
alter table public.activation_requests enable row level security;  -- no policies: no direct access

drop policy if exists products_read on public.products;
create policy products_read on public.products
  for select to anon, authenticated using (true);

drop policy if exists downloads_read on public.downloads;
create policy downloads_read on public.downloads
  for select to authenticated using (published);

drop policy if exists claims_read_own on public.claims;
create policy claims_read_own on public.claims
  for select to authenticated using (user_id = auth.uid());

-- Users see and remove their own activated computers (token column is not granted).
drop policy if exists activations_read_own on public.activations;
create policy activations_read_own on public.activations
  for select to authenticated using (user_id = auth.uid());
drop policy if exists activations_delete_own on public.activations;
create policy activations_delete_own on public.activations
  for delete to authenticated using (user_id = auth.uid());
revoke all on public.activations from anon, authenticated;
grant select (id, product_slug, machine_name, created_at, last_seen) on public.activations to authenticated;
grant delete on public.activations to authenticated;
revoke all on public.activation_requests from anon, authenticated;

-- ── Functions called by the site ─────────────────────────────────────────

-- Add a plugin to the signed-in user's account (idempotent).
create or replace function public.claim_plugin(p_slug text)
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if not exists (select 1 from products where slug = p_slug and available) then
    raise exception 'unknown_product';
  end if;
  insert into claims (user_id, product_slug) values (auth.uid(), p_slug)
  on conflict do nothing;
end $$;

-- List the signed-in user's plugins.
drop function if exists public.my_plugins();
create or replace function public.my_plugins()
returns table (product_slug text, claimed_at timestamptz)
language sql security definer set search_path = public
as $$
  select c.product_slug, c.claimed_at from claims c where c.user_id = auth.uid();
$$;

-- ── Plugin activation ────────────────────────────────────────────────────
-- Called by /account/ (signed in) after the user clicks "Activate" for a computer.
-- Adds the plugin to the library if needed. Re-activating the same computer reuses its slot.
create or replace function public.activation_approve(p_nonce text, p_slug text, p_machine text, p_name text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_id    bigint;
  v_count int;
  v_max   constant int := 2;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if p_nonce is null or p_nonce !~ '^[A-Za-z0-9]{32,128}$'
     or p_machine is null or p_machine !~ '^[A-Za-z0-9]{16,128}$' then
    raise exception 'bad_request';
  end if;
  if not exists (select 1 from products where slug = p_slug and available and needs_activation) then
    raise exception 'unknown_product';
  end if;

  insert into claims (user_id, product_slug) values (auth.uid(), p_slug) on conflict do nothing;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text || '/' || p_slug));

  select id into v_id from activations
  where user_id = auth.uid() and product_slug = p_slug and machine_id = p_machine;

  if v_id is null then
    select count(*) into v_count from activations where user_id = auth.uid() and product_slug = p_slug;
    if v_count >= v_max then raise exception 'limit_reached'; end if;
    insert into activations (user_id, product_slug, machine_id, machine_name, token)
    values (auth.uid(), p_slug, p_machine, left(coalesce(p_name, ''), 80),
            replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
    returning id into v_id;
  else
    update activations
    set machine_name = left(coalesce(nullif(p_name, ''), machine_name), 80), last_seen = now()
    where id = v_id;
  end if;

  delete from activation_requests where created_at < now() - interval '1 hour';
  insert into activation_requests (nonce, activation_id) values (p_nonce, v_id)
  on conflict (nonce) do update set activation_id = excluded.activation_id, created_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- Called by the plugin (anon) every few seconds after it opened the browser.
-- Returns null until the user approved, then the token once.
create or replace function public.activation_poll(p_nonce text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_token text;
  v_email text;
begin
  select a.token, u.email into v_token, v_email
  from activation_requests r
  join activations a on a.id = r.activation_id
  join auth.users u on u.id = a.user_id
  where r.nonce = p_nonce and r.created_at > now() - interval '1 hour';
  if v_token is null then return null; end if;
  delete from activation_requests where nonce = p_nonce;
  return jsonb_build_object('token', v_token, 'email', v_email);
end $$;

-- activation_check (the weekly "still activated?" call) is defined in the stats section below.

-- Called by the plugin's "Deactivate this computer" button.
create or replace function public.activation_release(p_token text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  delete from activations where token = p_token;
  return jsonb_build_object('ok', true);
end $$;

-- Let a user delete their own account (claims and activations are removed).
create or replace function public.delete_my_account()
returns void
language plpgsql security definer set search_path = public
as $$
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  delete from auth.users where id = auth.uid();
end $$;

revoke all on function public.claim_plugin(text)   from public, anon;
revoke all on function public.my_plugins()          from public, anon;
revoke all on function public.delete_my_account()   from public, anon;
grant execute on function public.claim_plugin(text) to authenticated;
grant execute on function public.my_plugins()        to authenticated;
grant execute on function public.delete_my_account() to authenticated;
revoke all on function public.activation_approve(text, text, text, text) from public, anon;
revoke all on function public.activation_poll(text)          from public;
revoke all on function public.activation_release(text)       from public;
grant execute on function public.activation_approve(text, text, text, text) to authenticated;
grant execute on function public.activation_poll(text)        to anon, authenticated;
grant execute on function public.activation_release(text)     to anon, authenticated;

-- ── Private installer storage ────────────────────────────────────────────
-- Upload files as installers/<product_slug>/<file>. Only users who added that
-- plugin can create a (short-lived) download link.

insert into storage.buckets (id, name, public)
values ('installers', 'installers', false)
on conflict (id) do nothing;

drop policy if exists "claimed users read installers" on storage.objects;
create policy "claimed users read installers" on storage.objects
  for select to authenticated
  using (
    bucket_id = 'installers'
    and exists (
      select 1 from public.claims c
      where c.user_id = auth.uid()
        and c.product_slug = (storage.foldername(name))[1]
    )
  );

-- ── Site stats and the /admin dashboard ─────────────────────────────────
create extension if not exists pgcrypto with schema extensions;

-- Safe to re-run. After the first run, make your own account an admin:
--   insert into public.admins (user_id) select id from auth.users where email = '<your sign-in email>'
--   on conflict do nothing;

-- Who can open /admin. Empty by default; no API access at all.
create table if not exists public.admins (
  user_id  uuid primary key references auth.users(id) on delete cascade,
  added_at timestamptz not null default now()
);
alter table public.admins enable row level security;
revoke all on public.admins from anon, authenticated;

create or replace function public.is_admin()
returns boolean
language sql stable security definer set search_path = public
as $$ select exists (select 1 from admins where user_id = auth.uid()); $$;

-- One row per installer download that passed the /files/* gate.
create table if not exists public.download_events (
  id            bigint generated always as identity primary key,
  at            timestamptz not null default now(),
  user_id       uuid references auth.users(id) on delete set null,
  product_slug  text not null,
  platform      text not null,   -- mac | windows | other
  version       text not null default '',
  path          text not null
);
create index if not exists download_events_at on public.download_events (at);
alter table public.download_events enable row level security;
revoke all on public.download_events from anon, authenticated;

-- Page views from the site's cookieless beacon (/api/hit). No IP or user agent is
-- stored: "visitor" is a hash of them with a random salt that changes every day
-- and is then deleted, so visitors can be counted per day but never followed.
create table if not exists public.page_views (
  id        bigint generated always as identity primary key,
  at        timestamptz not null default now(),
  path      text not null,
  ref_host  text not null default '',
  country   text not null default '',
  device    text not null default '',   -- mobile | desktop
  visitor   text not null
);
create index if not exists page_views_at on public.page_views (at);
alter table public.page_views enable row level security;
revoke all on public.page_views from anon, authenticated;

create table if not exists public.visit_salts (
  day   date primary key,
  salt  text not null
);
alter table public.visit_salts enable row level security;
revoke all on public.visit_salts from anon, authenticated;

-- Plugin version / OS reported by newer plugins in their weekly activation check.
alter table public.activations add column if not exists app_version text not null default '';
alter table public.activations add column if not exists os text not null default '';

-- Called by the /files/* gate with the downloading user's token.
create or replace function public.log_download(p_path text)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_file text;
  v_slug text;
begin
  if auth.uid() is null or p_path is null or p_path !~ '^/files/[a-z0-9-]+/[A-Za-z0-9._-]+$' then return; end if;
  v_slug := split_part(p_path, '/', 3);
  v_file := split_part(p_path, '/', 4);
  insert into download_events (user_id, product_slug, platform, version, path)
  values (
    auth.uid(), v_slug,
    case when v_file ~* '(mac|\.pkg$|\.dmg$)' then 'mac'
         when v_file ~* '(windows|\.exe$|\.msi$)' then 'windows' else 'other' end,
    coalesce(substring(v_file from '(\d+\.\d+\.\d+)'), ''),
    p_path
  );
end $$;

-- Called by /api/hit (Cloudflare) for each page view.
create or replace function public.log_visit(p_path text, p_ref text, p_country text, p_device text, p_client text)
returns void
language plpgsql security definer set search_path = public
as $$
declare
  v_salt text;
begin
  if p_path is null or p_path !~ '^/[A-Za-z0-9/._-]{0,120}$' then return; end if;
  select salt into v_salt from visit_salts where day = current_date;
  if v_salt is null then
    insert into visit_salts (day, salt) values (current_date, replace(gen_random_uuid()::text, '-', ''))
    on conflict (day) do nothing;
    select salt into v_salt from visit_salts where day = current_date;
    delete from visit_salts where day < current_date;
  end if;
  insert into page_views (path, ref_host, country, device, visitor)
  values (
    p_path,
    left(coalesce(case when p_ref ~ '^[a-z0-9.-]{1,100}$' then p_ref end, ''), 100),
    coalesce(case when p_country ~ '^[A-Z]{2}$' then p_country end, ''),
    case when p_device in ('mobile', 'desktop') then p_device else '' end,
    left(encode(extensions.digest(v_salt || '|' || coalesce(p_client, ''), 'sha256'), 'hex'), 24)
  );
end $$;

-- Newer plugins also send their version and OS; older ones keep calling with two arguments.
drop function if exists public.activation_check(text, text);
create or replace function public.activation_check(p_token text, p_machine text, p_version text default null, p_os text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  update activations
  set last_seen = now(),
      app_version = coalesce(case when p_version ~ '^\d+\.\d+\.\d+$' then p_version end, app_version),
      os = coalesce(case when p_os in ('mac', 'windows') then p_os end, os)
  where token = p_token and machine_id = p_machine;
  return jsonb_build_object('ok', found);
end $$;

-- Everything the dashboard shows, for the last p_days days. Admins only.
create or replace function public.admin_overview(p_days int default 30)
returns jsonb
language plpgsql stable security definer set search_path = public
as $$
declare
  v_from timestamptz;
  v_days int := least(greatest(coalesce(p_days, 30), 1), 365);
begin
  if not is_admin() then raise exception 'not_admin'; end if;
  v_from := date_trunc('day', now()) - (v_days - 1) * interval '1 day';
  return jsonb_build_object(
    'days', v_days,
    'totals', jsonb_build_object(
      'users',            (select count(*) from auth.users),
      'users_confirmed',  (select count(*) from auth.users where email_confirmed_at is not null),
      'users_new',        (select count(*) from auth.users where created_at >= v_from),
      'active_users',     (select count(*) from auth.users where last_sign_in_at >= v_from),
      'computers',        (select count(*) from activations),
      'computers_active', (select count(*) from activations where last_seen >= now() - interval '30 days'),
      'downloads',        (select count(*) from download_events where at >= v_from),
      'downloads_all',    (select count(*) from download_events),
      'downloads_since',  (select min(at) from download_events),
      'views',            (select count(*) from page_views where at >= v_from),
      'visitors',         (select coalesce(sum(n), 0) from (select count(distinct visitor) n from page_views where at >= v_from group by at::date) d),
      'views_since',      (select min(at) from page_views)
    ),
    'series', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'day', d::date,
        'signups',   (select count(*) from auth.users u where u.created_at::date = d::date),
        'downloads', (select count(*) from download_events e where e.at::date = d::date),
        'views',     (select count(*) from page_views v where v.at::date = d::date),
        'visitors',  (select count(distinct visitor) from page_views v where v.at::date = d::date)
      ) order by d), '[]'::jsonb)
      from generate_series(v_from, date_trunc('day', now()), interval '1 day') d
    ),
    'products', (
      select coalesce(jsonb_agg(jsonb_build_object(
        'slug', p.slug, 'name', p.name,
        'users',            (select count(*) from claims c where c.product_slug = p.slug),
        'computers',        (select count(*) from activations a where a.product_slug = p.slug),
        'computers_active', (select count(*) from activations a where a.product_slug = p.slug and a.last_seen >= now() - interval '30 days'),
        'downloads',        (select count(*) from download_events e where e.product_slug = p.slug and e.at >= v_from),
        'downloads_mac',    (select count(*) from download_events e where e.product_slug = p.slug and e.at >= v_from and e.platform = 'mac'),
        'downloads_win',    (select count(*) from download_events e where e.product_slug = p.slug and e.at >= v_from and e.platform = 'windows'),
        'downloads_all',    (select count(*) from download_events e where e.product_slug = p.slug)
      ) order by p.sort), '[]'::jsonb)
      from products p
    ),
    'download_versions', (
      select coalesce(jsonb_agg(x order by x->>'product', x->>'version' desc, x->>'platform'), '[]'::jsonb) from (
        select jsonb_build_object('product', product_slug, 'version', version, 'platform', platform, 'count', count(*)) x
        from download_events where at >= v_from group by product_slug, version, platform
      ) t
    ),
    'install_versions', (
      select coalesce(jsonb_agg(x order by x->>'product', x->>'version' desc), '[]'::jsonb) from (
        select jsonb_build_object('product', product_slug, 'version', coalesce(nullif(app_version, ''), 'unknown'),
                                  'os', coalesce(nullif(os, ''), 'unknown'), 'count', count(*)) x
        from activations where last_seen >= now() - interval '30 days'
        group by product_slug, app_version, os
      ) t
    ),
    'pages', (
      select coalesce(jsonb_agg(jsonb_build_object('key', path, 'count', n) order by n desc), '[]'::jsonb)
      from (select path, count(*) n from page_views where at >= v_from group by path order by n desc limit 15) t
    ),
    'referrers', (
      select coalesce(jsonb_agg(jsonb_build_object('key', ref_host, 'count', n) order by n desc), '[]'::jsonb)
      from (select ref_host, count(*) n from page_views where at >= v_from and ref_host <> '' group by ref_host order by n desc limit 15) t
    ),
    'countries', (
      select coalesce(jsonb_agg(jsonb_build_object('key', country, 'count', n) order by n desc), '[]'::jsonb)
      from (select country, count(*) n from page_views where at >= v_from and country <> '' group by country order by n desc limit 15) t
    ),
    'devices', (
      select coalesce(jsonb_agg(jsonb_build_object('key', device, 'count', n) order by n desc), '[]'::jsonb)
      from (select device, count(*) n from page_views where at >= v_from and device <> '' group by device) t
    )
  );
end $$;

-- Registered users with their plugins, computers and downloads. Admins only.
create or replace function public.admin_users()
returns table (email text, created_at timestamptz, last_sign_in_at timestamptz, confirmed boolean,
               plugins text[], computers jsonb, downloads bigint)
language plpgsql stable security definer set search_path = public
as $$
begin
  if not is_admin() then raise exception 'not_admin'; end if;
  return query
  select u.email::text, u.created_at, u.last_sign_in_at, u.email_confirmed_at is not null,
         coalesce((select array_agg(c.product_slug order by c.claimed_at) from claims c where c.user_id = u.id), '{}'),
         coalesce((select jsonb_agg(jsonb_build_object('product', a.product_slug, 'name', a.machine_name,
                     'version', a.app_version, 'os', a.os, 'last_seen', a.last_seen) order by a.created_at)
                   from activations a where a.user_id = u.id), '[]'::jsonb),
         (select count(*) from download_events e where e.user_id = u.id)
  from auth.users u
  order by u.created_at desc
  limit 2000;
end $$;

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

revoke all on function public.is_admin()                  from public, anon;
revoke all on function public.admin_marketing_contacts() from public, anon;
revoke all on function public.log_download(text)          from public, anon;
revoke all on function public.log_visit(text, text, text, text, text) from public;
revoke all on function public.activation_check(text, text, text, text) from public;
revoke all on function public.admin_overview(int)         from public, anon;
revoke all on function public.admin_users()               from public, anon;
grant execute on function public.is_admin()               to authenticated;
grant execute on function public.admin_marketing_contacts() to authenticated;
grant execute on function public.log_download(text)       to authenticated;
grant execute on function public.log_visit(text, text, text, text, text) to anon, authenticated;
grant execute on function public.activation_check(text, text, text, text) to anon, authenticated;
grant execute on function public.admin_overview(int)      to authenticated;
grant execute on function public.admin_users()            to authenticated;

-- ── Seed data ────────────────────────────────────────────────────────────

insert into public.products (slug, name, tagline, needs_ilok, needs_activation, sort) values
  ('chroma',  'Chroma',  'Multi-character compressor',        false, true,  1),
  ('prism',   'Prism',   'Multi-character EQ',                false, true,  2),
  ('lumen',   'Lumen',   'Reverb · Delay · Shimmer',          false, true,  3),
  ('convert', 'Convert', 'Media converter · no licence needed', false, false, 4)
on conflict (slug) do update
  set name = excluded.name, tagline = excluded.tagline, needs_ilok = excluded.needs_ilok,
      needs_activation = excluded.needs_activation, sort = excluded.sort;

insert into public.downloads (product_slug, platform, formats, version, min_os, public_url, size_bytes, note)
select * from (values
  ('convert', 'mac',     'App', '0.1.1', 'macOS 11+ · Apple Silicon', '/files/convert/Convert_0.1.1_aarch64.dmg',   25616334::bigint, 'Signed and notarized by Apple.'),
  ('convert', 'windows', 'App', '0.1.1', 'Windows 10/11 · x64',       '/files/convert/Convert_0.1.1_x64-setup.exe', 89639510::bigint, 'If Windows warns on first launch, click More info, then Run anyway.')
) v(product_slug, platform, formats, version, min_os, public_url, size_bytes, note)
where not exists (select 1 from public.downloads d where d.product_slug = 'convert');

-- Plugin installers served through the /files/* gate (one row per file).
insert into public.downloads (product_slug, platform, formats, version, min_os, public_url, size_bytes, note)
select * from (values
  ('lumen',  'windows', 'AAX · VST3', '0.5.5', 'Windows 10/11 · 64-bit', '/files/lumen/Lumen-0.5.5-Windows-Setup.exe',   4756732::bigint, 'Installs AAX (Pro Tools) and VST3. If Windows shows "Windows protected your PC", click More info, then Run anyway.'),
  ('lumen',  'mac',     'AAX · VST3 · AU', '0.5.4', 'macOS 11+ · Apple Silicon & Intel', '/files/lumen/Lumen-0.5.4-mac.pkg',   10135880::bigint, 'Signed and notarized by Apple. Installs AAX (Pro Tools), VST3 and AU.'),
  ('chroma', 'mac',     'AAX · VST3 · AU', '0.1.10', 'macOS 11+ · Apple Silicon & Intel', '/files/chroma/Chroma-0.1.10-mac.pkg', 9628215::bigint, 'Signed and notarized by Apple. Installs AAX (Pro Tools), VST3 and AU.'),
  ('chroma', 'windows', 'AAX · VST3', '0.1.10', 'Windows 10/11 · 64-bit', '/files/chroma/Chroma-0.1.10-Windows-Setup.exe', 4696932::bigint, 'Installs AAX (Pro Tools) and VST3. If Windows shows "Windows protected your PC", click More info, then Run anyway.'),
  ('prism',  'mac',     'AAX · VST3 · AU', '1.1.2', 'macOS 11+ · Apple Silicon & Intel', '/files/prism/Prism-1.1.2-mac.pkg', 9920312::bigint, 'Signed and notarized by Apple. Installs AAX (Pro Tools), VST3 and AU.'),
  ('prism',  'windows', 'AAX · VST3', '1.1.2', 'Windows 10/11 · 64-bit', '/files/prism/Prism-1.1.2-Windows-Setup.exe', 4726404::bigint, 'Installs AAX (Pro Tools) and VST3. If Windows shows "Windows protected your PC", click More info, then Run anyway.')
) v(product_slug, platform, formats, version, min_os, public_url, size_bytes, note)
where not exists (select 1 from public.downloads d where d.product_slug = v.product_slug and d.platform = v.platform);

-- ── Signed licences (same as supabase/licence.sql) ──────────────────────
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

-- ── Pro Partner Pack subscriptions (Paddle) ──────────────────────────────
-- Same as supabase/paddle.sql. Comes last so it replaces activation_approve and
-- activation_check above with the subscription-aware versions (has_pro replaces the
-- placeholder from the signed-licence section).
create extension if not exists pgcrypto with schema extensions;

-- ── Private settings (not exposed through the API) ──────────────────────
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;
create table if not exists private.settings (
  key   text primary key,
  value text not null
);
revoke all on private.settings from public, anon, authenticated;
insert into private.settings (key, value) values ('paddle_sandbox_entitles', 'true')
on conflict (key) do nothing;

-- ── Tables ───────────────────────────────────────────────────────────────
alter table public.products add column if not exists needs_subscription boolean not null default false;

create table if not exists public.subscriptions (
  paddle_subscription_id text primary key,
  user_id                uuid references auth.users(id) on delete set null,
  environment            text not null check (environment in ('sandbox', 'live')),
  paddle_customer_id     text,
  status                 text not null,          -- active, trialing, past_due, paused, canceled
  price_id               text,
  current_period_end     timestamptz,
  scheduled_change       text,                   -- e.g. 'cancel' when the user cancelled at period end
  scheduled_change_at    timestamptz,
  cancel_url             text,                   -- Paddle-hosted links for this subscription
  update_payment_url     text,
  event_at               timestamptz not null,   -- occurred_at of the newest event applied
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now()
);
create index if not exists subscriptions_user on public.subscriptions(user_id);

-- Every webhook received, for debugging and to skip duplicates.
create table if not exists public.paddle_events (
  event_id     text primary key,
  event_type   text not null,
  environment  text not null,
  result       text not null,
  received_at  timestamptz not null default now()
);

alter table public.subscriptions enable row level security;
alter table public.paddle_events enable row level security;  -- no policies: admins read via SQL editor
drop policy if exists subscriptions_read_own on public.subscriptions;
create policy subscriptions_read_own on public.subscriptions
  for select to authenticated using (user_id = auth.uid());
revoke all on public.subscriptions from anon, authenticated;
grant select (paddle_subscription_id, environment, status, current_period_end, scheduled_change,
              scheduled_change_at, cancel_url, update_payment_url, updated_at)
  on public.subscriptions to authenticated;
revoke all on public.paddle_events from anon, authenticated;

-- ── Entitlement ──────────────────────────────────────────────────────────
-- Active, trialing and past_due (Paddle is still retrying the card) keep access.
-- A cancellation at period end keeps status 'active' until the period is over.
create or replace function public.has_pro(p_user uuid)
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from subscriptions s
    where s.user_id = p_user
      and s.status in ('active', 'trialing', 'past_due')
      and (s.environment = 'live'
           or coalesce((select value from private.settings where key = 'paddle_sandbox_entitles'), 'false') = 'true')
  );
$$;
revoke all on function public.has_pro(uuid) from public, anon, authenticated;

create or replace function public.my_pro()
returns boolean
language sql stable security definer set search_path = public
as $$ select auth.uid() is not null and public.has_pro(auth.uid()); $$;
revoke all on function public.my_pro() from public, anon;
grant execute on function public.my_pro() to authenticated;

-- ── Webhook ──────────────────────────────────────────────────────────────
-- p_signature: the Paddle-Signature header ("ts=...;h1=...").  p_body: the raw request body.
create or replace function public.paddle_webhook(p_signature text, p_body text)
returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_ts    text;
  v_h1s   text[];
  v_env   text;
  v_key   record;
  v_ev    jsonb;
  v_d     jsonb;
  v_type  text;
  v_at    timestamptz;
  v_user  uuid;
  v_cd    text;
begin
  if p_signature is null or p_body is null or length(p_body) > 1000000 then
    return jsonb_build_object('ok', false, 'error', 'bad_request');
  end if;
  v_ts := substring(p_signature from '(?:^|;)ts=([0-9]+)');
  select array_agg(m[1]) into v_h1s from regexp_matches(p_signature, 'h1=([0-9a-f]{64})', 'g') m;
  if v_ts is null or v_h1s is null then
    return jsonb_build_object('ok', false, 'error', 'bad_signature');
  end if;
  if abs(extract(epoch from now()) - v_ts::bigint) > 300 then
    return jsonb_build_object('ok', false, 'error', 'stale');
  end if;

  for v_key in select key, value from private.settings where key in ('paddle_secret_sandbox', 'paddle_secret_live') loop
    if encode(hmac(v_ts || ':' || p_body, v_key.value, 'sha256'), 'hex') = any (v_h1s) then
      v_env := case v_key.key when 'paddle_secret_live' then 'live' else 'sandbox' end;
      exit;
    end if;
  end loop;
  if v_env is null then
    return jsonb_build_object('ok', false, 'error', 'bad_signature');
  end if;

  v_ev := p_body::jsonb;
  v_type := v_ev->>'event_type';
  v_d := v_ev->'data';
  v_at := coalesce((v_ev->>'occurred_at')::timestamptz, now());

  insert into paddle_events (event_id, event_type, environment, result)
  values (coalesce(v_ev->>'event_id', md5(p_body)), coalesce(v_type, '?'), v_env, 'received')
  on conflict (event_id) do nothing;
  if not found then
    return jsonb_build_object('ok', true, 'duplicate', true);
  end if;

  if v_type is null or v_type not like 'subscription.%' or v_d->>'id' is null then
    update paddle_events set result = 'ignored' where event_id = v_ev->>'event_id';
    return jsonb_build_object('ok', true, 'ignored', true);
  end if;

  -- The site puts the Supabase user id in custom_data when it opens checkout.
  v_cd := v_d->'custom_data'->>'user_id';
  if v_cd ~ '^[0-9a-fA-F-]{36}$' then
    select id into v_user from auth.users where id = v_cd::uuid;
  end if;
  if v_user is null then  -- e.g. a renewal event without custom_data: keep the known owner
    select user_id into v_user from subscriptions where paddle_subscription_id = v_d->>'id';
  end if;
  if v_user is null and v_d->>'customer_id' is not null then
    select user_id into v_user from subscriptions
    where paddle_customer_id = v_d->>'customer_id' and user_id is not null
    order by updated_at desc limit 1;
  end if;

  insert into subscriptions as s (paddle_subscription_id, user_id, environment, paddle_customer_id, status,
                                  price_id, current_period_end, scheduled_change, scheduled_change_at,
                                  cancel_url, update_payment_url, event_at)
  values (v_d->>'id', v_user, v_env, v_d->>'customer_id', coalesce(v_d->>'status', 'unknown'),
          v_d->'items'->0->'price'->>'id',
          (v_d->'current_billing_period'->>'ends_at')::timestamptz,
          v_d->'scheduled_change'->>'action',
          (v_d->'scheduled_change'->>'effective_at')::timestamptz,
          v_d->'management_urls'->>'cancel',
          v_d->'management_urls'->>'update_payment_method',
          v_at)
  on conflict (paddle_subscription_id) do update set
    user_id             = coalesce(excluded.user_id, s.user_id),
    paddle_customer_id  = coalesce(excluded.paddle_customer_id, s.paddle_customer_id),
    status              = excluded.status,
    price_id            = coalesce(excluded.price_id, s.price_id),
    current_period_end  = excluded.current_period_end,
    scheduled_change    = excluded.scheduled_change,
    scheduled_change_at = excluded.scheduled_change_at,
    cancel_url          = coalesce(excluded.cancel_url, s.cancel_url),
    update_payment_url  = coalesce(excluded.update_payment_url, s.update_payment_url),
    event_at            = excluded.event_at,
    updated_at          = now()
  where s.event_at <= excluded.event_at;   -- Paddle may deliver out of order

  update paddle_events set result = case when v_user is null then 'applied_no_user' else 'applied' end
  where event_id = v_ev->>'event_id';
  return jsonb_build_object('ok', true);
end $$;
revoke all on function public.paddle_webhook(text, text) from public;
grant execute on function public.paddle_webhook(text, text) to anon;

-- ── Activation: subscription products need an active subscription ───────
create or replace function public.activation_approve(p_nonce text, p_slug text, p_machine text, p_name text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_id    bigint;
  v_count int;
  v_max   constant int := 2;
begin
  if auth.uid() is null then raise exception 'not_signed_in'; end if;
  if p_nonce is null or p_nonce !~ '^[A-Za-z0-9]{32,128}$'
     or p_machine is null or p_machine !~ '^[A-Za-z0-9]{16,128}$' then
    raise exception 'bad_request';
  end if;
  if not exists (select 1 from products where slug = p_slug and available and needs_activation) then
    raise exception 'unknown_product';
  end if;
  if exists (select 1 from products where slug = p_slug and needs_subscription)
     and not public.has_pro(auth.uid()) then
    raise exception 'subscription_required';
  end if;

  insert into claims (user_id, product_slug) values (auth.uid(), p_slug) on conflict do nothing;
  perform pg_advisory_xact_lock(hashtext(auth.uid()::text || '/' || p_slug));

  select id into v_id from activations
  where user_id = auth.uid() and product_slug = p_slug and machine_id = p_machine;

  if v_id is null then
    select count(*) into v_count from activations where user_id = auth.uid() and product_slug = p_slug;
    if v_count >= v_max then raise exception 'limit_reached'; end if;
    insert into activations (user_id, product_slug, machine_id, machine_name, token)
    values (auth.uid(), p_slug, p_machine, left(coalesce(p_name, ''), 80),
            replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
    returning id into v_id;
  else
    update activations
    set machine_name = left(coalesce(nullif(p_name, ''), machine_name), 80), last_seen = now()
    where id = v_id;
  end if;

  delete from activation_requests where created_at < now() - interval '1 hour';
  insert into activation_requests (nonce, activation_id) values (p_nonce, v_id)
  on conflict (nonce) do update set activation_id = excluded.activation_id, created_at = now();
  return jsonb_build_object('ok', true);
end $$;

-- Weekly check from the plugin. For subscription products it also returns
-- subscription: false once the subscription has ended (ok stays true so the
-- computer keeps its slot; the plugin locks until the user subscribes again).
create or replace function public.activation_check(p_token text, p_machine text, p_version text default null, p_os text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_user uuid;
  v_slug text;
begin
  update activations
  set last_seen = now(),
      app_version = coalesce(case when p_version ~ '^\d+\.\d+\.\d+$' then p_version end, app_version),
      os = coalesce(case when p_os in ('mac', 'windows') then p_os end, os)
  where token = p_token and machine_id = p_machine
  returning user_id, product_slug into v_user, v_slug;
  if v_user is null then return jsonb_build_object('ok', false); end if;
  if exists (select 1 from products where slug = v_slug and needs_subscription) then
    return jsonb_build_object('ok', true, 'subscription', public.has_pro(v_user));
  end if;
  return jsonb_build_object('ok', true);
end $$;
