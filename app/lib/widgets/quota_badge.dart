import 'package:flutter/material.dart';

import '../services/generate_service.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';

/// Displays live AI quota & studio connection status clearly without ever
/// fabricating a "15 ready" state when loading, offline, or unavailable.
class QuotaBadge extends StatelessWidget {
  const QuotaBadge({
    super.key,
    required this.state,
    this.compact = false,
    this.onTap,
    this.dailyRemaining = 0,
    this.dailyLimit = 15,
    this.monthlyRemaining = 0,
    this.resetAt,
  });

  final QuotaUiState state;
  final bool compact;
  final VoidCallback? onTap;
  final int dailyRemaining;
  final int dailyLimit;
  final int monthlyRemaining;
  final String? resetAt;

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    final String? formattedReset = GenerateService.formatResetTimeUtc(resetAt);
    final _BadgeVisuals visuals = _resolveVisuals(p, formattedReset);

    final Widget badge = Container(
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 10 : 12,
        vertical: 6,
      ),
      decoration: BoxDecoration(
        color: visuals.backgroundColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: visuals.borderColor),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Icon(
            visuals.icon,
            size: 15,
            color: visuals.foregroundColor,
          ),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              visuals.labelText,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: visuals.foregroundColor,
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );

    if (onTap == null) {
      return Semantics(
        label: visuals.semanticsLabel,
        child: badge,
      );
    }

    return Semantics(
      button: true,
      label: '${visuals.semanticsLabel}. Tap to view AI quota details.',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Center(child: badge),
        ),
      ),
    );
  }

  _BadgeVisuals _resolveVisuals(PeelPalette p, String? formattedReset) {
    final String resetSuffix =
        formattedReset != null ? ', resets $formattedReset' : '';

    switch (state) {
      case QuotaUiState.offline:
        return _BadgeVisuals(
          labelText:
              compact ? 'Cloud AI • Offline' : 'Cloud AI Unavailable',
          semanticsLabel: 'Cloud AI unavailable',
          icon: Icons.layers_outlined,
          backgroundColor: p.goldSoft,
          borderColor: p.peelGold,
          foregroundColor: p.primaryInk,
        );
      case QuotaUiState.reviewer:
        return _BadgeVisuals(
          labelText: compact
              ? 'Reviewer Demo • AI Off'
              : 'Reviewer Demo • Standard Editor',
          semanticsLabel: 'Reviewer demo account, cloud AI disabled',
          icon: Icons.shield_outlined,
          backgroundColor: p.goldSoft,
          borderColor: p.peelGold,
          foregroundColor: p.primaryInk,
        );
      case QuotaUiState.standardEditor:
        return _BadgeVisuals(
          labelText: compact
              ? 'Studio Editor'
              : 'Peel Studio • Standard Editor',
          semanticsLabel: 'Standard layered editor ready',
          icon: Icons.layers_outlined,
          backgroundColor: p.studioIndigoSoft,
          borderColor: p.studioIndigo,
          foregroundColor: p.primaryInk,
        );
      case QuotaUiState.loading:
        return _BadgeVisuals(
          labelText: 'Checking AI quota…',
          semanticsLabel: 'Checking AI quota status',
          icon: Icons.sync_outlined,
          backgroundColor: p.studioBackdrop,
          borderColor: p.borderStrong,
          foregroundColor: p.primaryInk,
        );
      case QuotaUiState.error:
        return _BadgeVisuals(
          labelText: 'AI status unavailable',
          semanticsLabel: 'AI status unavailable',
          icon: Icons.cloud_off_outlined,
          backgroundColor: p.destructiveSoft,
          borderColor: p.destructiveAccent,
          foregroundColor: p.destructive,
        );
      case QuotaUiState.exhausted:
        final String compactExhausted = dailyRemaining <= 0
            ? '0/$dailyLimit today • Limit reached'
            : '$monthlyRemaining shared left • Limit reached';
        return _BadgeVisuals(
          labelText: compact
              ? compactExhausted
              : 'AI Limit Reached • $dailyRemaining/$dailyLimit today • $monthlyRemaining shared left',
          semanticsLabel:
              'AI generation limit reached, $dailyRemaining of $dailyLimit remaining today, $monthlyRemaining shared remaining$resetSuffix',
          icon: Icons.pause_circle_outline,
          backgroundColor: p.goldSoft,
          borderColor: p.peelGold,
          foregroundColor: p.primaryInk,
        );
      case QuotaUiState.disabled:
        return _BadgeVisuals(
          labelText: compact
              ? 'AI paused'
              : 'AI Paused • $dailyRemaining/$dailyLimit today • $monthlyRemaining shared left',
          semanticsLabel:
              'AI generation paused, $dailyRemaining of $dailyLimit remaining today, $monthlyRemaining shared remaining$resetSuffix',
          icon: Icons.pause_circle_outline,
          backgroundColor: p.goldSoft,
          borderColor: p.peelGold,
          foregroundColor: p.primaryInk,
        );
      case QuotaUiState.ready:
        return _BadgeVisuals(
          labelText: compact
              ? '$dailyRemaining/$dailyLimit today • $monthlyRemaining shared'
              : 'AI Ready • $dailyRemaining/$dailyLimit today • $monthlyRemaining shared left • 1K',
          semanticsLabel:
              'Cloud AI ready, $dailyRemaining of $dailyLimit generations remaining today, $monthlyRemaining shared beta generations remaining, 1K resolution$resetSuffix',
          icon: Icons.auto_awesome_outlined,
          backgroundColor: p.studioIndigoSoft,
          borderColor: p.studioIndigo,
          foregroundColor: p.primaryInk,
        );
    }
  }
}

class _BadgeVisuals {
  const _BadgeVisuals({
    required this.labelText,
    required this.semanticsLabel,
    required this.icon,
    required this.backgroundColor,
    required this.borderColor,
    required this.foregroundColor,
  });

  final String labelText;
  final String semanticsLabel;
  final IconData icon;
  final Color backgroundColor;
  final Color borderColor;
  final Color foregroundColor;
}
