# Session server (optional)

By default the app calls OpenAI with the API key you paste into Settings, kept in the iPhone's
Keychain. That's fine for your own phone. If you hand the app to other people, run this tiny
Cloudflare Worker instead, so your key stays on the server and each phone only holds an app token.

It handles one request per session: the app sends its WebRTC offer, the Worker adds your key and
forwards it to `POST https://api.openai.com/v1/live/sessions`, and returns OpenAI's answer. Audio
and video then flow directly between the phone and OpenAI; nothing streams through the Worker.

## Deploy

```bash
cd server
npx wrangler login
npx wrangler secret put OPENAI_API_KEY     # paste your OpenAI key
npx wrangler secret put APP_TOKEN          # paste a long random string, e.g. from: openssl rand -hex 32
npx wrangler deploy
```

Wrangler prints the Worker's address, e.g. `https://glasses-live-session.<you>.workers.dev`.

In the app: **Settings › Your server**, set the URL to that address plus `/session` and the
App token to the same random string. Leave the OpenAI key field empty.

## Try it locally

```bash
cd server
printf 'OPENAI_API_KEY=sk-...\nAPP_TOKEN=dev-token\n' > .dev.vars   # git-ignored
npx wrangler dev
```

Then point the app at `http://<your-mac's-LAN-IP>:8787/session` with token `dev-token`.

## Notes

- To stop a leaked app token from being used with a more expensive model, set `MODEL` under
  `[vars]` in `wrangler.toml`.
- Rotate `APP_TOKEN` with `npx wrangler secret put APP_TOKEN` at any time; update the app to match.
- The Workers free plan easily covers this: one small request per session.
