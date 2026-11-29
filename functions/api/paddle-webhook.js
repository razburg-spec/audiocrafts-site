// Paddle Billing webhook (Pro Partner Pack subscriptions).
// Paddle posts subscription.* events here. The signature is checked inside Supabase
// (public.paddle_webhook), where the webhook secret is stored, so this function only
// forwards the untouched raw body and the Paddle-Signature header. A non-2xx answer
// makes Paddle retry later.
const SUPABASE_URL = "https://cmolzvodpvktkjgrfrtt.supabase.co";
const SUPABASE_ANON_KEY = "sb_publishable_2AvUWy3rpblb4qEOgNutVw_4Gfx197l";

export async function onRequestPost({ request }) {
  const signature = request.headers.get("paddle-signature") || "";
  const body = await request.text();
  if (!signature || !body || body.length > 1000000) return reply(400, { ok: false, error: "bad_request" });

  let res;
  try {
    res = await fetch(SUPABASE_URL + "/rest/v1/rpc/paddle_webhook", {
      method: "POST",
      headers: { apikey: SUPABASE_ANON_KEY, Authorization: "Bearer " + SUPABASE_ANON_KEY, "Content-Type": "application/json" },
      body: JSON.stringify({ p_signature: signature, p_body: body }),
    });
  } catch (e) {
    return reply(502, { ok: false, error: "upstream" });
  }
  if (!res.ok) return reply(502, { ok: false, error: "upstream_" + res.status });
  const out = await res.json().catch(() => null);
  if (!out || !out.ok) return reply(out && out.error === "bad_request" ? 400 : 401, out || { ok: false });
  return reply(200, out);
}

export function onRequest() {
  return reply(405, { ok: false, error: "method_not_allowed" });
}

function reply(status, obj) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}
