# Kobo Mission Control UI (Cloudflare Workers + Local `kobo serve`)

Linear-inspired observability and control-plane UI for **Kobo (`工房`)**, designed as a first-class part of the factory.

## Two Operating Modes

1. **Local Direct Mode (zero build step)**:
   Run `kobo serve --host 127.0.0.1 --port 8787` from the repository root and open `http://127.0.0.1:8787`.
   Kobo serves `web/public/*` directly alongside `/api/v1/telemetry`, `/api/v1/intake`, `/api/v1/tickets`, and `/api/v1/gates/resolve`.

2. **Cloudflare Workers Edge Mode (NAT-friendly Push or Cloudflare Tunnel)**:
   ```bash
   cd web
   npx wrangler kv namespace create KOBO_STATE
   # Paste the returned KV id into web/wrangler.jsonc
   npx wrangler secret put KOBO_INGEST_TOKEN
   npx wrangler deploy
   ```
   Then configure `~/.config/kobo/env` on any worker machine (e.g. `local-rara`):
   ```sh
   export KOBO_TELEMETRY_URL="https://kobo-control-plane.<your-subdomain>.workers.dev"
   export KOBO_TELEMETRY_TOKEN="<same KOBO_INGEST_TOKEN>"
   export KOBO_NODE_NAME="local-rara"
   ```
   Every `kobo loop` cycle automatically pushes a fresh telemetry snapshot (`ledger`, `gateway`, `events`, `usage`, `receipts`, `self_upgrade`) to Cloudflare Workers without opening any inbound ports.
