import 'package:flutter/material.dart';

import '../services/legal_links.dart';
import '../theme/peel_theme.dart';

/// Opens the live Privacy Policy (`/privacy`) or Terms of Service (`/terms`)
/// page externally. If the origin is unavailable or launching fails, presents
/// an accessible fallback dialog (with a readable URL fallback when resolved).
Future<bool> openLegalDocument(
  BuildContext context,
  LegalDocument document, {
  LegalUrlLauncher? launcher,
  String? betaAuthBaseUrlOverride,
  bool? isWebOverride,
  Uri? webBaseUriOverride,
}) async {
  final LegalLinkLaunchResult result = await LegalLinks.launchDocument(
    document,
    launcher: launcher,
    betaAuthBaseUrlOverride: betaAuthBaseUrlOverride,
    isWebOverride: isWebOverride,
    webBaseUriOverride: webBaseUriOverride,
  );

  if (result.launched) {
    return true;
  }

  if (context.mounted) {
    await showLegalLinkFallbackDialog(
      context,
      document: document,
      fallbackUri: result.uri,
    );
  }
  return false;
}

/// Accessible fallback dialog shown when a legal document URL cannot be opened
/// externally or when no trusted origin is configured.
Future<void> showLegalLinkFallbackDialog(
  BuildContext context, {
  required LegalDocument document,
  Uri? fallbackUri,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext dialogContext) {
      final PeelPalette p = dialogContext.peel;
      return AlertDialog(
        key: const Key('legal-fallback-dialog'),
        backgroundColor: p.studioSurface,
        title: Text(
          document.title,
          style: TextStyle(
            fontSize: 18,
            fontWeight: FontWeight.w700,
            color: p.primaryInk,
          ),
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                fallbackUri != null
                    ? 'We couldn\u2019t open your browser automatically. You can view the ${document.title} at:'
                    : 'The ${document.title} page isn\u2019t available right now. Please try again later.',
                style: TextStyle(
                  fontSize: 14,
                  height: 1.5,
                  color: p.secondaryInk,
                ),
              ),
              if (fallbackUri != null) ...<Widget>[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: p.studioElevated,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: p.border),
                  ),
                  child: SelectableText(
                    fallbackUri.toString(),
                    key: const Key('legal-fallback-url'),
                    style: TextStyle(
                      fontSize: 13,
                      height: 1.4,
                      fontWeight: FontWeight.w600,
                      color: p.primaryInk,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: <Widget>[
          FilledButton(
            key: const Key('legal-fallback-close-button'),
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Close'),
          ),
        ],
      );
    },
  );
}

/// Accessible row of "Privacy Policy" and "Terms of Service" links with
/// >= 48x48 logical px touch targets and explicit link semantics.
class LegalLinksRow extends StatelessWidget {
  const LegalLinksRow({
    super.key,
    this.privacyKey,
    this.termsKey,
    this.onOpenPrivacyPolicy,
    this.onOpenTermsOfService,
  });

  final Key? privacyKey;
  final Key? termsKey;
  final VoidCallback? onOpenPrivacyPolicy;
  final VoidCallback? onOpenTermsOfService;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 12,
      runSpacing: 4,
      children: <Widget>[
        Semantics(
          link: true,
          child: TextButton(
            key: privacyKey,
            onPressed: onOpenPrivacyPolicy ??
                () => openLegalDocument(
                      context,
                      LegalDocument.privacyPolicy,
                    ),
            child: const Text('Privacy Policy'),
          ),
        ),
        Semantics(
          link: true,
          child: TextButton(
            key: termsKey,
            onPressed: onOpenTermsOfService ??
                () => openLegalDocument(
                      context,
                      LegalDocument.termsOfService,
                    ),
            child: const Text('Terms of Service'),
          ),
        ),
      ],
    );
  }
}
