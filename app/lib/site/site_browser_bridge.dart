import 'site_browser_bridge_stub.dart'
    if (dart.library.js_interop) 'site_browser_bridge_web.dart' as impl;

/// Outcome of checking same-origin `GET /web/auth/session`.
enum SiteSessionStatus {
  /// Confirmed HTTP `200` with JSON object `{"authenticated": true}`.
  authenticated,

  /// Confirmed unauthorized (`401`/`403` or HTTP `200` with `authenticated != true`).
  unauthorized,

  /// Transient transport, timeout, server (`5xx`), or malformed-response failure.
  transientError,
}

/// Browser bridge for the production `peel.pvitt.com` web entrypoint.
///
/// Communicates exclusively with same-origin gateway routes (`/web/auth/session`
/// and `/web/auth/logout`) on Web and fails closed on non-Web targets.
abstract class SiteBrowserBridge {
  const SiteBrowserBridge();

  /// Calls same-origin `GET /web/auth/session` (`credentials: 'same-origin'`).
  ///
  /// Distinguishes confirmed authorization ([SiteSessionStatus.authenticated]),
  /// confirmed unauthenticated responses ([SiteSessionStatus.unauthorized]), and
  /// transient network/server errors ([SiteSessionStatus.transientError]).
  Future<SiteSessionStatus> checkSession();

  /// Calls same-origin `POST /web/auth/logout` (`credentials: 'same-origin'`).
  Future<void> logout();

  /// Replaces the current browser location via `window.location.replace(url)`.
  void replaceLocation(String url);

  /// Opens a same-origin legal route (`/privacy` or `/terms`) in the browser.
  void openLegalPath(String path);
}

/// Classifies a `/web/auth/session` HTTP response into a [SiteSessionStatus].
///
/// - HTTP `200` with JSON object `{"authenticated": true}` ->
///   [SiteSessionStatus.authenticated].
/// - HTTP `401` or `403`, or HTTP `200` with a JSON object where
///   `"authenticated"` is not strictly boolean `true` ->
///   [SiteSessionStatus.unauthorized].
/// - HTTP `5xx`, other unexpected status codes, or non-object JSON payloads ->
///   [SiteSessionStatus.transientError].
SiteSessionStatus classifySessionResponse({
  required int statusCode,
  Object? decodedJson,
}) {
  if (statusCode == 401 || statusCode == 403) {
    return SiteSessionStatus.unauthorized;
  }
  if (statusCode != 200) {
    return SiteSessionStatus.transientError;
  }
  if (decodedJson is! Map<Object?, Object?>) {
    return SiteSessionStatus.transientError;
  }
  if (decodedJson['authenticated'] == true) {
    return SiteSessionStatus.authenticated;
  }
  return SiteSessionStatus.unauthorized;
}

/// Parses a `/web/auth/session` response into an authorization boolean.
///
/// Returns `true` strictly when [statusCode] is `200` and [decodedJson] is a
/// JSON object with `"authenticated": true`.
bool isAuthenticatedSessionPayload({
  required int statusCode,
  required Object? decodedJson,
}) {
  return classifySessionResponse(
        statusCode: statusCode,
        decodedJson: decodedJson,
      ) ==
      SiteSessionStatus.authenticated;
}

/// Creates the platform-appropriate [SiteBrowserBridge] implementation.
SiteBrowserBridge createSiteBrowserBridge() =>
    impl.createPlatformSiteBrowserBridge();
