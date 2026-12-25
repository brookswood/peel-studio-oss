"""Comprehensive mocked pytest suite for Build 1.0 (7) mixed-mode quota burn-down.

Verifies that `svg_layering`, `raster_decompose`, and `layer_edit` all share
atomic `SqliteQuotaStore.reserve_generation` burn-down with:
- Exact 1-unit per-user daily (15/day) and shared monthly (100/mo or <$20/mo) debit.
- Immediate updated `quota` payload in `202 Accepted` responses.
- Zero double debit on idempotent replay or polling (`GET /jobs`, `GET /jobs/{id}`, `GET /quota/status`).
- Zero debit on 422, 401, 403 (reviewer / revoked allowlist), 429 (concurrency / daily cap), and 503 (monthly cap).
- Zero refund after provider / timeout / sanitization failure, and normal debit on deliberate retry with a new key.
- Independent per-user daily caps sharing a single global monthly counter.

Zero live/paid API calls are made: all Vertex HTTP requests use `httpx.MockTransport`
and a temporary local token script.
"""

from __future__ import annotations

import uuid

import base64
import io
import stat
import threading
import time
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.config import Settings
from app.google_auth import (
    GoogleTokenVerificationError,
    VerifiedGoogleIdentity,
    validate_google_claims,
)
from app.job_runner import BackgroundJobRunner
from app.main import create_app
from app.security import hash_password

TEST_SESSION_SECRET = "b7-mixed-quota-session-secret-at-least-32-chars-001!"
TEST_REVIEW_PASSWORD = "ReviewPass-B7MixedQuota-12345!"
TEST_GOOGLE_CLIENT_IDS = ("web-client.apps.googleusercontent.com",)
TEST_ALLOWLIST = frozenset({"alice@example.com", "bob@example.com"})
TEST_VERTEX_TOKEN = f"test-vertex-token-{uuid.uuid4().hex}"

VALID_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080">'
    '<rect id="bg" x="0" y="0" width="1080" height="1080" fill="#1E293B"/>'
    '<circle id="badge" cx="540" cy="420" r="180" fill="#F97316"/>'
    '<text id="headline" x="540" y="760" font-size="72" fill="#FFFFFF" text-anchor="middle">Peel Studio</text>'
    "</svg>"
)


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def _make_png(
    width: int = 48,
    height: int = 48,
    color: tuple[int, int, int, int] = (200, 100, 50, 255),
) -> bytes:
    img = Image.new("RGBA", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _make_jpeg(width: int = 32, height: int = 32) -> bytes:
    img = Image.new("RGB", (width, height), (30, 60, 90))
    buf = io.BytesIO()
    img.save(buf, format="JPEG")
    return buf.getvalue()


def _write_token_script(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        f"#!/bin/sh\nprintf '%s\\n' '{TEST_VERTEX_TOKEN}'\nexit 0\n",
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
            "sub": "sub-alice-b7-001",
            "email": "alice@example.com",
            "email_verified": True,
            "name": "Alice Creator",
        },
        "bob-google-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "sub-bob-b7-002",
            "email": "bob@example.com",
            "email_verified": True,
            "name": "Bob Creator",
        },
    }


def _make_settings(
    tmp_path: Path,
    *,
    unit_price_usd: float = 0.05,
    gcp_baseline_usd: float = 1.0,
    allowlist: frozenset[str] = TEST_ALLOWLIST,
) -> Settings:
    token_cmd = str(_write_token_script(tmp_path / "get-vertex-token.sh"))
    return Settings(
        review_username="peel-review",
        review_password_hash=hash_password(TEST_REVIEW_PASSWORD, algorithm="scrypt"),
        session_secret=TEST_SESSION_SECRET,
        google_oauth_client_ids=TEST_GOOGLE_CLIENT_IDS,
        beta_allowlist=allowlist,
        session_ttl_seconds=3600,
        rate_limit_max_attempts=500,
        rate_limit_window_seconds=60,
        ai_unit_price_usd=unit_price_usd,
        gcp_monthly_baseline_usd=gcp_baseline_usd,
        ai_quota_db_path=str(tmp_path / "b7_quota.db"),
        vertex_token_command=token_cmd,
    )


def _auth_header(client: TestClient, id_token: str) -> dict[str, str]:
    resp = client.post("/api/v1/auth/google", json={"id_token": id_token})
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


def _review_auth_header(client: TestClient) -> dict[str, str]:
    resp = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    )
    assert resp.status_code == 200, resp.text
    return {"Authorization": f"Bearer {resp.json()['access_token']}"}


def _wait_for_terminal(
    client: TestClient, headers: dict[str, str], job_id: str, timeout_s: float = 10.0
) -> dict[str, Any]:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        resp = client.get(f"/api/v1/generate/jobs/{job_id}", headers=headers)
        assert resp.status_code == 200, resp.text
        data = resp.json()
        if data["status"] in ("succeeded", "failed"):
            return data
        time.sleep(0.01)
    raise AssertionError(f"Job {job_id} did not reach terminal state in {timeout_s}s")


def _build_mode_aware_transport(
    call_counter: list[int],
    *,
    png_b64: str,
) -> httpx.MockTransport:
    """Mock Vertex transport that returns valid output for svg_layering, raster_decompose, and layer_edit."""

    def handler(request: httpx.Request) -> httpx.Response:
        call_counter.append(1)
        body = request.content.decode("utf-8", errors="ignore")
        if "Edit ONLY this single isolated graphic layer" in body:
            parts = [{"inlineData": {"mimeType": "image/png", "data": png_b64}}]
        elif "Decompose the uploaded image into 3 to 6 aligned PNG layers" in body:
            parts = [
                {"inlineData": {"mimeType": "image/png", "data": png_b64}},
                {"inlineData": {"mimeType": "image/png", "data": png_b64}},
                {"inlineData": {"mimeType": "image/png", "data": png_b64}},
            ]
        elif "Create a clean, layered editable SVG graphic" in body:
            parts = [
                {
                    "inlineData": {
                        "mimeType": "image/svg+xml",
                        "data": _b64(VALID_SVG.encode("utf-8")),
                    }
                },
                {"inlineData": {"mimeType": "image/png", "data": png_b64}},
            ]
        else:
            raise AssertionError(f"Unexpected Vertex request payload: {body[:200]}")
        return httpx.Response(
            200,
            json={"candidates": [{"content": {"parts": parts}}]},
        )

    return httpx.MockTransport(handler)


def _svg_payload(key: str, prompt: str = "Minimal geometric poster") -> dict[str, Any]:
    return {
        "idempotency_key": key,
        "mode": "svg_layering",
        "prompt": prompt,
        "aspect_ratio": "1:1",
    }


def _raster_payload(
    key: str, png_b64: str, prompt: str = "Separate foreground and background"
) -> dict[str, Any]:
    return {
        "idempotency_key": key,
        "mode": "raster_decompose",
        "prompt": prompt,
        "aspect_ratio": "1:1",
        "image_base64": png_b64,
        "image_mime_type": "image/png",
    }


def _layer_edit_payload(
    key: str, png_b64: str, prompt: str = "Make the jacket emerald green"
) -> dict[str, Any]:
    return {
        "idempotency_key": key,
        "mode": "layer_edit",
        "prompt": prompt,
        "aspect_ratio": "1:1",
        "image_base64": png_b64,
        "image_mime_type": "image/png",
        "target_project_id": "proj-b7-001",
        "target_layer_id": "layer-img-001",
        "target_layer_name": "Hero Subject",
    }


def test_mixed_mode_burn_down_replay_and_polling_zero_double_debit(
    tmp_path: Path,
) -> None:
    """Same user burns 1 call per unique generation across all 3 modes; replay & polling never debit."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    settings = _make_settings(tmp_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=_build_mode_aware_transport(vertex_calls, png_b64=png_b64),
        job_runner=BackgroundJobRunner(max_workers=2),
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        # 1. svg_layering (key-1) -> daily_used=1, daily_remaining=14, monthly_used=1
        r1 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_svg_payload("b7-key-0001"),
        )
        assert r1.status_code == 202, r1.text
        d1 = r1.json()
        assert d1["quota"]["daily_used"] == 1
        assert d1["quota"]["daily_limit"] == 15
        assert d1["quota"]["daily_remaining"] == 14
        assert d1["quota"]["monthly_used"] == 1
        assert d1["quota"]["monthly_limit"] == 100
        assert d1["quota"]["monthly_remaining"] == 99
        assert d1["quota"]["reset_at"].endswith("Z")
        fin1 = _wait_for_terminal(client, alice, d1["job_id"])
        assert fin1["status"] == "succeeded"
        assert len(vertex_calls) == 1

        # 2. layer_edit (key-2) -> daily_used=2, daily_remaining=13, monthly_used=2
        r2 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("b7-key-0002", png_b64, "Add warm sunset glow"),
        )
        assert r2.status_code == 202, r2.text
        d2 = r2.json()
        assert d2["quota"]["daily_used"] == 2
        assert d2["quota"]["daily_remaining"] == 13
        assert d2["quota"]["monthly_used"] == 2
        assert d2["quota"]["monthly_remaining"] == 98
        fin2 = _wait_for_terminal(client, alice, d2["job_id"])
        assert fin2["status"] == "succeeded"
        assert len(vertex_calls) == 2

        # 3. Second unique layer_edit (key-3) -> daily_used=3, daily_remaining=12, monthly_used=3
        r3 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("b7-key-0003", png_b64, "Switch to neon blue rim light"),
        )
        assert r3.status_code == 202, r3.text
        d3 = r3.json()
        assert d3["quota"]["daily_used"] == 3
        assert d3["quota"]["daily_remaining"] == 12
        assert d3["quota"]["monthly_used"] == 3
        assert d3["quota"]["monthly_remaining"] == 97
        fin3 = _wait_for_terminal(client, alice, d3["job_id"])
        assert fin3["status"] == "succeeded"
        assert len(vertex_calls) == 3

        # 4. Duplicate replay with same idempotency_key (key-2) -> same job_id, 0 extra Vertex calls, no debit
        replay = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("b7-key-0002", png_b64, "Add warm sunset glow"),
        )
        assert replay.status_code == 202, replay.text
        replay_data = replay.json()
        assert replay_data["job_id"] == d2["job_id"]
        assert replay_data["quota"]["daily_used"] == 3
        assert replay_data["quota"]["daily_remaining"] == 12
        assert replay_data["quota"]["monthly_used"] == 3
        assert replay_data["quota"]["monthly_remaining"] == 97
        assert len(vertex_calls) == 3

        # 5. Polling GET /jobs, GET /jobs/{id}, and GET /quota/status repeatedly never decrements quota
        for _ in range(3):
            list_resp = client.get("/api/v1/generate/jobs", headers=alice)
            assert list_resp.status_code == 200
            assert len(list_resp.json()["jobs"]) == 3

            detail_resp = client.get(
                f"/api/v1/generate/jobs/{d3['job_id']}", headers=alice
            )
            assert detail_resp.status_code == 200
            detail_q = detail_resp.json()["quota"]
            assert detail_q["daily_used"] == 3
            assert detail_q["daily_remaining"] == 12
            assert detail_q["monthly_used"] == 3
            assert detail_q["monthly_remaining"] == 97

            status_resp = client.get("/api/v1/quota/status", headers=alice)
            assert status_resp.status_code == 200
            sq = status_resp.json()
            assert sq["daily_used"] == 3
            assert sq["daily_remaining"] == 12
            assert sq["monthly_global_used"] == 3
            assert sq["monthly_remaining"] == 97

        assert len(vertex_calls) == 3

        # 6. raster_decompose (key-4) also shares the same reserve_generation counter
        r4 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_raster_payload("b7-key-0004", png_b64),
        )
        assert r4.status_code == 202, r4.text
        d4 = r4.json()
        assert d4["quota"]["daily_used"] == 4
        assert d4["quota"]["daily_remaining"] == 11
        assert d4["quota"]["monthly_used"] == 4
        assert d4["quota"]["monthly_remaining"] == 96
        fin4 = _wait_for_terminal(client, alice, d4["job_id"])
        assert fin4["status"] == "succeeded"
        assert len(vertex_calls) == 4


def test_second_user_independent_daily_quota_shared_monthly_counter(
    tmp_path: Path,
) -> None:
    """User B starts at 15/15 daily while decrementing the exact same shared monthly counter."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    settings = _make_settings(tmp_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=_build_mode_aware_transport(vertex_calls, png_b64=png_b64),
        job_runner=BackgroundJobRunner(max_workers=2),
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")
        bob = _auth_header(client, "bob-google-token")

        # Alice burns 2 calls (1 svg_layering + 1 layer_edit)
        a1 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_svg_payload("alice-key-001"),
        )
        assert a1.status_code == 202
        _wait_for_terminal(client, alice, a1.json()["job_id"])

        a2 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("alice-key-002", png_b64),
        )
        assert a2.status_code == 202
        assert a2.json()["quota"]["daily_used"] == 2
        assert a2.json()["quota"]["monthly_used"] == 2
        _wait_for_terminal(client, alice, a2.json()["job_id"])

        # Bob starts with full 15/15 daily allowance, but sees shared monthly_used=2
        bob_before = client.get("/api/v1/quota/status", headers=bob)
        assert bob_before.status_code == 200
        assert bob_before.json()["daily_used"] == 0
        assert bob_before.json()["daily_remaining"] == 15
        assert bob_before.json()["monthly_global_used"] == 2
        assert bob_before.json()["monthly_remaining"] == 98

        # Bob runs his first layer_edit -> daily 1/15 (14 remaining), shared monthly 3/100 (97 remaining)
        b1 = client.post(
            "/api/v1/generate/jobs",
            headers=bob,
            json=_layer_edit_payload("bob-key-001", png_b64, "Add studio softbox light"),
        )
        assert b1.status_code == 202, b1.text
        bq = b1.json()["quota"]
        assert bq["daily_used"] == 1
        assert bq["daily_remaining"] == 14
        assert bq["monthly_used"] == 3
        assert bq["monthly_remaining"] == 97
        _wait_for_terminal(client, bob, b1.json()["job_id"])

        # Alice's daily count is untouched (2/15), while shared monthly reflects Bob's call (3/100)
        alice_after = client.get("/api/v1/quota/status", headers=alice)
        assert alice_after.status_code == 200
        assert alice_after.json()["daily_used"] == 2
        assert alice_after.json()["daily_remaining"] == 13
        assert alice_after.json()["monthly_global_used"] == 3
        assert alice_after.json()["monthly_remaining"] == 97
        assert len(vertex_calls) == 3


def test_daily_exhaustion_15_mixed_calls_blocks_16th_layer_edit_before_vertex(
    tmp_path: Path,
) -> None:
    """10 svg_layering + 5 layer_edit exhausts daily cap; 16th layer_edit returns 429 with 0 provider calls."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    settings = _make_settings(tmp_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=_build_mode_aware_transport(vertex_calls, png_b64=png_b64),
        job_runner=BackgroundJobRunner(max_workers=2),
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        for i in range(1, 11):
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json=_svg_payload(f"daily-svg-{i:04d}", f"Poster concept {i}"),
            )
            assert resp.status_code == 202, resp.text
            assert resp.json()["quota"]["daily_used"] == i
            assert resp.json()["quota"]["daily_remaining"] == 15 - i
            _wait_for_terminal(client, alice, resp.json()["job_id"])

        for j in range(1, 6):
            expected_used = 10 + j
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json=_layer_edit_payload(
                    f"daily-edit-{j:04d}", png_b64, f"Refine lighting pass {j}"
                ),
            )
            assert resp.status_code == 202, resp.text
            assert resp.json()["quota"]["daily_used"] == expected_used
            assert resp.json()["quota"]["daily_remaining"] == 15 - expected_used
            _wait_for_terminal(client, alice, resp.json()["job_id"])

        assert len(vertex_calls) == 15

        # 16th call (layer_edit) MUST be blocked with 429 BEFORE calling Vertex
        blocked = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("daily-edit-0016", png_b64, "One too many"),
        )
        assert blocked.status_code == 429, blocked.text
        blocked_body = blocked.json()
        assert "Daily AI generation quota exceeded" in blocked_body["detail"]
        assert blocked_body["reset_at"].endswith("Z")
        assert len(vertex_calls) == 15

        # Quota remains cleanly at 15/15 daily and 15/100 monthly
        status_resp = client.get("/api/v1/quota/status", headers=alice)
        assert status_resp.status_code == 200
        assert status_resp.json()["daily_used"] == 15
        assert status_resp.json()["daily_remaining"] == 0
        assert status_resp.json()["monthly_global_used"] == 15
        assert status_resp.json()["generation_enabled"] is False


def test_monthly_budget_exhaustion_blocks_layer_edit_with_503_before_vertex(
    tmp_path: Path,
) -> None:
    """Shared <$20/mo budget ceiling (with baseline) blocks layer_edit with 503 and 0 provider calls."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    # $19.50 baseline + $0.20/call -> call 1 ($19.70) & call 2 ($19.90) allowed; call 3 ($20.10 >= $20) blocked
    settings = _make_settings(
        tmp_path,
        unit_price_usd=0.20,
        gcp_baseline_usd=19.50,
    )
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=_build_mode_aware_transport(vertex_calls, png_b64=png_b64),
        job_runner=BackgroundJobRunner(max_workers=2),
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")
        bob = _auth_header(client, "bob-google-token")

        # Call 1 (Alice, svg_layering) -> $19.70 < $20.00
        r1 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_svg_payload("budget-key-0001"),
        )
        assert r1.status_code == 202, r1.text
        assert r1.json()["quota"]["monthly_used"] == 1
        assert r1.json()["quota"]["monthly_remaining"] == 1
        _wait_for_terminal(client, alice, r1.json()["job_id"])

        # Call 2 (Bob, raster_decompose) -> $19.90 < $20.00
        r2 = client.post(
            "/api/v1/generate/jobs",
            headers=bob,
            json=_raster_payload("budget-key-0002", png_b64),
        )
        assert r2.status_code == 202, r2.text
        assert r2.json()["quota"]["monthly_used"] == 2
        assert r2.json()["quota"]["monthly_remaining"] == 0
        _wait_for_terminal(client, bob, r2.json()["job_id"])
        assert len(vertex_calls) == 2

        # Call 3 (Bob, layer_edit) -> $20.10 >= $20.00 -> 503 BEFORE Vertex, 0 debit
        r3 = client.post(
            "/api/v1/generate/jobs",
            headers=bob,
            json=_layer_edit_payload("budget-key-0003", png_b64),
        )
        assert r3.status_code == 503, r3.text
        assert "Monthly AI generation budget limit reached" in r3.json()["detail"]
        assert len(vertex_calls) == 2

        bob_status = client.get("/api/v1/quota/status", headers=bob).json()
        assert bob_status["daily_used"] == 1
        assert bob_status["monthly_global_used"] == 2
        assert bob_status["monthly_remaining"] == 0
        assert bob_status["generation_enabled"] is False


@pytest.mark.parametrize("failure_kind", ["provider_500", "timeout", "sanitization"])
def test_provider_failure_on_layer_edit_burns_quota_no_refund_and_new_key_burns_again(
    tmp_path: Path,
    failure_kind: str,
) -> None:
    """Failed layer_edit burns 1 daily + 1 monthly with zero refund; new deliberate key burns another 1."""
    png_b64 = _b64(_make_png())
    attempt = {"count": 0}

    def handler(request: httpx.Request) -> httpx.Response:
        attempt["count"] += 1
        if attempt["count"] == 1:
            if failure_kind == "provider_500":
                return httpx.Response(500, json={"error": {"message": "upstream failure"}})
            if failure_kind == "timeout":
                raise httpx.ReadTimeout("simulated upstream timeout", request=request)
            # Corrupt bytes trigger OutputImageSanitizationError
            bad_b64 = _b64(b"not-a-valid-png-payload")
            return httpx.Response(
                200,
                json={
                    "candidates": [
                        {
                            "content": {
                                "parts": [
                                    {"inlineData": {"mimeType": "image/png", "data": bad_b64}}
                                ]
                            }
                        }
                    ]
                },
            )
        return httpx.Response(
            200,
            json={
                "candidates": [
                    {
                        "content": {
                            "parts": [
                                {"inlineData": {"mimeType": "image/png", "data": png_b64}}
                            ]
                        }
                    }
                ]
            },
        )

    settings = _make_settings(tmp_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
        job_runner=BackgroundJobRunner(max_workers=1),
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        # 1. First layer_edit fails upstream -> still burns 1 daily + 1 monthly (no refund)
        r_fail = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("fail-edit-0001", png_b64, "First attempt"),
        )
        assert r_fail.status_code == 202, r_fail.text
        assert r_fail.json()["quota"]["daily_used"] == 1
        assert r_fail.json()["quota"]["monthly_used"] == 1

        fin_fail = _wait_for_terminal(client, alice, r_fail.json()["job_id"])
        assert fin_fail["status"] == "failed"
        assert attempt["count"] == 1

        # Confirm zero refund in both job detail and /quota/status
        assert fin_fail["quota"]["daily_used"] == 1
        assert fin_fail["quota"]["daily_remaining"] == 14
        assert fin_fail["quota"]["monthly_used"] == 1
        qs_after_fail = client.get("/api/v1/quota/status", headers=alice).json()
        assert qs_after_fail["daily_used"] == 1
        assert qs_after_fail["daily_remaining"] == 14
        assert qs_after_fail["monthly_global_used"] == 1

        # 2. Deliberate new prompt with a new idempotency_key burns another 1 call and succeeds
        r_ok = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("retry-edit-0002", png_b64, "Second deliberate prompt"),
        )
        assert r_ok.status_code == 202, r_ok.text
        assert r_ok.json()["quota"]["daily_used"] == 2
        assert r_ok.json()["quota"]["daily_remaining"] == 13
        assert r_ok.json()["quota"]["monthly_used"] == 2
        assert r_ok.json()["quota"]["monthly_remaining"] == 98

        fin_ok = _wait_for_terminal(client, alice, r_ok.json()["job_id"])
        assert fin_ok["status"] == "succeeded"
        assert attempt["count"] == 2


def test_zero_debit_on_invalid_payloads_auth_revocation_and_concurrency_limit(
    tmp_path: Path,
) -> None:
    """422 invalid inputs, 401/403 auth & revoked allowlist, and 429 concurrency never debit quota."""
    png_b64 = _b64(_make_png())
    jpeg_b64 = _b64(_make_jpeg())
    vertex_calls: list[int] = []

    gate = threading.Event()
    started = threading.Event()
    started_count = {"n": 0}
    started_lock = threading.Lock()

    def blocking_handler(request: httpx.Request) -> httpx.Response:
        vertex_calls.append(1)
        with started_lock:
            started_count["n"] += 1
            if started_count["n"] >= 2:
                started.set()
        gate.wait(timeout=5.0)
        return httpx.Response(
            200,
            json={
                "candidates": [
                    {
                        "content": {
                            "parts": [
                                {"inlineData": {"mimeType": "image/png", "data": png_b64}}
                            ]
                        }
                    }
                ]
            },
        )

    settings = _make_settings(tmp_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(blocking_handler),
        job_runner=BackgroundJobRunner(max_workers=2),
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")
        reviewer = _review_auth_header(client)

        # A. Invalid layer_edit payloads -> 422, 0 debit, 0 provider calls
        invalid_payloads = [
            # JPEG rejected for layer_edit
            {
                "idempotency_key": "-".join(["invalid", "jpeg", "0001"]),
                "mode": "layer_edit",
                "prompt": "Brighten",
                "aspect_ratio": "1:1",
                "image_base64": jpeg_b64,
                "image_mime_type": "image/jpeg",
            },
            # Missing image
            {
                "idempotency_key": "invalid-noimg-0002",
                "mode": "layer_edit",
                "prompt": "Brighten",
                "aspect_ratio": "1:1",
            },
            # Whitespace-only prompt
            {
                "idempotency_key": "-".join(["invalid", "empty", "0003"]),
                "mode": "layer_edit",
                "prompt": "    ",
                "aspect_ratio": "1:1",
                "image_base64": png_b64,
                "image_mime_type": "image/png",
            },
            # Missing idempotency_key
            {
                "mode": "layer_edit",
                "prompt": "Brighten",
                "aspect_ratio": "1:1",
                "image_base64": png_b64,
                "image_mime_type": "image/png",
            },
        ]
        for bad in invalid_payloads:
            resp = client.post("/api/v1/generate/jobs", headers=alice, json=bad)
            assert resp.status_code == 422, (bad, resp.text)

        # B. Unauthenticated -> 401; Reviewer demo -> 403
        unauth = client.post(
            "/api/v1/generate/jobs",
            json=_layer_edit_payload("unauth-key-0001", png_b64),
        )
        assert unauth.status_code == 401

        rev_resp = client.post(
            "/api/v1/generate/jobs",
            headers=reviewer,
            json=_layer_edit_payload("review-key-0001", png_b64),
        )
        assert rev_resp.status_code == 403

        # C. Revoked allowlist -> 403
        bob = _auth_header(client, "bob-google-token")
        app.state.settings = Settings(
            **{
                **settings.__dict__,
                "beta_allowlist": frozenset({"alice@example.com"}),
            }
        )
        revoked = client.post(
            "/api/v1/generate/jobs",
            headers=bob,
            json=_layer_edit_payload("revoked-key-0001", png_b64),
        )
        assert revoked.status_code == 403

        # Verify 0 debit and 0 Vertex calls after all rejections
        qs0 = client.get("/api/v1/quota/status", headers=alice).json()
        assert qs0["daily_used"] == 0
        assert qs0["monthly_global_used"] == 0
        assert len(vertex_calls) == 0

        # D. Bounded concurrency rejection (2 active per user -> 3rd gets 429 with 0 debit)
        c1 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("conc-key-0001", png_b64, "Pass 1"),
        )
        c2 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("conc-key-0002", png_b64, "Pass 2"),
        )
        assert c1.status_code == 202
        assert c2.status_code == 202
        assert started.wait(timeout=3.0)

        c3 = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json=_layer_edit_payload("conc-key-0003", png_b64, "Pass 3 blocked"),
        )
        assert c3.status_code == 429
        assert "Retry-After" in c3.headers

        # Release the 2 active jobs and wait for completion
        gate.set()
        _wait_for_terminal(client, alice, c1.json()["job_id"])
        _wait_for_terminal(client, alice, c2.json()["job_id"])

        # Only 2 debits and 2 provider calls occurred (3rd rejected before debit)
        qs2 = client.get("/api/v1/quota/status", headers=alice).json()
        assert qs2["daily_used"] == 2
        assert qs2["daily_remaining"] == 13
        assert qs2["monthly_global_used"] == 2
        assert len(vertex_calls) == 2
