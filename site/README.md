# Peel Studio Web Gateway (`site/`)

Independent, hardened FastAPI web gateway for Peel Studio's public landing/legal pages and invite-only Flutter Web Studio.

## Architecture & Routing

- **Edge-owned paths (never handled here):** `/api/*` and `/healthz` always return `404`.
- **Health check:** `GET /web/healthz` -> `200 {"status": "ok"}`.
- **Always-public pages:**
  - `GET /privacy` -> renders `public/privacy.html` with HTML-escaped `CONTACT_EMAIL` substituted for `{{CONTACT_EMAIL}}`.
  - `GET /terms` -> renders `public/terms.html` with HTML-escaped `CONTACT_EMAIL` substituted for `{{CONTACT_EMAIL}}`.
  - `GET /site/{asset_path}` -> serves static files strictly under `public/` (excluding `privacy.html`, `terms.html`, `landing.html`, hidden dotfiles, directories, and symlinks escaping `public/`).
- **Auth-aware routing:**
  - `GET /landing` -> `200` `public/landing.html` when signed out; `302 /` when signed in (`Cache-Control: no-store`).
  - `GET /` -> `302 /landing` when signed out; `200` `studio/index.html` when signed in (`Cache-Control: no-store`).
  - `GET /{asset_path}` -> serves actual regular files inside `studio/` only when authenticated (`401` if unauthenticated, `404` if missing; no SPA wildcard fallback).
- **Web authentication endpoints (`/web/auth/*`, rate-limited, `Cache-Control: no-store`):**
  - `GET /web/auth/config` -> issues a one-use CSPRNG nonce (`__Host-peel_nonce` cookie) and returns `{client_id, nonce}`.
  - `POST /web/auth/google` -> enforces exact `Origin == PUBLIC_ORIGIN`, verifies RS256 Google ID token against `https://www.googleapis.com/oauth2/v3/certs`, consumes one-use nonce, enforces `email_verified === true` and `GOOGLE_ALLOWED_EMAILS` allowlist, stores only `sha256(session_token)` + `expires_at` in SQLite (`/data/sessions.db`, mode `0600`), and sets `__Host-peel_session`.
  - `GET /web/auth/session` -> validates `__Host-peel_session` (`200` or `401`).
  - `POST /web/auth/logout` -> enforces `Origin == PUBLIC_ORIGIN`, deletes session hash from SQLite, and clears `__Host-peel_session`.

## Required Environment Variables

| Variable | Required | Default | Description |
| --- | --- | --- | --- |
| `PUBLIC_ORIGIN` | Yes | — | Canonical public origin (e.g. `https://peel.pvitt.com`, no trailing slash) |
| `GOOGLE_CLIENT_ID` | Yes | — | Google OAuth Web Client ID |
| `GOOGLE_ALLOWED_EMAILS` | Yes | — | Comma-separated exact invited email allowlist |
| `CONTACT_EMAIL` | Yes | — | Support/legal contact email substituted into `/privacy` and `/terms` |
| `SITE_DATA_DIR` | No | `/data` | Directory for `sessions.db` |
| `SITE_PUBLIC_DIR` | No | `/srv/site/public` | Directory containing public landing, legal HTML, and static assets |
| `SITE_STUDIO_DIR` | No | `/srv/site/studio` | Directory containing Flutter Web build output |
| `SESSION_TTL_SECONDS` | No | `2592000` | Session lifetime in seconds (30 days) |
| `NONCE_TTL_SECONDS` | No | `300` | One-use nonce TTL in seconds |
| `NONCE_MAX_ENTRIES` | No | `2048` | Max concurrent in-memory nonces |
| `MAX_BODY_BYTES` | No | `16384` | Maximum request body size in bytes |
| `AUTH_RATE_LIMIT_MAX_REQUESTS` | No | `20` | Max `/web/auth/*` requests per IP per window |
| `AUTH_RATE_LIMIT_WINDOW_SECONDS` | No | `60` | Rate limit sliding window in seconds |

If required environment variables are missing or invalid, the gateway fails closed (`503`).

## Running Offline Tests

```bash
cd site
pytest -v
```

## Boot Recovery (`site/ops/` systemd User Service & Timer)

To start the existing `peel-studio-web` Docker container automatically after host reboot once `tailscale0` has a live global IPv4 address (without root, sudo, credentials, or recreating containers):

1. Install the helper script and systemd user units:
   ```bash
   install -d -m 0700 ~/.local/libexec/peel-studio ~/.config/systemd/user
   install -m 0700 site/ops/peel_studio_web_boot.py ~/.local/libexec/peel-studio/peel_studio_web_boot.py
   install -m 0644 site/ops/peel-studio-web-boot.service ~/.config/systemd/user/peel-studio-web-boot.service
   install -m 0644 site/ops/peel-studio-web-boot.timer ~/.config/systemd/user/peel-studio-web-boot.timer
   ```
2. Reload and enable the timer:
   ```bash
   systemctl --user daemon-reload
   systemctl --user enable --now peel-studio-web-boot.timer
   ```
3. Verify status:
   ```bash
   systemctl --user status peel-studio-web-boot.timer
   journalctl --user -u peel-studio-web-boot.service -n 20
   ```

The helper runs with `/usr/bin/python3 -I`, checks `/usr/sbin/ip -4 -o addr show dev tailscale0 scope global`, inspects only `peel-studio-web`, verifies every published port binding matches the live `tailscale0` IPv4, skips cleanly when already `running`, and runs `/usr/bin/docker start peel-studio-web` only when `exited` or `created`.
