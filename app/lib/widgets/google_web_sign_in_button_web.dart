import 'package:flutter/widgets.dart';
import 'package:google_sign_in_web/web_only.dart' as web;

/// Web-only Google Identity Services sign-in button using `google_sign_in_web`.
///
/// On Web, `GoogleSignIn.signIn()` does not return an OIDC `idToken`;
/// `renderButton(...)` triggers GIS and delivers a real `idToken` via
/// `GoogleSignIn.onCurrentUserChanged`.
Widget buildGoogleWebSignInButton({double? minimumWidth}) {
  return web.renderButton(
    configuration: web.GSIButtonConfiguration(
      type: web.GSIButtonType.standard,
      theme: web.GSIButtonTheme.outline,
      size: web.GSIButtonSize.large,
      text: web.GSIButtonText.continueWith,
      shape: web.GSIButtonShape.rectangular,
      minimumWidth: minimumWidth,
    ),
  );
}
