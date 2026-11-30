// Signed licences for the plugins (lumen repo: shared/rba/Licence.h, Activation.cpp).
//
// The plugin posts {token, machine, product, version, os}. Supabase public.licence_claims
// says whether that computer is still activated (and, for Pro Partner Pack plugins, whether
// the subscription is active). If so, this function signs a short licence with the Ed25519
// private key in the Cloudflare secret LICENCE_SIGNING_KEY (a JWK). The plugins only hold
// the public key, so nobody can forge or edit a licence, and a fake server cannot make one.
//
// Answers: {"ok":true,"licence":"<payload>.<sig>"} | {"ok":true,"subscription":false} | {"ok":false}
const SUPABASE_URL = "https://cmolzvodpvktkjgrfrtt.supabase.co";
const SUPABASE_ANON_KEY = "sb_publishable_2AvUWy3rpblb4qEOgNutVw_4Gfx197l";

const DAY = 24 * 60 * 60;
// How long a licence works without reaching the site, and how often the plugin renews it.
const TIERS = {
  free: { offline: 60 * DAY, refresh: 7 * DAY },
  pro:  { offline: 30 * DAY, refresh: 1 * DAY },
};

let signingKey = null;

export async function onRequestPost({ request, env }) {
  let body;
  try { body = JSON.parse(await request.text()); } catch (e) { return reply(400, { ok: false }); }
  const token = str(body.token, 128), machine = str(body.machine, 64), product = str(body.product, 40);
  if (token.length < 32 || !/^[0-9a-f]{16,64}$/.test(machine) || !/^[a-z0-9]{2,40}$/.test(product))
    return reply(400, { ok: false });

  let claims;
  try {
    const res = await fetch(SUPABASE_URL + "/rest/v1/rpc/licence_claims", {
      method: "POST",
      headers: { apikey: SUPABASE_ANON_KEY, Authorization: "Bearer " + SUPABASE_ANON_KEY, "Content-Type": "application/json" },
      body: JSON.stringify({
        p_token: token, p_machine: machine, p_product: product,
        p_version: str(body.version, 20), p_os: str(body.os, 10),
        p_country: (request.cf && request.cf.country) || null,
      }),
    });
    if (!res.ok) return reply(502, { ok: false, error: "upstream" });
    claims = await res.json();
  } catch (e) {
    return reply(502, { ok: false, error: "upstream" });
  }

  if (!claims || claims.ok !== true) return reply(200, { ok: false });
  if (claims.subscription === false) return reply(200, { ok: true, subscription: false });

  const tier = TIERS[claims.tier] ? claims.tier : "free";
  const now = Math.floor(Date.now() / 1000);
  const payload = [
    "v=1",
    "p=" + claims.product,
    "m=" + machine,
    "u=" + (await shortId(String(claims.user || ""))),
    "e=" + String(claims.email || "").replace(/[\r\n]/g, ""),
    "t=" + tier,
    "i=" + now,
    "x=" + (now + TIERS[tier].offline),
    "r=" + TIERS[tier].refresh,
  ].join("\n");

  let key;
  try { key = await getKey(env); } catch (e) { return reply(500, { ok: false, error: "key" }); }
  const data = new TextEncoder().encode(payload);
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "Ed25519" }, key, data));
  return reply(200, { ok: true, licence: b64url(data) + "." + b64url(sig) });
}

export function onRequest() {
  return reply(405, { ok: false });
}

async function getKey(env) {
  if (!signingKey) {
    const jwk = JSON.parse(env.LICENCE_SIGNING_KEY);
    signingKey = await crypto.subtle.importKey("jwk", jwk, { name: "Ed25519" }, false, ["sign"]);
  }
  return signingKey;
}

// Opaque per-account id for the licence watermark (not the raw account id).
async function shortId(user) {
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode("rba-licence|" + user)));
  return [...hash.slice(0, 8)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function b64url(bytes) {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function str(v, max) {
  return typeof v === "string" ? v.slice(0, max) : "";
}

function reply(status, obj) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}
