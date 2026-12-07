-- Prepaid Pro access through single-use codes (deal sites such as Audio Plugin Deals).
-- Run once in the Supabase SQL editor AFTER paddle.sql. Safe to re-run.
--
-- A code gives N months of Pro access with no card and no subscription. Redeeming
-- while access is still running extends it from its current end. has_pro() counts
-- these grants next to Paddle subscriptions, so activation and the plugins treat
-- them the same.
--
-- Make a batch of codes (SQL editor only; the codes are returned once, keep the CSV):
--   select * from private.make_redeem_codes('apd-launch-2026-12', 6, 500);
-- See what was redeemed:
--   select batch, count(*) filter (where redeemed_by is not null) as used, count(*) from private.redeem_codes group by batch;

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.redeem_codes (
  code         text primary key,              -- normalised: upper case, no dashes/spaces
  batch        text not null,
  months       int  not null check (months between 1 and 36),
  redeemed_by  uuid references auth.users(id) on delete set null,
  redeemed_at  timestamptz,
  created_at   timestamptz not null default now()
);
revoke all on private.redeem_codes from public, anon, authenticated;

create table if not exists private.redeem_attempts (
  user_id  uuid not null,
  at       timestamptz not null default now(),
  ok       boolean not null
);
create index if not exists redeem_attempts_user on private.redeem_attempts(user_id, at);
revoke all on private.redeem_attempts from public, anon, authenticated;

create table if not exists public.pro_grants (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  source      text not null,                   -- e.g. 'code:apd-launch-2026-12'
  starts_at   timestamptz not null,
  ends_at     timestamptz not null,
  created_at  timestamptz not null default now()
);
create index if not exists pro_grants_user on public.pro_grants(user_id, ends_at);
alter table public.pro_grants enable row level security;
drop policy if exists pro_grants_read_own on public.pro_grants;
create policy pro_grants_read_own on public.pro_grants for select to authenticated using (user_id = auth.uid());
revoke all on public.pro_grants from anon, authenticated;
grant select (source, starts_at, ends_at) on public.pro_grants to authenticated;

-- Entitlement: Paddle subscription (as in paddle.sql) OR a running prepaid grant.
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
  ) or exists (
    select 1 from pro_grants g
    where g.user_id = p_user and now() >= g.starts_at and now() < g.ends_at
  );
$$;
revoke all on function public.has_pro(uuid) from public, anon, authenticated;

-- Redeem a code for the signed-in user.
create or replace function public.redeem_code(p_code text)
returns jsonb
language plpgsql volatile security definer set search_path = public
as $$
declare
  v_user  uuid := auth.uid();
  v_code  text := upper(regexp_replace(coalesce(p_code, ''), '[^A-Za-z0-9]', '', 'g'));
  v_row   private.redeem_codes;
  v_start timestamptz;
  v_end   timestamptz;
begin
  if v_user is null then return jsonb_build_object('ok', false, 'error', 'not_signed_in'); end if;
  if (select count(*) from private.redeem_attempts a
      where a.user_id = v_user and not a.ok and a.at > now() - interval '1 hour') >= 10 then
    return jsonb_build_object('ok', false, 'error', 'too_many_attempts');
  end if;
  if v_code like 'RBA%' then v_code := substr(v_code, 4); end if;

  select * into v_row from private.redeem_codes where code = v_code for update;
  if not found then
    insert into private.redeem_attempts (user_id, ok) values (v_user, false);
    return jsonb_build_object('ok', false, 'error', 'invalid');
  end if;
  if v_row.redeemed_by is not null then
    insert into private.redeem_attempts (user_id, ok) values (v_user, false);
    return jsonb_build_object('ok', false, 'error', case when v_row.redeemed_by = v_user then 'already_yours' else 'used' end);
  end if;

  select greatest(now(), coalesce(max(g.ends_at), now())) into v_start
    from pro_grants g where g.user_id = v_user and g.ends_at > now();
  v_start := coalesce(v_start, now());
  v_end := v_start + make_interval(months => v_row.months);

  update private.redeem_codes set redeemed_by = v_user, redeemed_at = now() where code = v_code;
  insert into pro_grants (user_id, source, starts_at, ends_at) values (v_user, 'code:' || v_row.batch, v_start, v_end);
  insert into private.redeem_attempts (user_id, ok) values (v_user, true);
  return jsonb_build_object('ok', true, 'months', v_row.months, 'ends_at', v_end);
end;
$$;
revoke all on function public.redeem_code(text) from public, anon;
grant execute on function public.redeem_code(text) to authenticated;

-- Code generator (SQL editor / service role only). Codes look like RBA-7KQM-XW4P-D9TC
-- (no 0/O/1/I/L). Stored without the RBA prefix and dashes.
create or replace function private.make_redeem_codes(p_batch text, p_months int, p_count int)
returns table (code text)
language plpgsql volatile set search_path = public, extensions
as $$
declare
  alphabet constant text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';
  i int; j int; raw text; b bytea;
begin
  for i in 1..p_count loop
    loop
      b := gen_random_bytes(12); raw := '';
      for j in 0..11 loop raw := raw || substr(alphabet, (get_byte(b, j) % 31) + 1, 1); end loop;
      exit when not exists (select 1 from private.redeem_codes r where r.code = raw);
    end loop;
    insert into private.redeem_codes (code, batch, months) values (raw, p_batch, p_months);
    code := 'RBA-' || substr(raw, 1, 4) || '-' || substr(raw, 5, 4) || '-' || substr(raw, 9, 4);
    return next;
  end loop;
end;
$$;
revoke all on function private.make_redeem_codes(text, int, int) from public, anon, authenticated;
