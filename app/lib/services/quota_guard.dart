/// Reason why an AI generation or decomposition call was denied.
enum QuotaDenialReason {
  backendDisconnected,
  resolutionNotAllowed,
  unknownUnitPrice,
  dailyUserCapExceeded,
  monthlyGlobalCapExceeded,
  monthlyBudgetExceeded,
}

/// Result of evaluating an AI request against the studio quota and budget policy.
class QuotaDecision {
  const QuotaDecision.allow({
    required this.remainingDailyForUser,
    required this.remainingMonthlyGlobal,
    required this.projectedMonthlySpendUsd,
  })  : allowed = true,
        reason = null,
        message = 'Allowed under quota and budget policy.';

  const QuotaDecision.deny({
    required this.reason,
    required this.message,
    required this.remainingDailyForUser,
    required this.remainingMonthlyGlobal,
    required this.projectedMonthlySpendUsd,
  }) : allowed = false;

  final bool allowed;
  final QuotaDenialReason? reason;
  final String message;
  final int remainingDailyForUser;
  final int remainingMonthlyGlobal;
  final double projectedMonthlySpendUsd;
}

/// Pure Dart implementation of the Studio Quota & Budget Guard.
///
/// Guardrails:
/// - `15` calls/user/day maximum
/// - `100` calls/month global maximum OR SOONER to stay strictly below `$20/month`
/// - `1K` resolution only (`4K` disabled in V1)
/// - Single-call decomposition
/// - **Fail-closed** whenever backend is disconnected or unit price is unknown (`null`, `NaN`, or `<= 0`).
class QuotaGuard {
  const QuotaGuard({
    this.maxDailyPerUser = 15,
    this.maxMonthlyGlobal = 100,
    this.maxMonthlyBudgetUsd = 20.0,
    this.allowedResolutions = const <String>{'1K'},
  });

  final int maxDailyPerUser;
  final int maxMonthlyGlobal;
  final double maxMonthlyBudgetUsd;
  final Set<String> allowedResolutions;

  QuotaDecision evaluate({
    required bool backendConnected,
    required String resolution,
    required int userDailyCallsUsed,
    required int monthlyGlobalCallsUsed,
    required double currentMonthlySpendUsd,
    required double? estimatedCallUnitPriceUsd,
  }) {
    final int remainingDaily =
        (maxDailyPerUser - userDailyCallsUsed).clamp(0, maxDailyPerUser);
    final int remainingMonthly =
        (maxMonthlyGlobal - monthlyGlobalCallsUsed).clamp(0, maxMonthlyGlobal);

    if (!backendConnected) {
      return QuotaDecision.deny(
        reason: QuotaDenialReason.backendDisconnected,
        message:
            'Cloud AI generation isn\u2019t connected yet. Edit local layered designs or export SVG & PNG anytime.',
        remainingDailyForUser: remainingDaily,
        remainingMonthlyGlobal: remainingMonthly,
        projectedMonthlySpendUsd: currentMonthlySpendUsd,
      );
    }

    final String normalizedResolution = resolution.trim().toUpperCase();
    if (!allowedResolutions.contains(normalizedResolution)) {
      return QuotaDecision.deny(
        reason: QuotaDenialReason.resolutionNotAllowed,
        message:
            'Resolution "$resolution" is disabled in V1. Only 1K generation is enabled.',
        remainingDailyForUser: remainingDaily,
        remainingMonthlyGlobal: remainingMonthly,
        projectedMonthlySpendUsd: currentMonthlySpendUsd,
      );
    }

    // Fail closed on unknown, non-finite, or non-positive unit price.
    if (estimatedCallUnitPriceUsd == null ||
        estimatedCallUnitPriceUsd.isNaN ||
        estimatedCallUnitPriceUsd.isInfinite ||
        estimatedCallUnitPriceUsd <= 0.0) {
      return QuotaDecision.deny(
        reason: QuotaDenialReason.unknownUnitPrice,
        message:
            'Cloud AI pricing is not verified yet, so live generation stays paused to protect our <\$20/month budget.',
        remainingDailyForUser: remainingDaily,
        remainingMonthlyGlobal: remainingMonthly,
        projectedMonthlySpendUsd: currentMonthlySpendUsd,
      );
    }

    if (userDailyCallsUsed >= maxDailyPerUser) {
      return QuotaDecision.deny(
        reason: QuotaDenialReason.dailyUserCapExceeded,
        message:
            'Daily quota reached ($maxDailyPerUser calls/user/day). Resets at the next UTC day window.',
        remainingDailyForUser: 0,
        remainingMonthlyGlobal: remainingMonthly,
        projectedMonthlySpendUsd: currentMonthlySpendUsd,
      );
    }

    if (monthlyGlobalCallsUsed >= maxMonthlyGlobal) {
      return QuotaDecision.deny(
        reason: QuotaDenialReason.monthlyGlobalCapExceeded,
        message:
            'Monthly global beta cap reached ($maxMonthlyGlobal calls/month).',
        remainingDailyForUser: remainingDaily,
        remainingMonthlyGlobal: 0,
        projectedMonthlySpendUsd: currentMonthlySpendUsd,
      );
    }

    final double projectedSpend =
        currentMonthlySpendUsd + estimatedCallUnitPriceUsd;
    // Strictly below $20/month (< maxMonthlyBudgetUsd).
    if (projectedSpend >= maxMonthlyBudgetUsd) {
      return QuotaDecision.deny(
        reason: QuotaDenialReason.monthlyBudgetExceeded,
        message:
            'Monthly beta budget cap (\$${maxMonthlyBudgetUsd.toStringAsFixed(0)}/month) has been reached. Live generation is paused until next month.',
        remainingDailyForUser: remainingDaily,
        remainingMonthlyGlobal: remainingMonthly,
        projectedMonthlySpendUsd: projectedSpend,
      );
    }

    return QuotaDecision.allow(
      remainingDailyForUser: (remainingDaily - 1).clamp(0, maxDailyPerUser),
      remainingMonthlyGlobal: (remainingMonthly - 1).clamp(0, maxMonthlyGlobal),
      projectedMonthlySpendUsd: projectedSpend,
    );
  }
}
