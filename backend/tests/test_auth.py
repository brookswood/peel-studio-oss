"""Comprehensive pytest suite for Peel Studio auth, session, and tenant isolation."""

from __future__ import annotations

import logging
import subprocess
import sys
from pathlib import Path
from typing import Any

import pytest
from fastapi.testclient import TestClient

from app.config import Settings
from app.google_auth import (
    GoogleTokenVerificationError,
    VerifiedGoogleIdentity,
    validate_google_claims,
)
from app.main import CredentialRedactingFilter, create_app
from app.security import (
    SessionManager,
    SlidingWindowRateLimiter,
    hash_password,
    verify_password,
)

TEST_SESSION_SECRET = "test-session-secret-with-at-least-32-characters-entropy"
TEST_REVIEW_PASSWORD = "ReviewPass-OnlyForUnitTests-9876!"
TEST_GOOGLE_CLIENT_IDS = ("web-client-id.apps.googleusercontent.com", "ios-client-id.apps.googleusercontent.com")
TEST_ALLOWLIST = frozenset({"alice@example.com", "bob@example.com"})


class MutableClock:
    def __init__(self, start: float = 1_700_000_000.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class FakeGoogleTokenVerifier:
    """Deterministic Google ID token verifier for unit tests."""

    def __init__(self, token_map: dict[str, dict[str, Any]]) -> None:
        self._token_map = token_map

    def verify(
        self, token: str, allowed_client_ids: tuple[str, ...]
    ) -> VerifiedGoogleIdentity:
        claims = self._token_map.get(token)
        if claims is None:
            raise GoogleTokenVerificationError("Unknown or expired token")
        return validate_google_claims(claims, allowed_client_ids)


def _make_settings(**overrides: Any) -> Settings:
    defaults: dict[str, Any] = {
        "review_username": "peel-review",
        "review_password_hash": hash_password(TEST_REVIEW_PASSWORD, algorithm="argon2id"),
        "session_secret": TEST_SESSION_SECRET,
        "google_oauth_client_ids": TEST_GOOGLE_CLIENT_IDS,
        "beta_allowlist": TEST_ALLOWLIST,
        "session_ttl_seconds": 3600,
        "rate_limit_max_attempts": 5,
        "rate_limit_window_seconds": 60,
        "ai_unit_price_usd": 0.10,
        "gcp_monthly_baseline_usd": 6.0,
    }
    defaults.update(overrides)
    return Settings(**defaults)


def _default_google_tokens() -> dict[str, dict[str, Any]]:
    return {
        "valid-alice-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "google-sub-alice-111",
            "email": "Alice@Example.com",
            "email_verified": True,
            "name": "Alice Creator",
        },
        "valid-bob-token": {
            "iss": "accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[1],
            "sub": "google-sub-bob-222",
            "email": "bob@example.com",
            "email_verified": True,
            "name": "Bob Designer",
        },
        "unlisted-charlie-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "google-sub-charlie-333",
            "email": "charlie@example.com",
            "email_verified": True,
            "name": "Charlie Outside",
        },
        "unverified-email-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "google-sub-unverified-444",
            "email": "alice@example.com",
            "email_verified": False,
            "name": "Alice Unverified",
        },
        "wrong-aud-token": {
            "iss": "https://accounts.google.com",
            "aud": "evil-client-id.apps.googleusercontent.com",
            "sub": "google-sub-alice-111",
            "email": "alice@example.com",
            "email_verified": True,
        },
        "wrong-iss-token": {
            "iss": "https://evil.example.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "google-sub-alice-111",
            "email": "alice@example.com",
            "email_verified": True,
        },
    }


def _build_client(
    *,
    settings: Settings | None = None,
    clock: MutableClock | None = None,
    token_map: dict[str, dict[str, Any]] | None = None,
) -> tuple[TestClient, SessionManager, MutableClock]:
    resolved_clock = clock or MutableClock()
    resolved_settings = settings or _make_settings()
    session_manager = SessionManager(clock=resolved_clock)
    rate_limiter = SlidingWindowRateLimiter(
        max_attempts=resolved_settings.rate_limit_max_attempts,
        window_seconds=resolved_settings.rate_limit_window_seconds,
        clock=resolved_clock,
    )
    verifier = FakeGoogleTokenVerifier(
        _default_google_tokens() if token_map is None else token_map
    )
    app = create_app(
        settings=resolved_settings,
        google_verifier=verifier,
        session_manager=session_manager,
        rate_limiter=rate_limiter,
    )
    return TestClient(app), session_manager, resolved_clock


# ---------------------------------------------------------------------------
# 1. Reserved App Review Login Tests
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("algorithm", ["argon2id", "scrypt"])
def test_review_login_success_and_whitespace_trimming(algorithm: str) -> None:
    pw_hash = hash_password(TEST_REVIEW_PASSWORD, algorithm=algorithm)
    client, _, _ = _build_client(settings=_make_settings(review_password_hash=pw_hash))

    resp = client.post(
        "/api/v1/auth/review-login",
        json={"username": "  peel-review \t", "password": TEST_REVIEW_PASSWORD},
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["token_type"] == "bearer"
    assert body["access_token"]
    assert body["session"]["user_id"] == "demo-apple-review"
    assert body["session"]["tenant_id"] == "demo-apple-review"
    assert body["session"]["role"] == "reviewer_demo"
    assert body["session"]["is_admin"] is False
    assert body["session"]["auth_provider"] == "review_password"

    # Verify session endpoint accepts the minted Bearer token
    sess_resp = client.get(
        "/api/v1/auth/session",
        headers={"Authorization": f"Bearer {body['access_token']}"},
    )
    assert sess_resp.status_code == 200
    assert sess_resp.json()["user_id"] == "demo-apple-review"


def test_review_login_wrong_password_and_non_review_username_generic_401() -> None:
    client, _, _ = _build_client()

    wrong_pw = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": "wrong-password-123"},
    )
    wrong_user = client.post(
        "/api/v1/auth/review-login",
        json={"username": "alice@example.com", "password": TEST_REVIEW_PASSWORD},
    )
    assert wrong_pw.status_code == 401
    assert wrong_user.status_code == 401
    # Identical generic error message prevents username enumeration
    assert wrong_pw.json() == {"detail": "Invalid credentials"}
    assert wrong_user.json() == {"detail": "Invalid credentials"}


# ---------------------------------------------------------------------------
# 2. Fail-Closed Without Configuration (503)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "bad_hash",
    [
        None,
        "",
        "plaintext-password-not-a-hash",
        "scrypt$1024$8$1$short$short",
        "$argon2id$malformed",
    ],
)
def test_review_login_fails_closed_without_valid_hash(bad_hash: str | None) -> None:
    client, _, _ = _build_client(settings=_make_settings(review_password_hash=bad_hash))
    resp = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert resp.status_code == 503
    assert resp.json() == {"detail": "Auth service not configured"}


def test_review_login_fails_closed_without_session_secret() -> None:
    client, _, _ = _build_client(settings=_make_settings(session_secret=None))
    resp = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert resp.status_code == 503
    assert resp.json() == {"detail": "Auth service not configured"}


@pytest.mark.parametrize(
    "overrides",
    [
        {"google_oauth_client_ids": ()},
        {"beta_allowlist": frozenset()},
        {"session_secret": None},
        {"session_secret": "too-short"},
    ],
)
def test_google_login_fails_closed_without_config(overrides: dict[str, Any]) -> None:
    client, _, _ = _build_client(settings=_make_settings(**overrides))
    resp = client.post(
        "/api/v1/auth/google",
        json={"id_token": "valid-alice-token"},
    )
    assert resp.status_code == 503
    assert resp.json() == {"detail": "Auth service not configured"}


def test_session_validation_fails_closed_without_session_secret() -> None:
    client, _, _ = _build_client(settings=_make_settings(session_secret=None))
    resp = client.get(
        "/api/v1/auth/session",
        headers={"Authorization": "Bearer anything.here"},
    )
    assert resp.status_code == 503
    assert resp.json() == {"detail": "Auth service not configured"}


# ---------------------------------------------------------------------------
# 3. Rate Limiting (429 + Retry-After)
# ---------------------------------------------------------------------------


def test_review_login_rate_limit_429_and_window_recovery() -> None:
    clock = MutableClock()
    client, _, _ = _build_client(
        settings=_make_settings(rate_limit_max_attempts=5, rate_limit_window_seconds=60),
        clock=clock,
    )

    for _ in range(5):
        resp = client.post(
            "/api/v1/auth/review-login",
            json={"username": "peel-review", "password": "bad-password"},
        )
        assert resp.status_code == 401

    limited = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert limited.status_code == 429
    assert "Retry-After" in limited.headers
    assert int(limited.headers["Retry-After"]) >= 1

    # Advance past the 60s sliding window -> valid login succeeds
    clock.advance(61)
    recovered = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert recovered.status_code == 200


def test_google_login_rate_limit_429() -> None:
    clock = MutableClock()
    client, _, _ = _build_client(
        settings=_make_settings(rate_limit_max_attempts=5, rate_limit_window_seconds=60),
        clock=clock,
    )

    for _ in range(5):
        resp = client.post("/api/v1/auth/google", json={"id_token": "expired-token"})
        assert resp.status_code == 401

    limited = client.post("/api/v1/auth/google", json={"id_token": "valid-alice-token"})
    assert limited.status_code == 429
    assert int(limited.headers["Retry-After"]) >= 1


def test_spoofed_x_forwarded_for_cannot_bypass_rate_limit() -> None:
    """Rotating spoofed X-Forwarded-For headers from an untrusted peer MUST still hit 429."""
    clock = MutableClock()
    # Default settings: PEEL_TRUSTED_PROXY_IPS is unset/empty
    client, _, _ = _build_client(
        settings=_make_settings(rate_limit_max_attempts=5, rate_limit_window_seconds=60),
        clock=clock,
    )

    # Use distinct usernames AND distinct spoofed X-Forwarded-For headers so only
    # the real socket peer IP bucket can trigger 429.
    for idx in range(5):
        resp = client.post(
            "/api/v1/auth/review-login",
            json={"username": f"attacker-{idx}", "password": "bad-password"},
            headers={"X-Forwarded-For": f"203.0.113.{idx + 1}"},
        )
        assert resp.status_code == 401

    blocked = client.post(
        "/api/v1/auth/review-login",
        json={"username": "attacker-6", "password": "bad-password"},
        headers={"X-Forwarded-For": "203.0.113.99"},
    )
    assert blocked.status_code == 429
    assert int(blocked.headers["Retry-After"]) >= 1

    # Same protection on /api/v1/auth/google with distinct tokens & spoofed headers
    for idx in range(5):
        resp = client.post(
            "/api/v1/auth/google",
            json={"id_token": f"invalid-token-{idx}"},
            headers={"X-Forwarded-For": f"198.51.100.{idx + 1}"},
        )
        assert resp.status_code == 401

    blocked_google = client.post(
        "/api/v1/auth/google",
        json={"id_token": "valid-alice-token"},
        headers={"X-Forwarded-For": "198.51.100.99"},
    )
    assert blocked_google.status_code == 429
    assert int(blocked_google.headers["Retry-After"]) >= 1


def test_trusted_proxy_uses_rightmost_untrusted_x_forwarded_for() -> None:
    """When peer IP is in PEEL_TRUSTED_PROXY_IPS, honor rightmost non-trusted X-Forwarded-For IP."""
    clock = MutableClock()
    # Starlette TestClient uses peer host "testclient"; include an internal proxy hop "10.0.0.2"
    settings = _make_settings(
        rate_limit_max_attempts=5,
        rate_limit_window_seconds=60,
        trusted_proxy_ips=frozenset({"testclient", "10.0.0.2"}),
    )
    client, _, _ = _build_client(settings=settings, clock=clock)

    # Exhaust limit for real client IP 198.51.100.10 while attacker rotates leftmost spoofed IPs
    for idx in range(5):
        resp = client.post(
            "/api/v1/auth/review-login",
            json={"username": f"probe-{idx}", "password": "bad-password"},
            headers={"X-Forwarded-For": f"203.0.113.{idx + 1}, 198.51.100.10, 10.0.0.2"},
        )
        assert resp.status_code == 401

    # 6th attempt from same rightmost non-trusted IP (198.51.100.10) is rate-limited
    blocked = client.post(
        "/api/v1/auth/review-login",
        json={"username": "probe-6", "password": "bad-password"},
        headers={"X-Forwarded-For": "203.0.113.250, 198.51.100.10, 10.0.0.2"},
    )
    assert blocked.status_code == 429
    assert int(blocked.headers["Retry-After"]) >= 1

    # Distinct client IP (198.51.100.20) behind the same trusted proxy is NOT blocked
    other_client = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
        headers={"X-Forwarded-For": "198.51.100.20, 10.0.0.2"},
    )
    assert other_client.status_code == 200


# ---------------------------------------------------------------------------
# 4. Google ID Token Verification & Beta Allowlist
# ---------------------------------------------------------------------------


def test_google_login_allowlisted_user_and_ignores_spoofed_username_email() -> None:
    client, _, _ = _build_client()
    resp = client.post(
        "/api/v1/auth/google",
        json={
            "id_token": "valid-alice-token",
            "username": "peel-review",
            "email": "admin@peelstudio.example",
        },
    )
    assert resp.status_code == 200
    session = resp.json()["session"]
    # Identity comes strictly from the verified Google ID token claims
    assert session["user_id"] == "google:google-sub-alice-111"
    assert session["tenant_id"] == "tenant:google-sub-alice-111"
    assert session["email"] == "alice@example.com"
    assert session["role"] == "beta_creator"
    assert session["is_admin"] is False
    assert session["auth_provider"] == "google"


def test_google_login_non_allowlisted_returns_403() -> None:
    client, _, _ = _build_client()
    resp = client.post(
        "/api/v1/auth/google",
        json={"id_token": "unlisted-charlie-token"},
    )
    assert resp.status_code == 403
    assert "beta" in resp.json()["detail"].lower()


@pytest.mark.parametrize(
    "token",
    [
        "unverified-email-token",
        "wrong-aud-token",
        "wrong-iss-token",
        "nonexistent-or-expired-token",
    ],
)
def test_google_login_rejects_invalid_tokens_with_401(token: str) -> None:
    client, _, _ = _build_client()
    resp = client.post("/api/v1/auth/google", json={"id_token": token})
    assert resp.status_code == 401
    assert resp.json() == {"detail": "Invalid Google ID token"}


# ---------------------------------------------------------------------------
# 5. Demo Tenant Isolation, Cross-User Isolation, and Admin 403 Guard
# ---------------------------------------------------------------------------


def test_demo_and_user_tenant_isolation_and_admin_guard() -> None:
    client, session_manager, _ = _build_client()

    # Log in as demo reviewer, Alice, and Bob
    review_token = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    ).json()["access_token"]
    alice_token = client.post(
        "/api/v1/auth/google", json={"id_token": "valid-alice-token"}
    ).json()["access_token"]
    bob_token = client.post(
        "/api/v1/auth/google", json={"id_token": "valid-bob-token"}
    ).json()["access_token"]

    review_headers = {"Authorization": f"Bearer {review_token}"}
    alice_headers = {"Authorization": f"Bearer {alice_token}"}
    bob_headers = {"Authorization": f"Bearer {bob_token}"}

    # Alice creates a private project
    alice_proj = client.post(
        "/api/v1/projects",
        json={"title": "Alice Private Campaign", "preset": "4:5 Portrait"},
        headers=alice_headers,
    )
    assert alice_proj.status_code == 201
    alice_proj_id = alice_proj.json()["project_id"]

    # Demo reviewer sees ONLY isolated demo projects (never Alice's)
    demo_list = client.get("/api/v1/projects", headers=review_headers)
    assert demo_list.status_code == 200
    demo_projects = demo_list.json()["projects"]
    assert len(demo_projects) >= 2
    assert all(p["tenant_id"] == "demo-apple-review" for p in demo_projects)
    assert alice_proj_id not in {p["project_id"] for p in demo_projects}

    # Demo reviewer cannot fetch Alice's project
    assert (
        client.get(f"/api/v1/projects/{alice_proj_id}", headers=review_headers).status_code
        == 404
    )

    # Bob cannot list, fetch, or delete Alice's project
    bob_list = client.get("/api/v1/projects", headers=bob_headers)
    assert bob_list.status_code == 200
    assert bob_list.json()["projects"] == []
    assert (
        client.get(f"/api/v1/projects/{alice_proj_id}", headers=bob_headers).status_code
        == 404
    )
    assert (
        client.delete(
            f"/api/v1/projects/{alice_proj_id}", headers=bob_headers
        ).status_code
        == 404
    )

    # Alice can fetch and delete her own project
    assert (
        client.get(f"/api/v1/projects/{alice_proj_id}", headers=alice_headers).status_code
        == 200
    )
    assert (
        client.delete(
            f"/api/v1/projects/{alice_proj_id}", headers=alice_headers
        ).status_code
        == 204
    )

    # Admin route rejects demo reviewer and beta users with 403
    assert client.get("/api/v1/admin/status", headers=review_headers).status_code == 403
    assert client.get("/api/v1/admin/status", headers=alice_headers).status_code == 403

    # Explicitly minted admin token succeeds
    admin_token, _ = session_manager.mint_token(
        secret=TEST_SESSION_SECRET,
        user_id="admin:ops",
        tenant_id="tenant:ops",
        role="admin",
        is_admin=True,
        auth_provider="internal",
        display_name="Ops Admin",
    )
    admin_resp = client.get(
        "/api/v1/admin/status", headers={"Authorization": f"Bearer {admin_token}"}
    )
    assert admin_resp.status_code == 200
    assert admin_resp.json()["status"] == "ok"


# ---------------------------------------------------------------------------
# 6. Session Tampering, Expiry, and Logout Revocation
# ---------------------------------------------------------------------------


def test_session_tampering_expiry_and_logout() -> None:
    clock = MutableClock()
    client, _, _ = _build_client(
        settings=_make_settings(session_ttl_seconds=120),
        clock=clock,
    )

    token = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    ).json()["access_token"]

    # Tampered signature fails with 401
    payload_part, sig_part = token.split(".")
    tampered_sig = ("A" if sig_part[0] != "A" else "B") + sig_part[1:]
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {payload_part}.{tampered_sig}"},
        ).status_code
        == 401
    )

    # Logout immediately revokes token
    logout_resp = client.post(
        "/api/v1/auth/logout",
        headers={"Authorization": f"Bearer {token}"},
    )
    assert logout_resp.status_code == 200
    assert logout_resp.json() == {"status": "logged_out"}
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {token}"},
        ).status_code
        == 401
    )

    # Mint a fresh token and advance past TTL -> expires with 401
    fresh_token = client.post(
        "/api/v1/auth/google", json={"id_token": "valid-alice-token"}
    ).json()["access_token"]
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {fresh_token}"},
        ).status_code
        == 200
    )
    clock.advance(121)
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {fresh_token}"},
        ).status_code
        == 401
    )


# ---------------------------------------------------------------------------
# 7. Zero Credential Logging Verification
# ---------------------------------------------------------------------------


def test_zero_credential_logging(caplog: pytest.LogCaptureFixture) -> None:
    pw_hash = hash_password(TEST_REVIEW_PASSWORD, algorithm="argon2id")
    client, _, _ = _build_client(settings=_make_settings(review_password_hash=pw_hash))

    with caplog.at_level(logging.DEBUG):
        # Failed & successful review login
        client.post(
            "/api/v1/auth/review-login",
            json={"username": "peel-review", "password": "wrong-secret-password-xyz"},
        )
        ok_review = client.post(
            "/api/v1/auth/review-login",
            json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
        )
        review_token = ok_review.json()["access_token"]

        # Google login (valid & invalid)
        ok_google = client.post(
            "/api/v1/auth/google",
            json={"id_token": "valid-alice-token"},
        )
        google_session_token = ok_google.json()["access_token"]
        client.post(
            "/api/v1/auth/google",
            json={"id_token": "super-secret-invalid-google-id-token-9999"},
        )

        # Session check + logout
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {review_token}"},
        )
        client.post(
            "/api/v1/auth/logout",
            headers={"Authorization": f"Bearer {google_session_token}"},
        )

    combined_logs = "\n".join(record.getMessage() for record in caplog.records)
    forbidden_values = [
        TEST_REVIEW_PASSWORD,
        "wrong-secret-password-xyz",
        pw_hash,
        review_token,
        google_session_token,
        "valid-alice-token",
        "super-secret-invalid-google-id-token-9999",
        TEST_SESSION_SECRET,
        f"Bearer {review_token}",
    ]
    for secret_value in forbidden_values:
        assert secret_value not in combined_logs


def test_credential_redacting_filter_scrubs_accidental_leaks() -> None:
    redactor = CredentialRedactingFilter()
    record = logging.LogRecord(
        name="peel_studio.test",
        level=logging.INFO,
        pathname=__file__,
        lineno=1,
        msg="Authorization: Bearer secret.jwt.token password=mySecret123",
        args=(),
        exc_info=None,
    )
    assert redactor.filter(record) is True
    msg = record.getMessage()
    assert "secret.jwt.token" not in msg
    assert "mySecret123" not in msg
    assert "[REDACTED]" in msg


# ---------------------------------------------------------------------------
# 8. Offline Password Hash Helper CLI
# ---------------------------------------------------------------------------


def test_hash_review_password_cli_stdin() -> None:
    script_path = Path(__file__).resolve().parent.parent / "scripts" / "hash_review_password.py"
    proc = subprocess.run(
        [sys.executable, str(script_path), "--stdin", "--algorithm", "scrypt"],
        input=f"{TEST_REVIEW_PASSWORD}\n",
        text=True,
        capture_output=True,
        check=True,
    )
    generated_hash = proc.stdout.strip()
    assert generated_hash.startswith("scrypt$")
    assert TEST_REVIEW_PASSWORD not in generated_hash
    assert verify_password(TEST_REVIEW_PASSWORD, generated_hash) is True
    assert verify_password("wrong-password", generated_hash) is False
