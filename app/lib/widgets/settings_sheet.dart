import 'dart:async';

import 'package:flutter/material.dart';

import '../services/legal_links.dart';
import '../state/theme_controller.dart';
import '../theme/peel_theme.dart';
import 'legal_dialogs.dart';

/// Presents the global Peel Studio settings sheet with live Appearance controls.
Future<void> showStudioSettingsSheet({
  required BuildContext context,
  required ThemeController themeController,
  String? accountLabel,
  String? accountSubtitle,
  VoidCallback? onOpenPrivacyPolicy,
  VoidCallback? onOpenTermsOfService,
  FutureOr<void> Function()? onSignOut,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (BuildContext sheetContext) {
      return StudioSettingsSheet(
        themeController: themeController,
        accountLabel: accountLabel,
        accountSubtitle: accountSubtitle,
        onOpenPrivacyPolicy: onOpenPrivacyPolicy,
        onOpenTermsOfService: onOpenTermsOfService,
        onSignOut: onSignOut,
      );
    },
  );
}

class StudioSettingsSheet extends StatelessWidget {
  const StudioSettingsSheet({
    super.key,
    required this.themeController,
    this.accountLabel,
    this.accountSubtitle,
    this.onOpenPrivacyPolicy,
    this.onOpenTermsOfService,
    this.onSignOut,
  });

  final ThemeController themeController;
  final String? accountLabel;
  final String? accountSubtitle;
  final VoidCallback? onOpenPrivacyPolicy;
  final VoidCallback? onOpenTermsOfService;
  final FutureOr<void> Function()? onSignOut;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: themeController,
      builder: (BuildContext context, Widget? child) {
        final PeelPalette peel = context.peel;
        final AppThemePreference activePreference = themeController.preference;
        final double maxHeight = MediaQuery.sizeOf(context).height * 0.9;

        return SafeArea(
          top: false,
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 520,
                maxHeight: maxHeight,
              ),
              child: Material(
                key: const Key('studio-settings-sheet'),
                color: peel.studioSurface,
                shape: RoundedRectangleBorder(
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(20),
                  ),
                  side: BorderSide(color: peel.border),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    const SizedBox(height: 10),
                    Center(
                      child: Container(
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(
                          color: peel.borderStrong,
                          borderRadius: BorderRadius.circular(999),
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 12, 12, 12),
                      child: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              'Settings',
                              style: TextStyle(
                                color: peel.primaryInk,
                                fontSize: 19,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.3,
                              ),
                            ),
                          ),
                          IconButton(
                            key: const Key('settings-close-button'),
                            tooltip: 'Close settings',
                            onPressed: () => Navigator.of(context).maybePop(),
                            icon: Icon(
                              Icons.close,
                              color: peel.secondaryInk,
                            ),
                            constraints: const BoxConstraints(
                              minWidth: PeelTheme.minTouchTarget,
                              minHeight: PeelTheme.minTouchTarget,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Divider(height: 1, color: peel.border),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: <Widget>[
                            Text(
                              'Appearance',
                              style: TextStyle(
                                color: peel.primaryInk,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Artwork and exports keep their original colors.',
                              style: TextStyle(
                                color: peel.secondaryInk,
                                fontSize: 13,
                                height: 1.4,
                              ),
                            ),
                            const SizedBox(height: 14),
                            _ThemeOptionCard(
                              optionKey:
                                  const Key('settings-theme-option-system'),
                              label: 'System',
                              subtitle: 'Follow this device\u2019s appearance.',
                              icon: Icons.brightness_auto_outlined,
                              isSelected: activePreference ==
                                  AppThemePreference.system,
                              onTap: () => unawaited(
                                themeController
                                    .setPreference(AppThemePreference.system),
                              ),
                            ),
                            const SizedBox(height: 10),
                            _ThemeOptionCard(
                              optionKey:
                                  const Key('settings-theme-option-light'),
                              label: 'Light',
                              subtitle: 'Always use light mode.',
                              icon: Icons.light_mode_outlined,
                              isSelected:
                                  activePreference == AppThemePreference.light,
                              onTap: () => unawaited(
                                themeController
                                    .setPreference(AppThemePreference.light),
                              ),
                            ),
                            const SizedBox(height: 10),
                            _ThemeOptionCard(
                              optionKey:
                                  const Key('settings-theme-option-dark'),
                              label: 'Dark',
                              subtitle: 'Always use dark mode.',
                              icon: Icons.dark_mode_outlined,
                              isSelected:
                                  activePreference == AppThemePreference.dark,
                              onTap: () => unawaited(
                                themeController
                                    .setPreference(AppThemePreference.dark),
                              ),
                            ),
                            if (accountLabel != null ||
                                onSignOut != null) ...<Widget>[
                              const SizedBox(height: 20),
                              Divider(height: 1, color: peel.border),
                              const SizedBox(height: 16),
                              Text(
                                'Account',
                                style: TextStyle(
                                  color: peel.primaryInk,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              if (accountLabel != null) ...<Widget>[
                                const SizedBox(height: 4),
                                Text(
                                  accountLabel!,
                                  style: TextStyle(
                                    color: peel.primaryInk,
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                              if (accountSubtitle != null) ...<Widget>[
                                const SizedBox(height: 2),
                                Text(
                                  accountSubtitle!,
                                  style: TextStyle(
                                    color: peel.secondaryInk,
                                    fontSize: 13,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                              if (onSignOut != null) ...<Widget>[
                                const SizedBox(height: 12),
                                OutlinedButton.icon(
                                  key: const Key('settings-sign-out-button'),
                                  style: OutlinedButton.styleFrom(
                                    minimumSize: const Size(
                                      PeelTheme.minTouchTarget,
                                      46,
                                    ),
                                  ),
                                  onPressed: () {
                                    Navigator.of(context).pop();
                                    onSignOut!();
                                  },
                                  icon: const Icon(
                                    Icons.logout_outlined,
                                    size: 18,
                                  ),
                                  label: const Text('Sign Out'),
                                ),
                              ],
                            ],
                            const SizedBox(height: 20),
                            Divider(height: 1, color: peel.border),
                            const SizedBox(height: 16),
                            Text(
                              'Legal',
                              style: TextStyle(
                                color: peel.primaryInk,
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                            const SizedBox(height: 10),
                            _LegalLinkCard(
                              linkKey: const Key('settings-privacy-link'),
                              label: 'Privacy Policy',
                              icon: Icons.privacy_tip_outlined,
                              onTap: onOpenPrivacyPolicy ??
                                  () => unawaited(
                                        openLegalDocument(
                                          context,
                                          LegalDocument.privacyPolicy,
                                        ),
                                      ),
                            ),
                            const SizedBox(height: 10),
                            _LegalLinkCard(
                              linkKey: const Key('settings-terms-link'),
                              label: 'Terms of Service',
                              icon: Icons.description_outlined,
                              onTap: onOpenTermsOfService ??
                                  () => unawaited(
                                        openLegalDocument(
                                          context,
                                          LegalDocument.termsOfService,
                                        ),
                                      ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ThemeOptionCard extends StatelessWidget {
  const _ThemeOptionCard({
    required this.optionKey,
    required this.label,
    required this.subtitle,
    required this.icon,
    required this.isSelected,
    required this.onTap,
  });

  final Key optionKey;
  final String label;
  final String subtitle;
  final IconData icon;
  final bool isSelected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PeelPalette peel = context.peel;

    return Semantics(
      inMutuallyExclusiveGroup: true,
      selected: isSelected,
      button: true,
      label: '$label appearance. $subtitle',
      child: Material(
        color: isSelected ? peel.studioIndigoSoft : peel.studioElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: isSelected ? peel.studioIndigo : peel.border,
            width: isSelected ? 2 : 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: optionKey,
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PeelTheme.minTouchTarget,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: isSelected
                          ? peel.studioIndigo
                          : peel.studioSurface,
                      borderRadius: BorderRadius.circular(10),
                      border: isSelected
                          ? null
                          : Border.all(color: peel.border),
                    ),
                    child: Icon(
                      icon,
                      size: 20,
                      color: isSelected
                          ? peel.onStudioIndigo
                          : peel.primaryInk,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          label,
                          style: TextStyle(
                            color: peel.primaryInk,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: TextStyle(
                            color: peel.secondaryInk,
                            fontSize: 12.5,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  if (isSelected)
                    Icon(
                      Icons.check_circle,
                      size: 22,
                      color: peel.studioIndigo,
                    )
                  else
                    Container(
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: peel.borderStrong,
                          width: 1.8,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _LegalLinkCard extends StatelessWidget {
  const _LegalLinkCard({
    required this.linkKey,
    required this.label,
    required this.icon,
    required this.onTap,
  });

  final Key linkKey;
  final String label;
  final IconData icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final PeelPalette peel = context.peel;

    return Semantics(
      link: true,
      button: true,
      label: label,
      child: Material(
        color: peel.studioElevated,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: peel.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: linkKey,
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PeelTheme.minTouchTarget,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: <Widget>[
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: peel.studioSurface,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: peel.border),
                    ),
                    child: Icon(
                      icon,
                      size: 20,
                      color: peel.primaryInk,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        color: peel.primaryInk,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Icon(
                    Icons.open_in_new_rounded,
                    size: 18,
                    color: peel.secondaryInk,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
