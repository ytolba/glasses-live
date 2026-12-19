// Glasses Live session server: a Cloudflare Worker that keeps your OpenAI API key off the phone.
//
// The app POSTs its WebRTC offer here (Settings › Your server) with `Authorization: Bearer
// <APP_TOKEN>`. The Worker checks the token, forwards the request to OpenAI's
// POST /v1/live/sessions with your key, and returns OpenAI's answer unchanged. Media never
// passes through here: after this one request the phone talks to OpenAI directly over WebRTC.
//
// Secrets (set with `npx wrangler secret put <NAME>`):
//   OPENAI_API_KEY  your OpenAI key
//   APP_TOKEN       any long random string; paste the same value into the app
// Optional variable (wrangler.toml [vars]):
//   MODEL           force a model, so a leaked app token can't pick a pricier one

const OPENAI_URL = "https://api.openai.com/v1/live/sessions";

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname !== "/session") return json({ error: { message: "Not found" } }, 404);
    if (request.method !== "POST") return json({ error: { message: "Use POST" } }, 405);

    if (!env.OPENAI_API_KEY || !env.APP_TOKEN) {
      return json({ error: { message: "Server is missing OPENAI_API_KEY or APP_TOKEN" } }, 500);
    }
    if (!(await tokenMatches(request.headers.get("Authorization"), `Bearer ${env.APP_TOKEN}`))) {
      return json({ error: { message: "Wrong app token" } }, 401);
    }

    let body;
    try {
      body = await request.json();
    } catch {
      return json({ error: { message: "Body must be JSON" } }, 400);
    }
    if (typeof body?.transport?.sdp !== "string") {
      return json({ error: { message: "Missing transport.sdp" } }, 400);
    }
    if (env.MODEL) body.session = { ...(body.session ?? {}), model: env.MODEL };

    const upstream = await fetch(OPENAI_URL, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${env.OPENAI_API_KEY}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify(body),
    });
    return new Response(upstream.body, {
      status: upstream.status,
      headers: { "Content-Type": upstream.headers.get("Content-Type") ?? "application/json" },
    });
  },
};

/** Constant-time comparison, so the token can't be guessed byte by byte from timing. */
async function tokenMatches(given, expected) {
  if (typeof given !== "string") return false;
  const enc = new TextEncoder();
  const [a, b] = await Promise.all([
    crypto.subtle.digest("SHA-256", enc.encode(given)),
    crypto.subtle.digest("SHA-256", enc.encode(expected)),
  ]);
  return crypto.subtle.timingSafeEqual(a, b);
}

function json(value, status) {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}
