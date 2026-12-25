# Peel Studio Backend (`peel-ai-backend`)

FastAPI authentication, tenant isolation, and Option B quota/budget guardrail service for **Peel Studio** (Web + iOS).

## Security & Fail-Closed Design

- **Zero hardcoded secrets:** No passwords, password hashes, signing secrets, or OAuth credentials are stored in source code.
- **Fail-closed startup & request handling:**
  - `POST /api/v1/auth/review-login` returns `503 Service Unavailable` if `PEEL_REVIEW_PASSWORD_HASH` (must be a valid Argon2id or scrypt hash) or `PEEL_SESSION_SECRET` (>= 32 chars) is missing/malformed.
  - `POST /api/v1/auth/google` returns `503 Service Unavailable` if `GOOGLE_OAUTH_CLIENT_IDS`, `PEEL_BETA_ALLOWLIST`, or `PEEL_SESSION_SECRET` is missing/empty.
  - Session-protected routes fail closed (`503`) if `PEEL_SESSION_SECRET` is missing/malformed.
- **Zero credential logging:** Passwords, hashes, Google ID tokens, session tokens, and `Authorization` headers are never logged, backed by a defense-in-depth `CredentialRedactingFilter`.
- **Rate limiting:** Sliding-window rate limiting (`5 attempts / 60s` default) on `/api/v1/auth/review-login` and `/api/v1/auth/google`, returning `429 Too Many Requests` with `Retry-After`.
- **Strict tenant isolation:** The reserved App Review login (`peel-review`) mints an isolated non-admin demo session (`user_id="demo-apple-review"`, `tenant_id="demo-apple-review"`, `role="reviewer_demo"`, `is_admin=false`). Demo and beta users receive `403 Forbidden` on `/api/v1/admin/status` and `404 Not Found` on cross-tenant project lookups.

---

## Environment Variables & Secret Manager Mapping

All sensitive values are injected via environment variables mapped to GCP Secret Manager in Cloud Run:

| Environment Variable | Required For | Secret Manager Recommended Name | Description |
| :--- | :--- | :--- | :--- |
| `PEEL_SESSION_SECRET` | All auth & session routes | `peel-session-secret` | High-entropy HMAC-SHA256 signing secret (>= 32 chars). |
| `PEEL_REVIEW_USERNAME` | Review login | *(non-secret env var)* | Reserved review username. Defaults to `peel-review`. |
| `PEEL_REVIEW_PASSWORD_HASH` | Review login | `peel-review-password-hash` | Strong salted Argon2id or scrypt hash generated offline via `scripts/hash_review_password.py`. |
| `GOOGLE_OAUTH_CLIENT_IDS` | Google login | `peel-google-oauth-client-ids` | Comma-separated Google OAuth Client IDs (Web + iOS). |
| `PEEL_BETA_ALLOWLIST` | Google login | `peel-beta-allowlist` | Comma-separated lowercase email addresses enabled for invite-only beta. |
| `PEEL_AI_UNIT_PRICE_USD` | Option B quota guard & `/generate` | *(non-secret env var)* | Verified per-call AI unit cost in USD (`> 0`). Unset/<=0 fails closed (`503` / `generation_enabled: false`). |
| `PEEL_GCP_BASELINE_USD` | Option B quota guard & `/generate` | *(non-secret env var)* | Monthly GCP baseline cost in USD (`>= 0`). Required for `/api/v1/generate` (unset/invalid fails closed `503`). |
| `PEEL_AI_QUOTA_DB` | Persistent SQLite quota | *(non-secret env var)* | Writable SQLite file path for atomic WAL-mode Option B quota persistence across restarts. |
| `PEEL_VERTEX_TOKEN_COMMAND` | `/api/v1/generate` | *(non-secret env var)* | Absolute executable path (spaces allowed; invoked via `shell=False` as `[path]`) that prints a short-lived Vertex AI Bearer token to stdout in memory only. |
| `PEEL_SESSION_TTL_SECONDS` | Sessions | *(non-secret env var)* | Session lifetime in seconds (default `86400`). |
| `PEEL_RATE_LIMIT_MAX_ATTEMPTS` | Auth rate limiter | *(non-secret env var)* | Max auth attempts per window (default `5`). |
| `PEEL_RATE_LIMIT_WINDOW_SECONDS` | Auth rate limiter | *(non-secret env var)* | Sliding window length in seconds (default `60`). |
| `PEEL_TRUSTED_PROXY_IPS` | Auth rate limiter | *(non-secret env var)* | Comma-separated trusted reverse-proxy IPs. `X-Forwarded-For` is ignored unless the socket peer IP is in this allowlist (selecting the rightmost non-trusted IP). |
| `PEEL_CORS_ORIGINS` | Local dev / Web | *(non-secret env var)* | Comma-separated allowed CORS origins. |

---

## Generating the Review Password Hash Locally

Never pass plaintext passwords as command-line arguments or commit them to Git. Use the offline helper script to generate a salted Argon2id (or scrypt) hash:

```bash
python3 backend/scripts/hash_review_password.py
```

Or pipe from a local secret generator directly into Secret Manager without writing to disk.

---

## Local Development & Running Tests

```bash
cd backend
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

# Run the full pytest suite
pytest

# Run locally (supply local-only test env vars — never commit them)
uvicorn app.main:app --reload --port 8000
```

---

## Flutter Client Integration Contract (Username-First Sign-In Flow)

Peel Studio uses a **username-first sign-in screen** on Web and iOS:

1. The user enters their username or email in a single input field (the backend never exposes an endpoint to check whether a username/email exists or is allowlisted).
2. **Branch A — Reserved App Review Username (`peel-review`, trimmed):**
   - Client reveals a password input field and submits:
   - `POST /api/v1/auth/review-login`
     ```json
     {
       "username": "peel-review",
       "password": "<entered-password>"
     }
     ```
   - **Responses:**
     - `200 OK`: `{ "access_token": "...", "token_type": "bearer", "expires_at": "...", "session": { "user_id": "demo-apple-review", "tenant_id": "demo-apple-review", "role": "reviewer_demo", "is_admin": false, "auth_provider": "review_password", "display_name": "App Review Demo", "email": null, "expires_at": "..." } }`
     - `401 Unauthorized`: `{ "detail": "Invalid credentials" }`
     - `429 Too Many Requests`: includes `Retry-After` header
     - `503 Service Unavailable`: `{ "detail": "Auth service not configured" }`
3. **Branch B — All Other Users (Google Sign-In):**
   - Client launches native Google Sign-In (iOS) or Google Identity Services (Web) to obtain a signed **Google ID token**, then submits ONLY the ID token (any client-typed username/email is never trusted as identity):
   - `POST /api/v1/auth/google`
     ```json
     {
       "id_token": "<google-id-token>"
     }
     ```
   - **Responses:**
     - `200 OK`: `{ "access_token": "...", "token_type": "bearer", "expires_at": "...", "session": { "user_id": "google:<sub>", "tenant_id": "tenant:<sub>", "role": "beta_creator", "is_admin": false, "auth_provider": "google", "display_name": "...", "email": "...", "expires_at": "..." } }`
     - `401 Unauthorized`: `{ "detail": "Invalid Google ID token" }`
     - `403 Forbidden`: `{ "detail": "Account is not enabled for invite-only beta access" }` (client renders the invite-only beta notice + Sign out button)
     - `429 Too Many Requests`: includes `Retry-After` header
     - `503 Service Unavailable`: `{ "detail": "Auth service not configured" }`
4. **Authenticated API Calls:**
   - Send `Authorization: Bearer <access_token>` on:
     - `GET /api/v1/auth/session` — validate and inspect active session
     - `POST /api/v1/auth/logout` — immediately revoke the active session token
     - `GET /api/v1/quota/status` — inspect Option B daily quota (`15/user/day`, `1K` only, `4K` disabled, `100/mo` global cap, `<$20/mo` ceiling)
     - `GET /api/v1/projects`, `POST /api/v1/projects`, `GET /api/v1/projects/{project_id}`, `DELETE /api/v1/projects/{project_id}` — strictly tenant-scoped project records

---

## App Review Transparent Disclosure Notes

- **Reserved Demo Account:** The `peel-review` login exists solely to provide Apple App Review with a reliable, non-OAuth demo sign-in path into an isolated, non-admin sandbox tenant (`demo-apple-review`) containing pre-seeded demo projects. It has zero access to real user tenants or admin routes.
- **Credentials Handling:** The review password is provided exclusively via App Store Connect's private App Review Notes field and stored on the server solely as a salted hash in Secret Manager (`PEEL_REVIEW_PASSWORD_HASH`).
- **Apple App Store Review Guideline 4.8:** V1 Google-only Sign-In is restricted strictly to Web and Internal TestFlight. Sign in with Apple must be implemented and verified prior to External TestFlight or public App Store submission.
