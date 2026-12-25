#!/usr/bin/env bash
set -euo pipefail

# Peel Studio — Native Mac Spoke Internal TestFlight Build & Upload Script
#
# Guardrails:
# - Runs strictly on macOS (native Mac spoke) — never in cloud containers.
# - Marketing version (CFBundleShortVersionString) is hard-pinned to 1.0.
# - Only CFBundleVersion increments monotonically (starting at 1 after ASC check).
# - Internal TestFlight ONLY (testFlightInternalTestingOnly=true; never submits to External TestFlight or App Store).
# - Zero signing info, Team IDs, or API keys in Git.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
APP_DIR="${REPO_ROOT}/app"
IOS_DIR="${APP_DIR}/ios"
INFO_PLIST="${IOS_DIR}/Runner/Info.plist"
ICON_CONTENTS_JSON="${IOS_DIR}/Runner/Assets.xcassets/AppIcon.appiconset/Contents.json"
ICON_PNG="${IOS_DIR}/Runner/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png"
EXPORT_TEMPLATE="${SCRIPT_DIR}/ExportOptions.template.plist"
EXPORT_LOCAL="${SCRIPT_DIR}/ExportOptions.local.plist"
ASC_CONFIG="${SCRIPT_DIR}/asc-config.json"
RECEIPTS_DIR="${SCRIPT_DIR}/receipts"

FIXED_BUNDLE_ID="com.peelstudio.app"
FIXED_MARKETING_VERSION="1.0"
FIXED_DISPLAY_NAME="Peel Studio"

ENV_PEEL_API_BASE_URL="${PEEL_API_BASE_URL:-}"
ENV_PEEL_GOOGLE_CLIENT_ID="${PEEL_GOOGLE_CLIENT_ID:-}"

validate_peel_api_base_url() {
  local raw_url="$1"
  if [[ -z "${raw_url}" ]]; then
    return 0
  fi
  PEEL_URL_TO_VALIDATE="${raw_url}" python3 - <<'PY'
import os
import urllib.parse

raw = os.environ.get("PEEL_URL_TO_VALIDATE", "")
if not raw:
    raise SystemExit(0)
if any(ch.isspace() or ord(ch) < 0x20 or ord(ch) == 0x7F for ch in raw):
    raise SystemExit("ERROR: PEEL_API_BASE_URL must not contain whitespace or control characters.")

parsed = urllib.parse.urlparse(raw)
if parsed.scheme.lower() != "https":
    raise SystemExit("ERROR: PEEL_API_BASE_URL must use the https:// scheme (non-HTTPS remote URLs are rejected).")
if not parsed.netloc or not parsed.hostname:
    raise SystemExit("ERROR: PEEL_API_BASE_URL must include a valid host.")
if parsed.username is not None or parsed.password is not None:
    raise SystemExit("ERROR: PEEL_API_BASE_URL must not contain embedded userinfo credentials.")
try:
    _ = parsed.port
except ValueError:
    raise SystemExit("ERROR: PEEL_API_BASE_URL contains an invalid port.")
PY
}

MODE=""
BUILD_NUMBER=""
CONFIRM_UNUSED_BUILD=""
ICON_SVG_OVERRIDE=""

usage() {
  cat <<'EOF'
Peel Studio — Native Mac Spoke TestFlight Tool

Usage:
  ./mac/build-testflight.sh --check-only [--build-number <N>] [--icon-svg <path>]
  ./mac/build-testflight.sh --upload --build-number <N> [--confirm-unused-build <N>] [--icon-svg <path>]

Modes:
  --check-only                 Verify macOS toolchain, hydrate iOS project if needed,
                               render/verify opaque 1024x1024 AppIcon, validate Info.plist
                               (including UIScene manifest) & ExportOptions, run flutter
                               pub get / analyze / test. Does NOT sign or upload.
  --upload                     Run all checks, verify build number <N> is unused under 1.0
                               in App Store Connect, apply local-only automatic signing
                               (DEVELOPMENT_TEAM + CODE_SIGN_STYLE=Automatic) and optional
                               local google_reversed_client_id URL scheme / optional
                               PEEL_API_BASE_URL & PEEL_GOOGLE_CLIENT_ID --dart-defines,
                               build signed IPA with --build-name=1.0 --build-number=<N>,
                               verify IPA Info.plist, and upload to Internal TestFlight only.

Options:
  --build-number <N>           Positive integer CFBundleVersion (starts at 1).
  --confirm-unused-build <N>   Explicit founder confirmation that build number <N> was
                               manually verified as unused under 1.0 in App Store Connect
                               (use only if automated ASC API pre-check is unavailable).
  --icon-svg <path>            Optional path to peel-studio-app-icon.svg.
  -h, --help                   Show this help message.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check-only)
      MODE="check-only"
      shift
      ;;
    --upload)
      MODE="upload"
      shift
      ;;
    --build-number)
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --confirm-unused-build)
      CONFIRM_UNUSED_BUILD="$2"
      shift 2
      ;;
    --icon-svg)
      ICON_SVG_OVERRIDE="$2"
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

if [[ -z "${MODE}" ]]; then
  echo "ERROR: Specify either --check-only or --upload." >&2
  usage >&2
  exit 1
fi

if [[ "${MODE}" == "check-only" && -z "${BUILD_NUMBER}" ]]; then
  BUILD_NUMBER="1"
fi

if [[ "${MODE}" == "upload" && -z "${BUILD_NUMBER}" ]]; then
  echo "ERROR: --upload requires --build-number <N>." >&2
  exit 1
fi

if ! [[ "${BUILD_NUMBER}" =~ ^[1-9][0-9]*$ ]]; then
  echo "ERROR: --build-number must be a positive integer (got: '${BUILD_NUMBER}')." >&2
  exit 1
fi

if [[ -n "${CONFIRM_UNUSED_BUILD}" && "${CONFIRM_UNUSED_BUILD}" != "${BUILD_NUMBER}" ]]; then
  echo "ERROR: --confirm-unused-build (${CONFIRM_UNUSED_BUILD}) must match --build-number (${BUILD_NUMBER})." >&2
  exit 1
fi

echo "==> [1/7] Checking macOS native spoke environment..."
if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: This script must run on macOS (Darwin), not $(uname -s)." >&2
  exit 1
fi

for cmd in flutter xcodebuild xcrun python3 sips openssl; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: Required tool '${cmd}' not found in PATH." >&2
    exit 1
  fi
done

echo "Flutter: $(flutter --version | head -n 1)"
echo "Xcode:   $(xcodebuild -version | tr '\n' ' ')"
echo ""

if [[ ! -f "${APP_DIR}/pubspec.yaml" || ! -f "${APP_DIR}/lib/main.dart" ]]; then
  echo "ERROR: Missing app/pubspec.yaml or app/lib/main.dart." >&2
  echo "Ensure the Flutter core branch is merged before running this script." >&2
  exit 1
fi

if [[ ! -f "${INFO_PLIST}" || ! -f "${ICON_CONTENTS_JSON}" || ! -f "${EXPORT_TEMPLATE}" ]]; then
  echo "ERROR: Missing required iOS scaffold files (Info.plist, AppIcon Contents.json, or ExportOptions.template.plist)." >&2
  exit 1
fi

echo "==> [2/7] Hydrating iOS Runner project & enforcing Peel Studio versioning rules..."
TMP_BACKUP="$(mktemp -d)"
RESTORE_INFO_PLIST_ON_EXIT=false
RESTORE_PBXPROJ_ON_EXIT=false
PBXPROJ="${IOS_DIR}/Runner.xcodeproj/project.pbxproj"

cleanup() {
  if [[ "${RESTORE_INFO_PLIST_ON_EXIT}" == "true" && -f "${TMP_BACKUP}/Info.plist.clean" ]]; then
    cp "${TMP_BACKUP}/Info.plist.clean" "${INFO_PLIST}"
  fi
  if [[ "${RESTORE_PBXPROJ_ON_EXIT}" == "true" && -f "${TMP_BACKUP}/project.pbxproj.clean" && -f "${PBXPROJ}" ]]; then
    cp "${TMP_BACKUP}/project.pbxproj.clean" "${PBXPROJ}"
  fi
  rm -rf "${TMP_BACKUP}"
}
trap cleanup EXIT

cp "${INFO_PLIST}" "${TMP_BACKUP}/Info.plist"
cp "${ICON_CONTENTS_JSON}" "${TMP_BACKUP}/Contents.json"

if [[ ! -d "${IOS_DIR}/Runner.xcodeproj" ]]; then
  echo "ios/Runner.xcodeproj not present yet — running flutter create --platforms=ios,web --no-pub --empty..."
  # Snapshot existing app/lib, app/test, app/pubspec.yaml, app/web so flutter create never overwrites them
  cp "${APP_DIR}/pubspec.yaml" "${TMP_BACKUP}/pubspec.yaml"
  [[ -d "${APP_DIR}/lib" ]] && cp -R "${APP_DIR}/lib" "${TMP_BACKUP}/lib"
  [[ -d "${APP_DIR}/test" ]] && cp -R "${APP_DIR}/test" "${TMP_BACKUP}/test"
  [[ -d "${APP_DIR}/web" ]] && cp -R "${APP_DIR}/web" "${TMP_BACKUP}/web"
  HAD_WIDGET_TEST=false
  [[ -f "${APP_DIR}/test/widget_test.dart" ]] && HAD_WIDGET_TEST=true

  (
    cd "${APP_DIR}"
    flutter create --platforms=ios,web --no-pub --empty --org com.peelstudio --project-name peel_studio .
  )

  # Capture generated Info.plist before restoring ours so any Flutter 3.47+ UIScene manifest updates are merged
  if [[ -f "${INFO_PLIST}" ]]; then
    cp "${INFO_PLIST}" "${TMP_BACKUP}/Info.plist.generated"
  fi

  # Restore preserved app files and ensure no template counter widget_test.dart was introduced
  cp "${TMP_BACKUP}/pubspec.yaml" "${APP_DIR}/pubspec.yaml"
  if [[ -d "${TMP_BACKUP}/lib" ]]; then
    rm -rf "${APP_DIR}/lib"
    cp -R "${TMP_BACKUP}/lib" "${APP_DIR}/lib"
  fi
  if [[ -d "${TMP_BACKUP}/test" ]]; then
    rm -rf "${APP_DIR}/test"
    cp -R "${TMP_BACKUP}/test" "${APP_DIR}/test"
  elif [[ "${HAD_WIDGET_TEST}" == "false" && -f "${APP_DIR}/test/widget_test.dart" ]]; then
    rm -f "${APP_DIR}/test/widget_test.dart"
  fi
  if [[ -d "${TMP_BACKUP}/web" ]]; then
    rm -rf "${APP_DIR}/web"
    cp -R "${TMP_BACKUP}/web" "${APP_DIR}/web"
  fi
fi

# Restore committed Info.plist (preserving/merging UIApplicationSceneManifest for Flutter 3.47 + Xcode 27)
cp "${TMP_BACKUP}/Info.plist" "${INFO_PLIST}"
if [[ -f "${TMP_BACKUP}/Info.plist.generated" ]]; then
  python3 - "${INFO_PLIST}" "${TMP_BACKUP}/Info.plist.generated" <<'PY'
import plistlib
import sys
from pathlib import Path

committed_path = Path(sys.argv[1])
generated_path = Path(sys.argv[2])

with committed_path.open("rb") as f:
    committed = plistlib.load(f)
with generated_path.open("rb") as f:
    generated = plistlib.load(f)

if "UIApplicationSceneManifest" in generated:
    committed["UIApplicationSceneManifest"] = generated["UIApplicationSceneManifest"]
    with committed_path.open("wb") as f:
        plistlib.dump(committed, f, fmt=plistlib.FMT_XML)
    print("OK: Merged generated UIApplicationSceneManifest into Info.plist.")
PY
fi

mkdir -p "$(dirname "${ICON_CONTENTS_JSON}")"
cp "${TMP_BACKUP}/Contents.json" "${ICON_CONTENTS_JSON}"

if [[ -f "${PBXPROJ}" ]]; then
  python3 - "${PBXPROJ}" "${FIXED_BUNDLE_ID}" "${FIXED_MARKETING_VERSION}" "${BUILD_NUMBER}" <<'PY'
import re
import sys
from pathlib import Path

pbxproj_path = Path(sys.argv[1])
bundle_id = sys.argv[2]
marketing_version = sys.argv[3]
build_number = sys.argv[4]

text = pbxproj_path.read_text(encoding="utf-8")

# Enforce Runner bundle ID (preserve RunnerTests suffix if present)
def replace_bundle_id(match):
    val = match.group(1)
    if "RunnerTests" in val:
        return f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_id}.RunnerTests;"
    return f"PRODUCT_BUNDLE_IDENTIFIER = {bundle_id};"

text = re.sub(r"PRODUCT_BUNDLE_IDENTIFIER\s*=\s*([^;]+);", replace_bundle_id, text)

# Enforce fixed MARKETING_VERSION = 1.0 and explicit CURRENT_PROJECT_VERSION
if re.search(r"MARKETING_VERSION\s*=", text):
    text = re.sub(r"MARKETING_VERSION\s*=\s*[^;]+;", f"MARKETING_VERSION = {marketing_version};", text)
if re.search(r"CURRENT_PROJECT_VERSION\s*=", text):
    text = re.sub(r"CURRENT_PROJECT_VERSION\s*=\s*[^;]+;", f"CURRENT_PROJECT_VERSION = {build_number};", text)

# Disable GENERATE_INFOPLIST_FILE so Xcode does not auto-drift Info.plist version keys
if re.search(r"GENERATE_INFOPLIST_FILE\s*=", text):
    text = re.sub(r"GENERATE_INFOPLIST_FILE\s*=\s*[^;]+;", "GENERATE_INFOPLIST_FILE = NO;", text)

pbxproj_path.write_text(text, encoding="utf-8")
print(f"OK: Enforced pbxproj bundle={bundle_id}, MARKETING_VERSION={marketing_version}, CURRENT_PROJECT_VERSION={build_number}")
PY
fi

echo "==> [3/7] Rendering & verifying opaque 1024x1024 iOS App Icon..."
RENDER_ARGS=(--output "${ICON_PNG}")
if [[ -n "${ICON_SVG_OVERRIDE}" ]]; then
  RENDER_ARGS+=(--input "${ICON_SVG_OVERRIDE}")
fi
"${SCRIPT_DIR}/render-app-icon.sh" "${RENDER_ARGS[@]}"

echo "==> [4/7] Validating Info.plist (including UIScene manifest) & ExportOptions.template.plist..."
python3 - "${INFO_PLIST}" "${EXPORT_TEMPLATE}" "${FIXED_MARKETING_VERSION}" "${FIXED_DISPLAY_NAME}" <<'PY'
import plistlib
import sys
from pathlib import Path

info_path = Path(sys.argv[1])
export_path = Path(sys.argv[2])
expected_version = sys.argv[3]
expected_name = sys.argv[4]

with info_path.open("rb") as f:
    info = plistlib.load(f)

assert info.get("CFBundleDisplayName") == expected_name, f"Unexpected CFBundleDisplayName: {info.get('CFBundleDisplayName')}"
assert info.get("CFBundleName") == expected_name, f"Unexpected CFBundleName: {info.get('CFBundleName')}"
assert info.get("CFBundleShortVersionString") == expected_version, (
    f"CFBundleShortVersionString must stay fixed at {expected_version}, got {info.get('CFBundleShortVersionString')}"
)
assert info.get("CFBundleVersion") == "$(FLUTTER_BUILD_NUMBER)", (
    f"CFBundleVersion must use $(FLUTTER_BUILD_NUMBER), got {info.get('CFBundleVersion')}"
)
assert info.get("ITSAppUsesNonExemptEncryption") is False, "ITSAppUsesNonExemptEncryption must be false"
assert info.get("NSPhotoLibraryUsageDescription"), "Missing NSPhotoLibraryUsageDescription"
assert info.get("NSPhotoLibraryAddUsageDescription"), "Missing NSPhotoLibraryAddUsageDescription"

scene_manifest = info.get("UIApplicationSceneManifest")
assert isinstance(scene_manifest, dict), "Missing UIApplicationSceneManifest (required by Flutter 3.47 + Xcode 27)"
assert scene_manifest.get("UIApplicationSupportsMultipleScenes") is False, "UIApplicationSupportsMultipleScenes must be false"
scene_configs = scene_manifest.get("UISceneConfigurations", {}).get("UIWindowSceneSessionRoleApplication", [])
assert scene_configs and any(
    c.get("UISceneDelegateClassName") == "FlutterSceneDelegate" and c.get("UISceneStoryboardFile") == "Main"
    for c in scene_configs
), "UIApplicationSceneManifest must reference FlutterSceneDelegate and Main storyboard"

with export_path.open("rb") as f:
    export_opts = plistlib.load(f)

assert export_opts.get("manageAppVersionAndBuildNumber") is False, (
    "ExportOptions.template.plist MUST set manageAppVersionAndBuildNumber = false"
)
assert export_opts.get("testFlightInternalTestingOnly") is True, (
    "ExportOptions.template.plist MUST set testFlightInternalTestingOnly = true"
)
assert export_opts.get("method") == "app-store-connect", f"Unexpected method: {export_opts.get('method')}"
assert export_opts.get("destination") == "export", f"Unexpected destination: {export_opts.get('destination')}"

print("OK: Info.plist (including UIScene manifest) and ExportOptions.template.plist passed all policy assertions.")
PY

echo "==> [5/7] Running Flutter pub get, analyze, and unit/widget tests..."
(
  cd "${APP_DIR}"
  flutter pub get
  flutter analyze
  flutter test
)

if [[ "${MODE}" == "check-only" ]]; then
  if [[ -n "${ENV_PEEL_API_BASE_URL}" ]]; then
    validate_peel_api_base_url "${ENV_PEEL_API_BASE_URL}"
    echo "Optional env PEEL_API_BASE_URL: configured (HTTPS verified)"
  fi
  echo ""
  echo "SUCCESS (--check-only): Toolchain, iOS Runner scaffold, UIScene manifest, opaque 1024x1024 icon, Info.plist, and Flutter tests passed."
  echo "Next step for Internal TestFlight upload:"
  echo "  ./mac/build-testflight.sh --upload --build-number ${BUILD_NUMBER}"
  exit 0
fi

echo "==> [6/7] Reading local mac/asc-config.json & checking App Store Connect build numbers under ${FIXED_MARKETING_VERSION}..."
if [[ ! -f "${ASC_CONFIG}" ]]; then
  echo "ERROR: Local ${ASC_CONFIG} not found." >&2
  echo "Copy mac/asc-config.example.json -> mac/asc-config.json, chmod 600, and fill in local Apple values." >&2
  exit 1
fi

PERMS="$(stat -f '%Lp' "${ASC_CONFIG}")"
if [[ "${PERMS}" != "600" ]]; then
  echo "WARNING: ${ASC_CONFIG} permissions are ${PERMS}; tightening to 600..."
  chmod 600 "${ASC_CONFIG}"
fi

eval "$(python3 - "${ASC_CONFIG}" "${FIXED_BUNDLE_ID}" "${FIXED_MARKETING_VERSION}" <<'PY'
import json
import shlex
import sys
from pathlib import Path

cfg_path = Path(sys.argv[1])
expected_bundle = sys.argv[2]
expected_version = sys.argv[3]

cfg = json.loads(cfg_path.read_text(encoding="utf-8"))
required = [
    "bundle_id",
    "team_id",
    "asc_app_id",
    "asc_key_id",
    "asc_issuer_id",
    "asc_private_key_path",
    "marketing_version",
    "distribution_channel",
]
for key in required:
    val = str(cfg.get(key, "")).strip()
    if not val or "REPLACE_WITH_LOCAL_" in val:
        raise SystemExit(f"ERROR: mac/asc-config.json field '{key}' is missing or still has a placeholder value.")

if cfg["bundle_id"] != expected_bundle:
    raise SystemExit(f"ERROR: bundle_id must be '{expected_bundle}', got '{cfg['bundle_id']}'.")
if str(cfg["marketing_version"]) != expected_version:
    raise SystemExit(f"ERROR: marketing_version must stay fixed at '{expected_version}', got '{cfg['marketing_version']}'.")
if cfg["distribution_channel"] != "internal_testflight_only":
    raise SystemExit("ERROR: distribution_channel must be 'internal_testflight_only' (External TestFlight/App Store blocked).")

google_rev_id = str(cfg.get("google_reversed_client_id", "")).strip()
if "REPLACE_WITH_LOCAL_" in google_rev_id:
    google_rev_id = ""

cfg_api_base_url = str(cfg.get("peel_api_base_url") or "")
if "REPLACE_WITH_LOCAL_" in cfg_api_base_url:
    cfg_api_base_url = ""

cfg_google_client_id = str(cfg.get("peel_google_client_id") or "").strip()
if "REPLACE_WITH_LOCAL_" in cfg_google_client_id:
    cfg_google_client_id = ""

for env_name, val in [
    ("LOCAL_TEAM_ID", str(cfg["team_id"]).strip()),
    ("ASC_APP_ID", str(cfg["asc_app_id"]).strip()),
    ("ASC_KEY_ID", str(cfg["asc_key_id"]).strip()),
    ("ASC_ISSUER_ID", str(cfg["asc_issuer_id"]).strip()),
    ("ASC_PRIVATE_KEY_PATH", str(cfg["asc_private_key_path"]).strip()),
    ("GOOGLE_REVERSED_CLIENT_ID", google_rev_id),
    ("CFG_PEEL_API_BASE_URL", cfg_api_base_url),
    ("CFG_PEEL_GOOGLE_CLIENT_ID", cfg_google_client_id),
]:
    print(f"{env_name}={shlex.quote(val)}")
PY
)"

if [[ "${ASC_PRIVATE_KEY_PATH}" != /* ]]; then
  ASC_PRIVATE_KEY_PATH="${REPO_ROOT}/${ASC_PRIVATE_KEY_PATH}"
fi

if [[ ! -f "${ASC_PRIVATE_KEY_PATH}" ]]; then
  echo "ERROR: App Store Connect .p8 private key not found at: ${ASC_PRIVATE_KEY_PATH}" >&2
  exit 1
fi

KEY_PERMS="$(stat -f '%Lp' "${ASC_PRIVATE_KEY_PATH}")"
if [[ "${KEY_PERMS}" != "600" ]]; then
  echo "WARNING: ${ASC_PRIVATE_KEY_PATH} permissions are ${KEY_PERMS}; tightening to 600..."
  chmod 600 "${ASC_PRIVATE_KEY_PATH}"
fi

EXPECTED_KEY_BASENAME="AuthKey_${ASC_KEY_ID}.p8"
ACTUAL_KEY_BASENAME="$(basename "${ASC_PRIVATE_KEY_PATH}")"
if [[ "${ACTUAL_KEY_BASENAME}" != "${EXPECTED_KEY_BASENAME}" ]]; then
  echo "ERROR: xcrun altool requires the .p8 key filename to be '${EXPECTED_KEY_BASENAME}' (found '${ACTUAL_KEY_BASENAME}')." >&2
  echo "Rename the local key file to '${EXPECTED_KEY_BASENAME}' so API_PRIVATE_KEYS_DIR can reference it directly without copying." >&2
  exit 1
fi
ASC_KEY_DIR="$(cd "$(dirname "${ASC_PRIVATE_KEY_PATH}")" && pwd)"

# Verify requested build number is unused under 1.0 in App Store Connect
if [[ -n "${CONFIRM_UNUSED_BUILD}" ]]; then
  echo "Founder explicit confirmation provided: build ${FIXED_MARKETING_VERSION} (${BUILD_NUMBER}) verified unused in App Store Connect."
else
  echo "Querying App Store Connect API for existing builds under marketing version ${FIXED_MARKETING_VERSION}..."
  python3 - "${ASC_APP_ID}" "${ASC_KEY_ID}" "${ASC_ISSUER_ID}" "${ASC_PRIVATE_KEY_PATH}" "${FIXED_MARKETING_VERSION}" "${BUILD_NUMBER}" <<'PY'
import base64
import json
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request

app_id, key_id, issuer_id, p8_path, marketing_version, requested_build = sys.argv[1:7]
requested_num = int(requested_build)

def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")

def der_to_raw_ecdsa(der_sig: bytes) -> bytes:
    if len(der_sig) < 8 or der_sig[0] != 0x30:
        raise ValueError("Invalid DER ECDSA signature")
    idx = 2
    if der_sig[1] & 0x80:
        idx += der_sig[1] & 0x7F
    if der_sig[idx] != 0x02:
        raise ValueError("Expected INTEGER r")
    r_len = der_sig[idx + 1]
    r_bytes = der_sig[idx + 2 : idx + 2 + r_len]
    idx = idx + 2 + r_len
    if der_sig[idx] != 0x02:
        raise ValueError("Expected INTEGER s")
    s_len = der_sig[idx + 1]
    s_bytes = der_sig[idx + 2 : idx + 2 + s_len]
    r_raw = r_bytes.lstrip(b"\x00").rjust(32, b"\x00")
    s_raw = s_bytes.lstrip(b"\x00").rjust(32, b"\x00")
    return r_raw + s_raw

now = int(time.time())
header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
payload = {"iss": issuer_id, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}
signing_input = f"{b64url(json.dumps(header, separators=(',', ':')).encode())}.{b64url(json.dumps(payload, separators=(',', ':')).encode())}"

with tempfile.NamedTemporaryFile(delete=True) as msg_f:
    msg_f.write(signing_input.encode("ascii"))
    msg_f.flush()
    der = subprocess.check_output(
        ["openssl", "dgst", "-sha256", "-sign", p8_path, msg_f.name],
        stderr=subprocess.PIPE,
    )

jwt_token = f"{signing_input}.{b64url(der_to_raw_ecdsa(der))}"
query = urllib.parse.urlencode({
    "filter[app]": app_id,
    "filter[preReleaseVersion.version]": marketing_version,
    "fields[builds]": "version,processingState,uploadedDate",
    "limit": "200",
})
url = f"https://api.appstoreconnect.apple.com/v1/builds?{query}"
req = urllib.request.Request(url, headers={"Authorization": f"Bearer {jwt_token}"})

try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        data = json.loads(resp.read().decode("utf-8"))
except urllib.error.HTTPError as e:
    body = e.read().decode("utf-8", errors="replace")
    raise SystemExit(
        f"ERROR: App Store Connect API check failed (HTTP {e.code}): {body}\n"
        f"Verify mac/asc-config.json or pass --confirm-unused-build {requested_build} after checking App Store Connect manually."
    )
except Exception as e:
    raise SystemExit(
        f"ERROR: App Store Connect API check failed: {e}\n"
        f"Pass --confirm-unused-build {requested_build} only after verifying unused build numbers in App Store Connect manually."
    )

used_nums = []
for item in data.get("data", []):
    ver = str(item.get("attributes", {}).get("version", "")).strip()
    if ver.isdigit():
        used_nums.append(int(ver))

max_used = max(used_nums) if used_nums else 0
print(f"App Store Connect builds under {marketing_version}: {sorted(used_nums) if used_nums else 'none'} (max={max_used})")

if requested_num <= max_used:
    raise SystemExit(
        f"ERROR: Requested build number {requested_num} is NOT greater than highest existing ASC build ({max_used}) under {marketing_version}. "
        f"Use --build-number {max_used + 1} instead."
    )
print(f"OK: Build number {requested_num} is unused and monotonically greater than {max_used}.")
PY
fi

# Hydrate local gitignored ExportOptions.local.plist
python3 - "${EXPORT_TEMPLATE}" "${EXPORT_LOCAL}" "${LOCAL_TEAM_ID}" <<'PY'
import plistlib
import sys
from pathlib import Path

tpl_path = Path(sys.argv[1])
out_path = Path(sys.argv[2])
team_id = sys.argv[3]

with tpl_path.open("rb") as f:
    opts = plistlib.load(f)

opts["teamID"] = team_id
opts["manageAppVersionAndBuildNumber"] = False
opts["testFlightInternalTestingOnly"] = True

with out_path.open("wb") as f:
    plistlib.dump(opts, f, fmt=plistlib.FMT_XML)

print(f"OK: Wrote local {out_path} with manageAppVersionAndBuildNumber=false and testFlightInternalTestingOnly=true.")
PY

# Optional local-only injection of google_reversed_client_id into Info.plist (restored cleanly on EXIT)
if [[ -n "${GOOGLE_REVERSED_CLIENT_ID}" ]]; then
  cp "${INFO_PLIST}" "${TMP_BACKUP}/Info.plist.clean"
  RESTORE_INFO_PLIST_ON_EXIT=true
  python3 - "${INFO_PLIST}" "${GOOGLE_REVERSED_CLIENT_ID}" <<'PY'
import plistlib
import sys
from pathlib import Path

info_path = Path(sys.argv[1])
rev_client_id = sys.argv[2]

with info_path.open("rb") as f:
    info = plistlib.load(f)

url_types = list(info.get("CFBundleURLTypes", []))
already_present = any(
    rev_client_id in entry.get("CFBundleURLSchemes", [])
    for entry in url_types
    if isinstance(entry, dict)
)
if not already_present:
    url_types.append({
        "CFBundleTypeRole": "Editor",
        "CFBundleURLSchemes": [rev_client_id],
    })
info["CFBundleURLTypes"] = url_types

with info_path.open("wb") as f:
    plistlib.dump(info, f, fmt=plistlib.FMT_XML)

print("OK: Locally injected optional google_reversed_client_id into Info.plist (will be restored clean on exit).")
PY
fi

# Apply local-only automatic signing (DEVELOPMENT_TEAM + CODE_SIGN_STYLE=Automatic) without leaving it in Git/pbxproj
if [[ -f "${PBXPROJ}" ]]; then
  cp "${PBXPROJ}" "${TMP_BACKUP}/project.pbxproj.clean"
  RESTORE_PBXPROJ_ON_EXIT=true
  python3 - "${PBXPROJ}" "${LOCAL_TEAM_ID}" "${FIXED_BUNDLE_ID}" <<'PY'
import re
import sys
from pathlib import Path

pbxproj_path = Path(sys.argv[1])
team_id = sys.argv[2]
bundle_id = sys.argv[3]

text = pbxproj_path.read_text(encoding="utf-8")

# Set or inject CODE_SIGN_STYLE = Automatic and DEVELOPMENT_TEAM = <LOCAL_TEAM_ID> for Runner build configs
if re.search(r"CODE_SIGN_STYLE\s*=", text):
    text = re.sub(r"CODE_SIGN_STYLE\s*=\s*[^;]+;", "CODE_SIGN_STYLE = Automatic;", text)
else:
    text = re.sub(
        rf"(PRODUCT_BUNDLE_IDENTIFIER\s*=\s*{re.escape(bundle_id)};)",
        r"\1\n\t\t\t\tCODE_SIGN_STYLE = Automatic;",
        text,
    )

if re.search(r"DEVELOPMENT_TEAM\s*=", text):
    text = re.sub(r"DEVELOPMENT_TEAM\s*=\s*[^;]+;", f"DEVELOPMENT_TEAM = {team_id};", text)
else:
    text = re.sub(
        rf"(PRODUCT_BUNDLE_IDENTIFIER\s*=\s*{re.escape(bundle_id)};)",
        rf"\1\n\t\t\t\tDEVELOPMENT_TEAM = {team_id};",
        text,
    )

pbxproj_path.write_text(text, encoding="utf-8")
print("OK: Applied local-only automatic signing (CODE_SIGN_STYLE=Automatic + DEVELOPMENT_TEAM) for archive; will restore clean on exit.")
PY
fi

# Resolve optional local-only --dart-define values (env var overrides mac/asc-config.json; omitted when empty)
EFFECTIVE_PEEL_API_BASE_URL="${ENV_PEEL_API_BASE_URL:-${CFG_PEEL_API_BASE_URL}}"
EFFECTIVE_PEEL_GOOGLE_CLIENT_ID="${ENV_PEEL_GOOGLE_CLIENT_ID:-${CFG_PEEL_GOOGLE_CLIENT_ID}}"

if [[ -n "${EFFECTIVE_PEEL_API_BASE_URL}" ]]; then
  validate_peel_api_base_url "${EFFECTIVE_PEEL_API_BASE_URL}"
  echo "Build define PEEL_API_BASE_URL: configured (HTTPS verified)"
else
  echo "Build define PEEL_API_BASE_URL: omitted"
fi

if [[ -n "${EFFECTIVE_PEEL_GOOGLE_CLIENT_ID}" ]]; then
  echo "Build define PEEL_GOOGLE_CLIENT_ID: configured"
else
  echo "Build define PEEL_GOOGLE_CLIENT_ID: omitted"
fi

echo "==> [7/7] Building signed IPA (${FIXED_MARKETING_VERSION} (${BUILD_NUMBER})) & uploading to Internal TestFlight ONLY..."
(
  cd "${APP_DIR}"
  BUILD_CMD=(
    flutter build ipa
    --release
    --build-name="${FIXED_MARKETING_VERSION}"
    --build-number="${BUILD_NUMBER}"
    --export-options-plist="${EXPORT_LOCAL}"
  )
  if [[ -n "${EFFECTIVE_PEEL_API_BASE_URL}" ]]; then
    BUILD_CMD+=(--dart-define="PEEL_API_BASE_URL=${EFFECTIVE_PEEL_API_BASE_URL}")
  fi
  if [[ -n "${EFFECTIVE_PEEL_GOOGLE_CLIENT_ID}" ]]; then
    BUILD_CMD+=(--dart-define="PEEL_GOOGLE_CLIENT_ID=${EFFECTIVE_PEEL_GOOGLE_CLIENT_ID}")
  fi
  "${BUILD_CMD[@]}"
)

IPA_PATH="$(find "${APP_DIR}/build/ios/ipa" -maxdepth 1 -name '*.ipa' | head -n 1)"
if [[ -z "${IPA_PATH}" || ! -f "${IPA_PATH}" ]]; then
  echo "ERROR: Built IPA not found under ${APP_DIR}/build/ios/ipa/." >&2
  exit 1
fi

# Verify embedded Info.plist inside the IPA BEFORE uploading
python3 - "${IPA_PATH}" "${FIXED_BUNDLE_ID}" "${FIXED_MARKETING_VERSION}" "${BUILD_NUMBER}" "${GOOGLE_REVERSED_CLIENT_ID}" <<'PY'
import plistlib
import sys
import zipfile

ipa_path, expected_bundle, expected_short, expected_build, expected_google_scheme = sys.argv[1:6]
with zipfile.ZipFile(ipa_path, "r") as zf:
    plist_candidates = [n for n in zf.namelist() if n.startswith("Payload/") and n.endswith(".app/Info.plist") and n.count("/") == 2]
    if not plist_candidates:
        raise SystemExit("ERROR: Could not locate Payload/*.app/Info.plist inside built IPA.")
    info = plistlib.loads(zf.read(plist_candidates[0]))

actual_bundle = info.get("CFBundleIdentifier")
actual_short = info.get("CFBundleShortVersionString")
actual_build = info.get("CFBundleVersion")

print(f"IPA Info.plist -> CFBundleIdentifier={actual_bundle}, CFBundleShortVersionString={actual_short}, CFBundleVersion={actual_build}")

if actual_bundle != expected_bundle:
    raise SystemExit(f"ERROR: IPA CFBundleIdentifier mismatch: expected {expected_bundle}, got {actual_bundle}")
if actual_short != expected_short:
    raise SystemExit(f"ERROR: IPA CFBundleShortVersionString mismatch: expected {expected_short}, got {actual_short}")
if str(actual_build) != str(expected_build):
    raise SystemExit(f"ERROR: IPA CFBundleVersion mismatch: expected {expected_build}, got {actual_build}")
if "UIApplicationSceneManifest" not in info:
    raise SystemExit("ERROR: IPA Info.plist is missing UIApplicationSceneManifest.")
if expected_google_scheme:
    schemes = [
        s
        for entry in info.get("CFBundleURLTypes", [])
        if isinstance(entry, dict)
        for s in entry.get("CFBundleURLSchemes", [])
    ]
    if expected_google_scheme not in schemes:
        raise SystemExit("ERROR: IPA Info.plist is missing expected local google_reversed_client_id URL scheme.")
print("OK: Built IPA passed pre-upload Info.plist version, bundle, and UIScene assertions.")
PY

echo "Uploading ${IPA_PATH} to App Store Connect (Internal TestFlight ONLY) via API_PRIVATE_KEYS_DIR=${ASC_KEY_DIR}..."
API_PRIVATE_KEYS_DIR="${ASC_KEY_DIR}" xcrun altool \
  --upload-app \
  --type ios \
  --file "${IPA_PATH}" \
  --apiKey "${ASC_KEY_ID}" \
  --apiIssuer "${ASC_ISSUER_ID}"

mkdir -p "${RECEIPTS_DIR}"
UTC_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RECEIPT_FILE="${RECEIPTS_DIR}/testflight-${FIXED_MARKETING_VERSION}-${BUILD_NUMBER}-${UTC_STAMP}.json"
GIT_SHA="$(git -C "${REPO_ROOT}" rev-parse HEAD 2>/dev/null || echo 'unknown')"

python3 - "${RECEIPT_FILE}" "${FIXED_BUNDLE_ID}" "${FIXED_MARKETING_VERSION}" "${BUILD_NUMBER}" "${UTC_STAMP}" "${GIT_SHA}" <<'PY'
import json
import sys
from pathlib import Path

out_file, bundle_id, marketing_version, build_number, utc_stamp, git_sha = sys.argv[1:7]
receipt = {
    "app_name": "Peel Studio",
    "bundle_id": bundle_id,
    "cf_bundle_short_version_string": marketing_version,
    "cf_bundle_version": build_number,
    "distribution_channel": "internal_testflight_only",
    "testflight_internal_testing_only": True,
    "uploaded_at_utc": utc_stamp,
    "git_commit": git_sha,
}
Path(out_file).write_text(json.dumps(receipt, indent=2) + "\n", encoding="utf-8")
print(f"OK: Local non-secret upload receipt written to {out_file}")
PY

echo ""
echo "SUCCESS: Peel Studio ${FIXED_MARKETING_VERSION} (${BUILD_NUMBER}) uploaded to Internal TestFlight."
echo "Reminder: Do NOT add external TestFlight groups or submit to App Store Review."
