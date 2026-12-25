"""Strict SVG sanitizer, layer extractor, and clean SVG reconstructor.

Security & fidelity design:
- Hard-rejects DTD/entity declarations (<!DOCTYPE, <!ENTITY), <?xml-stylesheet,
  <script>, <foreignObject>, on* event handlers, javascript:/vbscript: URIs,
  external href/url(...) references, circular <use> graphs, >12 MB SVGs, and
  >2000 XML nodes.
- Safely drops <style> (including Google Fonts @import) and <filter> elements
  and filter="..." attributes without rejecting valid layered SVGs.
- Resolves <defs> and local <use href="#id"/> in paint order without duplicates
  or cycles, skipping filtered shadow duplicate <use> layers.
- Accepts embedded data:image/png;base64,... and data:image/jpeg;base64,...
  images, validates dimensions (<= 4096x4096), and normalizes JPEGs to PNG.
- Scales all layer coordinates from the SVG viewBox to the target canvas size.
- Reconstructs svg_markup strictly from the validated, normalized layers
  (never passes raw un-sanitized SVG through to clients).
"""

from __future__ import annotations

import re
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from typing import Any

from app.image_validation import (
    ImageValidationError,
    normalize_embedded_image_to_png,
)

MAX_SVG_BYTES = 12 * 1024 * 1024  # 12 MB (real 1K Gemini SVGs can be ~3.6+ MB)
MAX_SVG_NODES = 2000

_FORBIDDEN_RAW_PATTERNS = (
    re.compile(r"<!\s*doctype\b", re.IGNORECASE),
    re.compile(r"<!\s*entity\b", re.IGNORECASE),
    re.compile(r"<\?\s*xml-stylesheet\b", re.IGNORECASE),
)

_FORBIDDEN_TAGS = frozenset(
    {
        "script",
        "foreignobject",
        "iframe",
        "object",
        "embed",
        "audio",
        "video",
        "animate",
        "animatemotion",
        "animatetransform",
        "set",
        "handler",
    }
)

_DROPPED_TAGS = frozenset(
    {
        "style",
        "filter",
        "metadata",
        "title",
        "desc",
    }
)

_DATA_IMAGE_RE = re.compile(
    r"^data:(image/(?:png|jpeg));base64,([A-Za-z0-9+/=\s]+)$",
    re.IGNORECASE,
)

_EXTERNAL_URL_RE = re.compile(
    r"(?:https?:|ftp:|file:|//)",
    re.IGNORECASE,
)

_CSS_EXTERNAL_URL_RE = re.compile(
    r"url\(\s*['\"]?\s*(?:https?:|ftp:|file:|//)",
    re.IGNORECASE,
)

_TRANSLATE_RE = re.compile(
    r"translate\(\s*([+-]?\d*\.?\d+(?:[eE][+-]?\d+)?)"
    r"(?:[\s,]+([+-]?\d*\.?\d+(?:[eE][+-]?\d+)?))?\s*\)",
    re.IGNORECASE,
)

_HEX_COLOR_RE = re.compile(r"^#(?:[0-9a-fA-F]{3}|[0-9a-fA-F]{6})$")
_LOCAL_URL_REF_RE = re.compile(
    r"^url\(\s*['\"]?#([^)'\"\s]+)['\"]?\s*\)$",
    re.IGNORECASE,
)

_NAMED_COLORS: dict[str, str] = {
    "black": "#000000",
    "white": "#FFFFFF",
    "red": "#EF4444",
    "green": "#10B981",
    "blue": "#3B82F6",
    "yellow": "#F59E0B",
    "gray": "#6B7280",
    "grey": "#6B7280",
    "transparent": "#FFFFFF",
    "none": "#FFFFFF",
}


class SvgSanitizationError(ValueError):
    """Raised when SVG input violates security or structural constraints."""


@dataclass(frozen=True)
class SanitizedSvgResult:
    svg_markup: str
    layers: list[dict[str, Any]]


def _local_name(tag: str) -> str:
    if "}" in tag:
        return tag.rsplit("}", 1)[1].lower()
    return tag.lower()


def _parse_float(value: str | None, default: float = 0.0) -> float:
    if not value:
        return default
    cleaned = value.strip()
    for suffix in ("px", "pt", "%"):
        if cleaned.endswith(suffix):
            cleaned = cleaned[: -len(suffix)].strip()
    try:
        parsed = float(cleaned)
    except ValueError:
        return default
    return parsed


def _normalize_hex_color(value: str | None, default: str) -> str:
    if not value:
        return default
    cleaned = value.strip()
    if _HEX_COLOR_RE.match(cleaned):
        if len(cleaned) == 4:
            r, g, b = cleaned[1], cleaned[2], cleaned[3]
            return f"#{r}{r}{g}{g}{b}{b}".upper()
        return cleaned.upper()
    lower = cleaned.lower()
    if lower in _NAMED_COLORS:
        return _NAMED_COLORS[lower]
    return default


def _get_href(elem: ET.Element) -> str | None:
    for key, val in elem.attrib.items():
        if _local_name(key) == "href":
            return val.strip()
    return None


def _get_attr(elem: ET.Element, name: str) -> str | None:
    target = name.lower()
    for key, val in elem.attrib.items():
        if _local_name(key) == target:
            return val
    return None


def _humanize_name(raw: str | None, fallback: str) -> str:
    if not raw:
        return fallback
    raw_clean = re.sub(r"[\x00-\x1f]+", " ", raw).strip()
    if not raw_clean:
        return fallback
    cleaned = re.sub(r"^(?:layer|subject)[-_]+", "", raw_clean, flags=re.IGNORECASE)
    cleaned = re.sub(r"[-_]+", " ", cleaned).strip()
    cleaned = re.sub(r"\s+", " ", cleaned)
    if not cleaned:
        return fallback
    # Preserve explicit mixed-case labels from data-name (e.g. "CTA Button", "Promo Badge")
    if " " in raw_clean and any(ch.isupper() for ch in cleaned):
        return cleaned[:64]
    return cleaned.title()[:64]


def _resolve_paint_color(
    value: str | None,
    default: str,
    id_map: dict[str, ET.Element],
) -> str:
    if not value:
        return default
    trimmed = value.strip()
    ref_match = _LOCAL_URL_REF_RE.match(trimmed)
    if ref_match:
        target = id_map.get(ref_match.group(1))
        if target is not None and _local_name(target.tag) in (
            "lineargradient",
            "radialgradient",
        ):
            for child in list(target):
                if _local_name(child.tag) == "stop":
                    stop_color = _get_attr(child, "stop-color")
                    if stop_color:
                        return _normalize_hex_color(stop_color, default)
        return default
    return _normalize_hex_color(trimmed, default)


def _parse_translate(transform: str | None) -> tuple[float, float]:
    if not transform:
        return 0.0, 0.0
    dx, dy = 0.0, 0.0
    for match in _TRANSLATE_RE.finditer(transform):
        dx += float(match.group(1))
        if match.group(2) is not None:
            dy += float(match.group(2))
    return dx, dy


def _parse_viewbox(
    root: ET.Element, canvas_width: int, canvas_height: int
) -> tuple[float, float, float, float]:
    vb = _get_attr(root, "viewBox")
    if vb:
        parts = [p for p in re.split(r"[\s,]+", vb.strip()) if p]
        if len(parts) == 4:
            try:
                vx, vy, vw, vh = (float(p) for p in parts)
                if vw > 0 and vh > 0:
                    return vx, vy, vw, vh
            except ValueError:
                pass
    w = _parse_float(_get_attr(root, "width"), float(canvas_width))
    h = _parse_float(_get_attr(root, "height"), float(canvas_height))
    if w <= 0:
        w = float(canvas_width)
    if h <= 0:
        h = float(canvas_height)
    return 0.0, 0.0, w, h


def _validate_tree_security(root: ET.Element) -> tuple[dict[str, ET.Element], bool]:
    """Validate node count, forbidden tags, forbidden attributes, and <use> cycles."""
    id_map: dict[str, ET.Element] = {}
    node_count = 0
    has_complex_paths = False

    def _walk(elem: ET.Element, inside_dropped: bool) -> None:
        nonlocal node_count, has_complex_paths
        node_count += 1
        if node_count > MAX_SVG_NODES:
            raise SvgSanitizationError(
                f"SVG exceeds maximum node count of {MAX_SVG_NODES}"
            )

        tag = _local_name(elem.tag)
        if tag in _FORBIDDEN_TAGS:
            raise SvgSanitizationError(f"Forbidden SVG element <{tag}>")

        # Validate attributes on every element (even inside dropped containers)
        for attr_key, attr_val in elem.attrib.items():
            attr_name = _local_name(attr_key)
            val_str = str(attr_val or "")
            compact_val = re.sub(r"[\s\x00-\x1f]+", "", val_str).lower()

            if attr_name.startswith("on") and len(attr_name) > 2:
                raise SvgSanitizationError(
                    f"Forbidden SVG event handler attribute '{attr_name}'"
                )
            if "javascript:" in compact_val or "vbscript:" in compact_val:
                raise SvgSanitizationError(
                    f"Forbidden script URI in attribute '{attr_name}'"
                )
            if "@import" in compact_val:
                raise SvgSanitizationError(
                    f"Forbidden @import directive in attribute '{attr_name}'"
                )
            if _CSS_EXTERNAL_URL_RE.search(val_str):
                raise SvgSanitizationError(
                    f"Forbidden external URL in attribute '{attr_name}'"
                )

            if attr_name == "href":
                trimmed = val_str.strip()
                if tag == "use":
                    if not trimmed.startswith("#") or len(trimmed) < 2:
                        raise SvgSanitizationError(
                            "External or invalid <use> href is forbidden"
                        )
                elif tag == "image":
                    if not _DATA_IMAGE_RE.match(trimmed):
                        raise SvgSanitizationError(
                            "Only data:image/png or data:image/jpeg base64 URIs are allowed in <image>"
                        )
                else:
                    if _EXTERNAL_URL_RE.search(trimmed) or trimmed.lower().startswith("data:"):
                        raise SvgSanitizationError(
                            f"Forbidden external href on <{tag}>"
                        )

        if tag in _DROPPED_TAGS:
            # Safely drop <style>, <filter>, <metadata>, <title>, <desc>
            # Still count descendant nodes against MAX_SVG_NODES and check for <script>/on*
            for child in list(elem):
                _walk(child, inside_dropped=True)
            return

        if not inside_dropped:
            elem_id = _get_attr(elem, "id")
            if elem_id and elem_id.strip():
                id_map[elem_id.strip()] = elem
            if tag in ("path", "polygon", "polyline"):
                has_complex_paths = True

        for child in list(elem):
            _walk(child, inside_dropped=inside_dropped)

    _walk(root, inside_dropped=False)

    # Check for any circular <use> references across the entire document
    def _check_use_cycles(elem: ET.Element, ancestors: set[str]) -> None:
        tag = _local_name(elem.tag)
        if tag in _DROPPED_TAGS:
            return
        elem_id = _get_attr(elem, "id")
        added_id = False
        if elem_id and elem_id.strip():
            eid = elem_id.strip()
            if eid in ancestors:
                raise SvgSanitizationError("SVG contains circular <use> reference")
            ancestors.add(eid)
            added_id = True

        try:
            if tag == "use":
                href = _get_href(elem)
                if href and href.startswith("#"):
                    target_id = href[1:]
                    if target_id in ancestors:
                        raise SvgSanitizationError(
                            "SVG contains circular <use> reference"
                        )
                    target = id_map.get(target_id)
                    if target is not None:
                        _check_use_cycles(target, ancestors)
            for child in list(elem):
                _check_use_cycles(child, ancestors)
        finally:
            if added_id and elem_id:
                ancestors.discard(elem_id.strip())

    _check_use_cycles(root, set())
    return id_map, has_complex_paths


def _make_layer(
    *,
    layer_index: int,
    name: str,
    layer_type: str,
    x: float,
    y: float,
    width: float,
    height: float,
    z_index: int,
    fill_hex: str = "#FFFFFF",
    stroke_hex: str = "#111827",
    stroke_width: float = 0.0,
    shape_kind: str = "rectangle",
    text: str | None = None,
    font_size: float = 48.0,
    text_color_hex: str = "#111827",
    text_align: str = "left",
    image_png_base64: str | None = None,
) -> dict[str, Any]:
    return {
        "id": f"layer-{layer_index}",
        "name": name,
        "type": layer_type,
        "x": round(float(x), 2),
        "y": round(float(y), 2),
        "width": round(max(1.0, float(width)), 2),
        "height": round(max(1.0, float(height)), 2),
        "rotation": 0.0,
        "visible": True,
        "locked": False,
        "z_index": z_index,
        "fill_hex": fill_hex,
        "stroke_hex": stroke_hex,
        "stroke_width": round(max(0.0, float(stroke_width)), 2),
        "shape_kind": shape_kind,
        "text": text,
        "font_size": round(max(8.0, float(font_size)), 2),
        "text_color_hex": text_color_hex,
        "text_align": text_align,
        "image_png_base64": image_png_base64,
    }


def _reconstruct_svg(
    layers: list[dict[str, Any]], canvas_width: int, canvas_height: int
) -> str:
    """Reconstruct a strictly sanitized SVG document from validated layers."""
    svg_ns = "http://www.w3.org/2000/svg"
    ET.register_namespace("", svg_ns)
    svg_root = ET.Element(
        f"{{{svg_ns}}}svg",
        attrib={
            "viewBox": f"0 0 {canvas_width} {canvas_height}",
            "width": str(canvas_width),
            "height": str(canvas_height),
        },
    )

    for layer in sorted(layers, key=lambda item: item["z_index"]):
        group = ET.SubElement(
            svg_root,
            f"{{{svg_ns}}}g",
            attrib={
                "id": str(layer["id"]),
                "data-name": str(layer["name"]),
            },
        )
        ltype = layer["type"]
        if ltype == "image" and layer.get("image_png_base64"):
            ET.SubElement(
                group,
                f"{{{svg_ns}}}image",
                attrib={
                    "x": str(layer["x"]),
                    "y": str(layer["y"]),
                    "width": str(layer["width"]),
                    "height": str(layer["height"]),
                    "href": f"data:image/png;base64,{layer['image_png_base64']}",
                },
            )
        elif ltype == "text" and layer.get("text"):
            align = layer.get("text_align", "left")
            if align == "center":
                anchor = "middle"
                tx = round(layer["x"] + layer["width"] / 2.0, 2)
            elif align == "right":
                anchor = "end"
                tx = round(layer["x"] + layer["width"], 2)
            else:
                anchor = "start"
                tx = layer["x"]
            ty = round(layer["y"] + layer["font_size"], 2)
            text_elem = ET.SubElement(
                group,
                f"{{{svg_ns}}}text",
                attrib={
                    "x": str(tx),
                    "y": str(ty),
                    "font-size": str(layer["font_size"]),
                    "fill": str(layer["text_color_hex"]),
                    "text-anchor": anchor,
                },
            )
            text_elem.text = str(layer["text"])
        elif ltype == "shape":
            kind = layer.get("shape_kind", "rectangle")
            common = {
                "fill": str(layer["fill_hex"]),
                "stroke": str(layer["stroke_hex"]),
                "stroke-width": str(layer["stroke_width"]),
            }
            if kind == "circle":
                cx = round(layer["x"] + layer["width"] / 2.0, 2)
                cy = round(layer["y"] + layer["height"] / 2.0, 2)
                rx = round(layer["width"] / 2.0, 2)
                ry = round(layer["height"] / 2.0, 2)
                ET.SubElement(
                    group,
                    f"{{{svg_ns}}}ellipse",
                    attrib={
                        "cx": str(cx),
                        "cy": str(cy),
                        "rx": str(rx),
                        "ry": str(ry),
                        **common,
                    },
                )
            else:
                rx_val = "0"
                if kind == "roundedCard":
                    rx_val = str(round(min(layer["width"], layer["height"]) * 0.12, 2))
                elif kind == "pill":
                    rx_val = str(round(min(layer["width"], layer["height"]) / 2.0, 2))
                ET.SubElement(
                    group,
                    f"{{{svg_ns}}}rect",
                    attrib={
                        "x": str(layer["x"]),
                        "y": str(layer["y"]),
                        "width": str(layer["width"]),
                        "height": str(layer["height"]),
                        "rx": rx_val,
                        **common,
                    },
                )

    return ET.tostring(svg_root, encoding="unicode")


def sanitize_and_extract_svg(
    raw_svg: str,
    *,
    canvas_width: int,
    canvas_height: int,
    preview_png_base64: str | None = None,
) -> SanitizedSvgResult:
    """Validate, sanitize, extract editable layers, and reconstruct clean SVG."""
    if not isinstance(raw_svg, str) or not raw_svg.strip():
        raise SvgSanitizationError("SVG payload is empty")

    raw_bytes = raw_svg.encode("utf-8")
    if len(raw_bytes) > MAX_SVG_BYTES:
        raise SvgSanitizationError(
            f"SVG exceeds maximum size of {MAX_SVG_BYTES} bytes"
        )

    for pattern in _FORBIDDEN_RAW_PATTERNS:
        if pattern.search(raw_svg):
            raise SvgSanitizationError(
                "SVG contains forbidden DTD, ENTITY, or stylesheet declaration"
            )

    try:
        root = ET.fromstring(raw_svg)
    except ET.ParseError as exc:
        raise SvgSanitizationError("Malformed SVG XML document") from exc

    if _local_name(root.tag) != "svg":
        raise SvgSanitizationError("Root element must be <svg>")

    id_map, has_complex_paths = _validate_tree_security(root)
    vb_x, vb_y, vb_w, vb_h = _parse_viewbox(root, canvas_width, canvas_height)
    scale_x = canvas_width / vb_w
    scale_y = canvas_height / vb_h
    scale_avg = (scale_x + scale_y) / 2.0

    def _map_x(x: float) -> float:
        return (x - vb_x) * scale_x

    def _map_y(y: float) -> float:
        return (y - vb_y) * scale_y

    extracted_layers: list[dict[str, Any]] = []
    emitted_use_targets: set[str] = set()
    normalized_image_cache: dict[str, str] = {}

    def _extract_element(
        elem: ET.Element,
        *,
        offset_x: float,
        offset_y: float,
        group_name: str | None,
        in_shadow_or_filter: bool,
        ancestors: set[str],
    ) -> None:
        tag = _local_name(elem.tag)
        if tag in _DROPPED_TAGS or tag == "defs":
            return

        elem_id = (_get_attr(elem, "id") or "").strip()
        data_name = (_get_attr(elem, "data-name") or "").strip()
        has_filter_attr = _get_attr(elem, "filter") is not None
        is_shadow_group = "shadow" in elem_id.lower()
        shadow_flag = in_shadow_or_filter or has_filter_attr or is_shadow_group

        tx, ty = _parse_translate(_get_attr(elem, "transform"))
        cur_ox = offset_x + tx
        cur_oy = offset_y + ty
        cur_name = data_name or elem_id or group_name

        if tag == "g":
            for child in list(elem):
                _extract_element(
                    child,
                    offset_x=cur_ox,
                    offset_y=cur_oy,
                    group_name=cur_name,
                    in_shadow_or_filter=shadow_flag,
                    ancestors=ancestors,
                )
            return

        if tag == "use":
            # Skip shadow/filter-only duplicate <use> references
            if shadow_flag:
                return
            href = _get_href(elem)
            if not href or not href.startswith("#"):
                return
            target_id = href[1:]
            if target_id in ancestors:
                raise SvgSanitizationError("SVG contains circular <use> reference")
            if target_id in emitted_use_targets:
                return
            target = id_map.get(target_id)
            if target is None:
                return
            emitted_use_targets.add(target_id)
            use_x = _parse_float(_get_attr(elem, "x"), 0.0)
            use_y = _parse_float(_get_attr(elem, "y"), 0.0)
            ancestors.add(target_id)
            try:
                _extract_element(
                    target,
                    offset_x=cur_ox + use_x,
                    offset_y=cur_oy + use_y,
                    group_name=cur_name or target_id,
                    in_shadow_or_filter=False,
                    ancestors=ancestors,
                )
            finally:
                ancestors.discard(target_id)
            return

        if tag == "image":
            href = _get_href(elem)
            if not href:
                return
            match = _DATA_IMAGE_RE.match(href)
            if not match:
                raise SvgSanitizationError("Invalid embedded <image> data URI")
            mime_type = match.group(1).lower()
            b64_payload = match.group(2)

            cache_key = f"{mime_type}:{hash(b64_payload)}:{len(b64_payload)}"
            if cache_key in normalized_image_cache:
                png_b64 = normalized_image_cache[cache_key]
            else:
                try:
                    validated = normalize_embedded_image_to_png(
                        b64_payload, mime_type
                    )
                except ImageValidationError as exc:
                    raise SvgSanitizationError(str(exc)) from exc
                png_b64 = validated.base64_data
                normalized_image_cache[cache_key] = png_b64

            ix = _parse_float(_get_attr(elem, "x"), 0.0) + cur_ox
            iy = _parse_float(_get_attr(elem, "y"), 0.0) + cur_oy
            iw = _parse_float(_get_attr(elem, "width"), vb_w)
            ih = _parse_float(_get_attr(elem, "height"), vb_h)

            idx = len(extracted_layers) + 1
            extracted_layers.append(
                _make_layer(
                    layer_index=idx,
                    name=_humanize_name(cur_name, f"Image {idx}"),
                    layer_type="image",
                    x=_map_x(ix),
                    y=_map_y(iy),
                    width=iw * scale_x,
                    height=ih * scale_y,
                    z_index=len(extracted_layers),
                    image_png_base64=png_b64,
                )
            )
            return

        if tag == "text":
            text_content = " ".join(
                part.strip() for part in elem.itertext() if part and part.strip()
            ).strip()
            if not text_content:
                return

            tx_raw = _parse_float(_get_attr(elem, "x"), vb_w / 2.0) + cur_ox
            ty_raw = _parse_float(_get_attr(elem, "y"), vb_h / 2.0) + cur_oy
            raw_font_size = _parse_float(_get_attr(elem, "font-size"), 48.0)
            scaled_font = max(12.0, raw_font_size * scale_avg)
            color_hex = _normalize_hex_color(_get_attr(elem, "fill"), "#111827")

            anchor = (_get_attr(elem, "text-anchor") or "start").strip().lower()
            if anchor == "middle":
                text_align = "center"
            elif anchor == "end":
                text_align = "right"
            else:
                text_align = "left"

            est_width = min(
                float(canvas_width) * 0.9,
                max(len(text_content) * scaled_font * 0.58, 120.0),
            )
            est_height = max(scaled_font * 1.35, 32.0)

            mapped_x = _map_x(tx_raw)
            mapped_y = _map_y(ty_raw)

            if text_align == "center":
                layer_x = mapped_x - (est_width / 2.0)
            elif text_align == "right":
                layer_x = mapped_x - est_width
            else:
                layer_x = mapped_x

            layer_y = max(0.0, mapped_y - scaled_font)

            idx = len(extracted_layers) + 1
            extracted_layers.append(
                _make_layer(
                    layer_index=idx,
                    name=_humanize_name(cur_name, f"Text {idx}"),
                    layer_type="text",
                    x=layer_x,
                    y=layer_y,
                    width=est_width,
                    height=est_height,
                    z_index=len(extracted_layers),
                    text=text_content,
                    font_size=scaled_font,
                    text_color_hex=color_hex,
                    text_align=text_align,
                )
            )
            return

        if tag == "rect":
            rx_val = _parse_float(_get_attr(elem, "rx"), 0.0)
            ry_val = _parse_float(_get_attr(elem, "ry"), 0.0)
            x_raw = _parse_float(_get_attr(elem, "x"), 0.0) + cur_ox
            y_raw = _parse_float(_get_attr(elem, "y"), 0.0) + cur_oy
            w_raw = _parse_float(_get_attr(elem, "width"), 0.0)
            h_raw = _parse_float(_get_attr(elem, "height"), 0.0)
            if w_raw <= 0 or h_raw <= 0:
                return
            radius = max(rx_val, ry_val)
            if radius >= min(w_raw, h_raw) / 2.0 - 0.5 and radius > 0:
                shape_kind = "pill"
            elif radius > 0:
                shape_kind = "roundedCard"
            else:
                shape_kind = "rectangle"

            fill_hex = _resolve_paint_color(_get_attr(elem, "fill"), "#FFFFFF", id_map)
            stroke_attr = _get_attr(elem, "stroke")
            stroke_hex = _resolve_paint_color(stroke_attr, "#111827", id_map)
            stroke_w = (
                _parse_float(_get_attr(elem, "stroke-width"), 0.0) * scale_avg
                if stroke_attr and stroke_attr.strip().lower() != "none"
                else 0.0
            )
            idx = len(extracted_layers) + 1
            extracted_layers.append(
                _make_layer(
                    layer_index=idx,
                    name=_humanize_name(cur_name, f"Shape {idx}"),
                    layer_type="shape",
                    x=_map_x(x_raw),
                    y=_map_y(y_raw),
                    width=w_raw * scale_x,
                    height=h_raw * scale_y,
                    z_index=len(extracted_layers),
                    fill_hex=fill_hex,
                    stroke_hex=stroke_hex,
                    stroke_width=stroke_w,
                    shape_kind=shape_kind,
                )
            )
            return

        if tag in ("circle", "ellipse"):
            cx = _parse_float(_get_attr(elem, "cx"), 0.0) + cur_ox
            cy = _parse_float(_get_attr(elem, "cy"), 0.0) + cur_oy
            if tag == "circle":
                rx = ry = _parse_float(_get_attr(elem, "r"), 0.0)
            else:
                rx = _parse_float(_get_attr(elem, "rx"), 0.0)
                ry = _parse_float(_get_attr(elem, "ry"), 0.0)
            if rx <= 0 or ry <= 0:
                return
            fill_hex = _resolve_paint_color(_get_attr(elem, "fill"), "#FFFFFF", id_map)
            stroke_attr = _get_attr(elem, "stroke")
            stroke_hex = _resolve_paint_color(stroke_attr, "#111827", id_map)
            stroke_w = (
                _parse_float(_get_attr(elem, "stroke-width"), 0.0) * scale_avg
                if stroke_attr and stroke_attr.strip().lower() != "none"
                else 0.0
            )
            idx = len(extracted_layers) + 1
            extracted_layers.append(
                _make_layer(
                    layer_index=idx,
                    name=_humanize_name(cur_name, f"Circle {idx}"),
                    layer_type="shape",
                    x=_map_x(cx - rx),
                    y=_map_y(cy - ry),
                    width=(2.0 * rx) * scale_x,
                    height=(2.0 * ry) * scale_y,
                    z_index=len(extracted_layers),
                    fill_hex=fill_hex,
                    stroke_hex=stroke_hex,
                    stroke_width=stroke_w,
                    shape_kind="circle",
                )
            )
            return

    for child in list(root):
        _extract_element(
            child,
            offset_x=0.0,
            offset_y=0.0,
            group_name=None,
            in_shadow_or_filter=False,
            ancestors=set(),
        )

    has_image_layer = any(layer["type"] == "image" for layer in extracted_layers)
    if preview_png_base64 and (has_complex_paths or not extracted_layers) and not has_image_layer:
        # Preserve visual fidelity under live editable text/shape layers
        bg_layer = _make_layer(
            layer_index=1,
            name="Background",
            layer_type="image",
            x=0.0,
            y=0.0,
            width=float(canvas_width),
            height=float(canvas_height),
            z_index=0,
            image_png_base64=preview_png_base64,
        )
        extracted_layers = [bg_layer, *extracted_layers]

    if not extracted_layers:
        raise SvgSanitizationError("SVG contains no extractable visual or text layers")

    # Normalize sequential ids and z_index values
    normalized_layers: list[dict[str, Any]] = []
    for idx, layer in enumerate(extracted_layers):
        updated = dict(layer)
        updated["id"] = f"layer-{idx + 1}"
        updated["z_index"] = idx
        normalized_layers.append(updated)

    reconstructed = _reconstruct_svg(normalized_layers, canvas_width, canvas_height)
    return SanitizedSvgResult(svg_markup=reconstructed, layers=normalized_layers)
