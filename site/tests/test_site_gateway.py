"""Comprehensive offline test suite for the Peel Studio web gateway."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import sqlite3
import stat
import time
from pathlib import Path
from typing import Any

import jwt
import pytest
from cryptography.hazmat.primitives.asymmetric import rsa
from fastapi.testclient import TestClient
from jwt.algorithms import RSAAlgorithm

from app.config import ConfigError, SiteConfig
from app.main import (
    NONCE_COOKIE_NAME,
    SESSION_COOKIE_NAME,
    create_app,
    create_unconfigured_app,
)

PUBLIC_ORIGIN = "https://peel.pvitt.com"
GOOGLE_CLIENT_ID = "test-google-client-id.apps.googleusercontent.com"
ALLOWED_EMAIL = "founder@peelstudio.example"
CONTACT_EMAIL_XSS = 'support+<tag>&"quote"@peelstudio.example'


class MutableClock:
    def __init__(self, initial: float | None = None) -> None:
        self.now = time.time() if initial is None else initial

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


@pytest.fixture()
def rsa_keypair() -> tuple[rsa.RSAPrivateKey, dict[str, Any], str]:
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    public_key = private_key.public_key()
    jwk = json.loads(RSAAlgorithm.to_jwk(public_key))
    kid = "test-rsa-kid-1"
    jwk.update({"kid": kid, "use": "sig", "alg": "RS256"})
    return private_key, {"keys": [jwk]}, kid


def _make_id_token(
    private_key: rsa.RSAPrivateKey,
    kid: str,
    *,
    nonce: str,
    now: float,
    email: str = ALLOWED_EMAIL,
    email_verified: Any = True,
    aud: str = GOOGLE_CLIENT_ID,
    iss: str = "https://accounts.google.com",
    exp_offset: int = 300,
    iat_offset: int = 0,
    sub: str = "google-sub-123456",
) -> str:
    payload = {
        "sub": sub,
        "iss": iss,
        "aud": aud,
        "iat": int(now) + iat_offset,
        "exp": int(now) + exp_offset,
        "nonce": nonce,
        "email": email,
        "email_verified": email_verified,
    }
    return jwt.encode(payload, private_key, algorithm="RS256", headers={"kid": kid})


def _make_alg_none_token(payload: dict[str, Any]) -> str:
    def _b64(obj: dict[str, Any]) -> str:
        raw = json.dumps(obj, separators=(",", ":")).encode("utf-8")
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")

    return f"{_b64({'alg': 'none', 'typ': 'JWT', 'kid': 'test-rsa-kid-1'})}.{_b64(payload)}."


@pytest.fixture()
def site_dirs(tmp_path: Path) -> dict[str, Path]:
    public_dir = tmp_path / "public"
    studio_dir = tmp_path / "studio"
    data_dir = tmp_path / "data"
    outside_dir = tmp_path / "outside"

    (public_dir / "css").mkdir(parents=True)
    studio_dir.mkdir(parents=True)
    data_dir.mkdir(parents=True)
    outside_dir.mkdir(parents=True)

    (public_dir / "landing.html").write_text(
        "<!doctype html><html><body><h1>Peel Studio Landing</h1></body></html>",
        encoding="utf-8",
    )
    (public_dir / "privacy.html").write_text(
        "<!doctype html><html><body>Privacy contact: {{CONTACT_EMAIL}}</body></html>",
        encoding="utf-8",
    )
    (public_dir / "terms.html").write_text(
        "<!doctype html><html><body>Terms contact: {{CONTACT_EMAIL}}</body></html>",
        encoding="utf-8",
    )
    (public_dir / "css" / "app.css").write_text("body { color: #111; }", encoding="utf-8")
    (public_dir / ".env").write_text("SECRET=nope", encoding="utf-8")

    (studio_dir / "index.html").write_text(
        "<!doctype html><html><body><h1>Peel Studio App</h1></body></html>",
        encoding="utf-8",
    )
    (studio_dir / "main.dart.js").write_text("console.log('studio');", encoding="utf-8")
    (studio_dir / ".gitkeep").write_text("", encoding="utf-8")

    secret_outside = outside_dir / "secret.txt"
    secret_outside.write_text("TOP_SECRET_OUTSIDE", encoding="utf-8")
    os.symlink(secret_outside, public_dir / "escape_link.txt")
    os.symlink(secret_outside, studio_dir / "escape_link.js")

    return {
        "public": public_dir,
        "studio": studio_dir,
        "data": data_dir,
        "outside": outside_dir,
    }


@pytest.fixture()
def gateway_env(
    site_dirs: dict[str, Path], rsa_keypair: tuple[rsa.RSAPrivateKey, dict[str, Any], str]
) -> dict[str, Any]:
    private_key, jwks, kid = rsa_keypair
    clock = MutableClock()
    fetch_calls: list[str] = []

    def jwks_fetcher(url: str) -> dict[str, Any]:
        fetch_calls.append(url)
        return jwks

    config = SiteConfig(
        public_origin=PUBLIC_ORIGIN,
        google_client_id=GOOGLE_CLIENT_ID,
        google_allowed_emails=frozenset({ALLOWED_EMAIL}),
        contact_email=CONTACT_EMAIL_XSS,
        data_dir=site_dirs["data"],
        public_dir=site_dirs["public"],
        studio_dir=site_dirs["studio"],
        session_ttl_seconds=2592000,
        nonce_ttl_seconds=300,
        nonce_max_entries=2048,
        max_body_bytes=16384,
        auth_rate_limit_max_requests=50,
        auth_rate_limit_window_seconds=60,
    )
    app = create_app(config, jwks_fetcher=jwks_fetcher, clock=clock)
    client = TestClient(app, base_url=PUBLIC_ORIGIN)
    return {
        "app": app,
        "client": client,
        "config": config,
        "clock": clock,
        "private_key": private_key,
        "kid": kid,
        "jwks": jwks,
        "fetch_calls": fetch_calls,
        "dirs": site_dirs,
    }


def _assert_base_security_headers(response: Any) -> None:
    assert response.headers["x-content-type-options"] == "nosniff"
    assert response.headers["x-frame-options"] == "DENY"
    assert response.headers["referrer-policy"] == "strict-origin-when-cross-origin"
    assert (
        response.headers["strict-transport-security"]
        == "max-age=31536000; includeSubDomains"
    )
    assert (
        response.headers["permissions-policy"]
        == "camera=(), microphone=(), geolocation=()"
    )
    assert "content-security-policy" in response.headers


def _login_happy_path(env: dict[str, Any]) -> tuple[Any, str, str]:
    client: TestClient = env["client"]
    cfg_resp = client.get("/web/auth/config")
    assert cfg_resp.status_code == 200
    nonce = cfg_resp.json()["nonce"]
    token = _make_id_token(
        env["private_key"],
        env["kid"],
        nonce=nonce,
        now=env["clock"](),
    )
    login_resp = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": token},
    )
    return login_resp, nonce, token


def test_healthz_and_disabled_routes(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    resp = client.get("/web/healthz")
    assert resp.status_code == 200
    assert resp.json() == {"status": "ok"}
    _assert_base_security_headers(resp)

    for forbidden_path in (
        "/healthz",
        "/api",
        "/api/v1/foo",
        "/docs",
        "/redoc",
        "/openapi.json",
    ):
        r = client.get(forbidden_path)
        assert r.status_code == 404, f"Expected 404 for {forbidden_path}, got {r.status_code}"
        _assert_base_security_headers(r)


def test_public_pages_and_html_escaped_contact_email(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    # Signed-out GET / -> 302 /landing
    root_resp = client.get("/", follow_redirects=False)
    assert root_resp.status_code == 302
    assert root_resp.headers["location"] == "/landing"
    assert root_resp.headers["cache-control"] == "no-store"
    assert root_resp.headers["pragma"] == "no-cache"
    _assert_base_security_headers(root_resp)

    # Signed-out GET /landing -> 200 with Google GSI allowed in CSP
    landing_resp = client.get("/landing")
    assert landing_resp.status_code == 200
    assert "Peel Studio Landing" in landing_resp.text
    assert landing_resp.headers["cache-control"] == "no-store"
    assert "https://accounts.google.com/gsi/" in landing_resp.headers["content-security-policy"]
    _assert_base_security_headers(landing_resp)

    # /privacy and /terms always public with HTML-escaped CONTACT_EMAIL
    expected_escaped = "support+&lt;tag&gt;&amp;&quot;quote&quot;@peelstudio.example"
    for path in ("/privacy", "/terms"):
        resp = client.get(path)
        assert resp.status_code == 200
        assert resp.headers["content-type"].startswith("text/html; charset=utf-8")
        assert expected_escaped in resp.text
        assert "<tag>" not in resp.text
        assert "{{CONTACT_EMAIL}}" not in resp.text
        assert "script-src 'none'" in resp.headers["content-security-policy"]
        _assert_base_security_headers(resp)

    # Public static asset under /site/
    css_resp = client.get("/site/css/app.css")
    assert css_resp.status_code == 200
    assert "color: #111" in css_resp.text

    # Excluded HTML pages, dotfiles, and directories under /site/ -> 404
    for blocked in (
        "/site/privacy.html",
        "/site/terms.html",
        "/site/landing.html",
        "/site/.env",
        "/site/css",
    ):
        assert client.get(blocked).status_code == 404


def test_signed_out_studio_assets_and_no_spa_catchall(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    # Existing studio asset when signed out -> 401
    asset_resp = client.get("/main.dart.js")
    assert asset_resp.status_code == 401
    assert asset_resp.headers["cache-control"] == "no-store"

    # Non-existent path -> 404 (no catch-all index.html)
    missing_resp = client.get("/does-not-exist")
    assert missing_resp.status_code == 404
    assert "Peel Studio App" not in missing_resp.text

    # Hidden file in studio -> 404
    assert client.get("/.gitkeep").status_code == 404


def test_full_google_login_lifecycle_and_sqlite_zero_pii(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    # 1. Fetch auth config and verify nonce cookie attributes
    cfg_resp = client.get("/web/auth/config")
    assert cfg_resp.status_code == 200
    assert cfg_resp.headers["cache-control"] == "no-store"
    assert cfg_resp.headers["pragma"] == "no-cache"
    cfg_body = cfg_resp.json()
    assert cfg_body["client_id"] == GOOGLE_CLIENT_ID
    nonce = cfg_body["nonce"]
    assert isinstance(nonce, str) and len(nonce) >= 32

    nonce_set_cookie = cfg_resp.headers["set-cookie"]
    assert f"{NONCE_COOKIE_NAME}=" in nonce_set_cookie
    assert "HttpOnly" in nonce_set_cookie
    assert "Secure" in nonce_set_cookie
    assert "SameSite=lax" in nonce_set_cookie or "SameSite=Lax" in nonce_set_cookie
    assert "Path=/" in nonce_set_cookie
    assert "Max-Age=300" in nonce_set_cookie

    # 2. Exchange signed RS256 Google ID token for opaque session cookie
    id_token = _make_id_token(
        gateway_env["private_key"],
        gateway_env["kid"],
        nonce=nonce,
        now=gateway_env["clock"](),
    )
    login_resp = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": id_token},
    )
    assert login_resp.status_code == 200
    assert login_resp.json() == {"authenticated": True}
    assert login_resp.headers["cache-control"] == "no-store"
    assert login_resp.headers["pragma"] == "no-cache"

    set_cookies = login_resp.headers.get_list("set-cookie")
    session_header = next(h for h in set_cookies if h.startswith(f"{SESSION_COOKIE_NAME}="))
    assert "HttpOnly" in session_header
    assert "Secure" in session_header
    assert "SameSite=lax" in session_header or "SameSite=Lax" in session_header
    assert "Path=/" in session_header
    assert "Max-Age=2592000" in session_header

    raw_session_token = client.cookies.get(SESSION_COOKIE_NAME)
    assert raw_session_token is not None and len(raw_session_token) >= 32

    # 3. Verify SQLite DB permissions, schema, hashed-only storage, and ZERO PII
    db_path = gateway_env["dirs"]["data"] / "sessions.db"
    assert db_path.exists()
    db_mode = stat.S_IMODE(db_path.stat().st_mode)
    assert db_mode == 0o600

    conn = sqlite3.connect(str(db_path))
    try:
        cols = [row[1] for row in conn.execute("PRAGMA table_info(sessions)").fetchall()]
        assert cols == ["token_hash", "expires_at"]
        rows = conn.execute("SELECT token_hash, expires_at FROM sessions").fetchall()
        assert len(rows) == 1
        expected_hash = hashlib.sha256(raw_session_token.encode("utf-8")).hexdigest()
        assert rows[0][0] == expected_hash
        assert rows[0][1] > int(gateway_env["clock"]())
    finally:
        conn.close()

    # Check raw SQLite files (main DB + WAL if present) contain ZERO raw secrets or PII
    raw_bytes = b"".join(
        p.read_bytes()
        for p in gateway_env["dirs"]["data"].glob("sessions.db*")
        if p.is_file()
    )
    assert ALLOWED_EMAIL.encode("utf-8") not in raw_bytes
    assert raw_session_token.encode("utf-8") not in raw_bytes
    assert id_token.encode("utf-8") not in raw_bytes
    assert b"google-sub-123456" not in raw_bytes

    # 4. Authenticated session check, studio root, /landing redirect, and studio asset
    sess_resp = client.get("/web/auth/session")
    assert sess_resp.status_code == 200
    assert sess_resp.json() == {"authenticated": True}
    assert sess_resp.headers["cache-control"] == "no-store"

    root_resp = client.get("/")
    assert root_resp.status_code == 200
    assert "Peel Studio App" in root_resp.text
    assert root_resp.headers["cache-control"] == "no-store"

    landing_resp = client.get("/landing", follow_redirects=False)
    assert landing_resp.status_code == 302
    assert landing_resp.headers["location"] == "/"
    assert landing_resp.headers["cache-control"] == "no-store"

    asset_resp = client.get("/main.dart.js")
    assert asset_resp.status_code == 200
    assert "console.log('studio');" in asset_resp.text
    assert asset_resp.headers["cache-control"] == "no-store"

    # Unknown path still returns 404 even when authenticated (no SPA catch-all)
    assert client.get("/unknown/route").status_code == 404

    # 5. Logout revokes session & clears cookie
    logout_resp = client.post(
        "/web/auth/logout",
        headers={"Origin": PUBLIC_ORIGIN},
    )
    assert logout_resp.status_code == 200
    assert logout_resp.json() == {"authenticated": False}
    assert logout_resp.headers["cache-control"] == "no-store"

    sess_after = client.get("/web/auth/session")
    assert sess_after.status_code == 401
    assert sess_after.json() == {"authenticated": False}

    # Replaying old session cookie manually must fail because SQLite row was deleted
    client.cookies.set(SESSION_COOKIE_NAME, raw_session_token)
    replay_resp = client.get("/web/auth/session")
    assert replay_resp.status_code == 401


def test_nonce_replay_rejected(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]
    cfg_resp = client.get("/web/auth/config")
    nonce = cfg_resp.json()["nonce"]
    nonce_cookie = client.cookies.get(NONCE_COOKIE_NAME)
    assert nonce_cookie is not None

    token = _make_id_token(
        gateway_env["private_key"],
        gateway_env["kid"],
        nonce=nonce,
        now=gateway_env["clock"](),
    )

    first = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": token},
    )
    assert first.status_code == 200

    # Replaying the exact same nonce cookie + token must fail
    client.cookies.set(NONCE_COOKIE_NAME, nonce_cookie)
    second = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": token},
    )
    assert second.status_code == 401


def test_origin_enforcement_on_post_endpoints(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    # Missing Origin on /web/auth/google -> 403
    r1 = client.post("/web/auth/google", json={"credential": "abc"})
    assert r1.status_code == 403

    # Mismatched Origin on /web/auth/google -> 403
    r2 = client.post(
        "/web/auth/google",
        headers={"Origin": "https://evil.example"},
        json={"credential": "abc"},
    )
    assert r2.status_code == 403

    # Trailing slash Origin mismatch -> 403
    r3 = client.post(
        "/web/auth/google",
        headers={"Origin": f"{PUBLIC_ORIGIN}/"},
        json={"credential": "abc"},
    )
    assert r3.status_code == 403

    # Missing / mismatched Origin on /web/auth/logout -> 403
    assert client.post("/web/auth/logout").status_code == 403
    assert (
        client.post(
            "/web/auth/logout", headers={"Origin": "https://evil.example"}
        ).status_code
        == 403
    )


def test_non_allowlisted_email_rejected(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]
    nonce = client.get("/web/auth/config").json()["nonce"]
    token = _make_id_token(
        gateway_env["private_key"],
        gateway_env["kid"],
        nonce=nonce,
        now=gateway_env["clock"](),
        email="uninvited@other.example",
    )
    resp = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": token},
    )
    assert resp.status_code == 403
    assert client.cookies.get(SESSION_COOKIE_NAME) is None


@pytest.mark.parametrize(
    "case_name,token_builder",
    [
        (
            "email_verified_false",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce=nonce,
                now=env["clock"](),
                email_verified=False,
            ),
        ),
        (
            "email_verified_string_true",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce=nonce,
                now=env["clock"](),
                email_verified="true",
            ),
        ),
        (
            "wrong_aud",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce=nonce,
                now=env["clock"](),
                aud="wrong-client-id.apps.googleusercontent.com",
            ),
        ),
        (
            "wrong_iss",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce=nonce,
                now=env["clock"](),
                iss="https://evil.accounts.example",
            ),
        ),
        (
            "expired_token",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce=nonce,
                now=env["clock"](),
                iat_offset=-1000,
                exp_offset=-120,
            ),
        ),
        (
            "future_iat",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce=nonce,
                now=env["clock"](),
                iat_offset=300,
                exp_offset=600,
            ),
        ),
        (
            "wrong_nonce",
            lambda env, nonce: _make_id_token(
                env["private_key"],
                env["kid"],
                nonce="totally-different-nonce",
                now=env["clock"](),
            ),
        ),
        (
            "alg_none",
            lambda env, nonce: _make_alg_none_token(
                {
                    "sub": "123",
                    "iss": "https://accounts.google.com",
                    "aud": GOOGLE_CLIENT_ID,
                    "iat": int(env["clock"]()),
                    "exp": int(env["clock"]()) + 300,
                    "nonce": nonce,
                    "email": ALLOWED_EMAIL,
                    "email_verified": True,
                }
            ),
        ),
        (
            "alg_hs256",
            lambda env, nonce: jwt.encode(
                {
                    "sub": "123",
                    "iss": "https://accounts.google.com",
                    "aud": GOOGLE_CLIENT_ID,
                    "iat": int(env["clock"]()),
                    "exp": int(env["clock"]()) + 300,
                    "nonce": nonce,
                    "email": ALLOWED_EMAIL,
                    "email_verified": True,
                },
                "shared-hmac-secret-at-least-32-bytes-long",
                algorithm="HS256",
                headers={"kid": env["kid"]},
            ),
        ),
    ],
)
def test_invalid_google_id_tokens_rejected(
    gateway_env: dict[str, Any], case_name: str, token_builder: Any
) -> None:
    client: TestClient = gateway_env["client"]
    nonce = client.get("/web/auth/config").json()["nonce"]
    bad_token = token_builder(gateway_env, nonce)
    resp = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": bad_token},
    )
    assert resp.status_code == 401, f"Case {case_name} should return 401, got {resp.status_code}"


def test_path_traversal_and_symlink_escapes_rejected(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    # Log in first so we also test authenticated studio path traversal
    login_resp, _, _ = _login_happy_path(gateway_env)
    assert login_resp.status_code == 200

    for bad_path in (
        "/site/../app/main.py",
        "/site/%2e%2e/app/main.py",
        "/site/css/../../app/main.py",
        "/site/escape_link.txt",
        "/site/css\\..\\privacy.html",
        "/../etc/passwd",
        "/%2e%2e/etc/passwd",
        "/escape_link.js",
        "/api/v1/secret",
        "/healthz",
    ):
        resp = client.get(bad_path)
        assert resp.status_code == 404, f"Expected 404 for {bad_path}, got {resp.status_code}"
        assert "TOP_SECRET_OUTSIDE" not in resp.text


def test_body_size_limit_413(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]
    oversized = "x" * (gateway_env["config"].max_body_bytes + 512)

    resp = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN, "Content-Type": "application/json"},
        content=json.dumps({"credential": oversized}),
    )
    assert resp.status_code == 413
    _assert_base_security_headers(resp)


def test_rate_limiter_429_and_retry_after(
    site_dirs: dict[str, Path], rsa_keypair: tuple[rsa.RSAPrivateKey, dict[str, Any], str]
) -> None:
    _, jwks, _ = rsa_keypair
    clock = MutableClock()
    config = SiteConfig(
        public_origin=PUBLIC_ORIGIN,
        google_client_id=GOOGLE_CLIENT_ID,
        google_allowed_emails=frozenset({ALLOWED_EMAIL}),
        contact_email=CONTACT_EMAIL_XSS,
        data_dir=site_dirs["data"],
        public_dir=site_dirs["public"],
        studio_dir=site_dirs["studio"],
        auth_rate_limit_max_requests=3,
        auth_rate_limit_window_seconds=60,
    )
    app = create_app(config, jwks_fetcher=lambda _url: jwks, clock=clock)
    client = TestClient(app, base_url=PUBLIC_ORIGIN)

    for _ in range(3):
        assert client.get("/web/auth/config").status_code == 200

    limited = client.get("/web/auth/config")
    assert limited.status_code == 429
    assert int(limited.headers["retry-after"]) >= 1
    assert limited.headers["cache-control"] == "no-store"
    _assert_base_security_headers(limited)

    # Advancing clock past window restores access
    clock.advance(61)
    assert client.get("/web/auth/config").status_code == 200


def test_expired_session_cleaned_and_rejected(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]
    login_resp, _, _ = _login_happy_path(gateway_env)
    assert login_resp.status_code == 200
    assert client.get("/web/auth/session").status_code == 200

    # Advance past 30d TTL
    gateway_env["clock"].advance(2592000 + 5)

    expired_resp = client.get("/web/auth/session")
    assert expired_resp.status_code == 401
    assert expired_resp.json() == {"authenticated": False}

    # Confirm expired row was purged from SQLite
    db_path = gateway_env["dirs"]["data"] / "sessions.db"
    conn = sqlite3.connect(str(db_path))
    try:
        count = conn.execute("SELECT COUNT(*) FROM sessions").fetchone()[0]
        assert count == 0
    finally:
        conn.close()


def test_fail_closed_configuration_validation() -> None:
    # Missing required env vars
    with pytest.raises(ConfigError):
        SiteConfig.from_env({})

    # Trailing slash in PUBLIC_ORIGIN rejected
    with pytest.raises(ConfigError):
        SiteConfig.from_env(
            {
                "PUBLIC_ORIGIN": "https://peel.pvitt.com/",
                "GOOGLE_CLIENT_ID": GOOGLE_CLIENT_ID,
                "GOOGLE_ALLOWED_EMAILS": ALLOWED_EMAIL,
                "CONTACT_EMAIL": "support@peelstudio.example",
            }
        )

    # Unconfigured fallback app fails closed with 503
    unconfigured = create_unconfigured_app()
    client = TestClient(unconfigured, base_url=PUBLIC_ORIGIN)
    for path in ("/web/healthz", "/landing", "/web/auth/config", "/"):
        r = client.get(path)
        assert r.status_code == 503
        _assert_base_security_headers(r)


def test_google_issuer_without_scheme_and_jwks_caching(gateway_env: dict[str, Any]) -> None:
    client: TestClient = gateway_env["client"]

    # First login with accounts.google.com issuer fetches JWKS once
    nonce1 = client.get("/web/auth/config").json()["nonce"]
    token1 = _make_id_token(
        gateway_env["private_key"],
        gateway_env["kid"],
        nonce=nonce1,
        now=gateway_env["clock"](),
        iss="accounts.google.com",
    )
    r1 = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": token1},
    )
    assert r1.status_code == 200
    assert len(gateway_env["fetch_calls"]) == 1
    assert gateway_env["fetch_calls"][0] == "https://www.googleapis.com/oauth2/v3/certs"

    # Second login reuses cached JWKS without re-fetching
    nonce2 = client.get("/web/auth/config").json()["nonce"]
    token2 = _make_id_token(
        gateway_env["private_key"],
        gateway_env["kid"],
        nonce=nonce2,
        now=gateway_env["clock"](),
    )
    r2 = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN},
        json={"credential": token2},
    )
    assert r2.status_code == 200
    assert len(gateway_env["fetch_calls"]) == 1


def test_nonce_store_ttl_and_max_entries() -> None:
    from app.sessions import NonceStore

    clock = MutableClock(1000.0)
    store = NonceStore(ttl_seconds=60, max_entries=2, clock=clock)

    id1, n1 = store.issue()
    id2, n2 = store.issue()
    id3, n3 = store.issue()
    # max_entries=2 evicted id1
    assert store.size() == 2
    assert store.consume_and_verify(id1, n1) is False
    assert store.consume_and_verify(id2, n2) is True
    # id3 expires after TTL
    clock.advance(61.0)
    assert store.consume_and_verify(id3, n3) is False


def test_streamed_oversized_body_without_content_length_413(
    gateway_env: dict[str, Any]
) -> None:
    client: TestClient = gateway_env["client"]

    def _chunked_body():
        yield b'{"credential":"'
        for _ in range(20):
            yield b"a" * 1024
        yield b'"}'

    resp = client.post(
        "/web/auth/google",
        headers={"Origin": PUBLIC_ORIGIN, "Content-Type": "application/json"},
        content=_chunked_body(),
    )
    assert resp.status_code == 413
    _assert_base_security_headers(resp)
