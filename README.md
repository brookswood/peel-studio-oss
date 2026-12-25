# Peel Studio

Peel Studio is a layered SVG and image-peeling graphic editor for Web and iOS, backed by a FastAPI service.

## Architecture Overview

- `app/` — Flutter client (Web & iOS) featuring the layered canvas editor, SVG/raster layer inspector, export drawer, and authentication/session management.
- `backend/` — Python FastAPI backend providing project/asset persistence, AI generation & image-peeling endpoints, daily quota enforcement, and Google OAuth / Sign in with Apple verification. See [backend/README.md](backend/README.md).
- `site/` — Static marketing landing page and legal documentation (Privacy Policy, Terms of Service). See [site/README.md](site/README.md).
- `beta_auth/` — Lightweight beta access / OAuth helper service. See [beta_auth/README.md](beta_auth/README.md).
- `mac/` — Generic macOS/iOS build, icon rendering, and TestFlight archive helper scripts (parameterized via environment variables). See [mac/BUILD_TESTFLIGHT.md](mac/BUILD_TESTFLIGHT.md).

## Prerequisites

- **Flutter SDK** (3.x+) & **Dart** (for `app/`)
- **Python 3.11+** & `pip` / `venv` (for `backend/`, `beta_auth/`, and `site/`)
- **Xcode** (for iOS/macOS builds on macOS)

## Configuration

Configure the backend using the environment variables defined in `backend/app/config.py` (never commit `.env` files or credentials):

```bash
# Backend (example placeholders; see backend/README.md for full list)
export PEEL_SESSION_SECRET="replace-with-a-random-32-byte-secret"
export PEEL_CORS_ORIGINS="http://localhost:8080,http://127.0.0.1:8080"
export PEEL_BETA_ALLOWLIST="creator@example.com"
export PEEL_AI_QUOTA_DB="/path/to/peel_quota.sqlite3"
export PEEL_VERTEX_TOKEN_COMMAND="/path/to/get-vertex-token.sh"
export GCP_PROJECT_ID="your-gcp-project-id"
```

> **Vertex AI & Factory Separation:** Keyless product Vertex AI calls (via Application Default Credentials / GCP service identity and `PEEL_VERTEX_TOKEN_COMMAND`) are opt-in and billed separately from the subscription-only factory. Do not use or export Gemini API keys.

## Running Tests Offline

### Backend (`backend/`)

```bash
cd backend
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
pytest
```

### Beta Auth (`beta_auth/`) & Site (`site/`)

```bash
cd beta_auth
python3 -m venv .venv && source .venv/bin/activate
pip install -r requirements.txt -r requirements-dev.txt
pytest
```

### Flutter Client (`app/`)

```bash
cd app
flutter pub get
flutter test
```

## Generic macOS / iOS Build Instructions

The iOS build scripts in `mac/` are prepared for the original bundle setup. Forks must supply their own bundle ID, Apple Team ID, and signing configuration.

### 1. Generate the iOS Xcode Scaffold (Preserving Custom Overlays)

The repository includes custom iOS overlay files under `app/ios/Runner/` (`app/ios/Runner/Info.plist`, `app/ios/Runner/Runner.entitlements`, and `app/ios/Runner/Assets.xcassets/AppIcon.appiconset/`). To generate the full iOS Xcode project scaffold without losing these overlays:

```bash
cd app
flutter create --platforms=ios .
git checkout -- ios/Runner/Info.plist ios/Runner/Runner.entitlements ios/Runner/Assets.xcassets/AppIcon.appiconset
```

You can also regenerate app icons from the source SVG using `mac/render-app-icon.sh`.

### 2. Configure Signing & Build Templates

Copy the example config and export options templates in `mac/`:

- `mac/asc-config.example.json` (App Store Connect / signing configuration template)
- `mac/ExportOptions.template.plist` (Xcode archive export options template)

See [mac/BUILD_TESTFLIGHT.md](mac/BUILD_TESTFLIGHT.md) for full macOS build and `mac/build-testflight.sh` usage.

### 3. Build with `--dart-define`

Pass your backend URL, beta auth URL, and Google OAuth client ID at compile time:

```bash
cd app
flutter build ipa \
  --dart-define=PEEL_API_BASE_URL=https://api.example.com \
  --dart-define=PEEL_BETA_AUTH_BASE_URL=https://auth.example.com \
  --dart-define=PEEL_GOOGLE_CLIENT_ID=your-google-oauth-client-id.apps.googleusercontent.com
```

## Issue Intake & Factory

For automated issue intake details, see [.github/FACTORY.md](.github/FACTORY.md) (exported separately). The actual queue consumer is a private operator service polling issues with the owner-applied `factory` label.

## License

This project is licensed under the MIT License — see [LICENSE](LICENSE) for details.
