# Peel Studio — Native Mac Spoke Internal TestFlight Runbook (`1.0 (1)`)

This runbook governs signed iOS archiving and **Internal TestFlight** uploads for **Peel Studio** (`com.peelstudio.app`) on the local native Mac spoke.

> **Security Boundary:** Zero Apple signing keys, `.p8` files, Team IDs, provisioning profiles, or App Store Connect credentials may ever be committed to Git, copied to GCP, or placed in `.env`.

---

## 1. Prerequisites & Verified Toolchain

Run all commands below on the **native Mac spoke** (never inside cloud containers):

- **Xcode:** `27.2` (`Build 27B52`)
- **Flutter:** `3.47.9` (`channel stable`, `Dart 3.13.7`)
- **Apple Developer Program:** Enrolled (valid signing identity in macOS Keychain)
- **App Store Connect Record:** App **Peel Studio** registered with Explicit Bundle ID `com.peelstudio.app`
- **Optional SVG Renderer:** `librsvg` (`brew install librsvg`) for crispest icon rendering (script automatically falls back to Chrome headless or macOS `qlmanage` + CoreGraphics opaque flattening)

---

## 2. Standing Versioning & Distribution Policy

1. **Internal TestFlight Only:** V1 distribution is strictly **Internal TestFlight**. Do **not** create external tester groups, send external invitations, or submit for App Store Review.
2. **Fixed Marketing Version (`CFBundleShortVersionString`):** Stays hard-pinned at **`1.0`** forever unless the founder explicitly directs a change.
3. **Monotonic Build Number (`CFBundleVersion`):** Only `CFBundleVersion` increments per upload, starting at **`1`** after verifying existing build numbers in App Store Connect under `1.0`.
4. **No Xcode Auto-Renumbering & Internal-Only Export:** `mac/ExportOptions.template.plist` sets `manageAppVersionAndBuildNumber = false` and `testFlightInternalTestingOnly = true`, `app/ios/Runner/Info.plist` hard-pins `CFBundleShortVersionString = 1.0` (while retaining `UIApplicationSceneManifest` for Flutter 3.47 + Xcode 27), and `mac/build-testflight.sh` sets `GENERATE_INFOPLIST_FILE = NO` and passes `--build-name=1.0 --build-number=<N>` explicitly.
5. **Guideline 4.8 Gate:** V1 Google-only auth is restricted to Web + **Internal TestFlight**. Sign in with Apple must be added before any future External TestFlight or public App Store submission.

---

## 3. First-Time Local Setup (`mac/asc-config.json`)

1. Copy the non-secret template to the gitignored local config file and lock permissions:

```bash
cp mac/asc-config.example.json mac/asc-config.json
chmod 600 mac/asc-config.json
```

2. Place your App Store Connect API `.p8` key (App Manager role) locally (for example under `mac/AuthKey_<YOUR_KEY_ID>.p8`, gitignored by `mac/*.p8`, or `~/.appstoreconnect/private_keys/AuthKey_<YOUR_KEY_ID>.p8`) and lock permissions. Keep the exact Apple filename `AuthKey_<YOUR_KEY_ID>.p8` — `build-testflight.sh` points `API_PRIVATE_KEYS_DIR` directly at the existing directory containing the key (`dirname`) without copying the `.p8` file:

```bash
chmod 600 mac/AuthKey_<YOUR_KEY_ID>.p8
```

3. Edit `mac/asc-config.json` with your local Apple values:
   - `bundle_id`: `"com.peelstudio.app"`
   - `team_id`: Your 10-character Apple Developer Team ID (applied locally at build time as `DEVELOPMENT_TEAM` with `CODE_SIGN_STYLE=Automatic`, then restored clean on exit — never committed to Git or `project.pbxproj`)
   - `asc_app_id`: Numeric Apple ID of the **Peel Studio** app record in App Store Connect (found under **App Information → General Information → Apple ID**)
   - `asc_key_id`: App Store Connect API Key ID
   - `asc_issuer_id`: App Store Connect API Issuer ID (UUID)
   - `asc_private_key_path`: Path to your local `AuthKey_<YOUR_KEY_ID>.p8` (e.g., `"mac/AuthKey_<YOUR_KEY_ID>.p8"` or an absolute path such as `"/Users/<you>/.appstoreconnect/private_keys/AuthKey_<YOUR_KEY_ID>.p8"`)
   - `marketing_version`: `"1.0"` (must stay `1.0`)
   - `distribution_channel`: `"internal_testflight_only"` (enforced by script)
   - `google_reversed_client_id` *(optional)*: Leave `""` when not configured; when set locally, `build-testflight.sh --upload` injects `CFBundleURLTypes` -> `CFBundleURLSchemes` into `Info.plist` for the IPA build and restores `Info.plist` clean on exit so the scheme is never committed to Git.
   - `peel_api_base_url` *(optional)*: Leave `""` by default. When set locally (or via the `PEEL_API_BASE_URL` environment variable, which takes precedence), `build-testflight.sh --upload` validates that it is a strict `https://` URL with a valid host (rejecting non-HTTPS remote URLs fail-closed before building) and forwards `--dart-define=PEEL_API_BASE_URL=...` to `flutter build ipa` without logging the value.
   - `peel_google_client_id` *(optional)*: Leave `""` by default. When set locally (or via the `PEEL_GOOGLE_CLIENT_ID` environment variable, which takes precedence), `build-testflight.sh --upload` forwards `--dart-define=PEEL_GOOGLE_CLIENT_ID=...` to `flutter build ipa` without logging the value.

Verify Git does not track any local secrets:

```bash
git status --ignored mac/
```

---

## 4. Dry-Run Verification (`--check-only`)

Before signing or uploading, run the non-destructive check mode on the Mac spoke:

```bash
./mac/build-testflight.sh --check-only
```

This verifies:
- Running on macOS with `flutter`, `xcodebuild`, `xcrun`, `python3`, `sips`, and `openssl`
- iOS Runner project hydration (`flutter create --platforms=ios,web --no-pub --empty` if `app/ios/Runner.xcodeproj` does not yet exist) while preserving existing `app/lib/`, `app/test/`, `app/pubspec.yaml`, `app/web/`, committed `app/ios/Runner/Info.plist`, `UIApplicationSceneManifest`, and `AppIcon.appiconset/Contents.json` (with zero template counter `widget_test.dart` created)
- Opaque `1024x1024` iOS App Icon rendering (`hasAlpha: no`)
- `Info.plist` policy checks (`CFBundleShortVersionString == 1.0`, `CFBundleDisplayName == Peel Studio`, `ITSAppUsesNonExemptEncryption == false`, `UIApplicationSceneManifest` with `FlutterSceneDelegate` & `Main` storyboard)
- `ExportOptions.template.plist` checks (`manageAppVersionAndBuildNumber == false` and `testFlightInternalTestingOnly == true`)
- `flutter pub get`, `flutter analyze`, and `flutter test`

---

## 5. Founder Confirmation Before First Upload (`1.0 (1)`)

Before uploading build `1.0 (1)`, confirm:
1. **Export Compliance (`ITSAppUsesNonExemptEncryption = false`):** Confirm that Peel Studio V1 uses only standard HTTPS/TLS and local device processing (no custom/non-exempt cryptography).
2. **Unused Build Number under `1.0`:** Check App Store Connect → **Peel Studio → TestFlight → iOS Builds → Version 1.0**. If no builds exist yet, use `--build-number 1`. (`build-testflight.sh --upload` also queries the App Store Connect API automatically and blocks if the requested build number is not strictly greater than the highest existing build under `1.0`.)

---

## 6. Build & Upload `1.0 (1)` to Internal TestFlight

```bash
./mac/build-testflight.sh --upload --build-number 1
```

*(If the automated App Store Connect API pre-check is temporarily unreachable and you have manually verified in App Store Connect that build `1` is unused under `1.0`, you may pass `--confirm-unused-build 1` alongside `--build-number 1`.)*

What `--upload` performs:
1. Runs all `--check-only` validations and tests.
2. Queries App Store Connect API for existing builds under `1.0` and enforces monotonic incrementing.
3. Generates gitignored `mac/ExportOptions.local.plist` with `manageAppVersionAndBuildNumber = false` and `testFlightInternalTestingOnly = true`, applies local-only automatic signing (`CODE_SIGN_STYLE=Automatic`, `DEVELOPMENT_TEAM` from `mac/asc-config.json`), and optionally injects `google_reversed_client_id` into `Info.plist` (both restored clean on script exit).
4. Runs `flutter build ipa --release --build-name=1.0 --build-number=1 --export-options-plist=mac/ExportOptions.local.plist` (forwarding optional local-only `--dart-define` flags for `PEEL_API_BASE_URL` and `PEEL_GOOGLE_CLIENT_ID` only when explicitly configured via environment variables or `mac/asc-config.json`, after fail-closed HTTPS validation and without logging values).
5. Inspects `Payload/Runner.app/Info.plist` inside the built `.ipa` to assert `CFBundleIdentifier == com.peelstudio.app`, `CFBundleShortVersionString == 1.0`, `CFBundleVersion == 1`, and `UIApplicationSceneManifest` presence.
6. Uploads the `.ipa` via `xcrun altool` with `API_PRIVATE_KEYS_DIR` pointed directly at the existing `.p8` key directory (no key copying) to **Internal TestFlight only** and saves a non-secret local receipt under `mac/receipts/`.

For subsequent internal builds (e.g., build `2`), keep `1.0` fixed and increment only `--build-number`:

```bash
./mac/build-testflight.sh --upload --build-number 2
```

---

## 7. Release Verification Checklist (Every Upload)

- [ ] `CFBundleIdentifier` == `com.peelstudio.app`
- [ ] `CFBundleDisplayName` == `Peel Studio`
- [ ] `CFBundleShortVersionString` == `1.0` (fixed — never bumped without founder directive)
- [ ] `CFBundleVersion` incremented monotonically above the highest build number recorded in App Store Connect under `1.0` (starts at `1`)
- [ ] `manageAppVersionAndBuildNumber` == `false` and `testFlightInternalTestingOnly` == `true` in `ExportOptions`
- [ ] `UIApplicationSceneManifest` present with `FlutterSceneDelegate` & `Main` storyboard
- [ ] `AppIcon` `Icon-App-1024x1024@1x.png` is `1024x1024` with `hasAlpha: no`
- [ ] `ITSAppUsesNonExemptEncryption` == `false` confirmed by founder
- [ ] Distribution is **Internal TestFlight only** (zero external beta groups, zero external invitations, zero App Store submission)
- [ ] `git status` shows zero tracked secrets (`mac/asc-config.json`, `mac/*.p8`, `mac/ExportOptions.local.plist`, `mac/receipts/` remain ignored)

---

## 8. App Review Login & Transparent Reviewer Notes (Future Submission)

> **V1 Scope Reminder:** V1 remains **Internal TestFlight only** (`1.0 (1)`), with no external TestFlight submissions, no external tester invitations, and no App Store Review submission. The first local-first internal build does **not** block on external backend or OAuth services. The flow below documents the planned reviewer authentication mechanism for future App Store submissions (alongside the Guideline 4.8 Sign in with Apple requirement).

### Planned Username-First Sign-In Flow (Future Submission)
- On the sign-in screen, users enter their username/email first.
- Entering the exact reserved Apple App Review username (`peel-review`, trimmed of leading/trailing whitespace) reveals a standard password input field backed by a **server-only salted password hash** (`PEEL_REVIEW_PASSWORD_HASH`) and authenticates into an isolated, non-admin demo account (`demo-apple-review`) with pre-populated sample projects.
- Entering any other username/email triggers the standard Google Sign-In flow (and Sign in with Apple prior to any external/App Store release).
- **Zero hidden functionality & zero hardcoded secrets:** Never embed or commit actual password values in Git, source code, or documentation. Provide the server-managed demo password **only** inside App Store Connect's **App Review Information → Notes** field at submission time.

### Transparent Disclosure Text (Ready for App Store Connect Reviewer Notes)

Paste the following disclosure into **App Store Connect → App Review Information → Notes** when preparing a future external/App Store submission (replacing only the bracketed placeholder inside App Store Connect, never in Git):

```text
App Review Demo Account Instructions:
Peel Studio uses a username-first sign-in screen. For Apple App Review testing without a Google account, we provide a dedicated, non-admin demo account backed by server-side authentication:

1. On the sign-in screen, enter the reserved review username: peel-review
2. A password field will appear for the dedicated review account (demo-apple-review).
3. Enter the demo password provided below:
   Username: peel-review
   Password: [ENTER SERVER-MANAGED DEMO PASSWORD IN APP STORE CONNECT ONLY]

All other usernames proceed directly to standard OAuth sign-in. The demo account has standard user permissions only (no admin access) and is isolated from all production user data.
```
