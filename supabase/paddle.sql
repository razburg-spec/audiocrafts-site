-- Pro Partner Pack subscriptions through Paddle Billing.
-- Run once in the Supabase SQL editor after schema.sql. Safe to re-run.
--
-- Flow: the site opens Paddle Checkout with custom_data {user_id}. Paddle sends
-- subscription.* webhooks to /api/paddle-webhook (Cloudflare Pages Function), which
-- passes the raw body and the Paddle-Signature header to public.paddle_webhook().
-- That function checks the signature with the secret stored below, then keeps
-- public.subscriptions in sync. Plugins with products.needs_subscription = true can
-- only be activated (and stay activated) while the user's subscription is active.
--
-- After the first run, store the webhook secret(s) from Paddle (Developer tools >
-- Notifications > the destination > "Secret key"). Paste it yourself:
--   insert into private.settings (key, value) values ('paddle_secret_sandbox', '<paste>')
--   on conflict (key) do update set value = excluded.value;
-- and for the live account 'paddle_secret_live'. While testing, sandbox purchases
-- unlock the plugins; turn that off before launch:
--   update private.settings set value = 'false' where key = 'paddle_sandbox_entitles';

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
-- NOTE: redeem.sql redefines has_pro() to also count prepaid code grants.
-- If you re-run this file after redeem.sql, re-run redeem.sql afterwards.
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
