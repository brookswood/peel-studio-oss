"""Pure-Python image header validation and safe JPEG-to-PNG normalization.

Enforces strict magic-byte, byte-size, and pixel-dimension bounds before any
image decoder is invoked:
- Uploaded images: <= 5 MB, image/png or image/jpeg, <= 4096x4096, <= 16_777_216 px
- Output raster decomposition PNGs: <= 8 MB, image/png, <= 2048x2048, <= 4_194_304 px
- SVG embedded images: <= 8 MB, image/png or image/jpeg, <= 4096x4096, <= 16_777_216 px
  (JPEG embedded images are safely re-encoded to PNG in memory via Pillow).
"""

from __future__ import annotations

import base64
import binascii
import io
import struct
from dataclasses import dataclass

from PIL import Image

PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
JPEG_SOI = b"\xff\xd8"
ALLOWED_UPLOAD_MIMES = frozenset({"image/png", "image/jpeg"})

MAX_UPLOAD_BYTES = 5 * 1024 * 1024  # 5 MB
MAX_UPLOAD_DIM = 4096
MAX_UPLOAD_PIXELS = 16_777_216

MAX_OUTPUT_PNG_BYTES = 8 * 1024 * 1024  # 8 MB
MAX_RASTER_DECOMPOSE_DIM = 2048
MAX_RASTER_DECOMPOSE_PIXELS = 4_194_304

MAX_EMBEDDED_IMAGE_BYTES = 8 * 1024 * 1024  # 8 MB
MAX_EMBEDDED_IMAGE_DIM = 4096
MAX_EMBEDDED_IMAGE_PIXELS = 16_777_216

# JPEG SOF markers that carry frame dimensions (excluding DHT 0xC4, JPG 0xC8, DAC 0xCC)
_JPEG_SOF_MARKERS = frozenset(
    {
        0xC0,
        0xC1,
        0xC2,
        0xC3,
        0xC5,
        0xC6,
        0xC7,
        0xC9,
        0xCA,
        0xCB,
        0xCD,
        0xCE,
        0xCF,
    }
)


class ImageValidationError(ValueError):
    """Raised when image bytes, MIME type, or dimensions fail validation."""


class OutputImageSanitizationError(ImageValidationError):
    """Raised when provider-returned output image bytes are corrupt or oversized."""


@dataclass(frozen=True)
class ValidatedImage:
    mime_type: str
    width: int
    height: int
    raw_bytes: bytes
    base64_data: str


def decode_base64_strict(data: str, *, max_bytes: int) -> bytes:
    """Strictly decode base64 with an early upper-bound length check."""
    if not isinstance(data, str):
        raise ImageValidationError("Image data must be a base64 string")
    cleaned = "".join(data.split())
    if not cleaned:
        raise ImageValidationError("Image data must not be empty")
    # Base64 expands 3 bytes -> 4 chars; reject obviously oversized payloads early
    max_b64_len = ((max_bytes + 2) // 3) * 4 + 4
    if len(cleaned) > max_b64_len:
        raise ImageValidationError(
            f"Image exceeds maximum allowed size of {max_bytes} bytes"
        )
    try:
        raw = base64.b64decode(cleaned, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ImageValidationError("Invalid base64 image payload") from exc
    if not raw:
        raise ImageValidationError("Decoded image payload is empty")
    if len(raw) > max_bytes:
        raise ImageValidationError(
            f"Image exceeds maximum allowed size of {max_bytes} bytes"
        )
    return raw


def parse_png_dimensions(raw: bytes) -> tuple[int, int]:
    """Parse PNG IHDR dimensions in pure Python after verifying magic bytes."""
    if len(raw) < 24 or not raw.startswith(PNG_SIGNATURE):
        raise ImageValidationError("Invalid PNG magic bytes")
    chunk_len, chunk_type = struct.unpack(">I4s", raw[8:16])
    if chunk_type != b"IHDR" or chunk_len != 13:
        raise ImageValidationError("Malformed PNG IHDR chunk")
    width, height = struct.unpack(">II", raw[16:24])
    if width < 1 or height < 1:
        raise ImageValidationError("Invalid PNG dimensions")
    return width, height


def parse_jpeg_dimensions(raw: bytes) -> tuple[int, int]:
    """Parse JPEG SOF frame dimensions in pure Python after verifying magic bytes."""
    if len(raw) < 4 or not raw.startswith(JPEG_SOI) or raw[2] != 0xFF:
        raise ImageValidationError("Invalid JPEG magic bytes")

    idx = 2
    length = len(raw)
    while idx < length:
        # Skip padding 0xFF bytes
        while idx < length and raw[idx] == 0xFF:
            idx += 1
        if idx >= length:
            break
        marker = raw[idx]
        idx += 1

        # Standalone markers without length
        if marker in (0xD8, 0xD9) or (0xD0 <= marker <= 0xD7) or marker == 0x01:
            if marker == 0xD9:  # EOI
                break
            continue

        if marker == 0xDA:  # SOS — image data begins, no SOF after this
            break

        if idx + 2 > length:
            raise ImageValidationError("Truncated JPEG segment header")
        seg_len = struct.unpack(">H", raw[idx : idx + 2])[0]
        if seg_len < 2 or idx + seg_len > length:
            raise ImageValidationError("Invalid JPEG segment length")

        if marker in _JPEG_SOF_MARKERS:
            if seg_len < 7:
                raise ImageValidationError("Truncated JPEG SOF segment")
            height, width = struct.unpack(">HH", raw[idx + 3 : idx + 7])
            if width < 1 or height < 1:
                raise ImageValidationError("Invalid JPEG dimensions")
            return width, height

        idx += seg_len

    raise ImageValidationError("JPEG missing SOF dimension header")


def _check_bounds(
    width: int, height: int, *, max_dim: int, max_pixels: int
) -> None:
    if width < 1 or height < 1 or width > max_dim or height > max_dim:
        raise ImageValidationError(
            f"Image dimensions {width}x{height} exceed maximum {max_dim}x{max_dim}"
        )
    if width * height > max_pixels:
        raise ImageValidationError(
            f"Image pixel count {width * height} exceeds maximum {max_pixels}"
        )


def validate_uploaded_image(
    image_base64: str, image_mime_type: str
) -> ValidatedImage:
    """Validate an uploaded input image against size, MIME, magic bytes, and pixel bounds."""
    mime = image_mime_type.strip().lower()
    if mime not in ALLOWED_UPLOAD_MIMES:
        raise ImageValidationError(
            "Unsupported image MIME type; allowed: image/png, image/jpeg"
        )

    raw = decode_base64_strict(image_base64, max_bytes=MAX_UPLOAD_BYTES)
    if mime == "image/png":
        width, height = parse_png_dimensions(raw)
    else:
        width, height = parse_jpeg_dimensions(raw)

    _check_bounds(
        width, height, max_dim=MAX_UPLOAD_DIM, max_pixels=MAX_UPLOAD_PIXELS
    )
    clean_b64 = base64.b64encode(raw).decode("ascii")
    return ValidatedImage(
        mime_type=mime,
        width=width,
        height=height,
        raw_bytes=raw,
        base64_data=clean_b64,
    )


def validate_output_png(
    image_base64: str,
    *,
    max_bytes: int = MAX_OUTPUT_PNG_BYTES,
    max_dim: int = MAX_RASTER_DECOMPOSE_DIM,
    max_pixels: int = MAX_RASTER_DECOMPOSE_PIXELS,
) -> ValidatedImage:
    """Validate a PNG returned by the generation provider."""
    raw = decode_base64_strict(image_base64, max_bytes=max_bytes)
    width, height = parse_png_dimensions(raw)
    _check_bounds(width, height, max_dim=max_dim, max_pixels=max_pixels)
    clean_b64 = base64.b64encode(raw).decode("ascii")
    return ValidatedImage(
        mime_type="image/png",
        width=width,
        height=height,
        raw_bytes=raw,
        base64_data=clean_b64,
    )


def normalize_output_png_to_rgba(
    image_base64: str,
    *,
    max_bytes: int = MAX_OUTPUT_PNG_BYTES,
    max_dim: int = MAX_RASTER_DECOMPOSE_DIM,
    max_pixels: int = MAX_RASTER_DECOMPOSE_PIXELS,
) -> ValidatedImage:
    """Validate a provider PNG (RGB or RGBA) and normalize non-RGBA PNGs to RGBA."""
    raw = decode_base64_strict(image_base64, max_bytes=max_bytes)
    width, height = parse_png_dimensions(raw)
    _check_bounds(width, height, max_dim=max_dim, max_pixels=max_pixels)

    try:
        with Image.open(io.BytesIO(raw)) as img:
            if img.format != "PNG":
                raise ImageValidationError("Output image is not a valid PNG")
            img_w, img_h = img.size
            _check_bounds(img_w, img_h, max_dim=max_dim, max_pixels=max_pixels)
            if img.mode == "RGBA":
                clean_b64 = base64.b64encode(raw).decode("ascii")
                return ValidatedImage(
                    mime_type="image/png",
                    width=img_w,
                    height=img_h,
                    raw_bytes=raw,
                    base64_data=clean_b64,
                )
            rgba_img = img.convert("RGBA")
            out_buf = io.BytesIO()
            rgba_img.save(out_buf, format="PNG", optimize=True)
            rgba_bytes = out_buf.getvalue()
    except ImageValidationError:
        raise
    except Exception as exc:
        raise ImageValidationError("Failed to decode output PNG image") from exc

    if len(rgba_bytes) > max_bytes:
        raise ImageValidationError(
            f"Normalized RGBA PNG exceeds maximum allowed size of {max_bytes} bytes"
        )

    out_w, out_h = parse_png_dimensions(rgba_bytes)
    _check_bounds(out_w, out_h, max_dim=max_dim, max_pixels=max_pixels)
    clean_b64 = base64.b64encode(rgba_bytes).decode("ascii")
    return ValidatedImage(
        mime_type="image/png",
        width=out_w,
        height=out_h,
        raw_bytes=rgba_bytes,
        base64_data=clean_b64,
    )


def normalize_embedded_image_to_png(
    image_base64: str,
    image_mime_type: str,
    *,
    max_bytes: int = MAX_EMBEDDED_IMAGE_BYTES,
    max_dim: int = MAX_EMBEDDED_IMAGE_DIM,
    max_pixels: int = MAX_EMBEDDED_IMAGE_PIXELS,
) -> ValidatedImage:
    """Validate an embedded PNG or JPEG data URI and normalize JPEGs to PNG."""
    mime = image_mime_type.strip().lower()
    if mime not in ALLOWED_UPLOAD_MIMES:
        raise ImageValidationError(
            "Unsupported embedded image MIME type; allowed: image/png, image/jpeg"
        )

    raw = decode_base64_strict(image_base64, max_bytes=max_bytes)
    if mime == "image/png":
        width, height = parse_png_dimensions(raw)
        _check_bounds(width, height, max_dim=max_dim, max_pixels=max_pixels)
        clean_b64 = base64.b64encode(raw).decode("ascii")
        return ValidatedImage(
            mime_type="image/png",
            width=width,
            height=height,
            raw_bytes=raw,
            base64_data=clean_b64,
        )

    # JPEG path: validate pure-Python SOF bounds first, then re-encode to PNG via Pillow
    width, height = parse_jpeg_dimensions(raw)
    _check_bounds(width, height, max_dim=max_dim, max_pixels=max_pixels)

    try:
        with Image.open(io.BytesIO(raw)) as img:
            if img.format != "JPEG":
                raise ImageValidationError("Embedded image is not a valid JPEG")
            img_w, img_h = img.size
            _check_bounds(img_w, img_h, max_dim=max_dim, max_pixels=max_pixels)
            converted = img.convert("RGB")
            out_buf = io.BytesIO()
            converted.save(out_buf, format="PNG", optimize=True)
            png_bytes = out_buf.getvalue()
    except ImageValidationError:
        raise
    except Exception as exc:
        raise ImageValidationError("Failed to decode embedded JPEG image") from exc

    if len(png_bytes) > max_bytes:
        raise ImageValidationError(
            f"Normalized PNG exceeds maximum allowed size of {max_bytes} bytes"
        )

    png_w, png_h = parse_png_dimensions(png_bytes)
    _check_bounds(png_w, png_h, max_dim=max_dim, max_pixels=max_pixels)
    clean_b64 = base64.b64encode(png_bytes).decode("ascii")
    return ValidatedImage(
        mime_type="image/png",
        width=png_w,
        height=png_h,
        raw_bytes=png_bytes,
        base64_data=clean_b64,
    )


def normalize_layer_edit_png(
    edited_bytes: bytes,
    *,
    original_png_bytes: bytes,
    max_bytes: int = MAX_OUTPUT_PNG_BYTES,
    max_dim: int = MAX_EMBEDDED_IMAGE_DIM,
    max_pixels: int = MAX_EMBEDDED_IMAGE_PIXELS,
) -> tuple[bytes, int, int]:
    """Normalize a single-layer AI edit output PNG while preserving registration & cutout alpha.

    Thread-safe and performs ZERO `PIL.Image.MAX_IMAGE_PIXELS` mutations:
    1. Validates PNG magic bytes, byte size, and pure-Python IHDR dimensions pre-decode.
    2. Decodes both original and edited PNGs to RGBA.
    3. Resizes edited image to match original `(orig_w, orig_h)` with LANCZOS if dimensions differ.
    4. If the original has transparency (`min_alpha < 250`) and the model flattened the output
       (`min_alpha >= 250`), preserves the original alpha channel (`edited.putalpha(orig_alpha)`).
       If the model returned genuine transparency (`min_alpha < 250`), keeps the model's alpha.
    5. Re-encodes as clean RGBA PNG bytes and returns `(png_bytes, orig_w, orig_h)`.
    """
    if not isinstance(original_png_bytes, (bytes, bytearray)) or not original_png_bytes:
        raise ImageValidationError("Original layer PNG payload is empty")
    if len(original_png_bytes) > MAX_UPLOAD_BYTES:
        raise ImageValidationError(
            f"Original layer PNG exceeds maximum allowed size of {MAX_UPLOAD_BYTES} bytes"
        )
    orig_hdr_w, orig_hdr_h = parse_png_dimensions(bytes(original_png_bytes))
    _check_bounds(
        orig_hdr_w, orig_hdr_h, max_dim=MAX_UPLOAD_DIM, max_pixels=MAX_UPLOAD_PIXELS
    )

    if not isinstance(edited_bytes, (bytes, bytearray)) or not edited_bytes:
        raise OutputImageSanitizationError("Edited layer PNG payload is empty")
    if len(edited_bytes) > max_bytes:
        raise OutputImageSanitizationError(
            f"Edited layer PNG exceeds maximum allowed size of {max_bytes} bytes"
        )
    try:
        edited_hdr_w, edited_hdr_h = parse_png_dimensions(bytes(edited_bytes))
        _check_bounds(
            edited_hdr_w, edited_hdr_h, max_dim=max_dim, max_pixels=max_pixels
        )
    except ImageValidationError as exc:
        raise OutputImageSanitizationError(str(exc)) from exc

    orig_rgba: Image.Image | None = None
    edited_rgba: Image.Image | None = None
    try:
        with Image.open(io.BytesIO(original_png_bytes)) as orig_raw:
            if orig_raw.format != "PNG":
                raise ImageValidationError("Original layer image is not a valid PNG")
            orig_w, orig_h = orig_raw.size
            _check_bounds(
                orig_w, orig_h, max_dim=MAX_UPLOAD_DIM, max_pixels=MAX_UPLOAD_PIXELS
            )
            orig_rgba = orig_raw.convert("RGBA")

        with Image.open(io.BytesIO(edited_bytes)) as edited_raw:
            if edited_raw.format != "PNG":
                raise OutputImageSanitizationError(
                    "Edited layer image is not a valid PNG"
                )
            edited_w, edited_h = edited_raw.size
            _check_bounds(edited_w, edited_h, max_dim=max_dim, max_pixels=max_pixels)
            edited_rgba = edited_raw.convert("RGBA")

        if (edited_w, edited_h) != (orig_w, orig_h):
            resized = edited_rgba.resize((orig_w, orig_h), Image.Resampling.LANCZOS)
            edited_rgba.close()
            edited_rgba = resized

        orig_alpha = orig_rgba.getchannel("A")
        orig_min_alpha, _ = orig_alpha.getextrema()
        edited_alpha = edited_rgba.getchannel("A")
        edited_min_alpha, _ = edited_alpha.getextrema()

        if orig_min_alpha < 250 and edited_min_alpha >= 250:
            edited_rgba.putalpha(orig_alpha)

        out_buf = io.BytesIO()
        edited_rgba.save(out_buf, format="PNG", optimize=True)
        png_bytes = out_buf.getvalue()
    except OutputImageSanitizationError:
        raise
    except ImageValidationError as exc:
        raise OutputImageSanitizationError(str(exc)) from exc
    except Exception as exc:
        raise OutputImageSanitizationError(
            "Failed to decode or normalize edited layer PNG"
        ) from exc
    finally:
        if orig_rgba is not None:
            orig_rgba.close()
        if edited_rgba is not None:
            edited_rgba.close()

    if len(png_bytes) > max_bytes:
        raise OutputImageSanitizationError(
            f"Normalized layer edit PNG exceeds maximum allowed size of {max_bytes} bytes"
        )

    out_w, out_h = parse_png_dimensions(png_bytes)
    _check_bounds(out_w, out_h, max_dim=max_dim, max_pixels=max_pixels)
    return (png_bytes, orig_w, orig_h)
