import 'package:flutter/services.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

/// Outcome of an interactive native Sign in with Apple credential request.
class AppleSignInCredentialResult {
  const AppleSignInCredentialResult.success({
    required String this.identityToken,
    required String this.userIdentifier,
    this.displayName,
  })  : isSuccess = true,
        isCanceled = false,
        errorMessage = null;

  const AppleSignInCredentialResult.canceled()
      : isSuccess = false,
        isCanceled = true,
        identityToken = null,
        userIdentifier = null,
        displayName = null,
        errorMessage = null;

  const AppleSignInCredentialResult.failed(String message)
      : isSuccess = false,
        isCanceled = false,
        identityToken = null,
        userIdentifier = null,
        displayName = null,
        errorMessage = message;

  final bool isSuccess;
  final bool isCanceled;
  final String? identityToken;
  final String? userIdentifier;
  final String? displayName;
  final String? errorMessage;
}

/// Native Apple ID credential authorization state for a previously signed-in user.
enum AppleCredentialStatus {
  authorized,
  revoked,
  notFound,
  unavailable,
}

/// Platform adapter for native Sign in with Apple credential requests and
/// cold-start credential state checks.
abstract class AppleSignInAdapter {
  Future<AppleSignInCredentialResult> requestCredential({
    required String nonceSha256,
  });

  Future<AppleCredentialStatus> getCredentialState(String userIdentifier);
}

/// Production [AppleSignInAdapter] backed by `package:sign_in_with_apple`.
class DefaultAppleSignInAdapter implements AppleSignInAdapter {
  const DefaultAppleSignInAdapter();

  @override
  Future<AppleSignInCredentialResult> requestCredential({
    required String nonceSha256,
  }) async {
    final String trimmedNonce = nonceSha256.trim();
    if (trimmedNonce.isEmpty) {
      return const AppleSignInCredentialResult.failed(
        'Sign in with Apple could not be initialized. Please try again.',
      );
    }

    try {
      final AuthorizationCredentialAppleID credential =
          await SignInWithApple.getAppleIDCredential(
        scopes: const <AppleIDAuthorizationScopes>[
          AppleIDAuthorizationScopes.fullName,
        ],
        nonce: trimmedNonce,
      );

      final String? identityToken = credential.identityToken?.trim();
      final String? userIdentifier = credential.userIdentifier?.trim();
      if (identityToken == null ||
          identityToken.isEmpty ||
          userIdentifier == null ||
          userIdentifier.isEmpty) {
        return const AppleSignInCredentialResult.failed(
          'Apple did not return a valid identity token. Please try again.',
        );
      }

      final String? displayName = _formatDisplayName(
        givenName: credential.givenName,
        familyName: credential.familyName,
      );

      return AppleSignInCredentialResult.success(
        identityToken: identityToken,
        userIdentifier: userIdentifier,
        displayName: displayName,
      );
    } on SignInWithAppleAuthorizationException catch (error) {
      if (error.code == AuthorizationErrorCode.canceled) {
        return const AppleSignInCredentialResult.canceled();
      }
      return const AppleSignInCredentialResult.failed(
        'Sign in with Apple could not be completed. Please try again.',
      );
    } on MissingPluginException {
      return const AppleSignInCredentialResult.failed(
        'Sign in with Apple is not available on this device.',
      );
    } on PlatformException {
      return const AppleSignInCredentialResult.failed(
        'Sign in with Apple could not be completed on this device.',
      );
    } catch (_) {
      return const AppleSignInCredentialResult.failed(
        'Sign in with Apple could not be completed. Please try again.',
      );
    }
  }

  @override
  Future<AppleCredentialStatus> getCredentialState(
    String userIdentifier,
  ) async {
    final String trimmedId = userIdentifier.trim();
    if (trimmedId.isEmpty) {
      return AppleCredentialStatus.unavailable;
    }
    try {
      final CredentialState state =
          await SignInWithApple.getCredentialState(trimmedId);
      switch (state) {
        case CredentialState.authorized:
          return AppleCredentialStatus.authorized;
        case CredentialState.revoked:
          return AppleCredentialStatus.revoked;
        case CredentialState.notFound:
          return AppleCredentialStatus.notFound;
      }
    } on MissingPluginException {
      return AppleCredentialStatus.unavailable;
    } on PlatformException {
      return AppleCredentialStatus.unavailable;
    } catch (_) {
      return AppleCredentialStatus.unavailable;
    }
  }

  static String? _formatDisplayName({
    String? givenName,
    String? familyName,
  }) {
    final List<String> parts = <String>[];
    final String? given = givenName?.trim();
    final String? family = familyName?.trim();
    if (given != null && given.isNotEmpty) {
      parts.add(given);
    }
    if (family != null && family.isNotEmpty) {
      parts.add(family);
    }
    if (parts.isEmpty) return null;
    return parts.join(' ');
  }
}
