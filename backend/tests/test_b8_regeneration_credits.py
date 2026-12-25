"""Mocked pytest suite for Build 1.0 (8) AI regeneration & credit burn-down invariants.

Verifies that every new generation, identical-prompt regeneration, upload re-peel,
layer re-prompt, or fresh-key retry consumes exactly 1 daily credit + 1 shared monthly
credit (never cached or free), while idempotent replays and status polling debit 0 credits,
and daily (429) or shared monthly (503) exhaustion blocks before any Vertex AI call.

Zero live/paid API calls are made: all Vertex HTTP requests use `httpx.MockTransport`
and a temporary local token script.
"""

from __future__ import annotations

import uuid

import base64
import io
import stat
import time
from pathlib import Path
from typing import Any

import httpx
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

TEST_SESSION_SECRET = "b8-regen-credits-session-secret-at-least-32-chars!"
TEST_REVIEW_PASSWORD = "ReviewPass-B8RegenCredits-12345!"
TEST_GOOGLE_CLIENT_IDS = ("web-client.apps.googleusercontent.com",)
TEST_ALLOWLIST = frozenset({"alice@example.com", "bob@example.com"})
TEST_VERTEX_TOKEN = f"test-vertex-token-{uuid.uuid4().hex}"

VALID_SVG = (
    '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080">'
    '<rect id="bg" x="0" y="0" width="1080" height="1080" fill="#1E293B"/>'
    '<circle id="badge" cx="540" cy="420" r="180" fill="#F5B800"/>'
    '<text id="headline" x="540" y="760" font-size="72" fill="#FFFFFF" '
    'text-anchor="middle">Peel Studio</text>'
    "</svg>"
)


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def _make_png(
    width: int = 48,
    height: int = 48,
    color: tuple[int, int, int, int] = (245, 184, 0, 255),
) -> bytes:
    img = Image.new("RGBA", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _write_token_script(path: Path) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        f"#!/bin/sh\nprintf '%s\\n' '{TEST_VERTEX_TOKEN}'\nexit 0\n",
        encoding="utf-8",
    )
    path.chmod(stat.S_IRWXU)
    return path


class _FakeGoogleTokenVerifier:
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
            "sub": "sub-alice-b8-001",
            "email": "alice@example.com",
            "email_verified": True,
            "name": "Alice Creator",
        },
        "bob-google-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "sub-bob-b8-002",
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
) -> Settings:
    token_cmd = str(_write_token_script(tmp_path / "get-vertex-token.sh"))
    return Settings(
        review_username="peel-review",
        review_password_hash=hash_password(TEST_REVIEW_PASSWORD, algorithm="scrypt"),
        session_secret=TEST_SESSION_SECRET,
        google_oauth_client_ids=TEST_GOOGLE_CLIENT_IDS,
        beta_allowlist=TEST_ALLOWLIST,
        session_ttl_seconds=3600,
        rate_limit_max_attempts=500,
        rate_limit_window_seconds=60,
        ai_unit_price_usd=unit_price_usd,
        gcp_monthly_baseline_usd=gcp_baseline_usd,
        ai_quota_db_path=str(tmp_path / "b8_regen_quota.db"),
        vertex_token_command=token_cmd,
    )


def _auth_header(client: TestClient, id_token: str) -> dict[str, str]:
    resp = client.post("/api/v1/auth/google", json={"id_token": id_token})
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
    """Mock Vertex transport returning valid payloads for all 3 generation modes."""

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


def _create_test_app(
    tmp_path: Path,
    vertex_calls: list[int],
    *,
    png_b64: str,
    unit_price_usd: float = 0.05,
    gcp_baseline_usd: float = 1.0,
) -> Any:
    settings = _make_settings(
        tmp_path,
        unit_price_usd=unit_price_usd,
        gcp_baseline_usd=gcp_baseline_usd,
    )
    return create_app(
        settings=settings,
        google_verifier=_FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=_build_mode_aware_transport(vertex_calls, png_b64=png_b64),
        job_runner=BackgroundJobRunner(max_workers=2),
    )


def test_same_prompt_svg_layering_regeneration_debits_every_fresh_key(
    tmp_path: Path,
) -> None:
    """Identical-prompt svg_layering regeneration with fresh keys debits 1 daily + 1 shared monthly each time."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    app = _create_test_app(tmp_path, vertex_calls, png_b64=png_b64)

    identical_prompt = "Bold geometric coffee shop promo card with warm gold badge"
    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        job_ids: list[str] = []
        for idx in range(1, 4):
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json={
                    "idempotency_key": f"b8-svg-regen-000{idx}",
                    "mode": "svg_layering",
                    "prompt": identical_prompt,
                    "aspect_ratio": "1:1",
                    "style_preset": "studio_clean",
                },
            )
            assert resp.status_code == 202, resp.text
            data = resp.json()
            assert data["quota"]["daily_used"] == idx
            assert data["quota"]["daily_limit"] == 15
            assert data["quota"]["daily_remaining"] == 15 - idx
            assert data["quota"]["monthly_used"] == idx
            assert data["quota"]["monthly_limit"] == 100
            assert data["quota"]["monthly_remaining"] == 100 - idx
            job_ids.append(data["job_id"])

            terminal = _wait_for_terminal(client, alice, data["job_id"])
            assert terminal["status"] == "succeeded"

        assert len(set(job_ids)) == 3
        assert len(vertex_calls) == 3

        status_resp = client.get("/api/v1/quota/status", headers=alice)
        assert status_resp.status_code == 200
        q = status_resp.json()
        assert q["daily_used"] == 3
        assert q["daily_remaining"] == 12
        assert q["monthly_global_used"] == 3
        assert q["monthly_remaining"] == 97


def test_same_image_raster_decompose_repeel_debits_every_fresh_key(
    tmp_path: Path,
) -> None:
    """Re-peeling the exact same uploaded PNG with a fresh key debits 1 daily + 1 shared monthly each time."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    app = _create_test_app(tmp_path, vertex_calls, png_b64=png_b64)

    identical_prompt = "Separate foreground subject and background into aligned PNG layers"
    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        job_ids: list[str] = []
        for idx in range(1, 4):
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json={
                    "idempotency_key": f"b8-peel-regen-000{idx}",
                    "mode": "raster_decompose",
                    "prompt": identical_prompt,
                    "aspect_ratio": "1:1",
                    "image_base64": png_b64,
                    "image_mime_type": "image/png",
                },
            )
            assert resp.status_code == 202, resp.text
            data = resp.json()
            assert data["quota"]["daily_used"] == idx
            assert data["quota"]["daily_remaining"] == 15 - idx
            assert data["quota"]["monthly_used"] == idx
            assert data["quota"]["monthly_remaining"] == 100 - idx
            job_ids.append(data["job_id"])

            terminal = _wait_for_terminal(client, alice, data["job_id"])
            assert terminal["status"] == "succeeded"

        assert len(set(job_ids)) == 3
        assert len(vertex_calls) == 3


def test_same_prompt_and_png_layer_edit_regeneration_debits_every_fresh_key(
    tmp_path: Path,
) -> None:
    """Re-running layer_edit with identical prompt + PNG + target layer and fresh key debits every time."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    app = _create_test_app(tmp_path, vertex_calls, png_b64=png_b64)

    identical_prompt = "Recolor the jacket to warm emerald green with crisp rim light"
    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        job_ids: list[str] = []
        for idx in range(1, 4):
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json={
                    "idempotency_key": f"b8-layer-edit-regen-000{idx}",
                    "mode": "layer_edit",
                    "prompt": identical_prompt,
                    "aspect_ratio": "1:1",
                    "image_base64": png_b64,
                    "image_mime_type": "image/png",
                    "target_project_id": "proj-b8-001",
                    "target_layer_id": "layer-hero-001",
                    "target_layer_name": "Hero Subject",
                },
            )
            assert resp.status_code == 202, resp.text
            data = resp.json()
            assert data["quota"]["daily_used"] == idx
            assert data["quota"]["daily_remaining"] == 15 - idx
            assert data["quota"]["monthly_used"] == idx
            assert data["quota"]["monthly_remaining"] == 100 - idx
            job_ids.append(data["job_id"])

            terminal = _wait_for_terminal(client, alice, data["job_id"])
            assert terminal["status"] == "succeeded"

        assert len(set(job_ids)) == 3
        assert len(vertex_calls) == 3


def test_idempotency_replay_and_polling_debit_zero_credits(
    tmp_path: Path,
) -> None:
    """Replaying the same idempotency_key returns existing job_id with 0 extra debit/Vertex calls; polling debits 0."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    app = _create_test_app(tmp_path, vertex_calls, png_b64=png_b64)

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        payload = {
            "idempotency_key": "-".join(["b8", "idempotent", "key", "0001"]),
            "mode": "svg_layering",
            "prompt": "Minimal warm geometric studio badge",
            "aspect_ratio": "1:1",
        }
        first = client.post("/api/v1/generate/jobs", headers=alice, json=payload)
        assert first.status_code == 202, first.text
        first_data = first.json()
        assert first_data["quota"]["daily_used"] == 1
        assert first_data["quota"]["monthly_used"] == 1

        terminal = _wait_for_terminal(client, alice, first_data["job_id"])
        assert terminal["status"] == "succeeded"
        assert len(vertex_calls) == 1

        # Replay exact same idempotency_key multiple times -> same job_id, 0 extra debit, 0 extra Vertex calls
        for _ in range(3):
            replay = client.post("/api/v1/generate/jobs", headers=alice, json=payload)
            assert replay.status_code == 202, replay.text
            replay_data = replay.json()
            assert replay_data["job_id"] == first_data["job_id"]
            assert replay_data["quota"]["daily_used"] == 1
            assert replay_data["quota"]["daily_remaining"] == 14
            assert replay_data["quota"]["monthly_used"] == 1
            assert replay_data["quota"]["monthly_remaining"] == 99

        assert len(vertex_calls) == 1

        # Repeated polling across all read endpoints debits 0 credits
        for _ in range(4):
            list_resp = client.get("/api/v1/generate/jobs", headers=alice)
            assert list_resp.status_code == 200
            detail_resp = client.get(
                f"/api/v1/generate/jobs/{first_data['job_id']}", headers=alice
            )
            assert detail_resp.status_code == 200
            quota_resp = client.get("/api/v1/quota/status", headers=alice)
            assert quota_resp.status_code == 200
            q = quota_resp.json()
            assert q["daily_used"] == 1
            assert q["daily_remaining"] == 14
            assert q["monthly_global_used"] == 1
            assert q["monthly_remaining"] == 99

        assert len(vertex_calls) == 1


def test_daily_exhaustion_returns_429_before_calling_vertex(
    tmp_path: Path,
) -> None:
    """After 15/day generations, the 16th attempt (including identical-prompt regen) returns 429 with 0 Vertex calls."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    app = _create_test_app(tmp_path, vertex_calls, png_b64=png_b64)

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")

        for idx in range(1, 16):
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json={
                    "idempotency_key": f"b8-daily-cap-{idx:04d}",
                    "mode": "svg_layering",
                    "prompt": "Daily cap test graphic",
                    "aspect_ratio": "1:1",
                },
            )
            assert resp.status_code == 202, resp.text
            terminal = _wait_for_terminal(client, alice, resp.json()["job_id"])
            assert terminal["status"] == "succeeded"

        assert len(vertex_calls) == 15

        blocked = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json={
                "idempotency_key": "-".join(["b8", "daily", "cap", "0016"]),
                "mode": "svg_layering",
                "prompt": "Daily cap test graphic",
                "aspect_ratio": "1:1",
            },
        )
        assert blocked.status_code == 429, blocked.text
        assert "reset_at" in blocked.json()
        # Vertex was NOT called for the blocked 16th attempt
        assert len(vertex_calls) == 15

        q = client.get("/api/v1/quota/status", headers=alice).json()
        assert q["daily_used"] == 15
        assert q["daily_remaining"] == 0
        assert q["monthly_global_used"] == 15
        assert q["generation_enabled"] is False


def test_shared_monthly_budget_exhaustion_returns_503_before_calling_vertex(
    tmp_path: Path,
) -> None:
    """When shared monthly budget (<$20/mo) is exhausted, new generation/regen returns 503 before calling Vertex."""
    png_b64 = _b64(_make_png())
    vertex_calls: list[int] = []
    # $19.00 baseline + $0.30/unit => max 3 units before reaching $20.00 hard monthly cap
    app = _create_test_app(
        tmp_path,
        vertex_calls,
        png_b64=png_b64,
        unit_price_usd=0.30,
        gcp_baseline_usd=19.0,
    )

    with TestClient(app) as client:
        alice = _auth_header(client, "alice-google-token")
        bob = _auth_header(client, "bob-google-token")

        # Alice burns 2 shared monthly credits
        for idx in range(1, 3):
            resp = client.post(
                "/api/v1/generate/jobs",
                headers=alice,
                json={
                    "idempotency_key": f"b8-monthly-alice-{idx:04d}",
                    "mode": "svg_layering",
                    "prompt": "Shared pool test poster",
                    "aspect_ratio": "1:1",
                },
            )
            assert resp.status_code == 202, resp.text
            terminal = _wait_for_terminal(client, alice, resp.json()["job_id"])
            assert terminal["status"] == "succeeded"

        # Bob burns the 3rd (final) shared monthly credit
        r3 = client.post(
            "/api/v1/generate/jobs",
            headers=bob,
            json={
                "idempotency_key": "b8-monthly-bob-0001",
                "mode": "raster_decompose",
                "prompt": "Peel poster layers",
                "aspect_ratio": "1:1",
                "image_base64": png_b64,
                "image_mime_type": "image/png",
            },
        )
        assert r3.status_code == 202, r3.text
        assert r3.json()["quota"]["monthly_remaining"] == 0
        assert _wait_for_terminal(client, bob, r3.json()["job_id"])["status"] == "succeeded"
        assert len(vertex_calls) == 3

        # Next attempt by Alice (even with plenty of daily credits left) -> 503 BEFORE Vertex
        blocked = client.post(
            "/api/v1/generate/jobs",
            headers=alice,
            json={
                "idempotency_key": "-".join(["b8", "monthly", "alice", "0003"]),
                "mode": "layer_edit",
                "prompt": "Add warm highlight",
                "aspect_ratio": "1:1",
                "image_base64": png_b64,
                "image_mime_type": "image/png",
                "target_project_id": "proj-b8-002",
                "target_layer_id": "layer-001",
                "target_layer_name": "Hero",
            },
        )
        assert blocked.status_code == 503, blocked.text
        assert len(vertex_calls) == 3

        q = client.get("/api/v1/quota/status", headers=alice).json()
        assert q["monthly_remaining"] == 0
        assert q["generation_enabled"] is False
