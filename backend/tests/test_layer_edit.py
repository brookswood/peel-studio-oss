"""Comprehensive mocked pytest suite for Build 1.0 (6) single-image-layer AI Re-Prompt (`layer_edit`).

Zero live/paid provider calls are made: all Vertex HTTP requests use an injected
httpx.MockTransport and local temporary executable token scripts.
"""

from __future__ import annotations

import uuid

import base64
import io
import json
import logging
import sqlite3
import stat
import struct
import time
import zlib
from pathlib import Path
from typing import Any

import httpx
import pytest
from fastapi.testclient import TestClient
from PIL import Image

from app.config import DEFAULT_JOB_TTL_SECONDS, Settings
from app.google_auth import (
    GoogleTokenVerificationError,
    VerifiedGoogleIdentity,
    validate_google_claims,
)
from app.image_validation import (
    OutputImageSanitizationError,
    normalize_layer_edit_png,
)
from app.job_runner import BackgroundJobRunner
from app.job_store import SqliteJobStore
from app.main import create_app
from app.security import hash_password
from app.vertex_client import VERTEX_GENERATE_URL

TEST_SESSION_SECRET = "layer-edit-test-session-secret-at-least-32-chars-001!"
TEST_REVIEW_PASSWORD = "ReviewPass-LayerEdit-12345!"
TEST_GOOGLE_CLIENT_IDS = ("web-client.apps.googleusercontent.com",)
TEST_ALLOWLIST = frozenset({"alice@example.com", "bob@example.com"})
TEST_VERTEX_TOKEN = f"test-vertex-token-{uuid.uuid4().hex}"


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def _make_opaque_png(
    width: int = 64,
    height: int = 48,
    color: tuple[int, int, int] = (200, 100, 50),
    mode: str = "RGB",
) -> bytes:
    if mode == "RGBA":
        img = Image.new("RGBA", (width, height), (*color, 255))
    else:
        img = Image.new("RGB", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _make_cutout_png(
    width: int = 64,
    height: int = 48,
    subject_color: tuple[int, int, int, int] = (220, 40, 40, 255),
) -> bytes:
    """Create an RGBA PNG with transparent outer border (alpha=0) and opaque inner subject."""
    img = Image.new("RGBA", (width, height), (0, 0, 0, 0))
    for y in range(height // 4, (3 * height) // 4):
        for x in range(width // 4, (3 * width) // 4):
            img.putpixel((x, y), subject_color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _make_jpeg_bytes(width: int = 32, height: int = 32) -> bytes:
    img = Image.new("RGB", (width, height), (10, 20, 30))
    buf = io.BytesIO()
    img.save(buf, format="JPEG")
    return buf.getvalue()


def _make_fake_oversized_png_header(width: int = 5000, height: int = 5000) -> bytes:
    """Craft a minimal PNG with valid signature + IHDR declaring >4096x4096 dimensions."""
    ihdr_data = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    ihdr_crc = zlib.crc32(b"IHDR" + ihdr_data) & 0xFFFFFFFF
    ihdr_chunk = struct.pack(">I", 13) + b"IHDR" + ihdr_data + struct.pack(">I", ihdr_crc)
    iend_crc = zlib.crc32(b"IEND") & 0xFFFFFFFF
    iend_chunk = struct.pack(">I", 0) + b"IEND" + struct.pack(">I", iend_crc)
    return b"\x89PNG\r\n\x1a\n" + ihdr_chunk + iend_chunk


def _write_token_script(path: Path, *, token: str = TEST_VERTEX_TOKEN) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        f"#!/bin/sh\nprintf '%s\\n' '{token}'\nexit 0\n",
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
            "sub": "sub-alice-b6-001",
            "email": "alice@example.com",
            "email_verified": True,
            "name": "Alice Creator",
        },
        "bob-google-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "sub-bob-b6-002",
            "email": "bob@example.com",
            "email_verified": True,
            "name": "Bob Creator",
        },
    }


def _make_settings(
    tmp_path: Path,
    *,
    db_path: str | None = None,
    allowlist: frozenset[str] = TEST_ALLOWLIST,
) -> Settings:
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
        rate_limit_max_attempts=200,
        rate_limit_window_seconds=60,
        ai_unit_price_usd=0.07,
        gcp_monthly_baseline_usd=0.0,
        ai_quota_db_path=db_path,
        vertex_token_command=token_cmd,
        job_ttl_seconds=DEFAULT_JOB_TTL_SECONDS,
    )


def _build_client(
    tmp_path: Path,
    *,
    transport: httpx.BaseTransport,
    settings: Settings | None = None,
) -> tuple[TestClient, BackgroundJobRunner]:
    cfg = settings or _make_settings(tmp_path)
    job_runner = BackgroundJobRunner(max_workers=2)
    app = create_app(
        settings=cfg,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        job_runner=job_runner,
        vertex_transport=transport,
    )
    return TestClient(app), job_runner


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


def _poll_job_terminal(
    client: TestClient, token: str, job_id: str, *, timeout_s: float = 10.0
) -> dict[str, Any]:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        resp = client.get(
            f"/api/v1/generate/jobs/{job_id}",
            headers={"Authorization": f"Bearer {token}"},
        )
        assert resp.status_code == 200
        data = resp.json()
        if data["status"] in ("succeeded", "failed"):
            return data
        time.sleep(0.02)
    raise AssertionError(f"Job {job_id} did not reach terminal status in {timeout_s}s")


def _vertex_png_response(
    png_bytes: bytes,
    *,
    include_thought_and_tool_parts: bool = False,
) -> httpx.Response:
    parts: list[dict[str, Any]] = []
    if include_thought_and_tool_parts:
        parts.append(
            {
                "thought": True,
                "text": "Internal reasoning that must be skipped",
                "inlineData": {
                    "mimeType": "image/png",
                    "data": _b64(_make_opaque_png(16, 16, (1, 1, 1))),
                },
            }
        )
        parts.append(
            {
                "functionCall": {"name": "noop", "args": {}},
                "inlineData": {
                    "mimeType": "image/png",
                    "data": _b64(_make_opaque_png(16, 16, (2, 2, 2))),
                },
            }
        )
    parts.append(
        {
            "text": "Edited the single layer.",
            "thoughtSignature": "opaque-signature-ignored",
        }
    )
    parts.append(
        {
            "inlineData": {
                "mimeType": "image/png",
                "data": _b64(png_bytes),
            },
            "thoughtSignature": "opaque-img-signature-ignored",
        }
    )
    return httpx.Response(
        200,
        json={"candidates": [{"content": {"role": "model", "parts": parts}}]},
    )


# ---------------------------------------------------------------------------
# 1. Unit tests for normalize_layer_edit_png (RGBA alpha + registration + safety)
# ---------------------------------------------------------------------------


def test_normalize_layer_edit_png_preserves_cutout_alpha_when_model_flattens() -> None:
    orig_max_pixels = Image.MAX_IMAGE_PIXELS
    orig_png = _make_cutout_png(64, 48, (220, 40, 40, 255))
    # Model returns opaque RGB PNG (flattened background) with new blue color
    flattened_edited = _make_opaque_png(64, 48, (30, 90, 240), mode="RGB")

    out_bytes, out_w, out_h = normalize_layer_edit_png(
        flattened_edited, original_png_bytes=orig_png
    )

    assert Image.MAX_IMAGE_PIXELS == orig_max_pixels
    assert (out_w, out_h) == (64, 48)
    with Image.open(io.BytesIO(out_bytes)) as out_img:
        assert out_img.format == "PNG"
        assert out_img.mode == "RGBA"
        assert out_img.size == (64, 48)
        # Corner stays fully transparent (original cutout alpha preserved!)
        assert out_img.getpixel((0, 0))[3] == 0
        # Center subject keeps model's edited blue RGB + opaque alpha
        r, g, b, a = out_img.getpixel((32, 24))
        assert (r, g, b, a) == (30, 90, 240, 255)


def test_normalize_layer_edit_png_keeps_model_alpha_when_model_returns_transparency() -> None:
    orig_png = _make_cutout_png(64, 48, (220, 40, 40, 255))
    # Model returns genuine RGBA transparency with a different cutout shape
    model_img = Image.new("RGBA", (64, 48), (0, 0, 0, 0))
    model_img.putpixel((2, 2), (10, 200, 10, 255))  # pixel that was transparent in orig
    buf = io.BytesIO()
    model_img.save(buf, format="PNG")
    model_rgba_bytes = buf.getvalue()

    out_bytes, out_w, out_h = normalize_layer_edit_png(
        model_rgba_bytes, original_png_bytes=orig_png
    )

    assert (out_w, out_h) == (64, 48)
    with Image.open(io.BytesIO(out_bytes)) as out_img:
        assert out_img.mode == "RGBA"
        # Model's own alpha channel is preserved rather than overwritten by orig_alpha
        assert out_img.getpixel((2, 2)) == (10, 200, 10, 255)
        assert out_img.getpixel((32, 24))[3] == 0


def test_normalize_layer_edit_png_opaque_input_stays_rgba_exact_dims() -> None:
    orig_png = _make_opaque_png(80, 60, (100, 100, 100), mode="RGB")
    edited_png = _make_opaque_png(80, 60, (10, 220, 120), mode="RGB")

    out_bytes, out_w, out_h = normalize_layer_edit_png(
        edited_png, original_png_bytes=orig_png
    )

    assert (out_w, out_h) == (80, 60)
    with Image.open(io.BytesIO(out_bytes)) as out_img:
        assert out_img.mode == "RGBA"
        assert out_img.size == (80, 60)
        assert out_img.getpixel((0, 0)) == (10, 220, 120, 255)


def test_normalize_layer_edit_png_resizes_mismatched_dimensions_and_preserves_cutout() -> None:
    orig_png = _make_cutout_png(640, 480, (200, 50, 50, 255))
    # Model returns 1024x1024 flattened opaque PNG
    model_1024 = _make_opaque_png(1024, 1024, (40, 180, 240), mode="RGB")

    out_bytes, out_w, out_h = normalize_layer_edit_png(
        model_1024, original_png_bytes=orig_png
    )

    assert (out_w, out_h) == (640, 480)
    with Image.open(io.BytesIO(out_bytes)) as out_img:
        assert out_img.mode == "RGBA"
        assert out_img.size == (640, 480)
        assert out_img.getpixel((0, 0))[3] == 0
        assert out_img.getpixel((320, 240)) == (40, 180, 240, 255)


def test_normalize_layer_edit_png_rejects_corrupt_and_oversized_outputs_without_pillow_mutation() -> None:
    orig_max_pixels = Image.MAX_IMAGE_PIXELS
    orig_png = _make_opaque_png(32, 32)

    with pytest.raises(OutputImageSanitizationError):
        normalize_layer_edit_png(b"not-a-png", original_png_bytes=orig_png)

    with pytest.raises(OutputImageSanitizationError):
        normalize_layer_edit_png(
            _make_fake_oversized_png_header(5000, 5000),
            original_png_bytes=orig_png,
        )

    assert Image.MAX_IMAGE_PIXELS == orig_max_pixels


# ---------------------------------------------------------------------------
# 2. End-to-end mocked job flow: Vertex payload, targeting metadata, RGBA, logs
# ---------------------------------------------------------------------------


def test_layer_edit_job_vertex_payload_metadata_alpha_and_zero_secret_logs(
    tmp_path: Path, caplog: pytest.LogCaptureFixture
) -> None:
    orig_max_pixels = Image.MAX_IMAGE_PIXELS
    captured_requests: list[dict[str, Any]] = []
    input_png = _make_cutout_png(640, 480, (220, 40, 40, 255))
    input_b64 = _b64(input_png)
    # Model returns 1024x1024 flattened opaque PNG + thought/tool parts to skip
    model_output_png = _make_opaque_png(1024, 1024, (20, 130, 250), mode="RGB")

    def handler(request: httpx.Request) -> httpx.Response:
        captured_requests.append(
            {
                "url": str(request.url),
                "auth": request.headers.get("Authorization"),
                "body": json.loads(request.content.decode("utf-8")),
            }
        )
        return _vertex_png_response(
            model_output_png, include_thought_and_tool_parts=True
        )

    client, runner = _build_client(tmp_path, transport=httpx.MockTransport(handler))
    try:
        token = _login_google(client, "alice-google-token")
        prompt_secret = "Make the vintage car metallic cobalt blue SECRET_PROMPT_99"
        with caplog.at_level(logging.DEBUG):
            post_resp = client.post(
                "/api/v1/generate/jobs",
                headers={"Authorization": f"Bearer {token}"},
                json={
                    "idempotency_key": "layer-edit-job-0001",
                    "mode": "layer_edit",
                    "prompt": prompt_secret,
                    "aspect_ratio": "1:1",
                    "image_base64": input_b64,
                    "image_mime_type": "image/png",
                    "target_project_id": "proj-ai-1234",
                    "target_layer_id": "layer-subject-car",
                    "target_layer_name": "  Car  ",
                },
            )
            assert post_resp.status_code == 202
            summary = post_resp.json()
            assert summary["mode"] == "layer_edit"
            assert summary["has_upload"] is True
            assert summary["target_project_id"] == "proj-ai-1234"
            assert summary["target_layer_id"] == "layer-subject-car"
            assert summary["target_layer_name"] == "Car"
            assert summary["quota"]["daily_used"] == 1

            detail = _poll_job_terminal(client, token, summary["job_id"])
            assert detail["status"] == "succeeded"
            assert detail["layer_count"] == 1
            assert detail["target_project_id"] == "proj-ai-1234"
            assert detail["target_layer_id"] == "layer-subject-car"
            assert detail["target_layer_name"] == "Car"

            result = detail["result"]
            assert result is not None
            assert result["mode"] == "layer_edit"
            assert result["aspect_ratio"] == "1:1"
            assert result["canvas_width"] == 640
            assert result["canvas_height"] == 480
            assert result["svg_markup"] is None
            assert len(result["layers"]) == 1
            layer = result["layers"][0]
            assert layer["id"] == "layer-edit-1"
            assert layer["name"] == "Car"
            assert layer["type"] == "image"
            assert layer["width"] == 640.0
            assert layer["height"] == 480.0
            assert layer["image_png_base64"] == result["preview_png_base64"]

            # Verify decoded output PNG is 640x480 RGBA with preserved transparent cutout
            out_bytes = base64.b64decode(layer["image_png_base64"])
            with Image.open(io.BytesIO(out_bytes)) as out_img:
                assert out_img.format == "PNG"
                assert out_img.mode == "RGBA"
                assert out_img.size == (640, 480)
                assert out_img.getpixel((0, 0))[3] == 0
                assert out_img.getpixel((320, 240)) == (20, 130, 250, 255)

            # Verify GET /api/v1/generate/jobs also returns targeting metadata
            list_resp = client.get(
                "/api/v1/generate/jobs",
                headers={"Authorization": f"Bearer {token}"},
            )
            assert list_resp.status_code == 200
            listed = list_resp.json()["jobs"]
            assert len(listed) == 1
            assert listed[0]["target_project_id"] == "proj-ai-1234"
            assert listed[0]["target_layer_id"] == "layer-subject-car"
            assert listed[0]["target_layer_name"] == "Car"

        # Verify exact single Vertex v1 REST payload (zero retries)
        assert len(captured_requests) == 1
        req = captured_requests[0]
        assert req["url"] == VERTEX_GENERATE_URL
        assert req["auth"] == f"Bearer {TEST_VERTEX_TOKEN}"
        body = req["body"]
        gen_cfg = body["generationConfig"]
        assert gen_cfg["maxOutputTokens"] == 12000
        assert gen_cfg["responseModalities"] == ["TEXT", "IMAGE"]
        assert gen_cfg["imageConfig"] == {
            "imageSize": "1K",
            "imageOutputOptions": {"mimeType": "image/png"},
        }
        assert "task" not in gen_cfg["imageConfig"]
        assert "background" not in gen_cfg["imageConfig"]
        assert "aspectRatio" not in gen_cfg["imageConfig"]

        parts = body["contents"][0]["parts"]
        assert len(parts) == 2
        assert parts[0] == {
            "inlineData": {"mimeType": "image/png", "data": input_b64}
        }
        prompt_text = parts[1]["text"]
        assert "single isolated graphic layer" in prompt_text
        assert "transparent cutout" in prompt_text
        assert prompt_secret in prompt_text

        # Verify zero secret/prompt/base64 logging
        joined_logs = "\n".join(rec.getMessage() for rec in caplog.records)
        assert TEST_VERTEX_TOKEN not in joined_logs
        assert prompt_secret not in joined_logs
        assert input_b64[:40] not in joined_logs

        # Verify source upload PNG bytes are NOT persisted in SQLite generate_jobs
        db_path = tmp_path / "quota.db"
        conn = sqlite3.connect(str(db_path))
        try:
            row_text = str(conn.execute("SELECT * FROM generate_jobs").fetchall())
            assert input_b64[:64] not in row_text
        finally:
            conn.close()

        assert Image.MAX_IMAGE_PIXELS == orig_max_pixels
    finally:
        runner.shutdown(wait=True)


# ---------------------------------------------------------------------------
# 3. Seamless upgrade of an existing B5 SQLite database without target_* cols
# ---------------------------------------------------------------------------


def test_existing_b5_sqlite_schema_upgrades_idempotently(tmp_path: Path) -> None:
    db_path = tmp_path / "b5_existing.db"
    conn = sqlite3.connect(str(db_path))
    try:
        # Exact B5 generate_jobs schema without target_project_id/target_layer_id/target_layer_name
        conn.execute(
            """
            CREATE TABLE generate_jobs (
                job_id TEXT PRIMARY KEY,
                user_id TEXT NOT NULL,
                idempotency_key TEXT NOT NULL,
                status TEXT NOT NULL,
                mode TEXT NOT NULL,
                aspect_ratio TEXT NOT NULL,
                prompt_preview TEXT NOT NULL,
                style_preset TEXT,
                has_upload INTEGER NOT NULL DEFAULT 0,
                created_at TEXT NOT NULL,
                updated_at TEXT NOT NULL,
                started_at TEXT,
                completed_at TEXT,
                expires_at TEXT NOT NULL,
                duration_ms INTEGER,
                layer_count INTEGER,
                error_code TEXT,
                error_message TEXT,
                result_json TEXT,
                UNIQUE(user_id, idempotency_key)
            )
            """
        )
        conn.execute(
            """
            INSERT INTO generate_jobs (
                job_id, user_id, idempotency_key, status, mode, aspect_ratio,
                prompt_preview, style_preset, has_upload,
                created_at, updated_at, started_at, completed_at, expires_at,
                duration_ms, layer_count, error_code, error_message, result_json
            )
            VALUES (
                'job_legacy_b5', 'google:sub-alice-b6-001', 'legacy-b5-key-0001',
                'succeeded', 'svg_layering', '1:1', 'Legacy B5 prompt', NULL, 0,
                '2026-12-24T00:00:00Z', '2026-12-24T00:00:05Z',
                '2026-12-24T00:00:01Z', '2026-12-24T00:00:05Z',
                '2099-01-01T00:00:00Z', 4000, 3, NULL, NULL, NULL
            )
            """
        )
        conn.commit()
    finally:
        conn.close()

    # Initialize SqliteJobStore against the existing B5 DB (and initialize a second time to verify idempotency)
    store1 = SqliteJobStore(db_path=str(db_path))
    store2 = SqliteJobStore(db_path=str(db_path))

    conn = sqlite3.connect(str(db_path))
    try:
        cols = {row[1] for row in conn.execute("PRAGMA table_info(generate_jobs)").fetchall()}
        assert "target_project_id" in cols
        assert "target_layer_id" in cols
        assert "target_layer_name" in cols
    finally:
        conn.close()

    # Legacy B5 row still reads cleanly with None targeting metadata
    legacy = store1.get_job(job_id="job_legacy_b5", user_id="google:sub-alice-b6-001")
    assert legacy is not None
    assert legacy.target_project_id is None
    assert legacy.target_layer_id is None
    assert legacy.target_layer_name is None

    # New B6 layer_edit job persists targeting metadata in the upgraded DB
    record, _, created = store2.create_or_get_job(
        user_id="google:sub-alice-b6-001",
        idempotency_key="upgraded-b6-key-0001",
        mode="layer_edit",
        aspect_ratio="1:1",
        prompt_preview="Make it gold",
        style_preset=None,
        has_upload=True,
        target_project_id="proj-b6-1",
        target_layer_id="layer-b6-1",
        target_layer_name="Badge",
        reserve_quota_fn=lambda: "ok",
    )
    assert created is True
    fetched = store2.get_job(job_id=record.job_id, user_id="google:sub-alice-b6-001")
    assert fetched is not None
    assert fetched.target_project_id == "proj-b6-1"
    assert fetched.target_layer_id == "layer-b6-1"
    assert fetched.target_layer_name == "Badge"


# ---------------------------------------------------------------------------
# 4. Validation, Auth, Isolation, Idempotency, and Provider Failure Tests
# ---------------------------------------------------------------------------


def test_layer_edit_validation_rejects_bad_inputs_before_quota_debit(
    tmp_path: Path,
) -> None:
    call_count = 0

    def handler(_request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return _vertex_png_response(_make_opaque_png(32, 32))

    client, runner = _build_client(tmp_path, transport=httpx.MockTransport(handler))
    try:
        token = _login_google(client, "alice-google-token")
        valid_png_b64 = _b64(_make_opaque_png(32, 32))
        valid_jpg_b64 = _b64(_make_jpeg_bytes(32, 32))

        # Missing image -> 422
        r1 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "bad-layer-edit-0001",
                "mode": "layer_edit",
                "prompt": "Recolor layer",
                "aspect_ratio": "1:1",
            },
        )
        assert r1.status_code == 422

        # JPEG image -> 422
        r2 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "bad-layer-edit-0002",
                "mode": "layer_edit",
                "prompt": "Recolor layer",
                "aspect_ratio": "1:1",
                "image_base64": valid_jpg_b64,
                "image_mime_type": "image/jpeg",
            },
        )
        assert r2.status_code == 422

        # Invalid PNG magic bytes -> 422
        r3 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "bad-layer-edit-0003",
                "mode": "layer_edit",
                "prompt": "Recolor layer",
                "aspect_ratio": "1:1",
                "image_base64": valid_jpg_b64,
                "image_mime_type": "image/png",
            },
        )
        assert r3.status_code == 422

        # Invalid target_project_id -> 422
        r4 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "bad-layer-edit-0004",
                "mode": "layer_edit",
                "prompt": "Recolor layer",
                "aspect_ratio": "1:1",
                "image_base64": valid_png_b64,
                "image_mime_type": "image/png",
                "target_project_id": "invalid/project id!",
            },
        )
        assert r4.status_code == 422

        # Invalid target_layer_id -> 422
        r5 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "bad-layer-edit-0005",
                "mode": "layer_edit",
                "prompt": "Recolor layer",
                "aspect_ratio": "1:1",
                "image_base64": valid_png_b64,
                "image_mime_type": "image/png",
                "target_layer_id": "bad layer/id",
            },
        )
        assert r5.status_code == 422

        # Whitespace-only prompt -> 422
        r6 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "bad-layer-edit-0006",
                "mode": "layer_edit",
                "prompt": "    ",
                "aspect_ratio": "1:1",
                "image_base64": valid_png_b64,
                "image_mime_type": "image/png",
            },
        )
        assert r6.status_code == 422

        # Confirm zero quota debit and zero Vertex calls
        quota_resp = client.get(
            "/api/v1/quota/status",
            headers={"Authorization": f"Bearer {token}"},
        )
        assert quota_resp.status_code == 200
        assert quota_resp.json()["daily_used"] == 0
        assert call_count == 0
    finally:
        runner.shutdown(wait=True)


def test_layer_edit_auth_allowlist_isolation_and_idempotency(tmp_path: Path) -> None:
    call_count = 0

    def handler(_request: httpx.Request) -> httpx.Response:
        nonlocal call_count
        call_count += 1
        return _vertex_png_response(_make_opaque_png(32, 32, (0, 200, 100)))

    cfg = _make_settings(tmp_path)
    client, runner = _build_client(
        tmp_path, transport=httpx.MockTransport(handler), settings=cfg
    )
    try:
        png_b64 = _b64(_make_opaque_png(32, 32))
        body = {
            "idempotency_key": "idem-layer-edit-0001",
            "mode": "layer_edit",
            "prompt": "Turn green",
            "aspect_ratio": "1:1",
            "image_base64": png_b64,
            "image_mime_type": "image/png",
            "target_project_id": "proj-alice-1",
            "target_layer_id": "layer-alice-1",
            "target_layer_name": "Icon",
        }

        # Reviewer demo -> 403
        review_token = _login_review(client)
        r_rev = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {review_token}"},
            json=body,
        )
        assert r_rev.status_code == 403

        # Alice creates job + replays idempotently
        alice_token = _login_google(client, "alice-google-token")
        bob_token = _login_google(client, "bob-google-token")

        first = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {alice_token}"},
            json=body,
        )
        assert first.status_code == 202
        job_id = first.json()["job_id"]

        replay = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {alice_token}"},
            json=body,
        )
        assert replay.status_code == 202
        assert replay.json()["job_id"] == job_id

        detail = _poll_job_terminal(client, alice_token, job_id)
        assert detail["status"] == "succeeded"
        assert call_count == 1

        quota_resp = client.get(
            "/api/v1/quota/status",
            headers={"Authorization": f"Bearer {alice_token}"},
        )
        assert quota_resp.json()["daily_used"] == 1

        # User B cannot fetch or list User A's layer_edit job -> 404
        bob_get = client.get(
            f"/api/v1/generate/jobs/{job_id}",
            headers={"Authorization": f"Bearer {bob_token}"},
        )
        assert bob_get.status_code == 404

        bob_list = client.get(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {bob_token}"},
        )
        assert bob_list.status_code == 200
        assert bob_list.json()["jobs"] == []

        # Revoked allowlist -> 403 with zero debit
        client.app.state.settings = Settings(
            review_username=cfg.review_username,
            review_password_hash=cfg.review_password_hash,
            session_secret=cfg.session_secret,
            google_oauth_client_ids=cfg.google_oauth_client_ids,
            beta_allowlist=frozenset({"bob@example.com"}),
            session_ttl_seconds=cfg.session_ttl_seconds,
            rate_limit_max_attempts=cfg.rate_limit_max_attempts,
            rate_limit_window_seconds=cfg.rate_limit_window_seconds,
            ai_unit_price_usd=cfg.ai_unit_price_usd,
            gcp_monthly_baseline_usd=cfg.gcp_monthly_baseline_usd,
            ai_quota_db_path=cfg.ai_quota_db_path,
            vertex_token_command=cfg.vertex_token_command,
            job_ttl_seconds=cfg.job_ttl_seconds,
        )
        revoked_resp = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {alice_token}"},
            json={**body, "idempotency_key": "revoked-layer-edit-0002"},
        )
        assert revoked_resp.status_code == 403
        assert call_count == 1
    finally:
        runner.shutdown(wait=True)


def test_layer_edit_corrupt_output_returns_sanitization_error_and_file_data_rejected(
    tmp_path: Path,
) -> None:
    responses = [
        # First job: corrupt PNG bytes -> sanitization_error
        httpx.Response(
            200,
            json={
                "candidates": [
                    {
                        "content": {
                            "role": "model",
                            "parts": [
                                {
                                    "inlineData": {
                                        "mimeType": "image/png",
                                        "data": _b64(b"corrupt-png-payload"),
                                    }
                                }
                            ],
                        }
                    }
                ]
            },
        ),
        # Second job: fileData storage URI -> rejected (provider_error)
        httpx.Response(
            200,
            json={
                "candidates": [
                    {
                        "content": {
                            "role": "model",
                            "parts": [
                                {
                                    "fileData": {
                                        "mimeType": "image/png",
                                        "fileUri": "gs://bucket/forbidden.png",
                                    }
                                }
                            ],
                        }
                    }
                ]
            },
        ),
    ]
    call_idx = 0

    def handler(_request: httpx.Request) -> httpx.Response:
        nonlocal call_idx
        resp = responses[call_idx]
        call_idx += 1
        return resp

    client, runner = _build_client(tmp_path, transport=httpx.MockTransport(handler))
    try:
        token = _login_google(client, "alice-google-token")
        png_b64 = _b64(_make_opaque_png(32, 32))

        r1 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "corrupt-out-edit-0001",
                "mode": "layer_edit",
                "prompt": "Make it shiny",
                "aspect_ratio": "1:1",
                "image_base64": png_b64,
                "image_mime_type": "image/png",
            },
        )
        assert r1.status_code == 202
        d1 = _poll_job_terminal(client, token, r1.json()["job_id"])
        assert d1["status"] == "failed"
        assert d1["error_code"] == "sanitization_error"
        assert d1["result"] is None

        r2 = client.post(
            "/api/v1/generate/jobs",
            headers={"Authorization": f"Bearer {token}"},
            json={
                "idempotency_key": "filedata-out-edit-0002",
                "mode": "layer_edit",
                "prompt": "Make it matte",
                "aspect_ratio": "1:1",
                "image_base64": png_b64,
                "image_mime_type": "image/png",
            },
        )
        assert r2.status_code == 202
        d2 = _poll_job_terminal(client, token, r2.json()["job_id"])
        assert d2["status"] == "failed"
        assert d2["error_code"] == "provider_error"
        assert call_idx == 2
    finally:
        runner.shutdown(wait=True)
