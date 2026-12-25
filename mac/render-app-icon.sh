#!/usr/bin/env bash
set -euo pipefail

# Render Peel Studio's SVG app icon into an opaque 1024x1024 PNG (no alpha channel)
# for iOS AppIcon.appiconset on the native Mac spoke.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DEFAULT_OUTPUT="${REPO_ROOT}/app/ios/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png"
INPUT_SVG=""
OUTPUT_PNG="${DEFAULT_OUTPUT}"

usage() {
  cat <<'EOF'
Usage: ./mac/render-app-icon.sh [--input <svg-path>] [--output <png-path>]

Renders the Peel Studio app icon SVG to a 1024x1024 opaque PNG (no alpha channel)
required by App Store Connect / Xcode iOS Asset Catalogs.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --input)
      INPUT_SVG="$2"
      shift 2
      ;;
    --output)
      OUTPUT_PNG="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: mac/render-app-icon.sh must run on macOS (Darwin)." >&2
  exit 1
fi

if [[ -z "${INPUT_SVG}" ]]; then
  if [[ -f "${REPO_ROOT}/app/assets/brand/peel-studio-app-icon.svg" ]]; then
    INPUT_SVG="${REPO_ROOT}/app/assets/brand/peel-studio-app-icon.svg"
  elif [[ -f "${REPO_ROOT}/design/brand/peel-studio-app-icon.svg" ]]; then
    INPUT_SVG="${REPO_ROOT}/design/brand/peel-studio-app-icon.svg"
  else
    echo "ERROR: Could not find peel-studio-app-icon.svg in app/assets/brand/ or design/brand/." >&2
    echo "Pass --input <path/to/peel-studio-app-icon.svg> explicitly." >&2
    exit 1
  fi
fi

if [[ ! -f "${INPUT_SVG}" ]]; then
  echo "ERROR: Input SVG not found: ${INPUT_SVG}" >&2
  exit 1
fi

mkdir -p "$(dirname "${OUTPUT_PNG}")"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

RAW_PNG="${TMP_DIR}/raw-1024.png"

render_svg_to_raw_png() {
  if command -v rsvg-convert >/dev/null 2>&1; then
    echo "Rendering app icon via rsvg-convert..."
    rsvg-convert -w 1024 -h 1024 -b "#111827" "${INPUT_SVG}" -o "${RAW_PNG}"
    return 0
  fi

  if command -v resvg >/dev/null 2>&1; then
    echo "Rendering app icon via resvg..."
    resvg -w 1024 -h 1024 --background "#111827" "${INPUT_SVG}" "${RAW_PNG}"
    return 0
  fi

  if command -v inkscape >/dev/null 2>&1; then
    echo "Rendering app icon via inkscape..."
    inkscape "${INPUT_SVG}" --export-type=png --export-width=1024 --export-height=1024 \
      --export-background="#111827" --export-background-opacity=1.0 \
      --export-filename="${RAW_PNG}"
    return 0
  fi

  local chrome_bin="/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
  if [[ -x "${chrome_bin}" ]]; then
    echo "Rendering app icon via Google Chrome headless..."
    local html_file="${TMP_DIR}/icon.html"
    cat > "${html_file}" <<EOF
<!doctype html>
<html>
<head><meta charset="utf-8"><style>
html, body { margin: 0; padding: 0; width: 1024px; height: 1024px; background: #111827; overflow: hidden; }
img { display: block; width: 1024px; height: 1024px; }
</style></head>
<body><img src="file://${INPUT_SVG}" alt="Peel Studio App Icon"></body>
</html>
EOF
    "${chrome_bin}" --headless=new --disable-gpu --window-size=1024,1024 \
      --hide-scrollbars --screenshot="${RAW_PNG}" "file://${html_file}" >/dev/null 2>&1
    return 0
  fi

  if command -v qlmanage >/dev/null 2>&1; then
    echo "Rendering app icon via macOS qlmanage..."
    qlmanage -t -s 1024 -o "${TMP_DIR}" "${INPUT_SVG}" >/dev/null 2>&1
    local ql_out="${TMP_DIR}/$(basename "${INPUT_SVG}").png"
    if [[ -f "${ql_out}" ]]; then
      cp "${ql_out}" "${RAW_PNG}"
      return 0
    fi
  fi

  echo "ERROR: No SVG renderer found (install librsvg via 'brew install librsvg', or ensure Chrome/qlmanage is available)." >&2
  return 1
}

strip_alpha_to_opaque_png() {
  local src_png="$1"
  local dst_png="$2"

  if command -v swift >/dev/null 2>&1; then
    echo "Flattening icon to opaque 24-bit RGB 1024x1024 PNG via CoreGraphics..."
    swift - "${src_png}" "${dst_png}" <<'SWIFT'
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count == 3 else {
    fputs("Usage: swift <src> <dst>\n", stderr)
    exit(1)
}
let srcURL = URL(fileURLWithPath: args[1])
let dstURL = URL(fileURLWithPath: args[2])

guard let src = CGImageSourceCreateWithURL(srcURL as CFURL, nil),
      let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    fputs("ERROR: Failed to decode PNG: \(args[1])\n", stderr)
    exit(1)
}

let width = 1024
let height = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)

guard let ctx = CGContext(
    data: nil,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: 0,
    space: colorSpace,
    bitmapInfo: bitmapInfo.rawValue
) else {
    fputs("ERROR: Failed to create opaque CGContext.\n", stderr)
    exit(1)
}

// Primary Ink (#111827) opaque backdrop
ctx.setFillColor(red: 17.0 / 255.0, green: 24.0 / 255.0, blue: 39.0 / 255.0, alpha: 1.0)
ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
ctx.interpolationQuality = .high
ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))

guard let opaqueImage = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(dstURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("ERROR: Failed to create PNG destination.\n", stderr)
    exit(1)
}

CGImageDestinationAddImage(dest, opaqueImage, nil)
if !CGImageDestinationFinalize(dest) {
    fputs("ERROR: Failed to write opaque PNG.\n", stderr)
    exit(1)
}
SWIFT
    return 0
  fi

  # Lossless fallback via sips (24-bit BMP drops alpha channel, then convert back to PNG)
  echo "Flattening icon via sips fallback..."
  local bmp_tmp="${TMP_DIR}/opaque.bmp"
  sips -z 1024 1024 -s format bmp "${src_png}" --out "${bmp_tmp}" >/dev/null
  sips -s format png "${bmp_tmp}" --out "${dst_png}" >/dev/null
}

render_svg_to_raw_png
strip_alpha_to_opaque_png "${RAW_PNG}" "${OUTPUT_PNG}"

# Verify exact 1024x1024 dimensions and zero alpha channel
WIDTH="$(sips -g pixelWidth "${OUTPUT_PNG}" | awk '/pixelWidth:/ {print $2}')"
HEIGHT="$(sips -g pixelHeight "${OUTPUT_PNG}" | awk '/pixelHeight:/ {print $2}')"
HAS_ALPHA="$(sips -g hasAlpha "${OUTPUT_PNG}" | awk '/hasAlpha:/ {print $2}')"

if [[ "${WIDTH}" != "1024" || "${HEIGHT}" != "1024" ]]; then
  echo "ERROR: Expected 1024x1024 PNG, got ${WIDTH}x${HEIGHT}." >&2
  exit 1
fi

if [[ "${HAS_ALPHA}" != "no" ]]; then
  echo "ERROR: App Store Connect rejects iOS icons with an alpha channel (hasAlpha=${HAS_ALPHA})." >&2
  exit 1
fi

echo "OK: Rendered opaque 1024x1024 iOS app icon -> ${OUTPUT_PNG}"
