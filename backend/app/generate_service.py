"""Shared generation validation, response schemas, and execution helpers.

Reused identically by synchronous `POST /api/v1/generate` (B4) and asynchronous
background generation jobs (`POST /api/v1/generate/jobs` in B5) so both paths
share the exact same Vertex client, SVG sanitizer, image validation, and
`GenerateResponse` builder.
"""

from __future__ import annotations

import base64
import re
from dataclasses import dataclass
from typing import Literal

from pydantic import BaseModel

from app.image_validation import (
    ImageValidationError,
    OutputImageSanitizationError,
    normalize_layer_edit_png,
    validate_uploaded_image,
)
from app.quota import QuotaStatus
from app.svg_sanitizer import sanitize_and_extract_svg
from app.vertex_client import VertexGenerateClient

GenerateModeLiteral = Literal["svg_layering", "raster_decompose", "layer_edit"]

ASPECT_RATIO_DIMENSIONS: dict[str, tuple[int, int]] = {
    "1:1": (1080, 1080),
    "4:5": (1080, 1350),
    "9:16": (1080, 1920),
    "16:9": (1920, 1080),
}

PROMPT_PREVIEW_MAX_CHARS = 120
TARGET_LAYER_NAME_MAX_CHARS = 120
TARGET_ID_RE = re.compile(r"^[A-Za-z0-9._:-]{1,128}$")
_WHITESPACE_RE = re.compile(r"\s+")


class GenerateInputValidationError(ValueError):
    """Raised when generation request prompt/mode/image bounds fail validation (-> 422)."""


class GeneratedLayerResponse(BaseModel):
    id: str
    name: str
    type: Literal["text", "shape", "image"]
    x: float
    y: float
    width: float
    height: float
    rotation: float
    visible: bool
    locked: bool
    z_index: int
    fill_hex: str
    stroke_hex: str
    stroke_width: float
    shape_kind: Literal["rectangle", "roundedCard", "circle", "pill"]
    text: str | None = None
    font_size: float
    text_color_hex: str
    text_align: Literal["left", "center", "right"]
    image_png_base64: str | None = None


class GenerateQuotaResponse(BaseModel):
    daily_used: int
    daily_limit: int
    daily_remaining: int
    reset_at: str
    monthly_used: int
    monthly_limit: int
    monthly_remaining: int


class GenerateResponse(BaseModel):
    mode: GenerateModeLiteral
    aspect_ratio: Literal["1:1", "4:5", "9:16", "16:9"]
    canvas_width: int
    canvas_height: int
    svg_markup: str | None = None
    preview_png_base64: str | None = None
    layers: list[GeneratedLayerResponse]
    quota: GenerateQuotaResponse


@dataclass(frozen=True)
class ValidatedGenerateInput:
    mode: GenerateModeLiteral
    prompt: str
    aspect_ratio: Literal["1:1", "4:5", "9:16", "16:9"]
    style_preset: str | None
    image_base64: str | None
    image_mime_type: str | None
    target_project_id: str | None = None
    target_layer_id: str | None = None
    target_layer_name: str | None = None


def quota_status_to_response(quota_status: QuotaStatus) -> GenerateQuotaResponse:
    """Convert an Option B QuotaStatus snapshot into the public GenerateQuotaResponse."""
    return GenerateQuotaResponse(
        daily_used=quota_status.daily_used,
        daily_limit=quota_status.daily_limit,
        daily_remaining=quota_status.daily_remaining,
        reset_at=quota_status.reset_at,
        monthly_used=quota_status.monthly_global_used,
        monthly_limit=quota_status.monthly_global_cap,
        monthly_remaining=quota_status.monthly_remaining,
    )


def make_prompt_preview(prompt: str, max_chars: int = PROMPT_PREVIEW_MAX_CHARS) -> str:
    """Build a safely truncated, single-line preview of a user's trimmed prompt."""
    collapsed = _WHITESPACE_RE.sub(" ", prompt.strip())
    if len(collapsed) <= max_chars:
        return collapsed
    if max_chars <= 3:
        return collapsed[:max_chars]
    return collapsed[: max_chars - 3].rstrip() + "..."


def validate_generate_input(
    *,
    mode: GenerateModeLiteral,
    prompt: str,
    aspect_ratio: Literal["1:1", "4:5", "9:16", "16:9"],
    style_preset: str | None,
    image_base64: str | None,
    image_mime_type: str | None,
    target_project_id: str | None = None,
    target_layer_id: str | None = None,
    target_layer_name: str | None = None,
) -> ValidatedGenerateInput:
    """Validate trimmed prompt, mode requirements, targeting metadata, and uploaded image bounds."""
    trimmed_prompt = prompt.strip()
    if not (1 <= len(trimmed_prompt) <= 1500):
        raise GenerateInputValidationError(
            "Prompt must be between 1 and 1500 characters"
        )

    cleaned_style = style_preset.strip() if style_preset else None
    if cleaned_style == "":
        cleaned_style = None

    if target_project_id is not None and not TARGET_ID_RE.fullmatch(target_project_id):
        raise GenerateInputValidationError(
            "target_project_id must match ^[A-Za-z0-9._:-]{1,128}$"
        )

    if target_layer_id is not None and not TARGET_ID_RE.fullmatch(target_layer_id):
        raise GenerateInputValidationError(
            "target_layer_id must match ^[A-Za-z0-9._:-]{1,128}$"
        )

    cleaned_target_layer_name = (
        target_layer_name.strip() if target_layer_name is not None else None
    )
    if cleaned_target_layer_name == "":
        cleaned_target_layer_name = None
    if (
        cleaned_target_layer_name is not None
        and len(cleaned_target_layer_name) > TARGET_LAYER_NAME_MAX_CHARS
    ):
        raise GenerateInputValidationError(
            f"target_layer_name must be at most {TARGET_LAYER_NAME_MAX_CHARS} characters"
        )

    if mode == "raster_decompose" and not image_base64:
        raise GenerateInputValidationError(
            "An uploaded image is required for raster decomposition"
        )

    if mode == "layer_edit":
        if not image_base64:
            raise GenerateInputValidationError(
                "An uploaded PNG image is required for layer editing"
            )
        if image_mime_type is None or image_mime_type.strip().lower() != "image/png":
            raise GenerateInputValidationError(
                "Layer editing requires image_mime_type to be image/png"
            )

    if (image_base64 is None) != (image_mime_type is None):
        raise GenerateInputValidationError(
            "image_base64 and image_mime_type must both be provided together"
        )

    validated_image_b64: str | None = None
    validated_image_mime: str | None = None
    if image_base64 is not None and image_mime_type is not None:
        try:
            validated_img = validate_uploaded_image(image_base64, image_mime_type)
        except ImageValidationError as exc:
            raise GenerateInputValidationError(str(exc)) from exc
        validated_image_b64 = validated_img.base64_data
        validated_image_mime = validated_img.mime_type

    return ValidatedGenerateInput(
        mode=mode,
        prompt=trimmed_prompt,
        aspect_ratio=aspect_ratio,
        style_preset=cleaned_style,
        image_base64=validated_image_b64,
        image_mime_type=validated_image_mime,
        target_project_id=target_project_id,
        target_layer_id=target_layer_id,
        target_layer_name=cleaned_target_layer_name,
    )


def execute_generation(
    *,
    vertex_client: VertexGenerateClient,
    validated: ValidatedGenerateInput,
    quota_response: GenerateQuotaResponse,
) -> GenerateResponse:
    """Execute one Vertex AI generation call and build a sanitized GenerateResponse."""
    canvas_width, canvas_height = ASPECT_RATIO_DIMENSIONS[validated.aspect_ratio]

    if validated.mode == "svg_layering":
        svg_output = vertex_client.generate_svg(
            prompt=validated.prompt,
            aspect_ratio=validated.aspect_ratio,
            style_preset=validated.style_preset,
            image_base64=validated.image_base64,
            image_mime_type=validated.image_mime_type,
        )
        sanitized = sanitize_and_extract_svg(
            svg_output.raw_svg,
            canvas_width=canvas_width,
            canvas_height=canvas_height,
            preview_png_base64=svg_output.preview_png_base64,
        )
        layers = [
            GeneratedLayerResponse(**layer_dict) for layer_dict in sanitized.layers
        ]
        return GenerateResponse(
            mode="svg_layering",
            aspect_ratio=validated.aspect_ratio,
            canvas_width=canvas_width,
            canvas_height=canvas_height,
            svg_markup=sanitized.svg_markup,
            preview_png_base64=svg_output.preview_png_base64,
            layers=layers,
            quota=quota_response,
        )

    if validated.mode == "layer_edit":
        assert (
            validated.image_base64 is not None and validated.image_mime_type is not None
        )
        original_png_bytes: bytes | None = base64.b64decode(
            validated.image_base64, validate=True
        )
        try:
            edit_output = vertex_client.generate_layer_edit(
                prompt=validated.prompt,
                aspect_ratio=validated.aspect_ratio,
                style_preset=validated.style_preset,
                image_base64=validated.image_base64,
                image_mime_type=validated.image_mime_type,
            )
            try:
                normalized_png, orig_w, orig_h = normalize_layer_edit_png(
                    edit_output.raw_png_bytes,
                    original_png_bytes=original_png_bytes,
                )
            except OutputImageSanitizationError:
                raise
            except ImageValidationError as exc:
                raise OutputImageSanitizationError(str(exc)) from exc
        finally:
            original_png_bytes = None

        normalized_b64 = base64.b64encode(normalized_png).decode("ascii")
        layer_name = validated.target_layer_name or "Edited Layer"
        return GenerateResponse(
            mode="layer_edit",
            aspect_ratio=validated.aspect_ratio,
            canvas_width=orig_w,
            canvas_height=orig_h,
            svg_markup=None,
            preview_png_base64=normalized_b64,
            layers=[
                GeneratedLayerResponse(
                    id="layer-edit-1",
                    name=layer_name,
                    type="image",
                    x=0.0,
                    y=0.0,
                    width=float(orig_w),
                    height=float(orig_h),
                    rotation=0.0,
                    visible=True,
                    locked=False,
                    z_index=0,
                    fill_hex="#FFFFFF",
                    stroke_hex="#000000",
                    stroke_width=0.0,
                    shape_kind="rectangle",
                    text=None,
                    font_size=16.0,
                    text_color_hex="#111827",
                    text_align="left",
                    image_png_base64=normalized_b64,
                )
            ],
            quota=quota_response,
        )

    assert (
        validated.image_base64 is not None and validated.image_mime_type is not None
    )
    raster_output = vertex_client.generate_raster_decompose(
        prompt=validated.prompt,
        aspect_ratio=validated.aspect_ratio,
        style_preset=validated.style_preset,
        image_base64=validated.image_base64,
        image_mime_type=validated.image_mime_type,
    )
    raster_layers: list[GeneratedLayerResponse] = []
    for idx, png_b64 in enumerate(raster_output.png_layers_base64):
        layer_name = "Background" if idx == 0 else f"Layer {idx}"
        raster_layers.append(
            GeneratedLayerResponse(
                id=f"layer-{idx + 1}",
                name=layer_name,
                type="image",
                x=0.0,
                y=0.0,
                width=float(canvas_width),
                height=float(canvas_height),
                rotation=0.0,
                visible=True,
                locked=False,
                z_index=idx,
                fill_hex="#FFFFFF",
                stroke_hex="#111827",
                stroke_width=0.0,
                shape_kind="rectangle",
                text=None,
                font_size=48.0,
                text_color_hex="#111827",
                text_align="left",
                image_png_base64=png_b64,
            )
        )
    return GenerateResponse(
        mode="raster_decompose",
        aspect_ratio=validated.aspect_ratio,
        canvas_width=canvas_width,
        canvas_height=canvas_height,
        svg_markup=None,
        preview_png_base64=raster_output.png_layers_base64[0],
        layers=raster_layers,
        quota=quota_response,
    )
