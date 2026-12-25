# Peel Studio Beta Auth Service (`beta_auth/`)

Standalone, auth-only FastAPI service for Peel Studio iOS Beta authentication.
Completely isolated from `backend/` (no Google OAuth, no AI generation, no storage, no project routes, and no OpenAPI docs endpoints).

## Endpoints

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/healthz` | Liveness probe (`{"status": "ok"}`) |
| `POST` | `/api/v1/auth/apple/challenge` | Issues a single-use CSPRNG challenge + nonce pair |
| `POST` | `/api/v1/auth/apple` | Verifies Apple RS256 identity token + challenge nonce, mints `editor` session |
| `POST` | `/api/v1/auth/review-login` | Verifies reserved `peel-review` credentials, mints `reviewer_demo` session |
| `GET` | `/api/v1/auth/session` | Validates `Authorization: Bearer <token>` and returns session metadata |
| `POST` | `/api/v1/auth/logout` | Idempotently revokes the active session token |

`/docs`, `/redoc`, and `/openapi.json` are disabled (`404`).

## Environment Variables

| Variable | Required | Default | Notes |
|---|---|---|---|
| `PEEL_SESSION_SECRET` | Yes | — | Must be at least 32 characters; fail-closed `503` otherwise |
| `PEEL_REVIEW_PASSWORD_HASH` | For review login | — | Argon2id (`$argon2id$...`) or scrypt hash |
| `PEEL_APPLE_BUNDLE_ID` | No | `com.peelstudio.app` | Expected `aud` claim in Apple identity tokens |
| `PEEL_APPLE_SESSION_TTL_SECONDS` | No | `2592000` | Long-lived Apple beta session lifetime in seconds (default 30 days) |
| `PEEL_REVIEW_SESSION_TTL_SECONDS` | No | `14400` | Short-lived App Review session lifetime in seconds (default 4 hours) |
| `PEEL_CHALLENGE_TTL_SECONDS` | No | `300` | Single-use challenge TTL in seconds |
| `PEEL_CHALLENGE_MAX_ENTRIES` | No | `2048` | Max bounded in-memory challenges |
| `PEEL_RATE_LIMIT_WINDOW_SECONDS` | No | `60` | Sliding-window duration |
| `PEEL_RATE_LIMIT_PER_IP_MAX` | No | `20` | Max requests per IP per window |
| `PEEL_RATE_LIMIT_GLOBAL_MAX` | No | `200` | Global max requests per window |
| `PEEL_MAX_BODY_BYTES` | No | `16384` | Request body ceiling (`413` above limit) |
| `PEEL_TRUSTED_PROXY_IPS` | No | empty | Comma-separated proxy IPs allowed to supply `X-Forwarded-For` |

Apple's issuer (`https://appleid.apple.com`) and JWKS endpoint (`https://appleid.apple.com/auth/keys`) are fixed constants and are never configurable from environment or request input.

## Operational Notes & Revocation Scope

- **Single-instance in-memory revocation:** `POST /api/v1/auth/logout` records revoked token IDs (`jti`) in a bounded, thread-safe in-memory store inside the running single-worker (`--workers 1`) container.
- **Stateless cold-start limitation:** Because B13 intentionally operates with zero database or external state store, the in-memory revocation table (as well as single-use Apple challenges and sliding-window rate-limit counters) is cleared on container restart or scale-to-zero cold start. Client-side logout clears Keychain storage immediately, and all issued session tokens remain bounded by their configured TTLs (`PEEL_APPLE_SESSION_TTL_SECONDS` / `PEEL_REVIEW_SESSION_TTL_SECONDS`).

## Local Development & Testing

```bash
cd beta_auth
python3 -m venv .venv
.venv/bin/pip install -r requirements-dev.txt
.venv/bin/pytest -v
```

## Container Build

```bash
docker build -t peel-beta-auth:local beta_auth
docker run --rm -p 8080:8080 \
  -e PEEL_SESSION_SECRET="<32+-char-random-secret>" \
  -e PEEL_REVIEW_PASSWORD_HASH="<argon2id-hash>" \
  peel-beta-auth:local
```
