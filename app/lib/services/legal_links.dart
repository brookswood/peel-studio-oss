import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';

/// Legal documents hosted at exact allowlisted paths (`/privacy` and `/terms`).
enum LegalDocument {
  privacyPolicy(
    title: 'Privacy Policy',
    path: '/privacy',
  ),
  termsOfService(
    title: 'Terms of Service',
    path: '/terms',
  );

  const LegalDocument({
    required this.title,
    required this.path,
  });

  final String title;
  final String path;
}

/// Injectable launcher callback matching `url_launcher`'s `launchUrl`.
typedef LegalUrlLauncher = Future<bool> Function(
  Uri uri, {
  required LaunchMode mode,
});

/// Outcome of attempting to resolve and launch a legal document URL.
@immutable
class LegalLinkLaunchResult {
  const LegalLinkLaunchResult({
    required this.launched,
    this.uri,
  });

  final bool launched;
  final Uri? uri;
}

/// Strict, testable resolver and launcher for Peel Studio legal pages.
///
/// Security invariants:
/// - Only exact paths `/privacy` and `/terms` are permitted.
/// - Native/iOS builds read compile-time `PEEL_BETA_AUTH_BASE_URL` (zero
///   hardcoded domains), strictly requiring `https`, non-empty host, zero
///   userinfo/credentials, and extracting only the trusted origin
///   (`https://<host>[:<port>]`) so path-prefix smuggling is impossible.
/// - Web builds resolve same-origin `/privacy` or `/terms` from `Uri.base`,
///   strictly requiring `http`/`https`, non-empty host, and zero userinfo.
class LegalLinks {
  LegalLinks._();

  /// Exact allowlisted legal paths.
  static const Set<String> allowedPaths = <String>{
    '/privacy',
    '/terms',
  };

  /// Compile-time origin source for native/iOS builds (empty default; zero
  /// hardcoded hostnames in Git).
  static const String defaultBetaAuthBaseUrl = String.fromEnvironment(
    'PEEL_BETA_AUTH_BASE_URL',
    defaultValue: '',
  );

  /// Optional test-only launcher override. Always call [resetDebugOverrides]
  /// in test tearDown.
  @visibleForTesting
  static LegalUrlLauncher? debugLauncherOverride;

  /// Optional test-only `PEEL_BETA_AUTH_BASE_URL` override.
  @visibleForTesting
  static String? debugBetaAuthBaseUrlOverride;

  /// Optional test-only platform web flag override.
  @visibleForTesting
  static bool? debugIsWebOverride;

  /// Optional test-only web `Uri.base` override.
  @visibleForTesting
  static Uri? debugWebBaseUriOverride;

  /// Resets all `@visibleForTesting` overrides back to production defaults.
  @visibleForTesting
  static void resetDebugOverrides() {
    debugLauncherOverride = null;
    debugBetaAuthBaseUrlOverride = null;
    debugIsWebOverride = null;
    debugWebBaseUriOverride = null;
  }

  static Future<bool> _defaultLaunchUrl(
    Uri uri, {
    required LaunchMode mode,
  }) {
    return launchUrl(uri, mode: mode);
  }

  /// Resolves the trusted URI for [document], or returns `null` if the origin
  /// is missing, non-HTTPS (on native), or malformed.
  static Uri? resolveDocumentUri(
    LegalDocument document, {
    String? betaAuthBaseUrlOverride,
    bool? isWebOverride,
    Uri? webBaseUriOverride,
  }) {
    return resolveUriForPath(
      document.path,
      betaAuthBaseUrlOverride: betaAuthBaseUrlOverride,
      isWebOverride: isWebOverride,
      webBaseUriOverride: webBaseUriOverride,
    );
  }

  /// Resolves an allowlisted legal [path] (`/privacy` or `/terms`) against the
  /// validated origin for the active platform. Returns `null` on any invalid
  /// path or untrusted/malformed origin.
  static Uri? resolveUriForPath(
    String path, {
    String? betaAuthBaseUrlOverride,
    bool? isWebOverride,
    Uri? webBaseUriOverride,
  }) {
    if (!allowedPaths.contains(path)) {
      return null;
    }

    final bool isWeb = isWebOverride ?? debugIsWebOverride ?? kIsWeb;
    if (isWeb) {
      return _resolveWebUri(
        path,
        baseUri: webBaseUriOverride ?? debugWebBaseUriOverride ?? Uri.base,
      );
    }

    final String rawBaseUrl = betaAuthBaseUrlOverride ??
        debugBetaAuthBaseUrlOverride ??
        defaultBetaAuthBaseUrl;
    return _resolveNativeUri(path, rawBaseUrl: rawBaseUrl);
  }

  static Uri? _resolveWebUri(
    String path, {
    required Uri baseUri,
  }) {
    final String scheme = baseUri.scheme.toLowerCase();
    if (scheme != 'https' && scheme != 'http') {
      return null;
    }
    if (!baseUri.hasAuthority || baseUri.host.isEmpty) {
      return null;
    }
    if (baseUri.userInfo.isNotEmpty) {
      return null;
    }
    if (!_isValidHost(baseUri.host)) {
      return null;
    }
    if (baseUri.hasPort && (baseUri.port <= 0 || baseUri.port > 65535)) {
      return null;
    }

    final Uri resolved = baseUri.resolve(path);
    if (resolved.scheme != scheme ||
        resolved.host != baseUri.host ||
        resolved.port != baseUri.port ||
        resolved.path != path ||
        resolved.hasQuery ||
        resolved.hasFragment ||
        resolved.userInfo.isNotEmpty) {
      return null;
    }
    return resolved;
  }

  static Uri? _resolveNativeUri(
    String path, {
    required String rawBaseUrl,
  }) {
    final String trimmed = rawBaseUrl.trim();
    if (trimmed.isEmpty) {
      return null;
    }
    if (RegExp(r'[\s\x00-\x1f\x7f]').hasMatch(trimmed)) {
      return null;
    }

    final Uri? parsed = Uri.tryParse(trimmed);
    if (parsed == null) {
      return null;
    }
    if (parsed.scheme.toLowerCase() != 'https') {
      return null;
    }
    if (!parsed.hasAuthority || parsed.host.isEmpty) {
      return null;
    }
    if (parsed.userInfo.isNotEmpty) {
      return null;
    }

    // Belt-and-suspenders check: reject any `@` inside the authority segment
    // (e.g. `https://@example.com` where Uri.userInfo can be empty).
    final int schemeSep = trimmed.indexOf('://');
    if (schemeSep < 0) {
      return null;
    }
    final String afterScheme = trimmed.substring(schemeSep + 3);
    final int authorityEnd = afterScheme.indexOf(RegExp(r'[/?#]'));
    final String rawAuthority = authorityEnd < 0
        ? afterScheme
        : afterScheme.substring(0, authorityEnd);
    if (rawAuthority.isEmpty ||
        rawAuthority.contains('@') ||
        rawAuthority.contains(r'\')) {
      return null;
    }

    if (!_isValidHost(parsed.host)) {
      return null;
    }
    if (parsed.hasPort && (parsed.port <= 0 || parsed.port > 65535)) {
      return null;
    }

    // Extract strictly the trusted origin (scheme + host + optional port) and
    // apply the exact allowlisted path. Any path/query/fragment on the env var
    // is discarded to prevent path-prefix smuggling.
    return Uri(
      scheme: 'https',
      host: parsed.host,
      port: parsed.hasPort ? parsed.port : null,
      path: path,
    );
  }

  static bool _isValidHost(String host) {
    if (host.isEmpty || host.length > 253) {
      return false;
    }
    if (RegExp(r'[\s@/\\?#\x00-\x1f\x7f]').hasMatch(host)) {
      return false;
    }
    return true;
  }

  /// Resolves and launches [document] using `LaunchMode.externalApplication`.
  /// Never throws; returns [LegalLinkLaunchResult] with `launched: false` on
  /// missing/invalid origin or launch failure.
  static Future<LegalLinkLaunchResult> launchDocument(
    LegalDocument document, {
    LegalUrlLauncher? launcher,
    String? betaAuthBaseUrlOverride,
    bool? isWebOverride,
    Uri? webBaseUriOverride,
  }) async {
    final Uri? uri = resolveDocumentUri(
      document,
      betaAuthBaseUrlOverride: betaAuthBaseUrlOverride,
      isWebOverride: isWebOverride,
      webBaseUriOverride: webBaseUriOverride,
    );
    if (uri == null) {
      return const LegalLinkLaunchResult(launched: false);
    }

    final LegalUrlLauncher effectiveLauncher =
        launcher ?? debugLauncherOverride ?? _defaultLaunchUrl;
    try {
      final bool launched = await effectiveLauncher(
        uri,
        mode: LaunchMode.externalApplication,
      );
      return LegalLinkLaunchResult(
        launched: launched,
        uri: uri,
      );
    } catch (_) {
      return LegalLinkLaunchResult(
        launched: false,
        uri: uri,
      );
    }
  }
}
