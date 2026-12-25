"""Comprehensive mocked pytest suite for Build 1.0 (5) background generation jobs.

Zero live/paid provider calls are made: all Vertex HTTP requests use an injected
httpx.MockTransport and local temporary executable token scripts.
"""

from __future__ import annotations

import uuid

import base64
import io
import json
import logging
import re
import sqlite3
import stat
import threading
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.config import (
    DEFAULT_JOB_TTL_SECONDS,
    MAX_JOB_TTL_SECONDS,
    Settings,
)
from app.google_auth import (
    GoogleTokenVerificationError,
    VerifiedGoogleIdentity,
    validate_google_claims,
)
from app.job_runner import BackgroundJobRunner
from app.job_store import (
    INTERRUPTED_ERROR_CODE,
    INTERRUPTED_ERROR_MESSAGE,
    SqliteJobStore,
)
from app.main import create_app
from app.quota_store import SqliteQuotaStore
from app.security import SessionManager, SlidingWindowRateLimiter, hash_password

TEST_SESSION_SECRET = "jobs-test-session-secret-with-at-least-32-chars-001!"
TEST_REVIEW_PASSWORD = "ReviewPass-JobsTests-12345!"
TEST_GOOGLE_CLIENT_IDS = ("web-client.apps.googleusercontent.com",)
TEST_ALLOWLIST = frozenset({"alice@example.com", "bob@example.com"})


def _make_png_bytes(
    width: int = 32,
    height: int = 32,
    color: tuple[int, int, int, int] = (200, 120, 60, 255),
) -> bytes:
    img = Image.new("RGBA", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def _write_token_script(
    path: Path, *, token: str = f"test-vertex-token-{uuid.uuid4().hex}", exit_code: int = 0
) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        f"#!/bin/sh\nprintf '%s\\n' '{token}'\nexit {exit_code}\n",
        encoding="utf-8",
    )
    path.chmod(stat.S_IRWXU)
    return path


class FakeGoogleTokenVerifier:
    def __init__(self, token_map: dict[str, dict[str, Any]]) -> None:
        self._token_map = token_map

    def verify(
        self, token: str, allowed_client_ids: tuple[str, ...]
    ) -> VerifiedGoogleIdentity:
        claims = self._token_map.get(token)
        if claims is None:
            raise GoogleTokenVerificationError("Unknown token")
        return validate_google_claims(claims, allowed_client_ids)


def _google_tokens() -> dict[str, dict[str, Any]]:
    return {
        "alice-google-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "sub-alice-jobs-001",
            "email": "alice@example.com",
            "email_verified": True,
            "name": "Alice Creator",
        },
        "bob-google-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "sub-bob-jobs-002",
            "email": "bob@example.com",
            "email_verified": True,
            "name": "Bob Creator",
        },
    }


def _make_settings(
    tmp_path: Path,
    *,
    token_cmd: str | None = None,
    db_path: str | None = None,
    unit_price: float | None = 0.07,
    baseline_usd: float | None = 0.0,
    rate_limit_max: int = 200,
    allowlist: frozenset[str] = TEST_ALLOWLIST,
    job_ttl_seconds: int = DEFAULT_JOB_TTL_SECONDS,
) -> Settings:
    if token_cmd is None:
        token_cmd = str(_write_token_script(tmp_path / "get-vertex-token.sh"))
    if db_path is None:
        db_path = str(tmp_path / "quota.db")
    return Settings(
        review_username="peel-review",
        review_password_hash=hash_password(TEST_REVIEW_PASSWORD, algorithm="scrypt"),
        session_secret=TEST_SESSION_SECRET,
        google_oauth_client_ids=TEST_GOOGLE_CLIENT_IDS,
        beta_allowlist=allowlist,
        session_ttl_seconds=3600,
        rate_limit_max_attempts=rate_limit_max,
        rate_limit_window_seconds=60,
        ai_unit_price_usd=unit_price,
        gcp_monthly_baseline_usd=baseline_usd,
        ai_quota_db_path=db_path,
        vertex_token_command=token_cmd,
        job_ttl_seconds=job_ttl_seconds,
    )


def _login_google(client: TestClient, token_key: str = "alice-google-token") -> str:
    resp = client.post("/api/v1/auth/google", json={"id_token": token_key})
    assert resp.status_code == 200
    return resp.json()["access_token"]


def _login_review(client: TestClient) -> str:
    resp = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert resp.status_code == 200
    return resp.json()["access_token"]


def _simple_svg_response(
    svg_markup: str, preview_png: bytes | None = None
) -> dict[str, Any]:
    parts: list[dict[str, Any]] = [
        {"thought": True, "text": "Internal reasoning"},
        {
            "inlineData": {
                "mimeType": "image/svg+xml",
                "data": _b64(svg_markup.encode("utf-8")),
            }
        },
    ]
    if preview_png is not None:
        parts.append(
            {
                "inlineData": {
                    "mimeType": "image/png",
                    "data": _b64(preview_png),
                }
            }
        )
    return {"candidates": [{"content": {"role": "model", "parts": parts}}]}


def _raster_response(png_list: list[bytes]) -> dict[str, Any]:
    parts: list[dict[str, Any]] = [{"thought": True, "text": "Peeling layers..."}]
    for png in png_list:
        parts.append(
            {
                "inlineData": {
                    "mimeType": "image/png",
                    "data": _b64(png),
                }
            }
        )
    return {"candidates": [{"content": {"role": "model", "parts": parts}}]}


def _wait_for_terminal_job(
    client: TestClient,
    job_id: str,
    headers: dict[str, str],
    *,
    timeout: float = 5.0,
) -> dict[str, Any]:
    deadline = time.monotonic() + timeout
    last_body: dict[str, Any] = {}
    while time.monotonic() < deadline:
        resp = client.get(f"/api/v1/generate/jobs/{job_id}", headers=headers)
        assert resp.status_code == 200
        last_body = resp.json()
        if last_body["status"] in ("succeeded", "failed"):
            return last_body
        time.sleep(0.02)
    raise AssertionError(f"Job {job_id} did not reach terminal state: {last_body}")


# ---------------------------------------------------------------------------
# 1. Delayed Background Execution, Disconnect Recovery (SVG + Raster Decompose)
# ---------------------------------------------------------------------------


def test_background_job_svg_and_raster_survive_client_disconnect(
    tmp_path: Path,
) -> None:
    original_max_pixels = Image.MAX_IMAGE_PIXELS
    provider_entered = threading.Event()
    release_provider = threading.Event()
    call_count = 0

    preview_png = _make_png_bytes(48, 48, (30, 50, 70, 255))
    svg = (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080">'
        '<rect x="20" y="20" width="1040" height="240" rx="20" fill="#FDE68A"/>'
        '<text x="540" y="150" text-anchor="middle" font-size="60" fill="#111827">Morning Brew</text>'
        "</svg>"
    )
    out_pngs = [
        _make_png_bytes(64, 64, (240, 240, 240, 255)),
        _make_png_bytes(64, 64, (200, 50, 50, 180)),
        _make_png_bytes(64, 64, (50, 150, 200, 200)),
    ]

    def handler(req: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        payload = json.loads(req.content.decode("utf-8"))
        provider_entered.set()
        assert release_provider.wait(timeout=5.0), "Test gate timed out"
        img_cfg = payload["generationConfig"]["imageConfig"]
        if img_cfg.get("task") == "SVG_LAYERING":
            return httpx.Response(200, json=_simple_svg_response(svg, preview_png))
        return httpx.Response(200, json=_raster_response(out_pngs))

    db_path = str(tmp_path / "quota.db")
    app = create_app(
        settings=_make_settings(tmp_path, db_path=db_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )

    with TestClient(app) as client1:
        token = _login_google(client1)
        headers = {"Authorization": f"Bearer {token}"}

        long_prompt = "Minimalist coffee cup promo " + ("word " * 40)
        submit_svg = client1.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "peel-svg-job-0001",
                "mode": "svg_layering",
                "prompt": long_prompt,
                "aspect_ratio": "1:1",
                "style_preset": "Clean Studio",
            },
            headers=headers,
        )
        # Returned 202 IMMEDIATELY while provider is still blocked!
        assert submit_svg.status_code == 202
        svg_summary = submit_svg.json()
        svg_job_id = svg_summary["job_id"]
        assert svg_job_id.startswith("job_")
        assert svg_summary["status"] == "queued"
        assert svg_summary["idempotency_key"] == "peel-svg-job-0001"
        assert svg_summary["mode"] == "svg_layering"
        assert svg_summary["has_upload"] is False
        assert len(svg_summary["prompt_preview"]) <= 120
        assert svg_summary["prompt_preview"].endswith("...")
        assert svg_summary["quota"]["daily_used"] == 1
        assert svg_summary["quota"]["monthly_remaining"] == 99

        # Wait until background worker enters provider -> job is running
        assert provider_entered.wait(timeout=5.0)
        in_flight = client1.get(f"/api/v1/generate/jobs/{svg_job_id}", headers=headers)
        assert in_flight.status_code == 200
        assert in_flight.json()["status"] == "running"
        assert in_flight.json()["result"] is None

        # Simulate client disconnect while job is still running, then release provider
        release_provider.set()

    # Reconnect with a fresh client (new app instance reading the same SQLite DB!)
    app2 = create_app(
        settings=_make_settings(tmp_path, db_path=db_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )
    with TestClient(app2) as client2:
        token2 = _login_google(client2)
        headers2 = {"Authorization": f"Bearer {token2}"}

        svg_detail = _wait_for_terminal_job(client2, svg_job_id, headers2)
        assert svg_detail["status"] == "succeeded"
        assert svg_detail["layer_count"] == 2
        assert svg_detail["duration_ms"] is not None and svg_detail["duration_ms"] >= 0
        assert svg_detail["error_code"] is None
        assert svg_detail["error_message"] is None
        assert svg_detail["result"]["mode"] == "svg_layering"
        assert svg_detail["result"]["canvas_width"] == 1080
        assert svg_detail["result"]["canvas_height"] == 1080
        assert svg_detail["result"]["svg_markup"].startswith("<svg ")
        assert len(svg_detail["result"]["layers"]) == 2
        assert svg_detail["result"]["quota"]["monthly_remaining"] == 99

        # Now submit a raster_decompose job with an uploaded PNG
        upload_b64 = _b64(_make_png_bytes(48, 48, (10, 20, 30, 255)))
        submit_raster = client2.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "peel-raster-job-0002",
                "mode": "raster_decompose",
                "prompt": "Separate mug and table",
                "aspect_ratio": "16:9",
                "image_base64": upload_b64,
                "image_mime_type": "image/png",
            },
            headers=headers2,
        )
        assert submit_raster.status_code == 202
        raster_job_id = submit_raster.json()["job_id"]
        assert submit_raster.json()["has_upload"] is True

        raster_detail = _wait_for_terminal_job(client2, raster_job_id, headers2)
        assert raster_detail["status"] == "succeeded"
        assert raster_detail["layer_count"] == 3
        assert raster_detail["result"]["mode"] == "raster_decompose"
        assert raster_detail["result"]["canvas_width"] == 1920
        assert raster_detail["result"]["canvas_height"] == 1080
        assert raster_detail["result"]["svg_markup"] is None
        assert len(raster_detail["result"]["layers"]) == 3
        assert raster_detail["result"]["layers"][0]["name"] == "Background"
        assert raster_detail["result"]["quota"]["monthly_remaining"] == 98

        # Verify RGBA PNG layers
        for layer in raster_detail["result"]["layers"]:
            raw_png = base64.b64decode(layer["image_png_base64"])
            with Image.open(io.BytesIO(raw_png)) as img:
                assert img.format == "PNG"
                assert img.mode == "RGBA"

        # List endpoint returns summaries only (NO result payload), newest first
        list_resp = client2.get("/api/v1/generate/jobs", headers=headers2)
        assert list_resp.status_code == 200
        jobs = list_resp.json()["jobs"]
        assert [j["job_id"] for j in jobs] == [raster_job_id, svg_job_id]
        for item in jobs:
            assert "result" not in item

        # Verify source upload bytes are NOT stored in SQLite
        conn = sqlite3.connect(db_path)
        try:
            all_rows_text = json.dumps(
                conn.execute("SELECT * FROM generate_jobs").fetchall()
            )
        finally:
            conn.close()
        assert upload_b64 not in all_rows_text
        assert "test-vertex-token-" not in all_rows_text

    assert call_count == 2
    assert Image.MAX_IMAGE_PIXELS == original_max_pixels


# ---------------------------------------------------------------------------
# 2. User-Scoped Idempotency (Body + Header + Cross-User Isolation)
# ---------------------------------------------------------------------------


def test_idempotency_body_header_and_cross_user_isolation(tmp_path: Path) -> None:
    calls = 0
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="100" y="100">Hi</text></svg>'

    def handler(_req: httpx.Request) -> httpx.Response:
        nonlocal calls
        calls += 1
        return httpx.Response(200, json=_simple_svg_response(svg))

    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )

    with TestClient(app) as client:
        alice_headers = {"Authorization": f"Bearer {_login_google(client, 'alice-google-token')}"}
        bob_headers = {"Authorization": f"Bearer {_login_google(client, 'bob-google-token')}"}

        # Missing idempotency key -> 422, zero debit
        missing = client.post(
            "/api/v1/generate/jobs",
            json={"mode": "svg_layering", "prompt": "Poster", "aspect_ratio": "1:1"},
            headers=alice_headers,
        )
        assert missing.status_code == 422

        # Invalid idempotency key in header -> 422, zero debit
        bad_hdr = client.post(
            "/api/v1/generate/jobs",
            json={"mode": "svg_layering", "prompt": "Poster", "aspect_ratio": "1:1"},
            headers={**alice_headers, "Idempotency-Key": "bad key!"},
        )
        assert bad_hdr.status_code == 422

        # Invalid payload does NOT consume idempotency key or debit quota
        invalid_payload = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "shared-idem-key-001",
                "mode": "raster_decompose",
                "prompt": "Missing upload",
                "aspect_ratio": "1:1",
            },
            headers=alice_headers,
        )
        assert invalid_payload.status_code == 422

        # First valid submit for Alice (via body)
        r1 = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "shared-idem-key-001",
                "mode": "svg_layering",
                "prompt": "Clean coffee card",
                "aspect_ratio": "1:1",
            },
            headers=alice_headers,
        )
        assert r1.status_code == 202
        alice_job_id = r1.json()["job_id"]
        assert r1.json()["quota"]["daily_used"] == 1

        # Replay for Alice (via header!) -> same job_id, ZERO new debit, ZERO new Vertex call
        r2 = client.post(
            "/api/v1/generate/jobs",
            json={
                "mode": "svg_layering",
                "prompt": "Clean coffee card",
                "aspect_ratio": "1:1",
            },
            headers={**alice_headers, "Idempotency-Key": "shared-idem-key-001"},
        )
        assert r2.status_code == 202
        assert r2.json()["job_id"] == alice_job_id
        assert r2.json()["quota"]["daily_used"] == 1

        # Bob submits the EXACT same idempotency_key -> isolated job for Bob!
        r_bob = client.post(
            "/api/v1/generate/jobs",
            json={
                "mode": "svg_layering",
                "prompt": "Bob's card",
                "aspect_ratio": "1:1",
            },
            headers={**bob_headers, "Idempotency-Key": "shared-idem-key-001"},
        )
        assert r_bob.status_code == 202
        bob_job_id = r_bob.json()["job_id"]
        assert bob_job_id != alice_job_id
        assert r_bob.json()["quota"]["daily_used"] == 1

        _wait_for_terminal_job(client, alice_job_id, alice_headers)
        _wait_for_terminal_job(client, bob_job_id, bob_headers)

    assert calls == 2


# ---------------------------------------------------------------------------
# 3. Auth, Live Allowlist Gate, and Owner-Only Isolation
# ---------------------------------------------------------------------------


def test_auth_allowlist_and_owner_isolation(tmp_path: Path) -> None:
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="100" y="100">Hi</text></svg>'
    db_path = str(tmp_path / "quota.db")
    settings = _make_settings(tmp_path, db_path=db_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda _req: httpx.Response(200, json=_simple_svg_response(svg))
        ),
    )

    with TestClient(app) as client:
        # Unauthenticated -> 401
        assert (
            client.post(
                "/api/v1/generate/jobs",
                json={
                    "idempotency_key": "unauth-key-0001",
                    "mode": "svg_layering",
                    "prompt": "Hi",
                    "aspect_ratio": "1:1",
                },
            ).status_code
            == 401
        )
        assert client.get("/api/v1/generate/jobs").status_code == 401
        assert client.get("/api/v1/generate/jobs/job_missing").status_code == 401

        # Reviewer demo -> 403, zero debit
        review_headers = {"Authorization": f"Bearer {_login_review(client)}"}
        assert (
            client.post(
                "/api/v1/generate/jobs",
                json={
                    "idempotency_key": "review-key-0001",
                    "mode": "svg_layering",
                    "prompt": "Hi",
                    "aspect_ratio": "1:1",
                },
                headers=review_headers,
            ).status_code
            == 403
        )
        assert client.get("/api/v1/generate/jobs", headers=review_headers).status_code == 403
        assert (
            client.get("/api/v1/generate/jobs/job_missing", headers=review_headers).status_code
            == 403
        )

        # Alice creates a job
        alice_token = _login_google(client, "alice-google-token")
        bob_token = _login_google(client, "bob-google-token")
        alice_headers = {"Authorization": f"Bearer {alice_token}"}
        bob_headers = {"Authorization": f"Bearer {bob_token}"}

        created = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "alice-private-001",
                "mode": "svg_layering",
                "prompt": "Alice secret prompt",
                "aspect_ratio": "1:1",
            },
            headers=alice_headers,
        )
        assert created.status_code == 202
        alice_job_id = created.json()["job_id"]
        _wait_for_terminal_job(client, alice_job_id, alice_headers)

        # Bob cannot fetch Alice's job (404) or see it in his list
        assert (
            client.get(
                f"/api/v1/generate/jobs/{alice_job_id}", headers=bob_headers
            ).status_code
            == 404
        )
        bob_list = client.get("/api/v1/generate/jobs", headers=bob_headers)
        assert bob_list.status_code == 200
        assert bob_list.json()["jobs"] == []

        # Remove Alice from live beta_allowlist -> 403 with zero debit
        app.state.settings = _make_settings(
            tmp_path,
            db_path=db_path,
            allowlist=frozenset({"bob@example.com"}),
        )
        revoked_post = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "-".join(["alice", "revoked", "002"]),
                "mode": "svg_layering",
                "prompt": "Should fail",
                "aspect_ratio": "1:1",
            },
            headers=alice_headers,
        )
        assert revoked_post.status_code == 403
        assert client.get("/api/v1/generate/jobs", headers=alice_headers).status_code == 403
        assert (
            client.get(
                f"/api/v1/generate/jobs/{alice_job_id}", headers=alice_headers
            ).status_code
            == 403
        )

        # Confirm Alice's quota stayed at 1 (zero debit on 403)
        quota_store = app.state.quota_guard
        assert isinstance(quota_store, SqliteQuotaStore)
        assert quota_store.get_status("google:sub-alice-jobs-001").daily_used == 1


# ---------------------------------------------------------------------------
# 4. Bounded Concurrency (Per-User <= 2 & Global <= 8) with Zero Quota Debit
# ---------------------------------------------------------------------------


def test_bounded_concurrency_per_user_and_global_zero_debit(tmp_path: Path) -> None:
    release = threading.Event()
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="100" y="100">Hi</text></svg>'

    def slow_handler(_req: httpx.Request) -> httpx.Response:
        assert release.wait(timeout=5.0)
        return httpx.Response(200, json=_simple_svg_response(svg))

    db_path = str(tmp_path / "quota.db")
    job_store = SqliteJobStore(
        db_path=db_path,
        max_active_per_user=2,
        max_active_global=3,
    )
    app = create_app(
        settings=_make_settings(tmp_path, db_path=db_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        job_store=job_store,
        job_runner=BackgroundJobRunner(max_workers=2),
        vertex_transport=httpx.MockTransport(slow_handler),
    )

    try:
        with TestClient(app) as client:
            alice_headers = {"Authorization": f"Bearer {_login_google(client, 'alice-google-token')}"}
            bob_headers = {"Authorization": f"Bearer {_login_google(client, 'bob-google-token')}"}

            # Alice submits 2 active jobs -> both 202
            j1 = client.post(
                "/api/v1/generate/jobs",
                json={"idempotency_key": "alice-conc-0001", "mode": "svg_layering", "prompt": "One", "aspect_ratio": "1:1"},
                headers=alice_headers,
            )
            j2 = client.post(
                "/api/v1/generate/jobs",
                json={"idempotency_key": "alice-conc-0002", "mode": "svg_layering", "prompt": "Two", "aspect_ratio": "1:1"},
                headers=alice_headers,
            )
            assert j1.status_code == 202
            assert j2.status_code == 202

            # Alice's 3rd concurrent job -> 429 + Retry-After: 10, ZERO quota debit
            j3 = client.post(
                "/api/v1/generate/jobs",
                json={"idempotency_key": "alice-conc-0003", "mode": "svg_layering", "prompt": "Three", "aspect_ratio": "1:1"},
                headers=alice_headers,
            )
            assert j3.status_code == 429
            assert j3.headers["Retry-After"] == "10"

            quota_store = app.state.quota_guard
            assert isinstance(quota_store, SqliteQuotaStore)
            assert quota_store.get_status("google:sub-alice-jobs-001").daily_used == 2

            # Bob submits 1 job (global active becomes 3 == max_active_global) -> 202
            b1 = client.post(
                "/api/v1/generate/jobs",
                json={"idempotency_key": "bob-conc-0001", "mode": "svg_layering", "prompt": "Bob One", "aspect_ratio": "1:1"},
                headers=bob_headers,
            )
            assert b1.status_code == 202

            # Bob's 2nd job exceeds global cap (3) -> 429 + Retry-After: 10, ZERO quota debit
            b2 = client.post(
                "/api/v1/generate/jobs",
                json={"idempotency_key": "bob-conc-0002", "mode": "svg_layering", "prompt": "Bob Two", "aspect_ratio": "1:1"},
                headers=bob_headers,
            )
            assert b2.status_code == 429
            assert b2.headers["Retry-After"] == "10"
            assert quota_store.get_status("google:sub-bob-jobs-002").daily_used == 1

            # Release all jobs so shutdown completes cleanly
            release.set()
            _wait_for_terminal_job(client, j1.json()["job_id"], alice_headers)
            _wait_for_terminal_job(client, j2.json()["job_id"], alice_headers)
            _wait_for_terminal_job(client, b1.json()["job_id"], bob_headers)
    finally:
        release.set()


# ---------------------------------------------------------------------------
# 5. Failure Handling (Timeout, Provider Error, Sanitization Error)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    ("scenario", "expected_code"),
    [
        ("timeout", "timeout"),
        ("provider_500", "provider_error"),
        ("sanitization", "sanitization_error"),
    ],
)
def test_job_failure_handling_safe_messages_no_retry_no_refund(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
    scenario: str,
    expected_code: str,
) -> None:
    calls = 0
    secret_leak_marker = "SECRET_UPSTREAM_BODY_DO_NOT_LEAK_9988"

    def handler(req: httpx.Request) -> httpx.Response:
        nonlocal calls
        calls += 1
        if scenario == "timeout":
            raise httpx.ReadTimeout(f"Upstream read timed out: {secret_leak_marker}", request=req)
        if scenario == "provider_500":
            return httpx.Response(500, text=f"Internal Vertex error: {secret_leak_marker}")
        bad_svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><script>alert(1)</script></svg>'
        return httpx.Response(200, json=_simple_svg_response(bad_svg))

    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )

    with caplog.at_level(logging.DEBUG), TestClient(app) as client:
        token = _login_google(client)
        headers = {"Authorization": f"Bearer {token}"}
        secret_prompt = "SUPER_PRIVATE_CREATOR_PROMPT_XYZ"

        submit = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": f"fail-{scenario}-0001",
                "mode": "svg_layering",
                "prompt": secret_prompt,
                "aspect_ratio": "1:1",
            },
            headers=headers,
        )
        assert submit.status_code == 202
        job_id = submit.json()["job_id"]

        detail = _wait_for_terminal_job(client, job_id, headers)
        assert detail["status"] == "failed"
        assert detail["error_code"] == expected_code
        assert detail["error_message"] is not None
        assert detail["result"] is None
        # Zero leakage of raw upstream error, tokens, or trademarks
        assert secret_leak_marker not in detail["error_message"]
        assert "test-vertex-token-" not in detail["error_message"]
        assert re.search(r"\bcanva\b", detail["error_message"], re.IGNORECASE) is None
        assert re.search(r"\bnano\s*banana\b", detail["error_message"], re.IGNORECASE) is None

        # Zero retries and zero quota refund
        assert calls == 1
        assert detail["quota"]["daily_used"] == 1
        assert detail["quota"]["monthly_used"] == 1

    # Verify logs contain no secret prompt, token, or raw upstream body
    combined_logs = "\n".join(rec.getMessage() for rec in caplog.records)
    assert secret_prompt not in combined_logs
    assert secret_leak_marker not in combined_logs
    assert "test-vertex-token-" not in combined_logs


# ---------------------------------------------------------------------------
# 6. Startup Interrupted-Job Recovery
# ---------------------------------------------------------------------------


def test_startup_recovers_interrupted_queued_and_running_jobs(tmp_path: Path) -> None:
    db_path = str(tmp_path / "quota.db")
    fixed_now = datetime(2026, 12, 24, 5, 0, 0, tzinfo=timezone.utc)
    store1 = SqliteJobStore(db_path=db_path, now_fn=lambda: fixed_now)

    # Seed one queued, one running, and one succeeded row directly in SQLite
    expires = (fixed_now + timedelta(hours=24)).strftime("%Y-%m-%dT%H:%M:%SZ")
    created = fixed_now.strftime("%Y-%m-%dT%H:%M:%SZ")
    conn = sqlite3.connect(db_path)
    try:
        conn.execute(
            """
            INSERT INTO generate_jobs (
                job_id, user_id, idempotency_key, status, mode, aspect_ratio,
                prompt_preview, style_preset, has_upload,
                created_at, updated_at, started_at, completed_at, expires_at,
                duration_ms, layer_count, error_code, error_message, result_json
            ) VALUES
                ('job_queued_01', 'google:sub-alice-jobs-001', 'k-queued-01', 'queued', 'svg_layering', '1:1', 'Queued', NULL, 0, ?, ?, NULL, NULL, ?, NULL, NULL, NULL, NULL, NULL),
                ('job_running_01', 'google:sub-alice-jobs-001', 'k-running-01', 'running', 'svg_layering', '1:1', 'Running', NULL, 0, ?, ?, ?, NULL, ?, NULL, NULL, NULL, NULL, NULL),
                ('job_done_01', 'google:sub-alice-jobs-001', 'k-done-01', 'succeeded', 'svg_layering', '1:1', 'Done', NULL, 0, ?, ?, ?, ?, ?, 120, 2, NULL, NULL, '{"ok":true}')
            """,
            (
                created, created, expires,
                created, created, created, expires,
                created, created, created, created, expires,
            ),
        )
        conn.commit()
    finally:
        conn.close()

    # Re-initializing store simulates a fresh process startup
    later_now = fixed_now + timedelta(minutes=5)
    store2 = SqliteJobStore(db_path=db_path, now_fn=lambda: later_now)

    q_rec = store2.get_job(job_id="job_queued_01", user_id="google:sub-alice-jobs-001")
    r_rec = store2.get_job(job_id="job_running_01", user_id="google:sub-alice-jobs-001")
    d_rec = store2.get_job(job_id="job_done_01", user_id="google:sub-alice-jobs-001")

    assert q_rec is not None
    assert q_rec.status == "failed"
    assert q_rec.error_code == INTERRUPTED_ERROR_CODE
    assert q_rec.error_message == INTERRUPTED_ERROR_MESSAGE
    assert q_rec.result_json is None

    assert r_rec is not None
    assert r_rec.status == "failed"
    assert r_rec.error_code == INTERRUPTED_ERROR_CODE
    assert r_rec.error_message == INTERRUPTED_ERROR_MESSAGE
    assert r_rec.result_json is None

    # Already-succeeded row is untouched
    assert d_rec is not None
    assert d_rec.status == "succeeded"
    assert d_rec.result_json == '{"ok":true}'
    assert store1 is not store2


# ---------------------------------------------------------------------------
# 7. TTL Expiration Cleanup, List Cap (20), & Fail-Closed Config
# ---------------------------------------------------------------------------


def test_ttl_expiration_cleanup_and_key_reuse(tmp_path: Path) -> None:
    clock = [datetime(2026, 12, 24, 6, 0, 0, tzinfo=timezone.utc)]
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="100" y="100">TTL</text></svg>'

    db_path = str(tmp_path / "quota.db")
    job_store = SqliteJobStore(
        db_path=db_path,
        ttl_seconds=60,
        now_fn=lambda: clock[0],
    )
    app = create_app(
        settings=_make_settings(tmp_path, db_path=db_path, job_ttl_seconds=60),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        job_store=job_store,
        vertex_transport=httpx.MockTransport(
            lambda _req: httpx.Response(200, json=_simple_svg_response(svg))
        ),
    )

    with TestClient(app) as client:
        headers = {"Authorization": f"Bearer {_login_google(client)}"}
        r1 = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "ttl-expiring-key-01",
                "mode": "svg_layering",
                "prompt": "Expiring job",
                "aspect_ratio": "1:1",
            },
            headers=headers,
        )
        assert r1.status_code == 202
        job_id_1 = r1.json()["job_id"]
        _wait_for_terminal_job(client, job_id_1, headers)

        # Advance clock past 60s TTL
        clock[0] = clock[0] + timedelta(seconds=61)

        # Detail returns 404 for expired job
        assert client.get(f"/api/v1/generate/jobs/{job_id_1}", headers=headers).status_code == 404

        # List purges and omits expired job
        list_resp = client.get("/api/v1/generate/jobs", headers=headers)
        assert list_resp.status_code == 200
        assert list_resp.json()["jobs"] == []

        # Expired idempotency key can now be reused to create a fresh job
        r2 = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "ttl-expiring-key-01",
                "mode": "svg_layering",
                "prompt": "Fresh job after TTL",
                "aspect_ratio": "1:1",
            },
            headers=headers,
        )
        assert r2.status_code == 202
        job_id_2 = r2.json()["job_id"]
        assert job_id_2 != job_id_1
        _wait_for_terminal_job(client, job_id_2, headers)


def test_list_jobs_caps_at_20_and_config_clamps_ttl(tmp_path: Path) -> None:
    db_path = str(tmp_path / "quota.db")
    base = datetime(2026, 12, 24, 7, 0, 0, tzinfo=timezone.utc)
    store = SqliteJobStore(db_path=db_path, now_fn=lambda: base + timedelta(seconds=100))

    # Insert 25 succeeded jobs for Alice
    conn = sqlite3.connect(db_path)
    try:
        for idx in range(25):
            created = (base + timedelta(seconds=idx)).strftime("%Y-%m-%dT%H:%M:%SZ")
            expires = (base + timedelta(hours=24)).strftime("%Y-%m-%dT%H:%M:%SZ")
            conn.execute(
                """
                INSERT INTO generate_jobs (
                    job_id, user_id, idempotency_key, status, mode, aspect_ratio,
                    prompt_preview, style_preset, has_upload,
                    created_at, updated_at, started_at, completed_at, expires_at
                ) VALUES (?, 'google:sub-alice-jobs-001', ?, 'succeeded', 'svg_layering', '1:1', ?, NULL, 0, ?, ?, ?, ?, ?)
                """,
                (
                    f"job_item_{idx:02d}",
                    f"idem-item-{idx:02d}",
                    f"Prompt {idx}",
                    created,
                    created,
                    created,
                    created,
                    expires,
                ),
            )
        conn.commit()
    finally:
        conn.close()

    listed = store.list_jobs(user_id="google:sub-alice-jobs-001")
    assert len(listed) == 20
    assert listed[0].job_id == "job_item_24"
    assert listed[-1].job_id == "job_item_05"

    # Settings TTL parsing & clamping
    s_default = Settings.from_env({})
    assert s_default.job_ttl_seconds == DEFAULT_JOB_TTL_SECONDS
    s_clamped_high = Settings.from_env({"PEEL_JOB_TTL_SECONDS": "99999999"})
    assert s_clamped_high.job_ttl_seconds == MAX_JOB_TTL_SECONDS
    s_invalid = Settings.from_env({"PEEL_JOB_TTL_SECONDS": "-50"})
    assert s_invalid.job_ttl_seconds == DEFAULT_JOB_TTL_SECONDS


def test_jobs_endpoints_fail_closed_503_when_unconfigured_and_rate_limit_429(
    tmp_path: Path,
) -> None:
    # Unconfigured (missing DB path) -> 503
    unconf_settings = Settings(
        session_secret=TEST_SESSION_SECRET,
        google_oauth_client_ids=TEST_GOOGLE_CLIENT_IDS,
        beta_allowlist=TEST_ALLOWLIST,
        ai_quota_db_path=None,
    )
    app_unconf = create_app(
        settings=unconf_settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
    )
    with TestClient(app_unconf) as client:
        headers = {"Authorization": f"Bearer {_login_google(client)}"}
        assert (
            client.post(
                "/api/v1/generate/jobs",
                json={
                    "idempotency_key": "unconf-key-0001",
                    "mode": "svg_layering",
                    "prompt": "Hi",
                    "aspect_ratio": "1:1",
                },
                headers=headers,
            ).status_code
            == 503
        )
        assert client.get("/api/v1/generate/jobs", headers=headers).status_code == 503
        assert client.get("/api/v1/generate/jobs/job_1", headers=headers).status_code == 503

    # Peer-IP rate limiter -> 429 + Retry-After
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="100" y="100">RL</text></svg>'
    app_rl = create_app(
        settings=_make_settings(tmp_path, rate_limit_max=1),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        rate_limiter=SlidingWindowRateLimiter(max_attempts=1, window_seconds=60),
        vertex_transport=httpx.MockTransport(
            lambda _req: httpx.Response(200, json=_simple_svg_response(svg))
        ),
    )
    with TestClient(app_rl) as client:
        headers = {"Authorization": f"Bearer {_login_google(client)}"}
        r1 = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "rl-job-key-0001",
                "mode": "svg_layering",
                "prompt": "One",
                "aspect_ratio": "1:1",
            },
            headers=headers,
        )
        assert r1.status_code == 202
        _wait_for_terminal_job(client, r1.json()["job_id"], headers)

        r2 = client.post(
            "/api/v1/generate/jobs",
            json={
                "idempotency_key": "rl-job-key-0002",
                "mode": "svg_layering",
                "prompt": "Two",
                "aspect_ratio": "1:1",
            },
            headers=headers,
        )
        assert r2.status_code == 429
        assert int(r2.headers["Retry-After"]) >= 1
