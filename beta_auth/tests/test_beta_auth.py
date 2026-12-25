"""Comprehensive offline synthetic pytest suite for standalone beta_auth service.

Zero real network calls: generates an ephemeral RSA-2048 keypair in memory and
injects a synthetic JWKS fetcher into AppleTokenVerifier.
"""

from __future__ import annotations

import base64
import hashlib
import json
import logging
import time
from typing import Any

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from fastapi.testclient import TestClient

from app.apple_auth import AppleTokenVerifier
from app.config import APPLE_ISSUER, Settings
from app.main import CredentialRedactingFilter, create_app
from app.security import (
    AppleChallengeStore,
    SessionManager,
    SlidingWindowRateLimiter,
    hash_password,
)

TEST_SECRET = "s" * 48
TEST_BUNDLE_ID = "com.peelstudio.app"
TEST_REVIEW_PASSWORD = "Correct-Horse-Battery-Staple-2026!"
TEST_REVIEW_ARGON2_HASH = hash_password(TEST_REVIEW_PASSWORD, algorithm="argon2id")
TEST_REVIEW_SCRYPT_HASH = hash_password(TEST_REVIEW_PASSWORD, algorithm="scrypt")


class FakeClock:
    def __init__(self, initial: float) -> None:
        self.now = initial

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


def _b64url_uint(value: int) -> str:
    raw = value.to_bytes((value.bit_length() + 7) // 8, "big")
    return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")


def _generate_rsa_keypair(kid: str = "apple-test-kid-1") -> tuple[Any, dict[str, Any]]:
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    public_numbers = private_key.public_key().public_numbers()
    jwk_dict = {
        "kty": "RSA",
        "kid": kid,
        "use": "sig",
        "alg": "RS256",
        "n": _b64url_uint(public_numbers.n),
        "e": _b64url_uint(public_numbers.e),
    }
    return private_key, jwk_dict


@pytest.fixture(scope="module")
def rsa_keypair() -> tuple[Any, dict[str, Any]]:
    return _generate_rsa_keypair("apple-test-kid-1")


def _mint_apple_jwt(
    private_key: Any,
    *,
    kid: str = "apple-test-kid-1",
    sub: str | None = "001234.abcdef1234567890.0999",
    nonce_sha256: str | None = None,
    iss: str = APPLE_ISSUER,
    aud: str = TEST_BUNDLE_ID,
    iat: int | None = None,
    exp: int | None = None,
    email: str | None = None,
    include_sub: bool = True,
) -> str:
    now = int(time.time())
    payload: dict[str, Any] = {
        "iss": iss,
        "aud": aud,
        "iat": now if iat is None else iat,
        "exp": (now + 600) if exp is None else exp,
    }
    if include_sub and sub is not None:
        payload["sub"] = sub
    if nonce_sha256 is not None:
        payload["nonce"] = nonce_sha256
    if email is not None:
        payload["email"] = email
    return jwt.encode(payload, private_key, algorithm="RS256", headers={"kid": kid})


def _build_client(
    rsa_keypair: tuple[Any, dict[str, Any]],
    *,
    settings: Settings | None = None,
    clock: FakeClock | None = None,
    jwks_fetcher: Any = None,
    rate_limiter: SlidingWindowRateLimiter | None = None,
) -> TestClient:
    _, jwk_dict = rsa_keypair
    resolved_settings = settings or Settings(
        session_secret=TEST_SECRET,
        review_password_hash=TEST_REVIEW_ARGON2_HASH,
        apple_bundle_id=TEST_BUNDLE_ID,
    )
    resolved_clock = clock or FakeClock(time.time())
    fetcher = jwks_fetcher or (lambda: {"keys": [jwk_dict]})
    verifier = AppleTokenVerifier(
        bundle_id=resolved_settings.apple_bundle_id,
        jwks_ttl_seconds=resolved_settings.apple_jwks_ttl_seconds,
        refresh_cooldown_seconds=resolved_settings.apple_jwks_refresh_cooldown_seconds,
        iat_max_skew_seconds=resolved_settings.apple_iat_max_skew_seconds,
        jwks_fetcher=fetcher,
        clock=resolved_clock,
    )
    session_mgr = SessionManager(
        clock=resolved_clock,
        max_revocations=resolved_settings.revocation_max_entries,
    )
    challenge_store = AppleChallengeStore(
        ttl_seconds=resolved_settings.challenge_ttl_seconds,
        max_entries=resolved_settings.challenge_max_entries,
        clock=resolved_clock,
    )
    limiter = rate_limiter or SlidingWindowRateLimiter(
        per_ip_max_attempts=resolved_settings.rate_limit_per_ip_max,
        global_max_attempts=resolved_settings.rate_limit_global_max,
        window_seconds=resolved_settings.rate_limit_window_seconds,
    )
    app = create_app(
        settings=resolved_settings,
        apple_verifier=verifier,
        session_manager=session_mgr,
        challenge_store=challenge_store,
        rate_limiter=limiter,
    )
    return TestClient(app)


def test_healthz_and_docs_disabled_and_security_headers(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    client = _build_client(rsa_keypair)

    resp = client.get("/healthz")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ok"}
    assert resp.headers["cache-control"] == "no-store"
    assert resp.headers["pragma"] == "no-cache"
    assert resp.headers["x-content-type-options"] == "nosniff"

    for disabled_path in ("/docs", "/redoc", "/openapi.json"):
        r = client.get(disabled_path)
        assert r.status_code == 404


def test_apple_sign_in_valid_with_and_without_email(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    private_key, _ = rsa_keypair
    client = _build_client(rsa_keypair)

    # 1. With email claim and custom display_name
    ch1 = client.post("/api/v1/auth/apple/challenge")
    assert ch1.status_code == 200
    ch1_body = ch1.json()
    assert ch1_body["nonce_sha256"] == hashlib.sha256(
        ch1_body["nonce"].encode("utf-8")
    ).hexdigest()

    sub = "000987.appleuser123456.0001"
    expected_user_id = f"apple-{hashlib.sha256(sub.encode('utf-8')).hexdigest()[:24]}"
    id_token_1 = _mint_apple_jwt(
        private_key,
        sub=sub,
        nonce_sha256=ch1_body["nonce_sha256"],
        email="creator@privaterelay.appleid.com",
    )
    res1 = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch1_body["challenge_id"],
            "identity_token": id_token_1,
            "nonce": ch1_body["nonce"],
            "display_name": "  Ada Lovelace  ",
        },
    )
    assert res1.status_code == 200
    body1 = res1.json()
    assert body1["token_type"] == "bearer"
    assert body1["access_token"]
    assert body1["session"] == {
        "user_id": expected_user_id,
        "tenant_id": expected_user_id,
        "role": "editor",
        "is_admin": False,
        "auth_provider": "apple",
        "display_name": "Ada Lovelace",
        "email": None,
        "expires_at": body1["expires_at"],
    }

    # 2. Without email claim and without display_name (defaults cleanly)
    ch2 = client.post("/api/v1/auth/apple/challenge").json()
    id_token_2 = _mint_apple_jwt(
        private_key,
        sub="000987.noemailuser.0002",
        nonce_sha256=ch2["nonce_sha256"],
        email=None,
    )
    res2 = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch2["challenge_id"],
            "identity_token": id_token_2,
            "nonce": ch2["nonce"],
        },
    )
    assert res2.status_code == 200
    body2 = res2.json()
    assert body2["session"]["display_name"] == "Apple Studio Account"
    assert body2["session"]["email"] is None
    assert body2["session"]["role"] == "editor"
    assert body2["session"]["is_admin"] is False
    assert body2["session"]["auth_provider"] == "apple"


def test_apple_nonce_replay_and_wrong_nonce_rejected(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    private_key, _ = rsa_keypair
    client = _build_client(rsa_keypair)

    ch = client.post("/api/v1/auth/apple/challenge").json()
    id_token = _mint_apple_jwt(private_key, nonce_sha256=ch["nonce_sha256"])

    ok = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch["challenge_id"],
            "identity_token": id_token,
            "nonce": ch["nonce"],
        },
    )
    assert ok.status_code == 200

    # Replay must fail with 401
    replay = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch["challenge_id"],
            "identity_token": id_token,
            "nonce": ch["nonce"],
        },
    )
    assert replay.status_code == 401

    # Wrong nonce rejected AND consumes challenge atomically
    ch2 = client.post("/api/v1/auth/apple/challenge").json()
    id_token_2 = _mint_apple_jwt(private_key, nonce_sha256=ch2["nonce_sha256"])
    wrong_nonce = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch2["challenge_id"],
            "identity_token": id_token_2,
            "nonce": "totally-wrong-nonce",
        },
    )
    assert wrong_nonce.status_code == 401

    # Even retrying with the original nonce fails because challenge was consumed
    after_wrong = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch2["challenge_id"],
            "identity_token": id_token_2,
            "nonce": ch2["nonce"],
        },
    )
    assert after_wrong.status_code == 401

    # Token nonce mismatch (token carries hash of different nonce)
    ch3 = client.post("/api/v1/auth/apple/challenge").json()
    mismatched_token = _mint_apple_jwt(
        private_key,
        nonce_sha256=hashlib.sha256(b"other-nonce").hexdigest(),
    )
    mismatch = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch3["challenge_id"],
            "identity_token": mismatched_token,
            "nonce": ch3["nonce"],
        },
    )
    assert mismatch.status_code == 401


def test_apple_expired_challenge_rejected(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    private_key, _ = rsa_keypair
    clock = FakeClock(time.time())
    client = _build_client(rsa_keypair, clock=clock)

    ch = client.post("/api/v1/auth/apple/challenge").json()
    clock.advance(301)

    id_token = _mint_apple_jwt(private_key, nonce_sha256=ch["nonce_sha256"])
    res = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch["challenge_id"],
            "identity_token": id_token,
            "nonce": ch["nonce"],
        },
    )
    assert res.status_code == 401


def test_apple_token_claim_and_algorithm_rejections(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    private_key, _ = rsa_keypair
    now = int(time.time())
    clock = FakeClock(float(now))
    client = _build_client(rsa_keypair, clock=clock)

    def attempt(token: str) -> int:
        ch = client.post("/api/v1/auth/apple/challenge").json()
        resp = client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch["challenge_id"],
                "identity_token": token,
                "nonce": ch["nonce"],
            },
        )
        return resp.status_code

    # Wrong aud
    ch = client.post("/api/v1/auth/apple/challenge").json()
    bad_aud = _mint_apple_jwt(
        private_key, nonce_sha256=ch["nonce_sha256"], aud="com.evil.other"
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch["challenge_id"],
                "identity_token": bad_aud,
                "nonce": ch["nonce"],
            },
        ).status_code
        == 401
    )

    # Wrong iss
    ch = client.post("/api/v1/auth/apple/challenge").json()
    bad_iss = _mint_apple_jwt(
        private_key, nonce_sha256=ch["nonce_sha256"], iss="https://evil.example.com"
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch["challenge_id"],
                "identity_token": bad_iss,
                "nonce": ch["nonce"],
            },
        ).status_code
        == 401
    )

    # Expired token
    ch = client.post("/api/v1/auth/apple/challenge").json()
    expired_tok = _mint_apple_jwt(
        private_key, nonce_sha256=ch["nonce_sha256"], iat=now - 600, exp=now - 10
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch["challenge_id"],
                "identity_token": expired_tok,
                "nonce": ch["nonce"],
            },
        ).status_code
        == 401
    )

    # Future iat beyond clock skew
    ch = client.post("/api/v1/auth/apple/challenge").json()
    future_iat = _mint_apple_jwt(
        private_key, nonce_sha256=ch["nonce_sha256"], iat=now + 600, exp=now + 1200
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch["challenge_id"],
                "identity_token": future_iat,
                "nonce": ch["nonce"],
            },
        ).status_code
        == 401
    )

    # Missing sub
    ch = client.post("/api/v1/auth/apple/challenge").json()
    no_sub = _mint_apple_jwt(
        private_key, nonce_sha256=ch["nonce_sha256"], include_sub=False
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch["challenge_id"],
                "identity_token": no_sub,
                "nonce": ch["nonce"],
            },
        ).status_code
        == 401
    )

    # alg: none token
    header_none = base64.urlsafe_b64encode(
        json.dumps({"alg": "none", "typ": "JWT", "kid": "apple-test-kid-1"}).encode()
    ).rstrip(b"=").decode()
    payload_none = base64.urlsafe_b64encode(
        json.dumps(
            {
                "iss": APPLE_ISSUER,
                "aud": TEST_BUNDLE_ID,
                "sub": "001.none",
                "iat": now,
                "exp": now + 600,
                "nonce": "abc",
            }
        ).encode()
    ).rstrip(b"=").decode()
    assert attempt(f"{header_none}.{payload_none}.") == 401

    # alg: HS256 token
    hs256_tok = jwt.encode(
        {
            "iss": APPLE_ISSUER,
            "aud": TEST_BUNDLE_ID,
            "sub": "001.hs256",
            "iat": now,
            "exp": now + 600,
            "nonce": "abc",
        },
        "shared-secret",
        algorithm="HS256",
        headers={"kid": "apple-test-kid-1"},
    )
    assert attempt(hs256_tok) == 401


def test_jwks_cooldown_gated_refresh_on_unknown_kid(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    _, jwk1 = rsa_keypair
    priv2, jwk2 = _generate_rsa_keypair("apple-rotated-kid-2")
    fetch_count = 0
    current_keys = [jwk1]

    def fetcher() -> dict[str, Any]:
        nonlocal fetch_count
        fetch_count += 1
        return {"keys": list(current_keys)}

    clock = FakeClock(time.time())
    client = _build_client(rsa_keypair, clock=clock, jwks_fetcher=fetcher)

    # Initial unknown kid triggers 1 fetch (initial cache load)
    ch1 = client.post("/api/v1/auth/apple/challenge").json()
    tok_unknown = _mint_apple_jwt(
        priv2, kid="apple-rotated-kid-2", nonce_sha256=ch1["nonce_sha256"]
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch1["challenge_id"],
                "identity_token": tok_unknown,
                "nonce": ch1["nonce"],
            },
        ).status_code
        == 401
    )
    assert fetch_count == 1

    # Immediate retry within cooldown does NOT trigger another fetch
    ch2 = client.post("/api/v1/auth/apple/challenge").json()
    tok_unknown2 = _mint_apple_jwt(
        priv2, kid="apple-rotated-kid-2", nonce_sha256=ch2["nonce_sha256"]
    )
    assert (
        client.post(
            "/api/v1/auth/apple",
            json={
                "challenge_id": ch2["challenge_id"],
                "identity_token": tok_unknown2,
                "nonce": ch2["nonce"],
            },
        ).status_code
        == 401
    )
    assert fetch_count == 1

    # After cooldown expires and Apple publishes rotated key, single refresh succeeds
    current_keys.append(jwk2)
    clock.advance(31)
    ch3 = client.post("/api/v1/auth/apple/challenge").json()
    tok_rotated = _mint_apple_jwt(
        priv2, kid="apple-rotated-kid-2", nonce_sha256=ch3["nonce_sha256"]
    )
    res = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch3["challenge_id"],
            "identity_token": tok_rotated,
            "nonce": ch3["nonce"],
        },
    )
    assert res.status_code == 200
    assert fetch_count == 2


def test_review_login_argon2id_and_scrypt_and_rejections(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    client = _build_client(rsa_keypair)

    ok = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert ok.status_code == 200
    body = ok.json()
    assert body["token_type"] == "bearer"
    assert body["session"] == {
        "user_id": "demo-apple-review",
        "tenant_id": "demo-apple-review",
        "role": "reviewer_demo",
        "is_admin": False,
        "auth_provider": "review_password",
        "display_name": "App Review Demo",
        "email": None,
        "expires_at": body["expires_at"],
    }

    # Wrong password
    bad_pw = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": "wrong-password"},
    )
    assert bad_pw.status_code == 401

    # Non-reserved username
    bad_user = client.post(
        "/api/v1/auth/review-login",
        json={"username": "admin@example.com", "password": TEST_REVIEW_PASSWORD},
    )
    assert bad_user.status_code == 401

    # Scrypt hash format also supported
    scrypt_settings = Settings(
        session_secret=TEST_SECRET,
        review_password_hash=TEST_REVIEW_SCRYPT_HASH,
    )
    scrypt_client = _build_client(rsa_keypair, settings=scrypt_settings)
    ok_scrypt = scrypt_client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert ok_scrypt.status_code == 200


def test_session_validation_and_logout_revocation(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    client = _build_client(rsa_keypair)

    login = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert login.status_code == 200
    token = login.json()["access_token"]
    headers = {"Authorization": f"Bearer {token}"}

    # Valid session
    sess = client.get("/api/v1/auth/session", headers=headers)
    assert sess.status_code == 200
    assert sess.json()["user_id"] == "demo-apple-review"

    # Missing header -> 401
    assert client.get("/api/v1/auth/session").status_code == 401

    # Logout revokes token
    out = client.post("/api/v1/auth/logout", headers=headers)
    assert out.status_code == 200
    assert out.json() == {"status": "logged_out"}

    # Revoked token fails session check
    assert client.get("/api/v1/auth/session", headers=headers).status_code == 401

    # Idempotent second logout still returns 200
    out2 = client.post("/api/v1/auth/logout", headers=headers)
    assert out2.status_code == 200
    assert out2.json() == {"status": "logged_out"}


def test_distinct_apple_and_review_session_ttls(
    rsa_keypair: tuple[Any, dict[str, Any]],
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    private_key, _ = rsa_keypair
    base_now = int(time.time())
    clock = FakeClock(float(base_now))
    client = _build_client(rsa_keypair, clock=clock)

    # Default Apple session receives 30-day TTL (2592000s)
    ch = client.post("/api/v1/auth/apple/challenge").json()
    id_token = _mint_apple_jwt(
        private_key,
        nonce_sha256=ch["nonce_sha256"],
        iat=base_now,
        exp=base_now + 600,
    )
    apple_res = client.post(
        "/api/v1/auth/apple",
        json={
            "challenge_id": ch["challenge_id"],
            "identity_token": id_token,
            "nonce": ch["nonce"],
        },
    )
    assert apple_res.status_code == 200
    apple_token = apple_res.json()["access_token"]

    # Default review session receives 4-hour TTL (14400s)
    review_res = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert review_res.status_code == 200
    review_token = review_res.json()["access_token"]

    # Advance 4 hours + 1 second: review token is expired, Apple token is still valid
    clock.advance(14401)
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {review_token}"},
        ).status_code
        == 401
    )
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {apple_token}"},
        ).status_code
        == 200
    )

    # Advance past 30 days total: Apple token is now expired
    clock.advance(2592000 - 14401 + 1)
    assert (
        client.get(
            "/api/v1/auth/session",
            headers={"Authorization": f"Bearer {apple_token}"},
        ).status_code
        == 401
    )

    # Verify env-based overrides parse both TTLs independently
    monkeypatch.setenv("PEEL_APPLE_SESSION_TTL_SECONDS", "604800")
    monkeypatch.setenv("PEEL_REVIEW_SESSION_TTL_SECONDS", "3600")
    env_settings = Settings.from_env()
    assert env_settings.apple_session_ttl_seconds == 604800
    assert env_settings.review_session_ttl_seconds == 3600


def test_per_ip_and_global_rate_limiting(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    # Per-IP limit = 2, global limit = 3, trusting TestClient peer "testclient"
    settings = Settings(
        session_secret=TEST_SECRET,
        review_password_hash=TEST_REVIEW_ARGON2_HASH,
        rate_limit_per_ip_max=2,
        rate_limit_global_max=3,
        rate_limit_window_seconds=60,
        trusted_proxy_ips=frozenset({"testclient"}),
    )
    client = _build_client(rsa_keypair, settings=settings)

    # IP 1: 2 requests allowed, 3rd rejected by per-IP limit
    r1 = client.post(
        "/api/v1/auth/apple/challenge", headers={"X-Forwarded-For": "198.51.100.1"}
    )
    r2 = client.post(
        "/api/v1/auth/apple/challenge", headers={"X-Forwarded-For": "198.51.100.1"}
    )
    r3 = client.post(
        "/api/v1/auth/apple/challenge", headers={"X-Forwarded-For": "198.51.100.1"}
    )
    assert r1.status_code == 200
    assert r2.status_code == 200
    assert r3.status_code == 429
    assert int(r3.headers["retry-after"]) >= 1

    # IP 2: 1st request reaches global limit (3), 2nd rejected by global limit
    r4 = client.post(
        "/api/v1/auth/apple/challenge", headers={"X-Forwarded-For": "198.51.100.2"}
    )
    r5 = client.post(
        "/api/v1/auth/apple/challenge", headers={"X-Forwarded-For": "198.51.100.2"}
    )
    assert r4.status_code == 200
    assert r5.status_code == 429
    assert int(r5.headers["retry-after"]) >= 1


def test_body_size_limit_returns_413(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    client = _build_client(rsa_keypair)
    oversized = json.dumps({"username": "peel-review", "password": "x" * 20000})
    resp = client.post(
        "/api/v1/auth/review-login",
        content=oversized.encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    assert resp.status_code == 413
    assert resp.headers["cache-control"] == "no-store"


def test_fail_closed_503_when_secrets_missing_or_short(
    rsa_keypair: tuple[Any, dict[str, Any]],
) -> None:
    # Missing / short PEEL_SESSION_SECRET
    short_secret_client = _build_client(
        rsa_keypair,
        settings=Settings(
            session_secret="too-short",
            review_password_hash=TEST_REVIEW_ARGON2_HASH,
        ),
    )
    assert short_secret_client.post("/api/v1/auth/apple/challenge").status_code == 503
    assert (
        short_secret_client.post(
            "/api/v1/auth/apple",
            json={"challenge_id": "a", "identity_token": "b", "nonce": "c"},
        ).status_code
        == 503
    )
    assert (
        short_secret_client.post(
            "/api/v1/auth/review-login",
            json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
        ).status_code
        == 503
    )
    assert (
        short_secret_client.get(
            "/api/v1/auth/session", headers={"Authorization": "Bearer abc"}
        ).status_code
        == 503
    )

    # Valid session secret, but missing PEEL_REVIEW_PASSWORD_HASH
    no_review_hash_client = _build_client(
        rsa_keypair,
        settings=Settings(
            session_secret=TEST_SECRET,
            review_password_hash="",
        ),
    )
    assert (
        no_review_hash_client.post(
            "/api/v1/auth/review-login",
            json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
        ).status_code
        == 503
    )
    # Apple challenge still works when only review hash is missing
    assert no_review_hash_client.post("/api/v1/auth/apple/challenge").status_code == 200


def test_log_redaction_filter_scrubs_secrets() -> None:
    filt = CredentialRedactingFilter()
    record = logging.LogRecord(
        name="peel_beta_auth",
        level=logging.INFO,
        pathname=__file__,
        lineno=1,
        msg="Authorization: Bearer secretToken123 password=myPass nonce=rawNonce $argon2id$v=19$m=65536,t=3,p=2$salt$hash",
        args=(),
        exc_info=None,
    )
    assert filt.filter(record) is True
    rendered = record.getMessage()
    assert "secretToken123" not in rendered
    assert "myPass" not in rendered
    assert "rawNonce" not in rendered
    assert "$argon2id$" not in rendered
    assert "[REDACTED]" in rendered
