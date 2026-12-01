// Support form (/support/) -> email to the company mailbox through Resend.
//
// Every message is sent from support-form@razburg.com with the fixed subject prefix
// "[AudioCrafts Support]" so the mailbox can route it into its own folder by filter.
// Reply-To is the visitor's address, so answering in the mail client goes straight
// back to them. Needs the Cloudflare Pages secret RESEND_API_KEY (a Resend key that
// can send from razburg.com).
//
// Spam guards: a hidden honeypot field, a minimum fill time, strict length limits,
// and no copy is ever sent to the address typed into the form (so the form cannot
// be used to send mail to strangers).
//
// Answers: {"ok":true} | {"ok":false,"error":"<code>"}
const TO = "audiocrafts@razburg.com";
const FROM = "Raz Burg AudioCrafts Support Form <support-form@razburg.com>";
const SUBJECT_PREFIX = "[AudioCrafts Support]";

const TOPICS = {
  install: "Installation",
  activation: "Activation and account",
  daw: "DAW or plugin problem",
  bug: "Bug report",
  subscription: "Pro Partner Pack subscription",
  idea: "Feature idea or feedback",
  other: "Other",
};
const PRODUCTS = ["Chroma", "Prism", "Lumen", "Convert", "Pro Partner Pack", "General"];

export async function onRequestPost({ request, env }) {
  let body;
  try {
    const type = request.headers.get("content-type") || "";
    if (type.includes("application/json")) body = JSON.parse(await request.text());
    else body = Object.fromEntries(await request.formData());
  } catch (e) {
    return reply(400, { ok: false, error: "bad_request" });
  }

  // Bots fill every field and submit instantly. Pretend success so they move on.
  if (str(body.website, 200)) return reply(200, { ok: true });
  const elapsed = Date.now() - Number(body.t || 0);
  if (!(elapsed > 3000)) return reply(200, { ok: true });

  const name = line(body.name, 80);
  const email = line(body.email, 160).toLowerCase();
  const topicKey = TOPICS[body.topic] ? body.topic : "other";
  const product = PRODUCTS.includes(body.product) ? body.product : "General";
  const subject = line(body.subject, 120);
  const system = line(body.system, 160);
  const message = str(body.message, 6000).trim();

  if (!/^[^\s@]+@[^\s@]+\.[^\s@]{2,}$/.test(email)) return reply(400, { ok: false, error: "email" });
  if (message.length < 10) return reply(400, { ok: false, error: "message" });
  if (!env.RESEND_API_KEY) return reply(503, { ok: false, error: "not_configured" });

  const topic = TOPICS[topicKey];
  const country = (request.cf && request.cf.country) || "";
  const fullSubject = `${SUBJECT_PREFIX} ${topic} · ${product}` + (subject ? ` · ${subject}` : "");
  const rows = [
    ["From", (name ? name + " " : "") + "<" + email + ">"],
    ["Topic", topic],
    ["Product", product],
    ["System / DAW", system || "(not given)"],
    ["Country", country || "(unknown)"],
    ["Sent", new Date().toISOString().replace("T", " ").slice(0, 16) + " UTC"],
  ];
  const text = rows.map(([k, v]) => `${k}: ${v}`).join("\n") +
    (subject ? `\nSubject: ${subject}` : "") + "\n\n" + message +
    "\n\n--\nSent from the support form at audiocrafts.razburg.com/support/. Reply to answer the sender directly.";
  const html =
    '<div style="font:14px/1.55 -apple-system,Segoe UI,Roboto,sans-serif;color:#111">' +
    '<table style="border-collapse:collapse;margin-bottom:16px">' +
    rows.map(([k, v]) => `<tr><td style="padding:2px 14px 2px 0;color:#667;white-space:nowrap">${esc(k)}</td><td style="padding:2px 0">${esc(v)}</td></tr>`).join("") +
    (subject ? `<tr><td style="padding:2px 14px 2px 0;color:#667">Subject</td><td style="padding:2px 0"><b>${esc(subject)}</b></td></tr>` : "") +
    "</table>" +
    `<div style="white-space:pre-wrap;border-left:3px solid #2A63E0;padding:4px 0 4px 14px">${esc(message)}</div>` +
    '<p style="color:#889;font-size:12px;margin-top:20px">Sent from the support form at audiocrafts.razburg.com/support/. Reply to answer the sender directly.</p></div>';

  try {
    const res = await fetch("https://api.resend.com/emails", {
      method: "POST",
      headers: { Authorization: "Bearer " + env.RESEND_API_KEY, "Content-Type": "application/json" },
      body: JSON.stringify({
        from: FROM,
        to: [TO],
        reply_to: name ? `${name.replace(/[<>"]/g, "")} <${email}>` : email,
        subject: fullSubject,
        text,
        html,
        headers: { "X-AudioCrafts-Form": "support" },
        tags: [{ name: "source", value: "support_form" }],
      }),
    });
    if (!res.ok) return reply(502, { ok: false, error: "send_failed" });
  } catch (e) {
    return reply(502, { ok: false, error: "send_failed" });
  }
  return reply(200, { ok: true });
}

function str(v, max) { return typeof v === "string" ? v.slice(0, max) : ""; }
function line(v, max) { return str(v, max).replace(/[\r\n\t]+/g, " ").trim(); }
function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}
function reply(status, obj) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}
