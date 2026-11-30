# Accounts setup (Supabase)

The site stays static. Accounts, the plugin library, plugin activations and private
installer storage live in a Supabase project. Until `js/config.js` has the
project URL and anon key, `/account/` shows "Accounts are opening soon".

## 1. Project
1. Create a Supabase project (free tier, region close to users, e.g. Frankfurt).
2. SQL Editor → paste `supabase/schema.sql` → Run. It is idempotent.
3. Project Settings → API: copy the Project URL and the anon (publishable) key
   into `js/config.js`. Both are public by design; access is enforced by RLS.

## 2. Auth settings
- Authentication → Providers → Email: enabled, "Confirm email" ON.
- Authentication → URL Configuration:
  - Site URL: `https://audiocrafts.razburg.com/account/`
  - Redirect URLs: `https://audiocrafts.razburg.com/account/`,
    `https://deploy-preview-*--rbaudiocrafts.netlify.app/account/`
- Authentication → SMTP: set a custom SMTP sender (e.g. Resend). Supabase's
  built-in mailer only delivers to project team members, so sign-up emails to
  the public need custom SMTP.
- Optional: email templates with the AudioCrafts name.

## 3. Plugin activation
Plugins with `products.needs_activation = true` must be activated once per computer
(max 2 per user per plugin):

1. The plugin opens `/account/#activate=<slug>&m=<machine>&n=<computer name>&r=<nonce>`
   (`m` is a hash of the device id, `r` a random nonce only the plugin knows).
2. The signed-in user clicks Activate: `activation_approve` creates or reuses the
   computer's row in `activations` and files the nonce in `activation_requests`.
3. The plugin polls `activation_poll(nonce)` with the publishable key and receives
   a secret token once. It re-checks with `activation_check(token, machine)` every
   few days; removing the computer in My plugins (or deleting the account) makes
   that return `ok: false` and the plugin asks to activate again.
4. "Deactivate this computer" in the plugin calls `activation_release(token)`.

Usage:

```sql
select product_slug, count(*) as computers, count(distinct user_id) as users
from public.activations group by product_slug;
```

## 4. Installers
Upload to Storage bucket `installers` as `<product_slug>/<file>`, e.g.
`lumen/Lumen-0.4.0-mac.pkg`, then add a row:

```sql
insert into public.downloads (product_slug, platform, formats, version, min_os, storage_path, size_bytes)
values ('lumen', 'mac', 'AAX · VST3 · AU', '0.4.0', 'macOS 11+', 'lumen/Lumen-0.4.0-mac.pkg', 31000000);
```

Only signed-in users who added that plugin can create a 5-minute download
link. Free-tier storage allows files up to 50 MB.

Larger files (Convert) are served from the site itself under `/files/<slug>/`,
guarded by the Netlify edge function `netlify/edge-functions/gate.js`: it lets
the request through only if the short-lived `rba_at` cookie belongs to a user
who added that product. Add a `downloads` row with `public_url = '/files/<slug>/<file>'`.
Note: the GitHub repo is public, so files committed here are also visible on
GitHub; make the repo private to close that.

## 5. Auth emails (Resend)
- Authentication → SMTP: custom SMTP via Resend (`smtp.resend.com:465`, user `resend`,
  password = a Resend "Sending access" API key), sender `no-reply@audiocrafts.razburg.com`,
  name "Raz Burg AudioCrafts". Domain `audiocrafts.razburg.com` is verified in Resend
  (DKIM `resend._domainkey`, SPF/return path `send.`, DMARC `_dmarc.audiocrafts`).
- Authentication → Emails → Templates: paste `supabase/email-templates/*.html` with the
  subjects in `subjects.json`. Links go to `{{ .SiteURL }}?token_hash=...&type=...`, so
  every link in the email stays on audiocrafts.razburg.com (better for spam filters);
  `/account/` verifies the token with `verifyOtp`.

## 6. Admin dashboard (/admin/)
`/admin/` shows registered users, plugins added, activated computers, downloads
(per product, version and OS), page views and visitors. Data comes from the
`admin_overview` and `admin_users` functions, which raise `not_admin` unless the
signed-in user is in `public.admins`; the page itself holds no data.

- Downloads are logged by the `/files/*` gate (`log_download`, with the user's token).
- Page views come from `js/hit.js` → `functions/api/hit.js` → `log_visit`. No cookies;
  IP + user agent are hashed with a daily random salt (deleted the next day) only to
  count unique visitors per day.
- Plugins can send `p_version` ('1.2.3') and `p_os` ('mac' | 'windows') in
  `activation_check`; older plugins that send only token + machine keep working.

Add an admin (SQL editor; do not commit emails to this public repo):

```sql
insert into public.admins (user_id) select id from auth.users where email = '<email>'
on conflict do nothing;
```

## 4. Pro Partner Pack subscription (Paddle Billing)
1. SQL Editor → run `supabase/paddle.sql` (also included at the end of `schema.sql`).
2. Paddle → Catalog: product "Pro Partner Pack", price $4.99 / month.
3. Paddle → Developer tools → Authentication: a client-side token. Put it and the
   price id (`pri_...`) in `js/config.js` → `paddle` (sandbox block for preview deploys,
   production block for the live site).
4. Paddle → Developer tools → Notifications: new destination
   `https://audiocrafts.razburg.com/api/paddle-webhook` (sandbox: the preview URL also
   works), events `subscription.*`. Copy its secret key into Supabase yourself:
   `insert into private.settings (key, value) values ('paddle_secret_sandbox', '<secret>') on conflict (key) do update set value = excluded.value;`
   (`paddle_secret_live` for the live account).
5. Paddle → Checkout settings: default payment link = `https://audiocrafts.razburg.com/account/`
   (live also needs the domain approved in Paddle).
6. Run `supabase/pro-products.sql` (gravity, vertex, razor, propartnerrack; hidden until release).
7. Before launch: `update private.settings set value = 'false' where key = 'paddle_sandbox_entitles';`

`public.paddle_events` logs every webhook (result: applied / applied_no_user / ignored).

## Signed licences (plugins from December 2026 on)
1. SQL Editor → run `supabase/licence.sql` (also at the end of `schema.sql`). Safe to run again,
   and safe before or after `paddle.sql`.
2. Cloudflare → Pages → rbaudiocrafts → Settings → Variables and Secrets: secret
   `LICENCE_SIGNING_KEY` = the Ed25519 private key JWK (`{"kty":"OKP","crv":"Ed25519","d":"…","x":"…"}`),
   for Production and Preview. Backup copy: `C:\Users\Owner\Documents\Claude\licence-signing` on the
   studio PC. Never commit it. The matching public key is compiled into the plugins (lumen repo
   `shared/rba/Licence.cpp`).
3. Test: `curl -s -X POST https://audiocrafts.razburg.com/api/licence -d '{"token":"x"}'` answers
   `{"ok":false}` (400), never a server error.

