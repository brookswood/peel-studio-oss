import 'dart:convert';

import 'auth_http_transport.dart';

/// Authenticated session returned by Peel Studio cloud authentication.
class AuthSession {
  const AuthSession({
    required this.userId,
    required this.tenantId,
    required this.role,
    required this.isAdmin,
    required this.authProvider,
    this.displayName,
    this.email,
    this.accessToken,
    this.expiresAt,
    this.appleUserIdentifier,
  });

  final String userId;
  final String tenantId;
  final String role;
  final bool isAdmin;
  final String authProvider;
  final String? displayName;
  final String? email;
  final String? accessToken;
  final String? expiresAt;
  final String? appleUserIdentifier;

  AuthSession copyWith({
    String? appleUserIdentifier,
  }) {
    return AuthSession(
      userId: userId,
      tenantId: tenantId,
      role: role,
      isAdmin: isAdmin,
      authProvider: authProvider,
      displayName: displayName,
      email: email,
      accessToken: accessToken,
      expiresAt: expiresAt,
      appleUserIdentifier: appleUserIdentifier ?? this.appleUserIdentifier,
    );
  }

  /// Friendly label for displaying the active signed-in identity in the UI.
  String get accountLabel {
    if (email != null && email!.isNotEmpty) return email!;
    if (displayName != null && displayName!.isNotEmpty) return displayName!;
    return 'Signed-in studio account';
  }
}

/// Categorized failure reason for [AuthResult] to guide session recovery.
enum AuthFailureKind {
  none,
  unconfigured,
  invalidOrRevoked, // HTTP 401 or missing/expired token
  forbidden, // HTTP 403 (not allowlisted / revoked access)
  rateLimited, // HTTP 429
  transientNetwork, // network error, timeout, DNS/Tailscale offline, HTTP 5xx
  unexpectedResponse,
}

/// Outcome of an [AuthService] request. Always fails closed when unconfigured.
class AuthResult {
  const AuthResult.authenticated(this.session)
      : isAuthenticated = true,
        isBackendConfigured = true,
        message = 'Signed in.',
        failureKind = AuthFailureKind.none;

  const AuthResult.failed({
    required this.message,
    required this.isBackendConfigured,
    this.failureKind = AuthFailureKind.unexpectedResponse,
  })  : isAuthenticated = false,
        session = null;

  final bool isAuthenticated;
  final bool isBackendConfigured;
  final String message;
  final AuthSession? session;
  final AuthFailureKind failureKind;

  bool get isTransientFailure =>
      failureKind == AuthFailureKind.transientNetwork ||
      failureKind == AuthFailureKind.rateLimited;

  bool get isAuthRejected =>
      failureKind == AuthFailureKind.invalidOrRevoked ||
      failureKind == AuthFailureKind.forbidden;
}

/// Server-issued single-use Sign in with Apple challenge and nonce pair.
class AppleChallenge {
  const AppleChallenge({
    required this.challengeId,
    required this.nonce,
    required this.nonceSha256,
    this.expiresAt,
  });

  final String challengeId;
  final String nonce;
  final String nonceSha256;
  final String? expiresAt;
}

/// Outcome of requesting a Sign in with Apple challenge from the beta auth service.
class AppleChallengeResult {
  const AppleChallengeResult.ready(this.challenge)
      : isReady = true,
        isBackendConfigured = true,
        failureKind = AuthFailureKind.none,
        message = '';

  const AppleChallengeResult.failed({
    required this.message,
    required this.isBackendConfigured,
    this.failureKind = AuthFailureKind.unexpectedResponse,
  })  : isReady = false,
        challenge = null;

  final bool isReady;
  final bool isBackendConfigured;
  final AppleChallenge? challenge;
  final AuthFailureKind failureKind;
  final String message;

  bool get isTransientFailure =>
      failureKind == AuthFailureKind.transientNetwork ||
      failureKind == AuthFailureKind.rateLimited;
}

/// Authentication client for Peel Studio's FastAPI auth service.
///
/// Security invariants:
/// - Compile-time base URL read from `PEEL_API_BASE_URL`.
/// - Enforces HTTPS for all remote servers (`http://localhost` and
///   `http://127.0.0.1` are permitted strictly for local development).
/// - Fails closed whenever configuration is absent, non-HTTPS, or invalid.
/// - Requires a non-empty `access_token` and valid `session` object on login.
/// - Zero hardcoded passwords, zero auth bypasses, zero credential logging.
class AuthService {
  AuthService({
    String? apiBaseUrl,
    AuthHttpTransport? transport,
  })  : apiBaseUrl = normalizeApiBaseUrl(
          apiBaseUrl ??
              const String.fromEnvironment(
                'PEEL_API_BASE_URL',
                defaultValue: '',
              ),
        ),
        _transport = transport ?? HttpAuthTransport();

  /// Constructs an [AuthService] targeting the standalone beta auth service
  /// configured via `PEEL_BETA_AUTH_BASE_URL` (empty default; zero hardcoded hostnames).
  static AuthService betaAuth({
    String? apiBaseUrl,
    AuthHttpTransport? transport,
  }) {
    return AuthService(
      apiBaseUrl: apiBaseUrl ??
          const String.fromEnvironment(
            'PEEL_BETA_AUTH_BASE_URL',
            defaultValue: '',
          ),
      transport: transport,
    );
  }

  /// Exact reserved Apple App Review username (case-sensitive after `.trim()`).
  static const String reservedReviewUsername = 'peel-review';

  final String apiBaseUrl;
  final AuthHttpTransport _transport;

  /// Normalizes an API base URL by trimming whitespace and trailing slashes.
  static String normalizeApiBaseUrl(String raw) {
    final String trimmed = raw.trim();
    if (trimmed.endsWith('/')) {
      return trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  /// Validates that [rawUrl] uses HTTPS for remote hosts (HTTP is permitted
  /// strictly for localhost / 127.0.0.1 / ::1 during local development).
  static bool validateApiBaseUrl(String rawUrl) {
    final String normalized = normalizeApiBaseUrl(rawUrl);
    if (normalized.isEmpty) return false;
    final Uri? parsed = Uri.tryParse(normalized);
    if (parsed == null || parsed.host.isEmpty) return false;
    if (parsed.scheme == 'https') return true;
    if (parsed.scheme == 'http') {
      final String host = parsed.host.toLowerCase();
      return host == 'localhost' || host == '127.0.0.1' || host == '::1';
    }
    return false;
  }

  /// Returns `true` ONLY when the trimmed username equals `peel-review` exactly.
  static bool isReservedReviewUsername(String rawUsername) {
    return rawUsername.trim() == reservedReviewUsername;
  }

  /// Whether a valid secure backend URL has been configured.
  /// Enforces HTTPS on remote hosts; allows HTTP only for localhost / 127.0.0.1.
  bool get isConfigured => validateApiBaseUrl(apiBaseUrl);

  /// Signs in the reserved App Review demo account with username + password.
  /// Never logs credentials and always fails closed if cloud sign-in is unavailable.
  Future<AuthResult> reviewLogin({
    required String username,
    required String password,
  }) async {
    final String trimmedUsername = username.trim();
    if (!isReservedReviewUsername(trimmedUsername)) {
      return AuthResult.failed(
        isBackendConfigured: isConfigured,
        failureKind: isConfigured
            ? AuthFailureKind.invalidOrRevoked
            : AuthFailureKind.unconfigured,
        message: 'Password sign-in is only available for the review account.',
      );
    }
    if (password.isEmpty) {
      return AuthResult.failed(
        isBackendConfigured: isConfigured,
        failureKind: isConfigured
            ? AuthFailureKind.invalidOrRevoked
            : AuthFailureKind.unconfigured,
        message: 'Enter your password to continue.',
      );
    }
    if (!isConfigured) {
      return const AuthResult.failed(
        isBackendConfigured: false,
        failureKind: AuthFailureKind.unconfigured,
        message:
            'Cloud sign-in is not connected in this build. Please try again later or contact your beta administrator.',
      );
    }

    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/auth/review-login');
      final AuthHttpResponse response = await _transport.send(
        method: 'POST',
        uri: uri,
        headers: const <String, String>{
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode(<String, String>{
          'username': trimmedUsername,
          'password': password,
        }),
      );
      return _parseLoginResponse(response);
    } catch (_) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.transientNetwork,
        message:
            'We couldn\u2019t reach Peel Studio sign-in right now. Check your connection and try again.',
      );
    }
  }

  /// Signs in an invited beta creator using a verified Google ID token.
  /// Never trusts a typed username as proof of identity; fails closed when unavailable.
  Future<AuthResult> googleSignIn({
    required String? idToken,
  }) async {
    if (!isConfigured) {
      return const AuthResult.failed(
        isBackendConfigured: false,
        failureKind: AuthFailureKind.unconfigured,
        message:
            'Google Sign-In is not connected in this build. Please try again later or contact your beta administrator.',
      );
    }
    if (idToken == null || idToken.trim().isEmpty) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.invalidOrRevoked,
        message:
            'Google Sign-In was canceled or could not be completed on this device. Please try again.',
      );
    }

    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/auth/google');
      final AuthHttpResponse response = await _transport.send(
        method: 'POST',
        uri: uri,
        headers: const <String, String>{
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode(<String, String>{
          'id_token': idToken.trim(),
        }),
      );
      return _parseLoginResponse(response);
    } catch (_) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.transientNetwork,
        message:
            'We couldn\u2019t complete Google Sign-In right now. Please try again in a moment.',
      );
    }
  }

  /// Requests a single-use server challenge and nonce pair for Sign in with Apple.
  Future<AppleChallengeResult> requestAppleChallenge() async {
    if (!isConfigured) {
      return const AppleChallengeResult.failed(
        isBackendConfigured: false,
        failureKind: AuthFailureKind.unconfigured,
        message:
            'Sign in with Apple is not connected in this build. Please try again later.',
      );
    }

    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/auth/apple/challenge');
      final AuthHttpResponse response = await _transport.send(
        method: 'POST',
        uri: uri,
        headers: const <String, String>{
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
      );
      return _parseAppleChallengeResponse(response);
    } catch (_) {
      return const AppleChallengeResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.transientNetwork,
        message:
            'We couldn\u2019t reach Peel Studio sign-in right now. Check your connection and try again.',
      );
    }
  }

  /// Exchanges a native Sign in with Apple identity token and single-use nonce
  /// for a verified Peel Studio beta session.
  Future<AuthResult> appleSignIn({
    required String challengeId,
    required String identityToken,
    required String nonce,
    String? displayName,
  }) async {
    if (!isConfigured) {
      return const AuthResult.failed(
        isBackendConfigured: false,
        failureKind: AuthFailureKind.unconfigured,
        message:
            'Sign in with Apple is not connected in this build. Please try again later.',
      );
    }
    final String trimmedChallengeId = challengeId.trim();
    final String trimmedIdentityToken = identityToken.trim();
    final String trimmedNonce = nonce.trim();
    if (trimmedChallengeId.isEmpty ||
        trimmedIdentityToken.isEmpty ||
        trimmedNonce.isEmpty) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.invalidOrRevoked,
        message:
            'Sign in with Apple could not be completed on this device. Please try again.',
      );
    }

    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/auth/apple');
      final Map<String, Object?> payload = <String, Object?>{
        'challenge_id': trimmedChallengeId,
        'identity_token': trimmedIdentityToken,
        'nonce': trimmedNonce,
      };
      final String? trimmedDisplayName = _nonEmptyString(displayName);
      if (trimmedDisplayName != null) {
        payload['display_name'] = trimmedDisplayName;
      }
      final AuthHttpResponse response = await _transport.send(
        method: 'POST',
        uri: uri,
        headers: const <String, String>{
          'Content-Type': 'application/json',
          'Accept': 'application/json',
        },
        body: jsonEncode(payload),
      );
      return _parseLoginResponse(response);
    } catch (_) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.transientNetwork,
        message:
            'We couldn\u2019t complete Sign in with Apple right now. Please try again in a moment.',
      );
    }
  }

  /// Validates an active bearer session token with Peel Studio cloud auth.
  Future<AuthResult> fetchSession({String? sessionToken}) async {
    if (!isConfigured) {
      return const AuthResult.failed(
        isBackendConfigured: false,
        failureKind: AuthFailureKind.unconfigured,
        message: 'Cloud sign-in is not connected in this preview build.',
      );
    }
    if (sessionToken == null || sessionToken.trim().isEmpty) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.invalidOrRevoked,
        message: 'Your studio session has expired. Please sign in again.',
      );
    }
    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/auth/session');
      final AuthHttpResponse response = await _transport.send(
        method: 'GET',
        uri: uri,
        headers: <String, String>{
          'Accept': 'application/json',
          'Authorization': 'Bearer ${sessionToken.trim()}',
        },
      );
      return _parseSessionResponse(response, accessToken: sessionToken.trim());
    } catch (_) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.transientNetwork,
        message: 'We couldn\u2019t verify your session right now.',
      );
    }
  }

  /// Revokes the active session token when cloud auth is connected.
  Future<void> logout({String? sessionToken}) async {
    if (!isConfigured) return;
    if (sessionToken == null || sessionToken.trim().isEmpty) return;
    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/auth/logout');
      await _transport.send(
        method: 'POST',
        uri: uri,
        headers: <String, String>{
          'Accept': 'application/json',
          'Authorization': 'Bearer ${sessionToken.trim()}',
        },
      );
    } catch (_) {
      // Best-effort remote logout; local session state is always cleared by caller.
    }
  }

  AppleChallengeResult _parseAppleChallengeResponse(
    AuthHttpResponse response,
  ) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        final Object? decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          final String? challengeId = _nonEmptyString(decoded['challenge_id']);
          final String? nonce = _nonEmptyString(decoded['nonce']);
          final String? nonceSha256 = _nonEmptyString(decoded['nonce_sha256']);
          final String? expiresAt = _nonEmptyString(decoded['expires_at']);
          if (challengeId != null && nonce != null && nonceSha256 != null) {
            return AppleChallengeResult.ready(
              AppleChallenge(
                challengeId: challengeId,
                nonce: nonce,
                nonceSha256: nonceSha256,
                expiresAt: expiresAt,
              ),
            );
          }
        }
      } catch (_) {
        // Malformed payload fails closed below.
      }
      return const AppleChallengeResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.unexpectedResponse,
        message:
            'We received an unexpected sign-in challenge response. Please try again.',
      );
    }

    final AuthResult mapped = _mapErrorStatus(response.statusCode);
    return AppleChallengeResult.failed(
      isBackendConfigured: mapped.isBackendConfigured,
      failureKind: mapped.failureKind,
      message: mapped.message,
    );
  }

  AuthResult _parseLoginResponse(AuthHttpResponse response) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        final Object? decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          final Object? rawToken = decoded['access_token'];
          final String? accessToken =
              rawToken is String ? rawToken.trim() : null;
          if (accessToken == null || accessToken.isEmpty) {
            return const AuthResult.failed(
              isBackendConfigured: true,
              message:
                  'Sign-in response was incomplete. Please try again in a moment.',
            );
          }

          final Object? rawSession = decoded['session'];
          if (rawSession is Map<String, dynamic>) {
            final AuthSession? parsed = _parseSessionMap(
              rawSession,
              accessToken: accessToken,
              fallbackExpiresAt: decoded['expires_at']?.toString(),
            );
            if (parsed != null) {
              return AuthResult.authenticated(parsed);
            }
          }
        }
      } catch (_) {
        // Malformed payload fails closed below.
      }
      return const AuthResult.failed(
        isBackendConfigured: true,
        message:
            'We received an unexpected sign-in response. Please try again.',
      );
    }

    return _mapErrorStatus(response.statusCode);
  }

  AuthResult _parseSessionResponse(
    AuthHttpResponse response, {
    required String accessToken,
  }) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        final Object? decoded = jsonDecode(response.body);
        if (decoded is Map<String, dynamic>) {
          final Map<String, dynamic> sessionMap =
              decoded['session'] is Map<String, dynamic>
                  ? decoded['session'] as Map<String, dynamic>
                  : decoded;
          final AuthSession? parsed = _parseSessionMap(
            sessionMap,
            accessToken: accessToken,
            fallbackExpiresAt: decoded['expires_at']?.toString(),
          );
          if (parsed != null) {
            return AuthResult.authenticated(parsed);
          }
        }
      } catch (_) {
        // Malformed payload fails closed below.
      }
      return const AuthResult.failed(
        isBackendConfigured: true,
        message: 'We couldn\u2019t verify your session. Please sign in again.',
      );
    }

    return _mapErrorStatus(response.statusCode);
  }

  AuthSession? _parseSessionMap(
    Map<String, dynamic> map, {
    required String accessToken,
    String? fallbackExpiresAt,
  }) {
    final String? userId = _nonEmptyString(map['user_id']);
    final String? tenantId = _nonEmptyString(map['tenant_id']);
    final String? role = _nonEmptyString(map['role']);
    final String? authProvider = _nonEmptyString(map['auth_provider']);
    if (userId == null ||
        tenantId == null ||
        role == null ||
        authProvider == null) {
      return null;
    }

    final Object? rawIsAdmin = map['is_admin'];
    final bool isAdmin = rawIsAdmin is bool ? rawIsAdmin : false;
    final String? email = _nonEmptyString(map['email']);
    final String? displayName = _nonEmptyString(map['display_name']);
    final String? expiresAt =
        _nonEmptyString(map['expires_at']) ?? _nonEmptyString(fallbackExpiresAt);

    // Google sessions must include a verified email; apple and review_password allow email == null.
    if (authProvider == 'google' && email == null) {
      return null;
    }

    return AuthSession(
      userId: userId,
      tenantId: tenantId,
      role: role,
      isAdmin: isAdmin,
      authProvider: authProvider,
      displayName: displayName,
      email: email,
      accessToken: accessToken,
      expiresAt: expiresAt,
    );
  }

  AuthResult _mapErrorStatus(int statusCode) {
    if (statusCode == 401) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.invalidOrRevoked,
        message: 'Sign-in wasn\u2019t recognized. Check your details and try again.',
      );
    }
    if (statusCode == 403) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.forbidden,
        message:
            'This account isn\u2019t on the invite-only beta list yet. Switch to an invited Google account or contact your beta administrator.',
      );
    }
    if (statusCode == 429) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.rateLimited,
        message: 'Too many sign-in attempts. Please wait a moment and try again.',
      );
    }
    if (statusCode >= 500) {
      return const AuthResult.failed(
        isBackendConfigured: true,
        failureKind: AuthFailureKind.transientNetwork,
        message:
            'Cloud sign-in is temporarily unavailable. Please try again shortly.',
      );
    }
    return const AuthResult.failed(
      isBackendConfigured: true,
      failureKind: AuthFailureKind.unexpectedResponse,
      message:
          'Cloud sign-in is temporarily unavailable. Please try again shortly.',
    );
  }

  static String? _nonEmptyString(Object? raw) {
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
