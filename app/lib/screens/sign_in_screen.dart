import 'dart:async';

import 'package:flutter/material.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart';

import '../services/apple_auth_adapter.dart';
import '../services/auth_service.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';
import '../widgets/google_web_sign_in_button.dart';
import '../widgets/legal_dialogs.dart';
import '../widgets/peel_logo_mark.dart';

/// Screen 1 — Username-First Sign-In & Invite-Only Beta Gate.
///
/// Security invariants:
/// 1. Single username input field + primary Continue button.
/// 2. ONLY when `username.trim() == 'peel-review'` (exact match), reveal the
///    secure password field and route Continue to `POST /api/v1/auth/review-login`.
/// 3. All other nonempty usernames keep the password field hidden and route
///    Continue to real Google Sign-In (`POST /api/v1/auth/google`), failing closed
///    when backend/OAuth config is absent (never faking auth, never treating the
///    typed username as proof of identity, never enumerating allowlist emails).
/// 4. Leaving `peel-review` or switching identity clears the password immediately.
/// 5. Zero hardcoded passwords, zero auth bypasses, zero credential logging.
class SignInScreen extends StatefulWidget {
  const SignInScreen({
    super.key,
    required this.controller,
    required this.authService,
    required this.onEnterStudio,
    this.betaAuthService,
    this.appleSignInAdapter,
    this.showAppleSignIn = false,
    this.googleIdTokenProvider,
    this.isWebGoogleFlow = false,
    this.isWebGoogleConfigured = false,
    this.onActivateWebGoogleSignIn,
    this.webGoogleIdTokenStream,
    this.webGoogleButtonBuilder,
    this.initialStatusMessage,
    this.onOpenSettings,
  });

  final StudioController controller;
  final AuthService authService;
  final VoidCallback onEnterStudio;

  /// Standalone beta auth service for Sign in with Apple and review login.
  final AuthService? betaAuthService;

  /// Native Sign in with Apple credential adapter.
  final AppleSignInAdapter? appleSignInAdapter;

  /// Whether to show the prominent native Sign in with Apple button (iOS).
  final bool showAppleSignIn;

  /// Native iOS / non-Web Google OAuth ID token provider. When null, Google Sign-In
  /// fails closed cleanly instead of faking authentication.
  final Future<String?> Function()? googleIdTokenProvider;

  /// True on Flutter Web where GIS `renderButton` + `onCurrentUserChanged` provides
  /// the OIDC `idToken` (since `GoogleSignIn.signIn()` returns no `idToken` on Web).
  final bool isWebGoogleFlow;
  final bool isWebGoogleConfigured;
  final VoidCallback? onActivateWebGoogleSignIn;
  final Stream<String?>? webGoogleIdTokenStream;
  final Widget Function()? webGoogleButtonBuilder;

  /// Optional non-secret status message shown when redirected from session
  /// restoration or background session revocation.
  final String? initialStatusMessage;

  /// Optional callback to open global Studio Settings (e.g. Appearance).
  final VoidCallback? onOpenSettings;

  @override
  State<SignInScreen> createState() => _SignInScreenState();
}

class _SignInScreenState extends State<SignInScreen> {
  final TextEditingController _usernameController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();

  bool _showPasswordField = false;
  bool _showWebGoogleButton = false;
  bool _obscurePassword = true;
  bool _isSubmitting = false;
  bool _isAppleSubmitting = false;
  String? _statusMessage;
  bool _statusIsError = false;
  StreamSubscription<String?>? _webIdTokenSub;

  @override
  void initState() {
    super.initState();
    _webIdTokenSub =
        widget.webGoogleIdTokenStream?.listen(_handleWebGoogleIdToken);
  }

  @override
  void didUpdateWidget(covariant SignInScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.webGoogleIdTokenStream != oldWidget.webGoogleIdTokenStream) {
      _webIdTokenSub?.cancel();
      _webIdTokenSub =
          widget.webGoogleIdTokenStream?.listen(_handleWebGoogleIdToken);
    }
  }

  @override
  void dispose() {
    _webIdTokenSub?.cancel();
    _passwordController.clear();
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _handleUsernameChanged(String rawValue) {
    final bool isReviewAccount = AuthService.isReservedReviewUsername(rawValue);
    if (!isReviewAccount &&
        (_showPasswordField || _passwordController.text.isNotEmpty)) {
      _passwordController.clear();
      _obscurePassword = true;
    }
    setState(() {
      _showPasswordField = isReviewAccount;
      if (isReviewAccount || rawValue.trim().isEmpty) {
        _showWebGoogleButton = false;
      }
      _statusMessage = null;
      _statusIsError = false;
    });
  }

  Future<void> _handleWebGoogleIdToken(String? idToken) async {
    if (!mounted || !_showWebGoogleButton || _showPasswordField || _isSubmitting) {
      return;
    }

    setState(() {
      _isSubmitting = true;
      _statusMessage = null;
      _statusIsError = false;
    });

    final AuthResult result =
        await widget.authService.googleSignIn(idToken: idToken);

    if (!mounted) return;

    if (result.isAuthenticated && result.session != null) {
      _passwordController.clear();
      widget.controller.setAuthenticatedSession(result.session!);
      widget.onEnterStudio();
      return;
    }

    setState(() {
      _isSubmitting = false;
      _statusMessage = result.message;
      _statusIsError = true;
    });
  }

  Future<void> _handleAppleSignIn() async {
    if (_isSubmitting) return;

    final AuthService? betaService = widget.betaAuthService;
    if (betaService == null || !betaService.isConfigured) {
      setState(() {
        _statusMessage =
            'Sign in with Apple is not connected in this build. Please try again later or contact your beta administrator.';
        _statusIsError = true;
      });
      return;
    }

    setState(() {
      _isSubmitting = true;
      _isAppleSubmitting = true;
      _statusMessage = null;
      _statusIsError = false;
    });

    final AppleChallengeResult challengeResult =
        await betaService.requestAppleChallenge();
    if (!mounted) return;

    final AppleChallenge? challenge = challengeResult.challenge;
    if (!challengeResult.isReady || challenge == null) {
      setState(() {
        _isSubmitting = false;
        _isAppleSubmitting = false;
        _statusMessage = challengeResult.message.trim().isNotEmpty
            ? challengeResult.message
            : 'We couldn\u2019t start Sign in with Apple right now. Please try again.';
        _statusIsError = true;
      });
      return;
    }

    final AppleSignInAdapter adapter =
        widget.appleSignInAdapter ?? const DefaultAppleSignInAdapter();
    AppleSignInCredentialResult cred;
    try {
      cred = await adapter.requestCredential(
        nonceSha256: challenge.nonceSha256,
      );
    } catch (_) {
      cred = const AppleSignInCredentialResult.failed(
        'Sign in with Apple could not be completed on this device. Please try again.',
      );
    }
    if (!mounted) return;

    if (cred.isCanceled) {
      setState(() {
        _isSubmitting = false;
        _isAppleSubmitting = false;
        _statusMessage = null;
        _statusIsError = false;
      });
      return;
    }

    final String? identityToken = cred.identityToken?.trim();
    if (!cred.isSuccess || identityToken == null || identityToken.isEmpty) {
      final String errorText = (cred.errorMessage ?? '').trim();
      setState(() {
        _isSubmitting = false;
        _isAppleSubmitting = false;
        _statusMessage = errorText.isNotEmpty
            ? errorText
            : 'Sign in with Apple could not be completed on this device. Please try again.';
        _statusIsError = true;
      });
      return;
    }

    final AuthResult result = await betaService.appleSignIn(
      challengeId: challenge.challengeId,
      identityToken: identityToken,
      nonce: challenge.nonce,
      displayName: cred.displayName,
    );
    if (!mounted) return;

    if (result.isAuthenticated && result.session != null) {
      _passwordController.clear();
      final String? rawUserId = cred.userIdentifier?.trim();
      final AuthSession session = (rawUserId != null && rawUserId.isNotEmpty)
          ? result.session!.copyWith(appleUserIdentifier: rawUserId)
          : result.session!;
      widget.controller.setAuthenticatedSession(session);
      widget.onEnterStudio();
      return;
    }

    setState(() {
      _isSubmitting = false;
      _isAppleSubmitting = false;
      _statusMessage = result.message.trim().isNotEmpty
          ? result.message
          : 'We couldn\u2019t complete Sign in with Apple. Please try again.';
      _statusIsError = true;
    });
  }

  Future<void> _handleContinue() async {
    final String trimmedUsername = _usernameController.text.trim();
    if (trimmedUsername.isEmpty) {
      setState(() {
        _statusMessage = 'Enter your email or username to continue.';
        _statusIsError = true;
      });
      return;
    }

    if (!AuthService.isReservedReviewUsername(trimmedUsername) &&
        widget.isWebGoogleFlow) {
      if (widget.isWebGoogleConfigured) {
        widget.onActivateWebGoogleSignIn?.call();
        setState(() {
          _showWebGoogleButton = true;
          _isSubmitting = false;
          _statusMessage = null;
          _statusIsError = false;
        });
        return;
      }
      // Fail closed cleanly when Web Google OAuth or API URL is unconfigured.
      final AuthResult unconfigured =
          await widget.authService.googleSignIn(idToken: null);
      if (!mounted) return;
      setState(() {
        _showWebGoogleButton = false;
        _isSubmitting = false;
        _statusMessage = unconfigured.message;
        _statusIsError = true;
      });
      return;
    }

    setState(() {
      _isSubmitting = true;
      _statusMessage = null;
      _statusIsError = false;
    });

    final AuthResult result;
    if (AuthService.isReservedReviewUsername(trimmedUsername)) {
      final AuthService reviewService = (widget.betaAuthService != null &&
              widget.betaAuthService!.isConfigured)
          ? widget.betaAuthService!
          : widget.authService;
      result = await reviewService.reviewLogin(
        username: trimmedUsername,
        password: _passwordController.text,
      );
    } else {
      // Native iOS / non-Web flow: never treat typed username as proof of identity.
      String? idToken;
      if (widget.authService.isConfigured &&
          widget.googleIdTokenProvider != null) {
        try {
          idToken = await widget.googleIdTokenProvider!();
        } catch (_) {
          idToken = null;
        }
      }
      result = await widget.authService.googleSignIn(idToken: idToken);
    }

    if (!mounted) return;

    if (result.isAuthenticated && result.session != null) {
      _passwordController.clear();
      widget.controller.setAuthenticatedSession(result.session!);
      widget.onEnterStudio();
      return;
    }

    setState(() {
      _isSubmitting = false;
      _statusMessage = result.message;
      _statusIsError = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    final bool isNarrow = MediaQuery.sizeOf(context).width < 400;
    final bool isReviewMode = _showPasswordField;
    return Scaffold(
      backgroundColor: p.studioBackdrop,
      body: SafeArea(
        child: Stack(
          children: <Widget>[
            Center(
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                  isNarrow ? 12 : 20,
                  widget.onOpenSettings != null ? 56 : 24,
                  isNarrow ? 12 : 20,
                  24,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 440),
                  child: Card(
                    child: Padding(
                      padding: EdgeInsets.all(isNarrow ? 20 : 28),
                      child: AutofillGroup(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            const Center(child: PeelLogoMark(size: 64)),
                            const SizedBox(height: 16),
                            Text(
                              'Peel Studio',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: p.primaryInk,
                                fontSize: 28,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.6,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Peel any idea or image into editable layers.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: p.secondaryInk,
                                fontSize: 15,
                                height: 1.4,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: p.studioBackdrop,
                                borderRadius: BorderRadius.circular(10),
                                border: Border.all(color: p.border),
                              ),
                              child: Row(
                                children: <Widget>[
                                  Icon(
                                    Icons.lock_outline,
                                    size: 16,
                                    color: p.secondaryInk,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'Invite-only V1 Beta • Private per-user workspace',
                                      style: TextStyle(
                                        color: p.secondaryInk,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(height: 24),
                            if (widget.showAppleSignIn) ...<Widget>[
                              Semantics(
                                container: true,
                                button: true,
                                enabled: !_isSubmitting,
                                excludeSemantics: true,
                                label: _isSubmitting
                                    ? 'Signing in with Apple'
                                    : 'Sign in with Apple',
                                onTap: _isSubmitting ? null : _handleAppleSignIn,
                                child: AbsorbPointer(
                                  absorbing: _isSubmitting,
                                  child: Opacity(
                                    opacity: _isSubmitting ? 0.6 : 1.0,
                                    child: SignInWithAppleButton(
                                      key: const Key('signin-apple-button'),
                                      text: _isSubmitting
                                          ? 'Signing in…'
                                          : 'Sign in with Apple',
                                      height: 48,
                                      style: Theme.of(context).brightness ==
                                              Brightness.dark
                                          ? SignInWithAppleButtonStyle.white
                                          : SignInWithAppleButtonStyle.black,
                                      borderRadius: const BorderRadius.all(
                                        Radius.circular(12),
                                      ),
                                      onPressed: _isSubmitting
                                          ? () {}
                                          : _handleAppleSignIn,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 18),
                              LayoutBuilder(
                                builder: (
                                  BuildContext context,
                                  BoxConstraints constraints,
                                ) {
                                  return Row(
                                    children: <Widget>[
                                      Expanded(
                                        child: Divider(
                                          color: p.border,
                                          height: 1,
                                        ),
                                      ),
                                      ConstrainedBox(
                                        constraints: BoxConstraints(
                                          maxWidth: constraints.maxWidth * 0.78,
                                        ),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                          ),
                                          child: Text(
                                            'or sign in with invited account',
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              color: p.mutedSlate,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w500,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Expanded(
                                        child: Divider(
                                          color: p.border,
                                          height: 1,
                                        ),
                                      ),
                                    ],
                                  );
                                },
                              ),
                              const SizedBox(height: 18),
                            ],
                            TextField(
                              key: const Key('signin-username-field'),
                              controller: _usernameController,
                              enabled: !_isSubmitting,
                              keyboardType: TextInputType.emailAddress,
                              textInputAction: isReviewMode
                                  ? TextInputAction.next
                                  : TextInputAction.done,
                              autocorrect: false,
                              enableSuggestions: false,
                              autofillHints: const <String>[
                                AutofillHints.username,
                              ],
                              onChanged: _handleUsernameChanged,
                              onSubmitted: (_) {
                                if (!isReviewMode) {
                                  _handleContinue();
                                }
                              },
                              decoration: InputDecoration(
                                labelText: 'Email or username',
                                hintText: 'creator@example.com',
                                suffixIcon: _usernameController.text.isNotEmpty
                                    ? IconButton(
                                        tooltip: 'Clear username',
                                        icon: const Icon(Icons.close, size: 18),
                                        onPressed: _isSubmitting
                                            ? null
                                            : () {
                                                _usernameController.clear();
                                                _handleUsernameChanged('');
                                              },
                                      )
                                    : null,
                              ),
                            ),
                            if (isReviewMode) ...<Widget>[
                              const SizedBox(height: 14),
                              TextField(
                                key: const Key('signin-password-field'),
                                controller: _passwordController,
                                enabled: !_isSubmitting,
                                obscureText: _obscurePassword,
                                autocorrect: false,
                                enableSuggestions: false,
                                textInputAction: TextInputAction.done,
                                autofillHints: const <String>[
                                  AutofillHints.password,
                                ],
                                onSubmitted: (_) => _handleContinue(),
                                decoration: InputDecoration(
                                  labelText: 'Password',
                                  hintText: 'Enter review account password',
                                  suffixIcon: Semantics(
                                    button: true,
                                    label: _obscurePassword
                                        ? 'Show password'
                                        : 'Hide password',
                                    child: IconButton(
                                      key: const Key('signin-password-toggle'),
                                      tooltip: _obscurePassword
                                          ? 'Show password'
                                          : 'Hide password',
                                      onPressed: () {
                                        setState(() {
                                          _obscurePassword = !_obscurePassword;
                                        });
                                      },
                                      icon: Icon(
                                        _obscurePassword
                                            ? Icons.visibility_outlined
                                            : Icons.visibility_off_outlined,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: 16),
                            FilledButton(
                              key: const Key('signin-continue-button'),
                              onPressed: _isSubmitting ? null : _handleContinue,
                              child: (_isSubmitting && !_isAppleSubmitting)
                                  ? SizedBox(
                                      width: 20,
                                      height: 20,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2.2,
                                        color: p.onPeelGold,
                                      ),
                                    )
                                  : const Text('Continue'),
                            ),
                            const SizedBox(height: 8),
                            Text(
                              isReviewMode
                                  ? 'Enter your App Review password to sign in to the demo studio.'
                                  : 'Private invited Google beta accounts continue securely with Google Sign-In.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: p.mutedSlate,
                                fontSize: 12,
                              ),
                            ),
                            if (widget.isWebGoogleFlow &&
                                _showWebGoogleButton &&
                                !isReviewMode) ...<Widget>[
                              const SizedBox(height: 16),
                              Container(
                                key: const Key(
                                  'signin-web-google-button-container',
                                ),
                                padding: const EdgeInsets.all(14),
                                decoration: BoxDecoration(
                                  color: p.studioBackdrop,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: p.border),
                                ),
                                child: Column(
                                  children: <Widget>[
                                    Text(
                                      'Complete sign-in with your invited Google account:',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        color: p.primaryInk,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 12),
                                    Center(
                                      child:
                                          widget.webGoogleButtonBuilder != null
                                              ? widget.webGoogleButtonBuilder!()
                                              : buildGoogleWebSignInButton(
                                                  minimumWidth: 280,
                                                ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            if (_statusMessage == null &&
                                widget.initialStatusMessage != null &&
                                widget.initialStatusMessage!
                                    .trim()
                                    .isNotEmpty) ...<Widget>[
                              const SizedBox(height: 14),
                              Semantics(
                                liveRegion: true,
                                child: Container(
                                  key: const Key('session-status-banner'),
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: p.goldSoft,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: p.peelGold,
                                    ),
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Icon(
                                        Icons.info_outline,
                                        size: 18,
                                        color: p.primaryInk,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          widget.initialStatusMessage!.trim(),
                                          style: TextStyle(
                                            color: p.primaryInk,
                                            fontSize: 13,
                                            height: 1.35,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                            if (_statusMessage != null) ...<Widget>[
                              const SizedBox(height: 14),
                              Semantics(
                                liveRegion: true,
                                child: Container(
                                  key: const Key('signin-status-banner'),
                                  padding: const EdgeInsets.all(12),
                                  decoration: BoxDecoration(
                                    color: _statusIsError
                                        ? p.destructiveSoft
                                        : p.goldSoft,
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: _statusIsError
                                          ? p.destructiveAccent
                                          : p.peelGold,
                                    ),
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: <Widget>[
                                      Icon(
                                        _statusIsError
                                            ? Icons.info_outline
                                            : Icons.check_circle_outline,
                                        size: 18,
                                        color: _statusIsError
                                            ? p.destructive
                                            : p.primaryInk,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          _statusMessage!,
                                          style: TextStyle(
                                            color: _statusIsError
                                                ? p.destructive
                                                : p.primaryInk,
                                            fontSize: 13,
                                            height: 1.35,
                                            fontWeight: FontWeight.w500,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                            const SizedBox(height: 20),
                            const LegalLinksRow(
                              privacyKey: Key('signin-privacy-link'),
                              termsKey: Key('signin-terms-link'),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (widget.onOpenSettings != null)
              Positioned(
                top: 8,
                right: 12,
                child: IconButton(
                  key: const Key('signin-settings-button'),
                  tooltip: 'Settings',
                  onPressed: widget.onOpenSettings,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(
                      PeelTheme.minTouchTarget,
                      PeelTheme.minTouchTarget,
                    ),
                    backgroundColor: p.studioSurface,
                    foregroundColor: p.primaryInk,
                    side: BorderSide(color: p.border),
                  ),
                  icon: const Icon(Icons.settings_outlined),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
