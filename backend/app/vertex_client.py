"""Single-call Vertex AI REST client for Peel Studio generation.

Strictly enforces:
- Hard-pinned product project v1 REST endpoint (zero dynamic URL overrides).
- Keyless short-lived token obtained in memory from PEEL_VERTEX_TOKEN_COMMAND
  via subprocess.run([token_cmd], shell=False) — spaces in the executable path
  are preserved as a single argv element; tokens/stdout/stderr are never logged.
- inlineData ONLY for both request inputs and response outputs (zero fileData/gs://).
- Single REST call per operation, zero retries, timeout >= 300s (default 320s).
- Skips response parts marked with `"thought": true`.
"""

from __future__ import annotations

import base64
import binascii
import json
import logging
import os
import subprocess
from dataclasses import dataclass
from typing import Any, Protocol

import httpx

from app.image_validation import (
    ImageValidationError,
    MAX_EMBEDDED_IMAGE_DIM,
    MAX_EMBEDDED_IMAGE_PIXELS,
    MAX_OUTPUT_PNG_BYTES,
    MAX_RASTER_DECOMPOSE_DIM,
    MAX_RASTER_DECOMPOSE_PIXELS,
    OutputImageSanitizationError,
    decode_base64_strict,
    normalize_output_png_to_rgba,
    validate_output_png,
)

logger = logging.getLogger("peel_studio.vertex")

_GCP_PROJECT_ID = os.environ.get("GCP_PROJECT_ID", "your-gcp-project-id")

# Vertex AI v1 REST endpoint for Peel Studio product project.
VERTEX_GENERATE_URL = (
    f"https://aiplatform.googleapis.com/v1/projects/"
    f"{_GCP_PROJECT_ID}/locations/global/"
    "publishers/google/models/gemini-nano-banana-3:generateContent"
)

VERTEX_TIMEOUT_SECONDS = 320.0
TOKEN_COMMAND_TIMEOUT_SECONDS = 15.0
MAX_VERTEX_RESPONSE_BYTES = 48 * 1024 * 1024  # 48 MiB bounded HTTP response cap
VERTEX_MAX_OUTPUT_TOKENS = 12000
VERTEX_IMAGE_SIZE = "1K"
MIN_DECOMPOSE_LAYERS = 3
MAX_DECOMPOSE_LAYERS = 6

_TOOL_PART_KEYS = frozenset(
    {
        "functionCall",
        "functionResponse",
        "executableCode",
        "codeExecutionResult",
        "function_call",
        "function_response",
        "executable_code",
        "code_execution_result",
    }
)


class VertexConfigError(Exception):
    """Raised when Vertex token command or configuration is missing/invalid (-> 503)."""


class VertexTimeoutError(Exception):
    """Raised when the single Vertex REST call times out (-> 504)."""


class VertexResponseError(Exception):
    """Raised when Vertex returns an error status or invalid/missing media (-> 502)."""


class TokenProvider(Protocol):
    """Protocol for obtaining a short-lived Bearer access token in memory."""

    def get_access_token(self) -> str: ...


def validate_token_command(command_path: str | None) -> str:
    """Validate PEEL_VERTEX_TOKEN_COMMAND as a single executable path.

    Spaces in the executable path ARE allowed (the entire string is passed as
    `[command_path]` to `subprocess.run(..., shell=False)` without splitting).
    Rejects empty strings, newlines/NUL bytes, relative paths, non-files, and
    non-executable targets.
    """
    if not isinstance(command_path, str) or not command_path or not command_path.strip():
        raise VertexConfigError("Vertex token command is not configured")
    if any(ch in command_path for ch in ("\n", "\r", "\x00")):
        raise VertexConfigError("Vertex token command contains forbidden control characters")
    if not os.path.isabs(command_path):
        raise VertexConfigError("Vertex token command must be an absolute path")
    if not os.path.isfile(command_path):
        raise VertexConfigError("Vertex token command does not point to an existing file")
    if not os.access(command_path, os.X_OK):
        raise VertexConfigError("Vertex token command is not executable")
    return command_path


def is_valid_token_command(command_path: str | None) -> bool:
    try:
        validate_token_command(command_path)
        return True
    except VertexConfigError:
        return False


class SubprocessTokenProvider:
    """Executes a validated fixed executable path with shell=False and reads stdout in memory."""

    def __init__(self, command_path: str) -> None:
        self._command_path = validate_token_command(command_path)

    def get_access_token(self) -> str:
        try:
            proc = subprocess.run(
                [self._command_path],
                shell=False,
                capture_output=True,
                text=True,
                timeout=TOKEN_COMMAND_TIMEOUT_SECONDS,
                check=False,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            logger.error("Vertex token command execution failed")
            raise VertexConfigError("Vertex authentication token unavailable") from exc

        token = (proc.stdout or "").strip()
        if proc.returncode != 0 or not token:
            logger.error(
                "Vertex token command returned non-zero status=%s", proc.returncode
            )
            raise VertexConfigError("Vertex authentication token unavailable")
        return token


@dataclass(frozen=True)
class VertexSvgOutput:
    raw_svg: str
    preview_png_base64: str | None


@dataclass(frozen=True)
class VertexRasterOutput:
    png_layers_base64: list[str]


@dataclass(frozen=True)
class VertexLayerEditOutput:
    raw_png_bytes: bytes


def _build_prompt_text(
    *,
    mode: str,
    prompt: str,
    aspect_ratio: str,
    style_preset: str | None,
) -> str:
    style_clause = f" Style preset: {style_preset}." if style_preset else ""
    if mode == "svg_layering":
        return (
            f"Create a clean, layered editable SVG graphic ({aspect_ratio} aspect ratio) "
            "with rich, meaningful object separation. "
            "When the scene is rich or multi-element, decompose it into 8 to 15 independently "
            "editable elements (do NOT artificially pad minimal designs with unnecessary layers). "
            'Separate each meaningful object into its own distinct <g id="..." data-name="..."> '
            "group with descriptive semantic names (for example: background, foreground vs background, "
            "vehicle separate from driver/person, props, decorations, ground shadows, and badge shapes "
            "separate from their labels). "
            "Use ONLY genuinely supported editable SVG elements: simple geometric shapes "
            "(<rect>, <circle>, <ellipse>), separate transparent embedded raster cutouts (<image>), "
            "and distinct live <text> elements. Do NOT rely on unsupported <polygon>, <polyline>, "
            "diagonal <line>, or complex <path> silhouettes — represent illustrated or organic "
            "subjects as separate transparent embedded <image> objects inside their own <g> groups. "
            "Emit a distinct live <text> element for each independent label (title, subtitle, price, "
            "badge text, CTA) with meaningful id and data-name attributes — NEVER flatten labels into "
            "images or combine independent labels as <tspan> runs inside a single <text> element — "
            f"so each imports as its own independently movable live text layer.{style_clause} "
            f"User request: {prompt}"
        )
    if mode == "layer_edit":
        return (
            "Edit ONLY this single isolated graphic layer according to the user's instruction. "
            "Return a single edited PNG image (do not decompose into multiple layers). "
            "Preserve the exact framing, scale, canvas position/registration, and silhouette alignment "
            "of the input layer. Preserve any transparent cutout background — do NOT add a solid "
            f"backdrop, frame, or opaque background if the input has transparency.{style_clause} "
            f"User edit instruction: {prompt}"
        )
    return (
        f"Decompose the uploaded image into {MIN_DECOMPOSE_LAYERS} to {MAX_DECOMPOSE_LAYERS} "
        f"aligned PNG layers ({aspect_ratio} aspect ratio) prioritizing clean object isolation: "
        "return layer 0 as the clean opaque backdrop/background with foreground subjects cleanly "
        "removed, and return each subsequent layer as an aligned transparent RGBA PNG isolating "
        "distinct meaningful subjects even when they touch in the source photo (for example: "
        "backdrop, vehicle or primary subject, driver or person, secondary props and decorations, "
        "and signage or text overlays). Surround isolated foreground subjects with transparent "
        f"pixels so each layer can be moved independently.{style_clause} "
        f"Guidance: {prompt}"
    )


def build_vertex_payload(
    *,
    mode: str,
    prompt: str,
    aspect_ratio: str,
    style_preset: str | None = None,
    image_base64: str | None = None,
    image_mime_type: str | None = None,
) -> dict[str, Any]:
    """Build the exact Vertex AI v1 generateContent JSON payload (inlineData only)."""
    parts: list[dict[str, Any]] = []
    if image_base64 and image_mime_type:
        parts.append(
            {
                "inlineData": {
                    "mimeType": image_mime_type,
                    "data": image_base64,
                }
            }
        )
    parts.append(
        {
            "text": _build_prompt_text(
                mode=mode,
                prompt=prompt,
                aspect_ratio=aspect_ratio,
                style_preset=style_preset,
            )
        }
    )

    if mode == "svg_layering":
        image_config: dict[str, Any] = {
            "aspectRatio": aspect_ratio,
            "imageSize": VERTEX_IMAGE_SIZE,
            "task": "SVG_LAYERING",
        }
    elif mode == "raster_decompose":
        # Explicitly omit `task` and `background` for single-call prompt-driven decomposition
        image_config = {
            "aspectRatio": aspect_ratio,
            "imageSize": VERTEX_IMAGE_SIZE,
            "imageOutputOptions": {"mimeType": "image/png"},
        }
    elif mode == "layer_edit":
        # Single-layer PNG edit: omit `task`, `background`, and multi-layer decomposition
        image_config = {
            "imageSize": VERTEX_IMAGE_SIZE,
            "imageOutputOptions": {"mimeType": "image/png"},
        }
    else:
        raise ValueError(f"Unsupported generation mode: {mode}")

    return {
        "contents": [{"role": "user", "parts": parts}],
        "generationConfig": {
            "maxOutputTokens": VERTEX_MAX_OUTPUT_TOKENS,
            "responseModalities": ["TEXT", "IMAGE"],
            "imageConfig": image_config,
        },
    }


def _extract_inline_parts(response_json: dict[str, Any]) -> list[tuple[str, str]]:
    """Extract (mime_type, base64_data) from non-thought inlineData parts only."""
    candidates = response_json.get("candidates")
    if not isinstance(candidates, list) or not candidates:
        raise VertexResponseError("Generation provider returned no candidates")

    first = candidates[0]
    content = first.get("content") if isinstance(first, dict) else None
    parts = content.get("parts") if isinstance(content, dict) else None
    if not isinstance(parts, list) or not parts:
        raise VertexResponseError("Generation provider returned no content parts")

    inline_items: list[tuple[str, str]] = []
    for part in parts:
        if not isinstance(part, dict):
            continue
        # Skip model thought parts and tool/function parts; ignore thoughtSignature fields
        if part.get("thought") is True:
            continue
        if any(key in part for key in _TOOL_PART_KEYS):
            continue
        # Reject fileData / GCS storage URIs (inlineData only)
        if "fileData" in part or "file_data" in part:
            raise VertexResponseError(
                "Generation provider returned unsupported storage reference"
            )
        inline = part.get("inlineData") or part.get("inline_data")
        if not isinstance(inline, dict):
            continue
        mime = str(inline.get("mimeType") or inline.get("mime_type") or "").strip().lower()
        data = inline.get("data")
        if mime and isinstance(data, str) and data.strip():
            inline_items.append((mime, data))
    return inline_items


class VertexGenerateClient:
    """Single-call, zero-retry Vertex AI REST client."""

    def __init__(
        self,
        *,
        token_provider: TokenProvider,
        timeout_seconds: float = VERTEX_TIMEOUT_SECONDS,
        max_response_bytes: int = MAX_VERTEX_RESPONSE_BYTES,
        transport: httpx.BaseTransport | None = None,
    ) -> None:
        if timeout_seconds < 300.0:
            raise ValueError("Vertex timeout must be at least 300 seconds")
        if max_response_bytes < 1:
            raise ValueError("max_response_bytes must be positive")
        self._token_provider = token_provider
        self._timeout_seconds = timeout_seconds
        self._max_response_bytes = max_response_bytes
        self._transport = transport

    def _post_once(self, payload: dict[str, Any]) -> dict[str, Any]:
        """Execute exactly ONE HTTP POST with zero retries, 48 MiB response cap, and zero secret/body logging."""
        token = self._token_provider.get_access_token()
        headers = {
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        }
        client_kwargs: dict[str, Any] = {
            "timeout": httpx.Timeout(self._timeout_seconds),
        }
        if self._transport is not None:
            client_kwargs["transport"] = self._transport

        raw_body = bytearray()
        try:
            with httpx.Client(**client_kwargs) as client:
                with client.stream(
                    "POST",
                    VERTEX_GENERATE_URL,
                    json=payload,
                    headers=headers,
                ) as response:
                    if response.status_code != 200:
                        logger.warning(
                            "Vertex generation returned HTTP status=%s",
                            response.status_code,
                        )
                        raise VertexResponseError(
                            "AI generation provider returned an error"
                        )

                    content_length_hdr = response.headers.get("content-length")
                    if content_length_hdr is not None:
                        try:
                            declared_len = int(content_length_hdr.strip())
                        except ValueError:
                            declared_len = 0
                        if declared_len > self._max_response_bytes:
                            logger.warning(
                                "Vertex response Content-Length exceeded limit"
                            )
                            raise VertexResponseError(
                                "AI generation provider response exceeded size limit"
                            )

                    for chunk in response.iter_bytes():
                        if not chunk:
                            continue
                        raw_body.extend(chunk)
                        if len(raw_body) > self._max_response_bytes:
                            logger.warning(
                                "Vertex streamed response body exceeded size limit"
                            )
                            raise VertexResponseError(
                                "AI generation provider response exceeded size limit"
                            )
        except VertexResponseError:
            raise
        except httpx.TimeoutException as exc:
            logger.warning("Vertex generation request timed out")
            raise VertexTimeoutError("AI generation request timed out") from exc
        except httpx.HTTPError as exc:
            logger.warning("Vertex generation transport error")
            raise VertexResponseError("AI generation provider request failed") from exc

        try:
            parsed = json.loads(bytes(raw_body).decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as exc:
            raise VertexResponseError(
                "AI generation provider returned malformed JSON"
            ) from exc

        if not isinstance(parsed, dict):
            raise VertexResponseError("AI generation provider returned invalid payload")
        return parsed

    def generate_svg(
        self,
        *,
        prompt: str,
        aspect_ratio: str,
        style_preset: str | None = None,
        image_base64: str | None = None,
        image_mime_type: str | None = None,
    ) -> VertexSvgOutput:
        payload = build_vertex_payload(
            mode="svg_layering",
            prompt=prompt,
            aspect_ratio=aspect_ratio,
            style_preset=style_preset,
            image_base64=image_base64,
            image_mime_type=image_mime_type,
        )
        body = self._post_once(payload)
        inline_items = _extract_inline_parts(body)

        raw_svg: str | None = None
        preview_png_b64: str | None = None

        for mime, b64_data in inline_items:
            if mime == "image/svg+xml" and raw_svg is None:
                try:
                    decoded = base64.b64decode("".join(b64_data.split()), validate=True)
                    raw_svg = decoded.decode("utf-8")
                except (binascii.Error, UnicodeDecodeError, ValueError) as exc:
                    raise VertexResponseError(
                        "Provider returned invalid SVG base64 payload"
                    ) from exc
            elif mime == "image/png" and preview_png_b64 is None:
                try:
                    validated = validate_output_png(
                        b64_data,
                        max_bytes=MAX_OUTPUT_PNG_BYTES,
                        max_dim=MAX_EMBEDDED_IMAGE_DIM,
                        max_pixels=MAX_EMBEDDED_IMAGE_PIXELS,
                    )
                    preview_png_b64 = validated.base64_data
                except ImageValidationError as exc:
                    raise VertexResponseError(
                        "Provider returned invalid preview PNG"
                    ) from exc

        if raw_svg is None:
            raise VertexResponseError("Provider did not return an SVG layer asset")

        return VertexSvgOutput(raw_svg=raw_svg, preview_png_base64=preview_png_b64)

    def generate_raster_decompose(
        self,
        *,
        prompt: str,
        aspect_ratio: str,
        style_preset: str | None = None,
        image_base64: str,
        image_mime_type: str,
    ) -> VertexRasterOutput:
        payload = build_vertex_payload(
            mode="raster_decompose",
            prompt=prompt,
            aspect_ratio=aspect_ratio,
            style_preset=style_preset,
            image_base64=image_base64,
            image_mime_type=image_mime_type,
        )
        body = self._post_once(payload)
        inline_items = _extract_inline_parts(body)

        validated_pngs: list[str] = []
        for mime, b64_data in inline_items:
            if mime != "image/png":
                continue
            try:
                validated = normalize_output_png_to_rgba(
                    b64_data,
                    max_bytes=MAX_OUTPUT_PNG_BYTES,
                    max_dim=MAX_RASTER_DECOMPOSE_DIM,
                    max_pixels=MAX_RASTER_DECOMPOSE_PIXELS,
                )
            except ImageValidationError as exc:
                raise VertexResponseError(
                    f"Provider returned invalid PNG layer: {exc}"
                ) from exc
            validated_pngs.append(validated.base64_data)

        if not (MIN_DECOMPOSE_LAYERS <= len(validated_pngs) <= MAX_DECOMPOSE_LAYERS):
            raise VertexResponseError(
                f"Provider returned {len(validated_pngs)} PNG layers; expected {MIN_DECOMPOSE_LAYERS}..{MAX_DECOMPOSE_LAYERS}"
            )

        return VertexRasterOutput(png_layers_base64=validated_pngs)

    def generate_layer_edit(
        self,
        *,
        prompt: str,
        aspect_ratio: str,
        style_preset: str | None = None,
        image_base64: str,
        image_mime_type: str,
    ) -> VertexLayerEditOutput:
        payload = build_vertex_payload(
            mode="layer_edit",
            prompt=prompt,
            aspect_ratio=aspect_ratio,
            style_preset=style_preset,
            image_base64=image_base64,
            image_mime_type=image_mime_type,
        )
        body = self._post_once(payload)
        inline_items = _extract_inline_parts(body)

        for mime, b64_data in inline_items:
            if mime != "image/png":
                continue
            try:
                raw_png = decode_base64_strict(b64_data, max_bytes=MAX_OUTPUT_PNG_BYTES)
            except ImageValidationError as exc:
                raise OutputImageSanitizationError(
                    f"Provider returned invalid edited PNG: {exc}"
                ) from exc
            return VertexLayerEditOutput(raw_png_bytes=raw_png)

        raise VertexResponseError("Provider did not return an edited PNG layer")
