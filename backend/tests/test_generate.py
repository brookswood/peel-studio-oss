"""Comprehensive mocked pytest suite for POST /api/v1/generate & SQLite quota.

Zero live/paid provider calls are made: all Vertex HTTP requests use an injected
httpx.MockTransport and local temporary executable token scripts.
"""

from __future__ import annotations

import uuid

import base64
import io
import json
import logging
import os
import re
import stat
import struct
import zlib
from datetime import datetime, timezone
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
from app.image_validation import (
    ImageValidationError,
    normalize_embedded_image_to_png,
    normalize_output_png_to_rgba,
)
from app.main import create_app
from app.quota import OptionBQuotaGuard
from app.quota_store import SqliteQuotaStore
from app.security import SessionManager, SlidingWindowRateLimiter, hash_password
from app.svg_sanitizer import SvgSanitizationError, sanitize_and_extract_svg
from app.vertex_client import (
    MAX_VERTEX_RESPONSE_BYTES,
    VERTEX_GENERATE_URL,
    VERTEX_TIMEOUT_SECONDS,
    SubprocessTokenProvider,
    VertexConfigError,
    VertexGenerateClient,
    VertexResponseError,
    validate_token_command,
)

TEST_SESSION_SECRET = "generate-test-session-secret-with-at-least-32-chars!"
TEST_REVIEW_PASSWORD = "ReviewPass-GenerateTests-12345!"
TEST_GOOGLE_CLIENT_IDS = ("web-client.apps.googleusercontent.com",)
TEST_ALLOWLIST = frozenset({"alice@example.com", "bob@example.com"})


# ---------------------------------------------------------------------------
# Helpers: synthetic PNG/JPEG generators, fake Google verifier, token scripts
# ---------------------------------------------------------------------------


def _make_png_bytes(
    width: int = 32,
    height: int = 32,
    color: tuple[int, int, int, int] = (200, 120, 60, 255),
) -> bytes:
    img = Image.new("RGBA", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return buf.getvalue()


def _make_jpeg_bytes(
    width: int = 64,
    height: int = 64,
    color: tuple[int, int, int] = (240, 232, 220),
) -> bytes:
    img = Image.new("RGB", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=85)
    return buf.getvalue()


def _make_fake_png_header_only(width: int, height: int) -> bytes:
    """Create a tiny valid-magic PNG with arbitrary IHDR width/height (for bound tests)."""
    ihdr_data = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    ihdr_crc = zlib.crc32(b"IHDR" + ihdr_data) & 0xFFFFFFFF
    ihdr = struct.pack(">I", 13) + b"IHDR" + ihdr_data + struct.pack(">I", ihdr_crc)
    iend_crc = zlib.crc32(b"IEND") & 0xFFFFFFFF
    iend = struct.pack(">I", 0) + b"IEND" + struct.pack(">I", iend_crc)
    return b"\x89PNG\r\n\x1a\n" + ihdr + iend


def _b64(data: bytes) -> str:
    return base64.b64encode(data).decode("ascii")


def _write_token_script(
    path: Path, *, token: str = f"test-vertex-token-{uuid.uuid4().hex}", exit_code: int = 0
) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"#!/bin/sh\nprintf '%s\\n' '{token}'\nexit {exit_code}\n", encoding="utf-8")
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
            "sub": "sub-alice-001",
            "email": "alice@example.com",
            "email_verified": True,
            "name": "Alice Creator",
        },
        "bob-google-token": {
            "iss": "https://accounts.google.com",
            "aud": TEST_GOOGLE_CLIENT_IDS[0],
            "sub": "sub-bob-002",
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
    session_secret: str | None = TEST_SESSION_SECRET,
) -> Settings:
    if token_cmd is None:
        token_cmd = str(_write_token_script(tmp_path / "get-vertex-token.sh"))
    if db_path is None:
        db_path = str(tmp_path / "quota.db")
    return Settings(
        review_username="peel-review",
        review_password_hash=hash_password(TEST_REVIEW_PASSWORD, algorithm="scrypt"),
        session_secret=session_secret,
        google_oauth_client_ids=TEST_GOOGLE_CLIENT_IDS,
        beta_allowlist=TEST_ALLOWLIST,
        session_ttl_seconds=3600,
        rate_limit_max_attempts=rate_limit_max,
        rate_limit_window_seconds=60,
        ai_unit_price_usd=unit_price,
        gcp_monthly_baseline_usd=baseline_usd,
        ai_quota_db_path=db_path,
        vertex_token_command=token_cmd,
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


def _simple_svg_response(svg_markup: str, preview_png: bytes | None = None) -> dict[str, Any]:
    parts: list[dict[str, Any]] = [
        {"thought": True, "text": "Internal reasoning that must be skipped"},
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
    parts.append({"text": "Done generating SVG layers."})
    return {"candidates": [{"content": {"role": "model", "parts": parts}}]}


def _raster_response(png_list: list[bytes]) -> dict[str, Any]:
    parts: list[dict[str, Any]] = [
        {"thought": True, "text": "Decomposing layers..."},
    ]
    for png in png_list:
        parts.append(
            {
                "inlineData": {
                    "mimeType": "image/png",
                    "data": _b64(png),
                }
            }
        )
    parts.append({"text": "Returned layers."})
    return {"candidates": [{"content": {"role": "model", "parts": parts}}]}


# ---------------------------------------------------------------------------
# 1. Auth, Role Gate, and Rate Limiting
# ---------------------------------------------------------------------------


def test_generate_rejects_unauthenticated_and_reviewer_demo(tmp_path: Path) -> None:
    calls: list[httpx.Request] = []
    transport = httpx.MockTransport(
        lambda req: (calls.append(req), httpx.Response(200, json={}))[1]
    )
    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=transport,
    )
    client = TestClient(app)

    payload = {
        "mode": "svg_layering",
        "prompt": "Warm geometric coffee card",
        "aspect_ratio": "1:1",
    }

    # Unauthenticated -> 401
    unauth = client.post("/api/v1/generate", json=payload)
    assert unauth.status_code == 401

    # Reviewer demo -> 403
    review_token = _login_review(client)
    forbidden = client.post(
        "/api/v1/generate",
        json=payload,
        headers={"Authorization": f"Bearer {review_token}"},
    )
    assert forbidden.status_code == 403
    assert len(calls) == 0


def test_generate_peer_ip_rate_limiter_returns_429(tmp_path: Path) -> None:
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="100" y="100">Hi</text></svg>'
    transport = httpx.MockTransport(
        lambda req: httpx.Response(200, json=_simple_svg_response(svg))
    )
    settings = _make_settings(tmp_path, rate_limit_max=2)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        rate_limiter=SlidingWindowRateLimiter(max_attempts=2, window_seconds=60),
        vertex_transport=transport,
    )
    client = TestClient(app)
    token = _login_google(client)
    headers = {"Authorization": f"Bearer {token}"}
    body = {"mode": "svg_layering", "prompt": "Coffee poster", "aspect_ratio": "1:1"}

    assert client.post("/api/v1/generate", json=body, headers=headers).status_code == 200
    assert client.post("/api/v1/generate", json=body, headers=headers).status_code == 200
    limited = client.post("/api/v1/generate", json=body, headers=headers)
    assert limited.status_code == 429
    assert int(limited.headers["Retry-After"]) >= 1


# ---------------------------------------------------------------------------
# 2. Fail-Closed Configuration & PEEL_VERTEX_TOKEN_COMMAND (with spaces!)
# ---------------------------------------------------------------------------


def test_token_command_with_spaces_executes_without_splitting(
    tmp_path: Path, caplog: pytest.LogCaptureFixture
) -> None:
    secret_vertex_token = f"test-vertex-token-{uuid.uuid4().hex}"
    spaced_script = _write_token_script(
        tmp_path / "dir with spaces" / "get token",
        token=secret_vertex_token,
    )

    seen_auth: list[str] = []
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"><text x="540" y="200">Spaced</text></svg>'

    def handler(req: httpx.Request) -> httpx.Response:
        seen_auth.append(req.headers.get("Authorization", ""))
        return httpx.Response(200, json=_simple_svg_response(svg))

    settings = _make_settings(tmp_path, token_cmd=str(spaced_script))
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )
    client = TestClient(app)
    google_session = _login_google(client)

    with caplog.at_level(logging.DEBUG):
        resp = client.post(
            "/api/v1/generate",
            json={"mode": "svg_layering", "prompt": "Minimal coffee card", "aspect_ratio": "1:1"},
            headers={"Authorization": f"Bearer {google_session}"},
        )

    assert resp.status_code == 200
    assert seen_auth == [f"Bearer {secret_vertex_token}"]

    # Zero credential logging check
    combined_logs = "\n".join(rec.getMessage() for rec in caplog.records)
    assert secret_vertex_token not in combined_logs
    assert google_session not in combined_logs
    assert TEST_SESSION_SECRET not in combined_logs


@pytest.mark.parametrize(
    "bad_kind",
    [
        "unset",
        "relative",
        "nonexistent",
        "directory",
        "non_executable",
        "newline",
        "nul",
    ],
)
def test_invalid_vertex_token_command_fails_closed_503(
    tmp_path: Path, bad_kind: str
) -> None:
    if bad_kind == "unset":
        cmd: str | None = ""
    elif bad_kind == "relative":
        cmd = "scripts/get-token.sh"
    elif bad_kind == "nonexistent":
        cmd = str(tmp_path / "does-not-exist.sh")
    elif bad_kind == "directory":
        d = tmp_path / "a-dir"
        d.mkdir()
        cmd = str(d)
    elif bad_kind == "non_executable":
        f = tmp_path / "nonexec.sh"
        f.write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
        f.chmod(0o644)
        cmd = str(f)
    elif bad_kind == "newline":
        cmd = str(tmp_path / "tok\n.sh")
    else:
        cmd = str(tmp_path / "tok\x00.sh")

    with pytest.raises(VertexConfigError):
        validate_token_command(cmd)

    settings = _make_settings(tmp_path, token_cmd=cmd)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
    )
    client = TestClient(app)
    token = _login_google(client)

    resp = client.post(
        "/api/v1/generate",
        json={"mode": "svg_layering", "prompt": "Hello", "aspect_ratio": "1:1"},
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 503


@pytest.mark.parametrize(
    "missing_env",
    [
        "PEEL_VERTEX_TOKEN_COMMAND",
        "PEEL_AI_UNIT_PRICE_USD",
        "PEEL_GCP_BASELINE_USD",
        "PEEL_AI_QUOTA_DB",
        "PEEL_SESSION_SECRET",
    ],
)
def test_missing_required_env_var_fails_closed_503(
    tmp_path: Path, missing_env: str
) -> None:
    script = _write_token_script(tmp_path / "tok.sh")
    env = {
        "PEEL_SESSION_SECRET": TEST_SESSION_SECRET,
        "GOOGLE_OAUTH_CLIENT_IDS": TEST_GOOGLE_CLIENT_IDS[0],
        "PEEL_BETA_ALLOWLIST": "alice@example.com",
        "PEEL_VERTEX_TOKEN_COMMAND": str(script),
        "PEEL_AI_UNIT_PRICE_USD": "0.07",
        "PEEL_GCP_BASELINE_USD": "2.00",
        "PEEL_AI_QUOTA_DB": str(tmp_path / "quota.db"),
    }
    del env[missing_env]

    settings = Settings.from_env(env)
    assert settings.is_generate_configured is False

    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
    )
    client = TestClient(app)

    if missing_env == "PEEL_SESSION_SECRET":
        headers = {"Authorization": "Bearer anything.here"}
    else:
        token = _login_google(client)
        headers = {"Authorization": f"Bearer {token}"}

    resp = client.post(
        "/api/v1/generate",
        json={"mode": "svg_layering", "prompt": "Test", "aspect_ratio": "1:1"},
        headers=headers,
    )
    assert resp.status_code == 503


# ---------------------------------------------------------------------------
# 3. Vertex Payload Rules (v1 endpoint, inlineData-only, 1K, 12000, timeout >= 300)
# ---------------------------------------------------------------------------


def test_svg_layering_text_and_upload_exact_vertex_v1_payload(tmp_path: Path) -> None:
    captured: list[tuple[str, dict[str, Any]]] = []
    preview_png = _make_png_bytes(64, 64, (20, 40, 60, 255))
    svg = (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1350">'
        '<rect x="40" y="40" width="1000" height="300" rx="24" fill="#F59E0B"/>'
        '<text x="540" y="200" text-anchor="middle" font-size="64" fill="#111827">Morning Brew</text>'
        "</svg>"
    )

    def handler(req: httpx.Request) -> httpx.Response:
        captured.append((str(req.url), json.loads(req.content.decode("utf-8"))))
        return httpx.Response(200, json=_simple_svg_response(svg, preview_png))

    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )
    client = TestClient(app)
    token = _login_google(client)
    headers = {"Authorization": f"Bearer {token}"}

    # Text-only request
    r1 = client.post(
        "/api/v1/generate",
        json={
            "mode": "svg_layering",
            "prompt": "Warm coffee promo card",
            "aspect_ratio": "4:5",
            "style_preset": "studio_clean",
        },
        headers=headers,
    )
    assert r1.status_code == 200
    body1 = r1.json()
    assert body1["mode"] == "svg_layering"
    assert body1["canvas_width"] == 1080
    assert body1["canvas_height"] == 1350
    assert body1["svg_markup"].startswith("<svg ")
    assert body1["preview_png_base64"] is not None
    assert len(body1["layers"]) == 2
    assert body1["layers"][0]["type"] == "shape"
    assert body1["layers"][0]["shape_kind"] == "roundedCard"
    assert body1["layers"][1]["type"] == "text"
    assert body1["layers"][1]["text"] == "Morning Brew"
    assert body1["quota"]["daily_used"] == 1
    assert body1["quota"]["daily_remaining"] == 14
    assert body1["quota"]["monthly_used"] == 1
    assert body1["quota"]["monthly_limit"] == 100
    assert body1["quota"]["monthly_remaining"] == 99

    # Upload + prompt request
    upload_png = _b64(_make_png_bytes(48, 48))
    r2 = client.post(
        "/api/v1/generate",
        json={
            "mode": "svg_layering",
            "prompt": "Turn this into layered vector card",
            "aspect_ratio": "4:5",
            "image_base64": upload_png,
            "image_mime_type": "image/png",
        },
        headers=headers,
    )
    assert r2.status_code == 200

    assert len(captured) == 2
    # Verify exact pinned /v1/ URL (NOT /v1beta1/)
    for url, payload in captured:
        assert url == VERTEX_GENERATE_URL
        expected_project = os.environ.get("GCP_PROJECT_ID", "your-gcp-project-id")
        assert f"/v1/projects/{expected_project}/" in url
        assert "/v1beta1/" not in url
        gen_cfg = payload["generationConfig"]
        assert gen_cfg["maxOutputTokens"] == 12000
        assert gen_cfg["responseModalities"] == ["TEXT", "IMAGE"]
        assert gen_cfg["imageConfig"]["imageSize"] == "1K"
        assert gen_cfg["imageConfig"]["aspectRatio"] == "4:5"
        assert gen_cfg["imageConfig"]["task"] == "SVG_LAYERING"
        assert "fileData" not in json.dumps(payload)
        assert "gs://" not in json.dumps(payload)

    # Second call includes inlineData for uploaded PNG
    parts2 = captured[1][1]["contents"][0]["parts"]
    assert parts2[0]["inlineData"]["mimeType"] == "image/png"
    assert parts2[0]["inlineData"]["data"] == upload_png
    assert VERTEX_TIMEOUT_SECONDS >= 300.0

    # Zero trademark strings in API responses
    raw_resp_text = json.dumps(body1).lower()
    assert re.search(r"\bcanva\b", raw_resp_text) is None
    assert re.search(r"\bnano\s*banana\b", raw_resp_text) is None


def test_raster_decompose_exact_payload_and_3_to_6_png_layers(tmp_path: Path) -> None:
    captured: list[dict[str, Any]] = []
    out_pngs = [
        _make_png_bytes(64, 64, (240, 240, 240, 255)),
        _make_png_bytes(64, 64, (200, 50, 50, 180)),
        _make_png_bytes(64, 64, (50, 150, 200, 200)),
        _make_png_bytes(64, 64, (50, 200, 100, 220)),
    ]

    def handler(req: httpx.Request) -> httpx.Response:
        assert str(req.url) == VERTEX_GENERATE_URL
        captured.append(json.loads(req.content.decode("utf-8")))
        return httpx.Response(200, json=_raster_response(out_pngs))

    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )
    client = TestClient(app)
    token = _login_google(client)

    upload_jpg = _b64(_make_jpeg_bytes(64, 64))
    resp = client.post(
        "/api/v1/generate",
        json={
            "mode": "raster_decompose",
            "prompt": "Separate foreground mug and coffee beans from table",
            "aspect_ratio": "16:9",
            "image_base64": upload_jpg,
            "image_mime_type": "image/jpeg",
        },
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["mode"] == "raster_decompose"
    assert body["canvas_width"] == 1920
    assert body["canvas_height"] == 1080
    assert body["svg_markup"] is None
    assert len(body["layers"]) == 4
    assert [layer["z_index"] for layer in body["layers"]] == [0, 1, 2, 3]
    assert all(layer["type"] == "image" for layer in body["layers"])
    assert body["layers"][0]["name"] == "Background"

    # Verify exact raster_decompose imageConfig: NO `task`, NO `background`
    assert len(captured) == 1
    img_cfg = captured[0]["generationConfig"]["imageConfig"]
    assert img_cfg["imageSize"] == "1K"
    assert img_cfg["aspectRatio"] == "16:9"
    assert img_cfg["imageOutputOptions"] == {"mimeType": "image/png"}
    assert "task" not in img_cfg
    assert "background" not in img_cfg


# ---------------------------------------------------------------------------
# 4. Real 1K Live Gemini SVG Evidence Test (defs, style, filter, JPEG->PNG, use)
# ---------------------------------------------------------------------------


def test_real_1k_gemini_svg_response_structure_and_coordinate_scaling(
    tmp_path: Path,
) -> None:
    bg_jpeg_b64 = _b64(_make_jpeg_bytes(128, 128, (245, 238, 226)))
    cup_png_b64 = _b64(_make_png_bytes(64, 80, (120, 80, 50, 255)))
    lemon_png_b64 = _b64(_make_png_bytes(48, 48, (240, 210, 40, 255)))
    preview_png = _make_png_bytes(64, 64, (245, 238, 226, 255))

    real_style_svg = f"""<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
  <defs>
    <style>@import url('https://fonts.googleapis.com/css2?family=Playfair+Display:wght@700&amp;display=swap');</style>
    <filter id="soft-shadow" x="-20%" y="-20%" width="140%" height="140%">
      <feGaussianBlur in="SourceAlpha" stdDeviation="12"/>
    </filter>
    <g id="subject-cup">
      <image href="data:image/png;base64,{cup_png_b64}" x="128" y="384" width="384" height="512"/>
    </g>
    <g id="subject-lemon">
      <image href="data:image/png;base64,{lemon_png_b64}" x="576" y="512" width="256" height="256"/>
    </g>
    <g id="headline">
      <text x="512" y="258" text-anchor="middle" font-size="122" fill="#1e3133">Fresh Start</text>
    </g>
  </defs>
  <g id="layer-background">
    <image href="data:image/jpeg;base64,{bg_jpeg_b64}" width="1024" height="1024"/>
  </g>
  <g id="layer-shadows">
    <use href="#subject-cup" filter="url(#soft-shadow)"/>
    <use href="#subject-lemon" filter="url(#soft-shadow)"/>
  </g>
  <g id="layer-cup">
    <use href="#subject-cup"/>
  </g>
  <g id="layer-lemon">
    <use href="#subject-lemon"/>
  </g>
  <g id="layer-headline">
    <use href="#headline"/>
  </g>
</svg>"""

    transport = httpx.MockTransport(
        lambda req: httpx.Response(
            200, json=_simple_svg_response(real_style_svg, preview_png)
        )
    )
    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=transport,
    )
    client = TestClient(app)
    token = _login_google(client)

    resp = client.post(
        "/api/v1/generate",
        json={
            "mode": "svg_layering",
            "prompt": "Fresh Start iced tea and lemon editorial card",
            "aspect_ratio": "1:1",
        },
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 200
    body = resp.json()

    layers = body["layers"]
    # Exactly 4 layers (shadows deduplicated/skipped, no duplicates of cup/lemon!)
    assert len(layers) == 4
    assert [l["z_index"] for l in layers] == [0, 1, 2, 3]
    assert [l["type"] for l in layers] == ["image", "image", "image", "text"]

    # Layer 0: Background JPEG was normalized to valid PNG and scaled 1024 -> 1080
    bg_layer = layers[0]
    assert bg_layer["name"] == "Background"
    assert bg_layer["x"] == 0.0
    assert bg_layer["y"] == 0.0
    assert bg_layer["width"] == 1080.0
    assert bg_layer["height"] == 1080.0
    bg_raw = base64.b64decode(bg_layer["image_png_base64"])
    assert bg_raw.startswith(b"\x89PNG\r\n\x1a\n")

    # Layer 1 & 2: Cup & Lemon scaled from 1024 -> 1080
    cup_layer = layers[1]
    assert cup_layer["x"] == pytest.approx(128.0 * (1080.0 / 1024.0), abs=0.05)
    assert cup_layer["width"] == pytest.approx(384.0 * (1080.0 / 1024.0), abs=0.05)

    lemon_layer = layers[2]
    assert lemon_layer["x"] == pytest.approx(576.0 * (1080.0 / 1024.0), abs=0.05)

    # Layer 3: Headline live editable text on top
    text_layer = layers[3]
    assert text_layer["text"] == "Fresh Start"
    assert text_layer["text_align"] == "center"
    assert text_layer["text_color_hex"] == "#1E3133"
    assert text_layer["font_size"] == pytest.approx(122.0 * (1080.0 / 1024.0), abs=0.05)

    # Reconstructed svg_markup is strictly sanitized
    reconstructed = body["svg_markup"]
    assert "<style" not in reconstructed
    assert "@import" not in reconstructed
    assert "fonts.googleapis.com" not in reconstructed
    assert "<filter" not in reconstructed
    assert "data:image/jpeg" not in reconstructed
    assert "data:image/png;base64," in reconstructed
    assert "Fresh Start" in reconstructed


def test_svg_use_cycle_rejected_and_large_3_8mb_svg_allowed() -> None:
    cyclic_svg = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">
      <defs>
        <g id="node-a"><use href="#node-b"/></g>
        <g id="node-b"><use href="#node-a"/></g>
      </defs>
      <use href="#node-a"/>
    </svg>"""
    with pytest.raises(SvgSanitizationError, match="circular"):
        sanitize_and_extract_svg(cyclic_svg, canvas_width=1080, canvas_height=1080)

    # Build a valid ~3.8 MB SVG (exceeding old 2 MB cap, within new 12 MB cap)
    # Use a 1024x1024 noisy RGBA PNG so base64 size is > 3.6 MB
    raw_noise = os.urandom(1024 * 1024 * 3)
    big_img = Image.frombytes("RGB", (1024, 1024), raw_noise)
    buf = io.BytesIO()
    big_img.save(buf, format="PNG", compress_level=0)
    big_png_b64 = _b64(buf.getvalue())
    big_svg = (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">'
        f'<g id="layer-background"><image href="data:image/png;base64,{big_png_b64}" width="1024" height="1024"/></g>'
        '<text x="512" y="120" text-anchor="middle" font-size="64" fill="#111827">Large SVG</text>'
        "</svg>"
    )
    assert len(big_svg.encode("utf-8")) > 3_600_000
    result = sanitize_and_extract_svg(big_svg, canvas_width=1080, canvas_height=1080)
    assert len(result.layers) == 2
    assert result.layers[0]["type"] == "image"
    assert result.layers[1]["text"] == "Large SVG"


# ---------------------------------------------------------------------------
# 5. SVG Security Sanitization & Image Validation Failures
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "malicious_svg",
    [
        '<!DOCTYPE svg [<!ENTITY xxe SYSTEM "file:///etc/passwd">]><svg viewBox="0 0 10 10"><text>&xxe;</text></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><script>alert(1)</script><text x="10" y="20">Hi</text></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><foreignObject width="50" height="50"><div/></foreignObject></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text x="10" y="20" onclick="alert(1)">Hi</text></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><image href="https://evil.example.com/pixel.png" width="100" height="100"/></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><use href="https://evil.example.com/a.svg#x"/></svg>',
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><a href="javascript:alert(1)"><text x="10" y="20">Hi</text></a></svg>',
    ],
)
def test_svg_sanitizer_rejects_malicious_payloads(malicious_svg: str) -> None:
    with pytest.raises(SvgSanitizationError):
        sanitize_and_extract_svg(malicious_svg, canvas_width=1080, canvas_height=1080)


def test_raster_decompose_rejects_bad_png_counts_corrupt_bytes_and_oversized_pixels(
    tmp_path: Path,
) -> None:
    valid_png = _make_png_bytes(32, 32)
    oversized_png = _make_fake_png_header_only(3000, 3000)

    bad_responses = [
        _raster_response([valid_png, valid_png]),  # < 3 layers
        _raster_response([valid_png] * 7),  # > 6 layers
        _raster_response([b"not-a-png", valid_png, valid_png]),  # corrupt magic bytes
        _raster_response([oversized_png, valid_png, valid_png]),  # > 2048x2048
        {
            "candidates": [
                {
                    "content": {
                        "parts": [
                            {
                                "fileData": {
                                    "mimeType": "image/png",
                                    "fileUri": "gs://some-bucket/layer.png",
                                }
                            }
                        ]
                    }
                }
            ]
        },
    ]

    for idx, bad_json in enumerate(bad_responses):
        app = create_app(
            settings=_make_settings(tmp_path, db_path=str(tmp_path / f"bad-{idx}.db")),
            google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
            vertex_transport=httpx.MockTransport(
                lambda req, payload=bad_json: httpx.Response(200, json=payload)
            ),
        )
        client = TestClient(app)
        token = _login_google(client)
        resp = client.post(
            "/api/v1/generate",
            json={
                "mode": "raster_decompose",
                "prompt": "Split layers",
                "aspect_ratio": "1:1",
                "image_base64": _b64(valid_png),
                "image_mime_type": "image/png",
            },
            headers={"Authorization": f"Bearer {token}"},
        )
        assert resp.status_code == 502


def test_input_image_validation_rejects_mismatched_mime_and_oversized_upload(
    tmp_path: Path,
) -> None:
    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
    )
    client = TestClient(app)
    token = _login_google(client)
    headers = {"Authorization": f"Bearer {token}"}

    # JPEG bytes declared as image/png -> 422
    r_mismatch = client.post(
        "/api/v1/generate",
        json={
            "mode": "raster_decompose",
            "prompt": "Peel",
            "aspect_ratio": "1:1",
            "image_base64": _b64(_make_jpeg_bytes(32, 32)),
            "image_mime_type": "image/png",
        },
        headers=headers,
    )
    assert r_mismatch.status_code == 422

    # Dimensions > 4096x4096 -> 422
    huge_png = _make_fake_png_header_only(5000, 5000)
    r_huge = client.post(
        "/api/v1/generate",
        json={
            "mode": "raster_decompose",
            "prompt": "Peel",
            "aspect_ratio": "1:1",
            "image_base64": _b64(huge_png),
            "image_mime_type": "image/png",
        },
        headers=headers,
    )
    assert r_huge.status_code == 422

    # Missing image for raster_decompose -> 422
    r_missing = client.post(
        "/api/v1/generate",
        json={
            "mode": "raster_decompose",
            "prompt": "Peel",
            "aspect_ratio": "1:1",
        },
        headers=headers,
    )
    assert r_missing.status_code == 422


# ---------------------------------------------------------------------------
# 6. Persistent Atomic SQLite Quota: Restart, Debit-Before-Fail, Caps & <$20
# ---------------------------------------------------------------------------


def test_sqlite_quota_persists_across_app_restart_and_debits_on_provider_failure(
    tmp_path: Path,
) -> None:
    db_file = str(tmp_path / "persistent-quota.db")
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text x="10" y="50">Ok</text></svg>'

    # Instance 1: 1 success + 1 timeout + 1 upstream 500 (zero retries!)
    provider_calls = 0

    def flaky_handler(req: httpx.Request) -> httpx.Response:
        nonlocal provider_calls
        provider_calls += 1
        if provider_calls == 1:
            return httpx.Response(200, json=_simple_svg_response(svg))
        if provider_calls == 2:
            raise httpx.ReadTimeout("Simulated 320s timeout")
        return httpx.Response(500, json={"error": "upstream failure"})

    app1 = create_app(
        settings=_make_settings(tmp_path, db_path=db_file),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(flaky_handler),
    )
    client1 = TestClient(app1)
    token1 = _login_google(client1)
    h1 = {"Authorization": f"Bearer {token1}"}
    req_body = {"mode": "svg_layering", "prompt": "Test card", "aspect_ratio": "1:1"}

    assert client1.post("/api/v1/generate", json=req_body, headers=h1).status_code == 200
    assert client1.post("/api/v1/generate", json=req_body, headers=h1).status_code == 504
    assert client1.post("/api/v1/generate", json=req_body, headers=h1).status_code == 502
    assert provider_calls == 3  # Strictly single call, zero retries!

    # Instance 2: brand new app pointing at the SAME SQLite file (simulating restart)
    app2 = create_app(
        settings=_make_settings(tmp_path, db_path=db_file),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: httpx.Response(200, json=_simple_svg_response(svg))
        ),
    )
    client2 = TestClient(app2)
    token2 = _login_google(client2)
    h2 = {"Authorization": f"Bearer {token2}"}

    # GET /api/v1/quota/status reflects all 3 debits (including timeout + 502!)
    q_status = client2.get("/api/v1/quota/status", headers=h2)
    assert q_status.status_code == 200
    q_body = q_status.json()
    assert q_body["daily_used"] == 3
    assert q_body["daily_remaining"] == 12
    assert q_body["monthly_global_used"] == 3


def test_sqlite_quota_enforces_15_daily_cap_100_monthly_cap_and_under_20_budget(
    tmp_path: Path,
) -> None:
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text x="10" y="50">Ok</text></svg>'

    # A. 15/user/day cap -> 16th returns 429 + reset_at without calling Vertex
    daily_calls = 0
    app_daily = create_app(
        settings=_make_settings(tmp_path, db_path=str(tmp_path / "daily.db")),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: (
                exec("pass"),
                httpx.Response(200, json=_simple_svg_response(svg)),
            )[1]
        ),
    )
    # Replace transport with counter
    def count_handler(req: httpx.Request) -> httpx.Response:
        nonlocal daily_calls
        daily_calls += 1
        return httpx.Response(200, json=_simple_svg_response(svg))

    app_daily.state.vertex_transport = httpx.MockTransport(count_handler)
    client_d = TestClient(app_daily)
    alice_tok = _login_google(client_d, "alice-google-token")
    headers_a = {"Authorization": f"Bearer {alice_tok}"}
    body = {"mode": "svg_layering", "prompt": "Daily cap test", "aspect_ratio": "1:1"}

    for _ in range(15):
        assert client_d.post("/api/v1/generate", json=body, headers=headers_a).status_code == 200
    assert daily_calls == 15

    r16 = client_d.post("/api/v1/generate", json=body, headers=headers_a)
    assert r16.status_code == 429
    assert "reset_at" in r16.json()
    assert daily_calls == 15  # Provider NOT called!

    # B. < $20/mo budget cap including PEEL_GCP_BASELINE_USD triggers sooner than 100 calls
    # Baseline $19.50 + $0.20/call -> 2 calls ($19.90 < $20.00), 3rd ($20.10 >= $20.00) -> 503
    budget_calls = 0

    def budget_handler(req: httpx.Request) -> httpx.Response:
        nonlocal budget_calls
        budget_calls += 1
        return httpx.Response(200, json=_simple_svg_response(svg))

    app_budget = create_app(
        settings=_make_settings(
            tmp_path,
            db_path=str(tmp_path / "budget.db"),
            unit_price=0.20,
            baseline_usd=19.50,
        ),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(budget_handler),
    )
    client_b = TestClient(app_budget)
    tok_b = _login_google(client_b)
    hb = {"Authorization": f"Bearer {tok_b}"}

    assert client_b.post("/api/v1/generate", json=body, headers=hb).status_code == 200
    assert client_b.post("/api/v1/generate", json=body, headers=hb).status_code == 200
    r_over_budget = client_b.post("/api/v1/generate", json=body, headers=hb)
    assert r_over_budget.status_code == 503
    assert budget_calls == 2  # Provider NOT called on 3rd!

    # C. 100/month global shared cap across users -> 101st returns 503 without calling Vertex
    fixed_now = datetime(2026, 12, 10, 12, 0, tzinfo=timezone.utc)
    monthly_store = SqliteQuotaStore(
        db_path=str(tmp_path / "monthly.db"),
        unit_price_usd=0.07,
        gcp_monthly_baseline_usd=0.0,
        now_fn=lambda: fixed_now,
    )
    for i in range(100):
        monthly_store.reserve_generation(user_id=f"user-{i // 10}")

    monthly_calls = 0

    def monthly_handler(req: httpx.Request) -> httpx.Response:
        nonlocal monthly_calls
        monthly_calls += 1
        return httpx.Response(200, json=_simple_svg_response(svg))

    app_monthly = create_app(
        settings=_make_settings(tmp_path, db_path=str(tmp_path / "monthly.db")),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        quota_guard=monthly_store,
        vertex_transport=httpx.MockTransport(monthly_handler),
    )
    client_m = TestClient(app_monthly)
    tok_m = _login_google(client_m)
    r_101 = client_m.post(
        "/api/v1/generate",
        json=body,
        headers={"Authorization": f"Bearer {tok_m}"},
    )
    assert r_101.status_code == 503
    assert monthly_calls == 0


# ---------------------------------------------------------------------------
# 7. Real Live Response Evidence: thoughtSignature, RGB->RGBA, 48 MiB Cap
# ---------------------------------------------------------------------------


def test_thought_signature_and_tool_parts_ignored_and_never_logged(
    tmp_path: Path, caplog: pytest.LogCaptureFixture
) -> None:
    secret_thought_sig = "_".join(["THOUGHT", "SIG", "OPAQUE", "SECRET", "998877665544332211"])
    svg = (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080">'
        '<text x="540" y="200" text-anchor="middle" font-size="64" fill="#111827">Clean</text>'
        "</svg>"
    )
    response_json = {
        "candidates": [
            {
                "content": {
                    "role": "model",
                    "parts": [
                        {
                            "thought": True,
                            "text": "Internal chain of thought",
                            "thoughtSignature": secret_thought_sig,
                        },
                        {
                            "functionCall": {"name": "internal_tool", "args": {"x": 1}},
                            "thoughtSignature": secret_thought_sig,
                        },
                        {
                            "functionResponse": {"name": "internal_tool", "response": {"ok": True}},
                        },
                        {
                            "inlineData": {
                                "mimeType": "image/svg+xml",
                                "data": _b64(svg.encode("utf-8")),
                            },
                            "thoughtSignature": secret_thought_sig,
                        },
                        {
                            "text": "Generated cleanly.",
                            "thoughtSignature": secret_thought_sig,
                        },
                    ],
                }
            }
        ]
    }

    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: httpx.Response(200, json=response_json)
        ),
    )
    client = TestClient(app)
    token = _login_google(client)

    with caplog.at_level(logging.DEBUG):
        resp = client.post(
            "/api/v1/generate",
            json={
                "mode": "svg_layering",
                "prompt": "Minimal headline card",
                "aspect_ratio": "1:1",
            },
            headers={"Authorization": f"Bearer {token}"},
        )

    assert resp.status_code == 200
    body = resp.json()
    assert len(body["layers"]) == 1
    assert body["layers"][0]["text"] == "Clean"
    assert secret_thought_sig not in json.dumps(body)

    combined_logs = "\n".join(rec.getMessage() for rec in caplog.records)
    assert secret_thought_sig not in combined_logs


def test_raster_decompose_normalizes_rgb_background_layer_to_rgba(
    tmp_path: Path,
) -> None:
    # Real 3-layer decomposition: layer 0 is RGB PNG, layers 1 & 2 are RGBA PNGs
    rgb_img = Image.new("RGB", (64, 64), (242, 236, 224))
    rgb_buf = io.BytesIO()
    rgb_img.save(rgb_buf, format="PNG")
    rgb_bg_bytes = rgb_buf.getvalue()
    with Image.open(io.BytesIO(rgb_bg_bytes)) as check_bg:
        assert check_bg.mode == "RGB"

    fg1_bytes = _make_png_bytes(64, 64, (190, 60, 40, 210))
    fg2_bytes = _make_png_bytes(64, 64, (40, 140, 180, 190))

    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: httpx.Response(
                200, json=_raster_response([rgb_bg_bytes, fg1_bytes, fg2_bytes])
            )
        ),
    )
    client = TestClient(app)
    token = _login_google(client)

    resp = client.post(
        "/api/v1/generate",
        json={
            "mode": "raster_decompose",
            "prompt": "Separate subjects from background",
            "aspect_ratio": "1:1",
            "image_base64": _b64(rgb_bg_bytes),
            "image_mime_type": "image/png",
        },
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 200
    layers = resp.json()["layers"]
    assert len(layers) == 3

    for idx, layer in enumerate(layers):
        raw = base64.b64decode(layer["image_png_base64"])
        assert raw.startswith(b"\x89PNG\r\n\x1a\n")
        with Image.open(io.BytesIO(raw)) as decoded:
            assert decoded.format == "PNG"
            assert decoded.mode == "RGBA", f"layer {idx} must be RGBA"
            assert decoded.size == (64, 64)


def test_vertex_response_enforces_48mib_bounded_http_limit(tmp_path: Path) -> None:
    assert MAX_VERTEX_RESPONSE_BYTES == 48 * 1024 * 1024

    # 1. Content-Length > 48 MiB rejected immediately with 502
    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: httpx.Response(
                200,
                headers={"Content-Length": str(MAX_VERTEX_RESPONSE_BYTES + 1)},
                content=b"{}",
            )
        ),
    )
    client = TestClient(app)
    token = _login_google(client)
    resp = client.post(
        "/api/v1/generate",
        json={"mode": "svg_layering", "prompt": "Huge response", "aspect_ratio": "1:1"},
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 502

    # 2. Streamed body exceeding max_response_bytes without Content-Length rejected
    script = _write_token_script(tmp_path / "tok-cap.sh")
    bounded_client = VertexGenerateClient(
        token_provider=SubprocessTokenProvider(str(script)),
        max_response_bytes=1024,
        transport=httpx.MockTransport(
            lambda req: httpx.Response(200, content=b"{" + b" " * 2048 + b"}")
        ),
    )
    with pytest.raises(VertexResponseError, match="exceeded size limit"):
        bounded_client.generate_svg(prompt="Test", aspect_ratio="1:1")


# ---------------------------------------------------------------------------
# 8. Build 1.0 (4) Truthful Quota Status, Live Allowlist, Role & Pillow Safety
# ---------------------------------------------------------------------------


def test_quota_status_and_generate_enforce_live_allowlist_revocation(
    tmp_path: Path,
) -> None:
    provider_calls = 0
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text x="10" y="50">Ok</text></svg>'

    def handler(req: httpx.Request) -> httpx.Response:
        nonlocal provider_calls
        provider_calls += 1
        return httpx.Response(200, json=_simple_svg_response(svg))

    settings = _make_settings(tmp_path)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(handler),
    )
    client = TestClient(app)

    alice_token = _login_google(client, "alice-google-token")
    headers = {"Authorization": f"Bearer {alice_token}"}

    # Initially allowlisted -> generation_enabled is True
    q_before = client.get("/api/v1/quota/status", headers=headers)
    assert q_before.status_code == 200
    assert q_before.json()["generation_enabled"] is True
    assert q_before.json()["fail_closed_reason"] is None
    assert q_before.json()["monthly_remaining"] == 100

    # Remove Alice from settings.beta_allowlist while her session token is still valid
    updated_settings = Settings(
        review_username=settings.review_username,
        review_password_hash=settings.review_password_hash,
        session_secret=settings.session_secret,
        google_oauth_client_ids=settings.google_oauth_client_ids,
        beta_allowlist=frozenset({"bob@example.com"}),
        session_ttl_seconds=settings.session_ttl_seconds,
        rate_limit_max_attempts=settings.rate_limit_max_attempts,
        rate_limit_window_seconds=settings.rate_limit_window_seconds,
        ai_unit_price_usd=settings.ai_unit_price_usd,
        gcp_monthly_baseline_usd=settings.gcp_monthly_baseline_usd,
        ai_quota_db_path=settings.ai_quota_db_path,
        vertex_token_command=settings.vertex_token_command,
    )
    app.state.settings = updated_settings

    # GET /api/v1/quota/status truthfully reports disabled
    q_after = client.get("/api/v1/quota/status", headers=headers)
    assert q_after.status_code == 200
    q_body = q_after.json()
    assert q_body["generation_enabled"] is False
    assert q_body["fail_closed_reason"] == "Beta access for this account is currently paused."
    assert "bob@example.com" not in json.dumps(q_body)

    # POST /api/v1/generate returns 403 with ZERO quota debit and ZERO provider calls
    gen_resp = client.post(
        "/api/v1/generate",
        json={"mode": "svg_layering", "prompt": "Should fail", "aspect_ratio": "1:1"},
        headers=headers,
    )
    assert gen_resp.status_code == 403
    assert provider_calls == 0

    # Verify zero quota debit occurred
    q_check = client.get("/api/v1/quota/status", headers=headers).json()
    assert q_check["daily_used"] == 0
    assert q_check["monthly_global_used"] == 0


def test_non_beta_creator_roles_blocked_on_status_and_generate_with_zero_debit(
    tmp_path: Path,
) -> None:
    provider_calls = 0
    session_manager = SessionManager()
    app = create_app(
        settings=_make_settings(tmp_path),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        session_manager=session_manager,
        vertex_transport=httpx.MockTransport(
            lambda req: (
                exec("pass"),
                httpx.Response(200, json={}),
            )[1]
        ),
    )

    def counting_handler(req: httpx.Request) -> httpx.Response:
        nonlocal provider_calls
        provider_calls += 1
        return httpx.Response(200, json={})

    app.state.vertex_transport = httpx.MockTransport(counting_handler)
    client = TestClient(app)

    # 1. Reviewer demo session
    review_token = _login_review(client)
    # 2. Admin role even with Google provider + allowlisted email
    admin_google_token, _ = session_manager.mint_token(
        secret=TEST_SESSION_SECRET,
        user_id="admin:alice",
        tenant_id="tenant:admin",
        role="admin",
        is_admin=True,
        auth_provider="google",
        display_name="Admin Alice",
        email="alice@example.com",
        ttl_seconds=3600,
    )
    # 3. beta_creator role with non-Google provider
    non_google_beta_token, _ = session_manager.mint_token(
        secret=TEST_SESSION_SECRET,
        user_id="internal:alice",
        tenant_id="tenant:internal",
        role="beta_creator",
        is_admin=False,
        auth_provider="internal",
        display_name="Internal Alice",
        email="alice@example.com",
        ttl_seconds=3600,
    )

    for tok in (review_token, admin_google_token, non_google_beta_token):
        headers = {"Authorization": f"Bearer {tok}"}
        q_resp = client.get("/api/v1/quota/status", headers=headers)
        assert q_resp.status_code == 200
        q_body = q_resp.json()
        assert q_body["generation_enabled"] is False
        assert (
            q_body["fail_closed_reason"]
            == "AI generation is available only for invited Google accounts."
        )

        g_resp = client.post(
            "/api/v1/generate",
            json={"mode": "svg_layering", "prompt": "Blocked", "aspect_ratio": "1:1"},
            headers=headers,
        )
        assert g_resp.status_code == 403
        assert provider_calls == 0

    # Confirm zero monthly debits in SQLite
    alice_token = _login_google(client, "alice-google-token")
    q_alice = client.get(
        "/api/v1/quota/status", headers={"Authorization": f"Bearer {alice_token}"}
    ).json()
    assert q_alice["monthly_global_used"] == 0
    assert q_alice["monthly_remaining"] == 100
    assert q_alice["generation_enabled"] is True


@pytest.mark.parametrize(
    "config_case",
    [
        "missing_token_cmd",
        "non_executable_token_cmd",
        "missing_quota_db",
        "in_memory_quota_guard",
        "missing_unit_price",
        "invalid_unit_price",
        "missing_baseline",
        "negative_baseline",
    ],
)
def test_quota_status_fails_closed_on_missing_or_invalid_service_config(
    tmp_path: Path, config_case: str
) -> None:
    non_exec = tmp_path / "nonexec-token.sh"
    non_exec.write_text("#!/bin/sh\necho hi\n", encoding="utf-8")
    non_exec.chmod(0o644)

    overrides: dict[str, Any] = {}
    custom_guard: OptionBQuotaGuard | None = None

    if config_case == "missing_token_cmd":
        overrides["token_cmd"] = ""
    elif config_case == "non_executable_token_cmd":
        overrides["token_cmd"] = str(non_exec)
    elif config_case == "missing_quota_db":
        overrides["db_path"] = ""
    elif config_case == "in_memory_quota_guard":
        custom_guard = OptionBQuotaGuard(unit_price_usd=0.07, gcp_monthly_baseline_usd=0.0)
    elif config_case == "missing_unit_price":
        overrides["unit_price"] = None
    elif config_case == "invalid_unit_price":
        overrides["unit_price"] = 0.0
    elif config_case == "missing_baseline":
        overrides["baseline_usd"] = None
    elif config_case == "negative_baseline":
        overrides["baseline_usd"] = -1.0

    settings = _make_settings(tmp_path, **overrides)
    app = create_app(
        settings=settings,
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        quota_guard=custom_guard,
    )
    client = TestClient(app)
    token = _login_google(client, "alice-google-token")

    resp = client.get(
        "/api/v1/quota/status",
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["generation_enabled"] is False
    assert body["monthly_remaining"] == 0
    assert body["fail_closed_reason"] == "Cloud AI generation is temporarily unavailable."

    # Never leak paths, env var names, allowlists, or trademarks
    serialized = json.dumps(body)
    for forbidden in (
        "PEEL_",
        str(tmp_path),
        "quota.db",
        "nonexec-token.sh",
        "bob@example.com",
        "canva",
        "nano banana",
    ):
        assert forbidden.lower() not in serialized.lower()


def test_quota_status_daily_and_monthly_exhaustion_reasons_and_boundary_math(
    tmp_path: Path,
) -> None:
    svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100"><text x="10" y="50">Ok</text></svg>'

    # 1. Exact budget boundary: baseline=19.00, unit_price=0.50 -> 1 call allowed, 2nd blocked
    app_budget = create_app(
        settings=_make_settings(
            tmp_path,
            db_path=str(tmp_path / "b4-budget.db"),
            unit_price=0.50,
            baseline_usd=19.00,
        ),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: httpx.Response(200, json=_simple_svg_response(svg))
        ),
    )
    client_b = TestClient(app_budget)
    tok_b = _login_google(client_b, "alice-google-token")
    hb = {"Authorization": f"Bearer {tok_b}"}

    q0 = client_b.get("/api/v1/quota/status", headers=hb).json()
    assert q0["monthly_remaining"] == 1
    assert q0["generation_enabled"] is True

    g1 = client_b.post(
        "/api/v1/generate",
        json={"mode": "svg_layering", "prompt": "One call", "aspect_ratio": "1:1"},
        headers=hb,
    )
    assert g1.status_code == 200
    assert g1.json()["quota"]["monthly_remaining"] == 0

    q1 = client_b.get("/api/v1/quota/status", headers=hb).json()
    assert q1["monthly_remaining"] == 0
    assert q1["generation_enabled"] is False
    assert (
        q1["fail_closed_reason"]
        == "Monthly beta generation capacity has been reached."
    )

    # 2. Daily cap exhausted -> generation_enabled False + clear daily reason
    app_daily = create_app(
        settings=_make_settings(
            tmp_path,
            db_path=str(tmp_path / "b4-daily.db"),
            unit_price=0.05,
            baseline_usd=0.0,
        ),
        google_verifier=FakeGoogleTokenVerifier(_google_tokens()),
        vertex_transport=httpx.MockTransport(
            lambda req: httpx.Response(200, json=_simple_svg_response(svg))
        ),
    )
    client_d = TestClient(app_daily)
    tok_d = _login_google(client_d, "alice-google-token")
    hd = {"Authorization": f"Bearer {tok_d}"}
    for _ in range(15):
        assert (
            client_d.post(
                "/api/v1/generate",
                json={"mode": "svg_layering", "prompt": "Daily", "aspect_ratio": "1:1"},
                headers=hd,
            ).status_code
            == 200
        )

    qd = client_d.get("/api/v1/quota/status", headers=hd).json()
    assert qd["daily_remaining"] == 0
    assert qd["monthly_remaining"] == 85
    assert qd["generation_enabled"] is False
    assert (
        qd["fail_closed_reason"]
        == "Daily generation limit reached. Resets at next UTC midnight."
    )


def test_pillow_max_image_pixels_never_mutated_and_bounds_enforced(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    sentinel_max_pixels = 77_777_777
    monkeypatch.setattr(Image, "MAX_IMAGE_PIXELS", sentinel_max_pixels)

    # RGB PNG -> RGBA normalization does not mutate Image.MAX_IMAGE_PIXELS
    rgb_img = Image.new("RGB", (48, 32), (100, 150, 200))
    rgb_buf = io.BytesIO()
    rgb_img.save(rgb_buf, format="PNG")
    out_png = normalize_output_png_to_rgba(_b64(rgb_buf.getvalue()))
    assert out_png.width == 48
    assert out_png.height == 32
    assert Image.MAX_IMAGE_PIXELS == sentinel_max_pixels

    # Embedded JPEG -> PNG normalization does not mutate Image.MAX_IMAGE_PIXELS
    jpg_bytes = _make_jpeg_bytes(64, 48)
    out_emb = normalize_embedded_image_to_png(_b64(jpg_bytes), "image/jpeg")
    assert out_emb.mime_type == "image/png"
    assert out_emb.width == 64
    assert out_emb.height == 48
    assert Image.MAX_IMAGE_PIXELS == sentinel_max_pixels

    # Oversized dimensions are still strictly rejected without touching Image.MAX_IMAGE_PIXELS
    oversized_png = _make_fake_png_header_only(2049, 2049)
    with pytest.raises(ImageValidationError, match="exceed maximum"):
        normalize_output_png_to_rgba(_b64(oversized_png))
    assert Image.MAX_IMAGE_PIXELS == sentinel_max_pixels

    oversized_emb_png = _make_fake_png_header_only(4097, 100)
    with pytest.raises(ImageValidationError, match="exceed maximum"):
        normalize_embedded_image_to_png(_b64(oversized_emb_png), "image/png")
    assert Image.MAX_IMAGE_PIXELS == sentinel_max_pixels
