"""Build 1.0 (9) tests for object-separation prompts and SVG sanitizer fidelity/security.

Zero live/paid provider calls: all Vertex HTTP interactions use httpx.MockTransport.
"""

from __future__ import annotations

import uuid

import base64
import io
import json
import re
import xml.etree.ElementTree as ET
from typing import Any

import httpx
import pytest
from PIL import Image

from app.generate_service import GeneratedLayerResponse
from app.svg_sanitizer import (
    MAX_SVG_BYTES,
    MAX_SVG_NODES,
    SvgSanitizationError,
    sanitize_and_extract_svg,
)
from app.vertex_client import (
    MAX_DECOMPOSE_LAYERS,
    MIN_DECOMPOSE_LAYERS,
    VERTEX_IMAGE_SIZE,
    VERTEX_MAX_OUTPUT_TOKENS,
    VertexGenerateClient,
    VertexResponseError,
    VertexTimeoutError,
    build_vertex_payload,
)


class _StaticTokenProvider:
    def get_access_token(self) -> str:
        return f"test-vertex-token-{uuid.uuid4().hex}"


def _make_png_b64(
    width: int = 32,
    height: int = 32,
    color: tuple[int, int, int, int] = (200, 120, 60, 255),
) -> str:
    img = Image.new("RGBA", (width, height), color)
    buf = io.BytesIO()
    img.save(buf, format="PNG")
    return base64.b64encode(buf.getvalue()).decode("ascii")


def _build_rich_12_object_supported_svg() -> str:
    """Rich 12-object scene using ONLY genuinely supported SVG elements + safe <defs>."""
    vehicle_png = _make_png_b64(48, 32, (220, 38, 38, 220))
    driver_png = _make_png_b64(32, 32, (250, 204, 21, 220))
    flag_png = _make_png_b64(24, 32, (248, 250, 252, 200))
    return f"""<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080">
  <defs>
    <linearGradient id="sky-grad" x1="0%" y1="0%" x2="0%" y2="100%">
      <stop offset="0%" stop-color="#0F172A"/>
      <stop offset="100%" stop-color="#1E3A8A"/>
    </linearGradient>
    <radialGradient id="sun-glow" cx="50%" cy="50%" r="50%">
      <stop offset="0%" stop-color="#FDE047"/>
      <stop offset="100%" stop-color="#F59E0B"/>
    </radialGradient>
    <clipPath id="card-clip">
      <rect x="0" y="0" width="1080" height="1080"/>
    </clipPath>
  </defs>
  <g id="g-background" data-name="Background" clip-path="url(#card-clip)">
    <rect x="0" y="0" width="1080" height="1080" fill="url(#sky-grad)"/>
  </g>
  <g id="g-sun" data-name="Sun Disc">
    <circle cx="880" cy="240" r="90" fill="url(#sun-glow)"/>
  </g>
  <g id="g-shadow" data-name="Ground Shadow">
    <ellipse cx="520" cy="760" rx="280" ry="32" fill="#020617"/>
  </g>
  <g id="g-vehicle" data-name="Vehicle Cutout">
    <image href="data:image/png;base64,{vehicle_png}" x="220" y="590" width="540" height="160"/>
  </g>
  <g id="g-driver" data-name="Driver Cutout">
    <image href="data:image/png;base64,{driver_png}" x="420" y="530" width="100" height="100"/>
  </g>
  <g id="g-prop-flag" data-name="Racing Flag">
    <image href="data:image/png;base64,{flag_png}" x="790" y="510" width="110" height="120"/>
  </g>
  <g id="g-badge" data-name="Promo Badge">
    <rect id="badge-shape" data-name="Promo Badge" x="760" y="90" width="220" height="72" rx="36" fill="#F59E0B"/>
  </g>
  <g id="g-badge-label" data-name="Badge Label">
    <text id="badge-text" data-name="Badge Label" x="870" y="138" text-anchor="middle" font-size="32" fill="#111827">LIMITED</text>
  </g>
  <g id="g-title" data-name="Title">
    <text id="title-text" data-name="Title" x="100" y="190" font-size="84" fill="#FFFFFF">Weekend Rally</text>
  </g>
  <g id="g-subtitle" data-name="Subtitle">
    <text id="subtitle-text" data-name="Subtitle" x="100" y="265" font-size="40" fill="#CBD5E1"><tspan>Coastal</tspan> <tspan>Drive</tspan> <tspan>Series</tspan></text>
  </g>
  <g id="g-price" data-name="Price">
    <text id="price-text" data-name="Price" x="100" y="965" font-size="68" fill="#FDE047">$49</text>
  </g>
  <g id="g-cta" data-name="CTA Button">
    <text id="cta-text" data-name="CTA Button" x="960" y="960" text-anchor="end" font-size="44" fill="#FFFFFF">Reserve Now</text>
  </g>
</svg>"""


# ---------------------------------------------------------------------------
# 1. Upgraded SVG Layering Prompt Builder (Generate & Upload-to-SVG)
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("with_upload", [False, True])
def test_svg_layering_prompt_includes_object_separation_and_preserves_invariants(
    with_upload: bool,
) -> None:
    kwargs: dict[str, Any] = {
        "mode": "svg_layering",
        "prompt": "Retro racing poster with car, driver, flags, and ticket price",
        "aspect_ratio": "4:5",
        "style_preset": "editorial_bold",
    }
    if with_upload:
        kwargs["image_base64"] = _make_png_b64()
        kwargs["image_mime_type"] = "image/png"

    payload = build_vertex_payload(**kwargs)
    parts = payload["contents"][0]["parts"]
    text_part = parts[-1]["text"]
    lower = text_part.lower()

    # Required object-separation guidance
    assert "8 to 15" in lower
    assert "do not artificially pad minimal designs" in lower
    assert 'data-name="..."' in text_part
    assert "<rect>, <circle>, <ellipse>" in text_part
    assert "<image>" in text_part
    assert "do not rely on unsupported <polygon>" in lower
    assert "complex <path> silhouettes" in lower
    assert "vehicle" in lower and "driver" in lower
    assert "props" in lower and "decorations" in lower and "shadow" in lower
    assert "badge" in lower and "labels" in lower
    assert "distinct live <text>" in lower
    assert "never flatten labels" in lower
    assert "<tspan>" in lower
    assert "title" in lower and "subtitle" in lower and "price" in lower and "cta" in lower

    # Strict invariants unchanged
    gen_cfg = payload["generationConfig"]
    assert VERTEX_IMAGE_SIZE == "1K"
    assert gen_cfg["maxOutputTokens"] == VERTEX_MAX_OUTPUT_TOKENS == 12000
    assert gen_cfg["responseModalities"] == ["TEXT", "IMAGE"]
    assert gen_cfg["imageConfig"] == {
        "aspectRatio": "4:5",
        "imageSize": "1K",
        "task": "SVG_LAYERING",
    }

    # inlineData only & zero trademark/internal names
    serialized = json.dumps(payload).lower()
    assert "filedata" not in serialized
    assert "gs://" not in serialized
    assert re.search(r"\bcanva\b", serialized) is None
    assert re.search(r"\bnano\s*banana\b", serialized) is None
    assert re.search(r"\boption\s*b\b", serialized) is None

    if with_upload:
        assert len(parts) == 2
        assert parts[0]["inlineData"]["mimeType"] == "image/png"
    else:
        assert len(parts) == 1


# ---------------------------------------------------------------------------
# 2. Upgraded Raster Decompose (Peel) Prompt Builder & Invariants
# ---------------------------------------------------------------------------


def test_raster_decompose_prompt_prioritizes_object_isolation_and_preserves_invariants() -> None:
    payload = build_vertex_payload(
        mode="raster_decompose",
        prompt="Peel race car, driver, flags, and signage from track backdrop",
        aspect_ratio="16:9",
        image_base64=_make_png_b64(),
        image_mime_type="image/png",
    )
    text_part = payload["contents"][0]["parts"][-1]["text"]
    lower = text_part.lower()

    # Required object-isolation guidance
    assert MIN_DECOMPOSE_LAYERS == 3
    assert MAX_DECOMPOSE_LAYERS == 6
    assert "3 to 6 aligned png layers" in lower
    assert "object isolation" in lower
    assert "transparent rgba png" in lower
    assert "even when they touch" in lower
    assert "backdrop" in lower
    assert "vehicle" in lower and "driver" in lower
    assert "props" in lower and "signage" in lower
    assert "transparent pixels" in lower
    assert "moved independently" in lower

    # Strict invariants unchanged
    img_cfg = payload["generationConfig"]["imageConfig"]
    assert img_cfg == {
        "aspectRatio": "16:9",
        "imageSize": "1K",
        "imageOutputOptions": {"mimeType": "image/png"},
    }
    assert "task" not in img_cfg
    assert "background" not in img_cfg

    serialized = json.dumps(payload).lower()
    assert re.search(r"\bcanva\b", serialized) is None
    assert re.search(r"\bnano\s*banana\b", serialized) is None
    assert re.search(r"\boption\s*b\b", serialized) is None


# ---------------------------------------------------------------------------
# 3. Single REST Call, Zero Retries, and 3..6 Layer Bounds
# ---------------------------------------------------------------------------


def test_vertex_client_single_rest_call_and_zero_retries_on_error_or_timeout() -> None:
    # 500 error -> exactly 1 call, zero retries
    error_calls = 0

    def error_handler(_req: httpx.Request) -> httpx.Response:
        nonlocal error_calls
        error_calls += 1
        return httpx.Response(500, json={"error": "upstream failure"})

    client_err = VertexGenerateClient(
        token_provider=_StaticTokenProvider(),
        transport=httpx.MockTransport(error_handler),
    )
    with pytest.raises(VertexResponseError):
        client_err.generate_svg(prompt="Poster", aspect_ratio="1:1")
    assert error_calls == 1

    # Timeout -> exactly 1 call, zero retries
    timeout_calls = 0

    def timeout_handler(req: httpx.Request) -> httpx.Response:
        nonlocal timeout_calls
        timeout_calls += 1
        raise httpx.ReadTimeout("timed out", request=req)

    client_timeout = VertexGenerateClient(
        token_provider=_StaticTokenProvider(),
        transport=httpx.MockTransport(timeout_handler),
    )
    with pytest.raises(VertexTimeoutError):
        client_timeout.generate_raster_decompose(
            prompt="Peel photo",
            aspect_ratio="1:1",
            image_base64=_make_png_b64(),
            image_mime_type="image/png",
        )
    assert timeout_calls == 1


@pytest.mark.parametrize("layer_count,should_succeed", [(2, False), (3, True), (6, True), (7, False)])
def test_raster_decompose_enforces_3_to_6_layer_bounds_in_single_call(
    layer_count: int, should_succeed: bool
) -> None:
    calls = 0
    png_b64 = _make_png_b64(16, 16)

    def handler(_req: httpx.Request) -> httpx.Response:
        nonlocal calls
        calls += 1
        parts = [
            {"inlineData": {"mimeType": "image/png", "data": png_b64}}
            for _ in range(layer_count)
        ]
        return httpx.Response(
            200,
            json={"candidates": [{"content": {"role": "model", "parts": parts}}]},
        )

    client = VertexGenerateClient(
        token_provider=_StaticTokenProvider(),
        transport=httpx.MockTransport(handler),
    )
    if should_succeed:
        out = client.generate_raster_decompose(
            prompt="Peel objects",
            aspect_ratio="1:1",
            image_base64=png_b64,
            image_mime_type="image/png",
        )
        assert len(out.png_layers_base64) == layer_count
    else:
        with pytest.raises(VertexResponseError, match="expected 3..6"):
            client.generate_raster_decompose(
                prompt="Peel objects",
                aspect_ratio="1:1",
                image_base64=png_b64,
                image_mime_type="image/png",
            )
    assert calls == 1


# ---------------------------------------------------------------------------
# 4. SVG Sanitizer: Supported 12-Object Scene & No BBox Rect Approximation
# ---------------------------------------------------------------------------


def test_svg_sanitizer_preserves_supported_12_object_scene_and_data_names() -> None:
    raw_svg = _build_rich_12_object_supported_svg()
    result = sanitize_and_extract_svg(raw_svg, canvas_width=1080, canvas_height=1080)

    layers = result.layers
    assert len(layers) == 12
    assert [layer["z_index"] for layer in layers] == list(range(12))
    assert [layer["id"] for layer in layers] == [f"layer-{i}" for i in range(1, 13)]

    # Every layer must satisfy the public Pydantic GeneratedLayerResponse schema
    validated = [GeneratedLayerResponse(**layer) for layer in layers]
    assert len(validated) == 12

    names = [layer["name"] for layer in layers]
    assert names == [
        "Background",
        "Sun Disc",
        "Ground Shadow",
        "Vehicle Cutout",
        "Driver Cutout",
        "Racing Flag",
        "Promo Badge",
        "Badge Label",
        "Title",
        "Subtitle",
        "Price",
        "CTA Button",
    ]

    # Gradient stop-color resolved for Background & Sun Disc
    assert layers[0]["type"] == "shape"
    assert layers[0]["fill_hex"] == "#0F172A"
    assert layers[1]["type"] == "shape"
    assert layers[1]["shape_kind"] == "circle"
    assert layers[1]["fill_hex"] == "#FDE047"
    assert layers[2]["type"] == "shape"
    assert layers[2]["shape_kind"] == "circle"

    # Separate transparent embedded <image> cutouts remain distinct image layers
    image_layers = [layer for layer in layers if layer["type"] == "image"]
    assert [img["name"] for img in image_layers] == [
        "Vehicle Cutout",
        "Driver Cutout",
        "Racing Flag",
    ]
    assert all(img["image_png_base64"] for img in image_layers)

    # Badge shape and its label are independent layers
    badge_shape = layers[6]
    badge_label = layers[7]
    assert badge_shape["type"] == "shape"
    assert badge_shape["shape_kind"] == "pill"
    assert badge_label["type"] == "text"
    assert badge_label["text"] == "LIMITED"

    # All 5 live text labels are independently movable text layers
    text_layers = [layer for layer in layers if layer["type"] == "text"]
    assert [(t["name"], t["text"]) for t in text_layers] == [
        ("Badge Label", "LIMITED"),
        ("Title", "Weekend Rally"),
        ("Subtitle", "Coastal Drive Series"),
        ("Price", "$49"),
        ("CTA Button", "Reserve Now"),
    ]

    # Reconstructed svg_markup retains separate <g id="..." data-name="..."> groups
    parsed = ET.fromstring(result.svg_markup)
    groups = [
        elem for elem in list(parsed) if elem.tag.rsplit("}", 1)[-1].lower() == "g"
    ]
    assert len(groups) == 12
    assert [g.attrib.get("id") for g in groups] == [f"layer-{i}" for i in range(1, 13)]
    assert [g.attrib.get("data-name") for g in groups] == names


def test_svg_sanitizer_never_converts_polygon_diagonal_line_or_path_into_solid_rects() -> None:
    """Unsupported geometry must NEVER be approximated as solid bounding-box <rect>s."""
    svg_with_unsupported_geometry = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080">
  <g id="g-triangle" data-name="Triangle Roof">
    <polygon points="540,120 240,420 840,420" fill="#DC2626"/>
  </g>
  <g id="g-diagonal" data-name="Diagonal Slash">
    <line x1="100" y1="900" x2="980" y2="180" stroke="#38BDF8" stroke-width="8"/>
  </g>
  <g id="g-silhouette" data-name="Car Silhouette">
    <path d="M 180 720 C 260 540, 620 520, 860 720 Z" fill="#1E293B"/>
  </g>
  <g id="g-title" data-name="Title">
    <text x="540" y="960" text-anchor="middle" font-size="64" fill="#111827">Clean Headline</text>
  </g>
</svg>"""

    # Without preview_png_base64: only the genuine live <text> layer is extracted (zero fake <rect>s!)
    res_no_preview = sanitize_and_extract_svg(
        svg_with_unsupported_geometry,
        canvas_width=1080,
        canvas_height=1080,
    )
    assert len(res_no_preview.layers) == 1
    assert res_no_preview.layers[0]["type"] == "text"
    assert res_no_preview.layers[0]["name"] == "Title"
    assert res_no_preview.layers[0]["text"] == "Clean Headline"
    assert "<rect" not in res_no_preview.svg_markup

    # With preview_png_base64: Build 8 fallback preserves visual fidelity as Background image + live text,
    # still NEVER emitting solid bounding-box <rect> layers for polygon/line/path!
    preview_b64 = _make_png_b64(64, 64, (240, 240, 240, 255))
    res_with_preview = sanitize_and_extract_svg(
        svg_with_unsupported_geometry,
        canvas_width=1080,
        canvas_height=1080,
        preview_png_base64=preview_b64,
    )
    assert len(res_with_preview.layers) == 2
    assert res_with_preview.layers[0]["type"] == "image"
    assert res_with_preview.layers[0]["name"] == "Background"
    assert res_with_preview.layers[1]["type"] == "text"
    assert res_with_preview.layers[1]["text"] == "Clean Headline"
    assert all(layer["type"] != "shape" for layer in res_with_preview.layers)
    assert "<rect" not in res_with_preview.svg_markup


@pytest.mark.parametrize(
    "injected_payload",
    [
        "<script>alert('xss')</script>",
        '<rect x="0" y="0" width="10" height="10" onload="alert(1)"/>',
        '<a href="javascript:alert(1)"><text x="10" y="20">Click</text></a>',
        '<image href="https://evil.example.com/tracker.png" width="10" height="10"/>',
        '<use href="https://evil.example.com/sprites.svg#icon"/>',
        '<rect x="0" y="0" width="10" height="10" fill="url(https://evil.example.com/g.svg#x)"/>',
        '<foreignObject width="100" height="100"><div/></foreignObject>',
    ],
)
def test_svg_sanitizer_blocks_xss_and_external_refs_inside_rich_scene(
    injected_payload: str,
) -> None:
    malicious_svg = _build_rich_12_object_supported_svg().replace(
        "</svg>", f"  {injected_payload}\n</svg>"
    )
    with pytest.raises(SvgSanitizationError):
        sanitize_and_extract_svg(malicious_svg, canvas_width=1080, canvas_height=1080)


def test_svg_sanitizer_preserves_size_and_node_count_security_caps() -> None:
    # Oversized SVG (> MAX_SVG_BYTES) rejected
    oversized = "<svg>" + (" " * (MAX_SVG_BYTES + 1)) + "</svg>"
    with pytest.raises(SvgSanitizationError, match="maximum size"):
        sanitize_and_extract_svg(oversized, canvas_width=1080, canvas_height=1080)

    # Excessive node count (> MAX_SVG_NODES) rejected
    many_rects = "".join(
        f'<rect x="{i}" y="0" width="1" height="1"/>' for i in range(MAX_SVG_NODES + 5)
    )
    too_many_nodes = (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100">{many_rects}</svg>'
    )
    with pytest.raises(SvgSanitizationError, match="maximum node count"):
        sanitize_and_extract_svg(too_many_nodes, canvas_width=1080, canvas_height=1080)
