-- Pro Partner Pack products (subscription only). Run after paddle.sql. Safe to re-run.
-- Rows start hidden (available = false): hidden products cannot be activated and do not
-- show in My plugins. At release, flip each one on:
--   update public.products set available = true where slug in ('gravity','vertex','razor','propartnerrack');
insert into public.products (slug, name, tagline, needs_ilok, needs_activation, needs_subscription, available, sort) values
  ('gravity',        'Gravity',          'Bus compressor · Pro Partner Pack',    false, true, true, false, 11),
  ('vertex',         'Vertex',           'Mastering limiter · Pro Partner Pack', false, true, true, false, 12),
  ('razor',          'Razor',            'Clipper · Pro Partner Pack',           false, true, true, false, 13),
  ('propartnerrack', 'Pro Partner Rack', 'The Pro Partner Pack in one rack',     false, true, true, false, 14)
on conflict (slug) do update
  set name = excluded.name, tagline = excluded.tagline,
      needs_activation = true, needs_subscription = true, sort = excluded.sort;
