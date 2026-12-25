import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/services/quota_guard.dart';

void main() {
  const QuotaGuard guard = QuotaGuard();

  group('QuotaGuard (Option B fail-closed policy)', () {
    test('fails closed when AI backend is disconnected', () {
      final QuotaDecision decision = guard.evaluate(
        backendConnected: false,
        resolution: '1K',
        userDailyCallsUsed: 0,
        monthlyGlobalCallsUsed: 0,
        currentMonthlySpendUsd: 0.0,
        estimatedCallUnitPriceUsd: 0.12,
      );

      expect(decision.allowed, isFalse);
      expect(decision.reason, QuotaDenialReason.backendDisconnected);
    });

    test('denies 4K resolution in V1 (1K only)', () {
      final QuotaDecision decision = guard.evaluate(
        backendConnected: true,
        resolution: '4K',
        userDailyCallsUsed: 0,
        monthlyGlobalCallsUsed: 0,
        currentMonthlySpendUsd: 0.0,
        estimatedCallUnitPriceUsd: 0.12,
      );

      expect(decision.allowed, isFalse);
      expect(decision.reason, QuotaDenialReason.resolutionNotAllowed);
    });

    test('fails closed when unit price is null, zero, negative, or NaN', () {
      for (final double? price in <double?>[null, 0.0, -0.05, double.nan]) {
        final QuotaDecision decision = guard.evaluate(
          backendConnected: true,
          resolution: '1K',
          userDailyCallsUsed: 0,
          monthlyGlobalCallsUsed: 0,
          currentMonthlySpendUsd: 0.0,
          estimatedCallUnitPriceUsd: price,
        );

        expect(decision.allowed, isFalse);
        expect(decision.reason, QuotaDenialReason.unknownUnitPrice);
      }
    });

    test('denies when user reaches 15 calls/day cap', () {
      final QuotaDecision decision = guard.evaluate(
        backendConnected: true,
        resolution: '1K',
        userDailyCallsUsed: 15,
        monthlyGlobalCallsUsed: 15,
        currentMonthlySpendUsd: 1.80,
        estimatedCallUnitPriceUsd: 0.12,
      );

      expect(decision.allowed, isFalse);
      expect(decision.reason, QuotaDenialReason.dailyUserCapExceeded);
      expect(decision.remainingDailyForUser, 0);
    });

    test('denies when monthly global cap (100) is reached', () {
      final QuotaDecision decision = guard.evaluate(
        backendConnected: true,
        resolution: '1K',
        userDailyCallsUsed: 1,
        monthlyGlobalCallsUsed: 100,
        currentMonthlySpendUsd: 12.0,
        estimatedCallUnitPriceUsd: 0.12,
      );

      expect(decision.allowed, isFalse);
      expect(decision.reason, QuotaDenialReason.monthlyGlobalCapExceeded);
      expect(decision.remainingMonthlyGlobal, 0);
    });

    test('denies when projected monthly spend reaches or exceeds \$20/month', () {
      final QuotaDecision decision = guard.evaluate(
        backendConnected: true,
        resolution: '1K',
        userDailyCallsUsed: 2,
        monthlyGlobalCallsUsed: 50,
        currentMonthlySpendUsd: 19.90,
        estimatedCallUnitPriceUsd: 0.10,
      );

      expect(decision.allowed, isFalse);
      expect(decision.reason, QuotaDenialReason.monthlyBudgetExceeded);
    });

    test('allows valid 1K call strictly within all Option B caps', () {
      final QuotaDecision decision = guard.evaluate(
        backendConnected: true,
        resolution: '1K',
        userDailyCallsUsed: 4,
        monthlyGlobalCallsUsed: 20,
        currentMonthlySpendUsd: 2.40,
        estimatedCallUnitPriceUsd: 0.12,
      );

      expect(decision.allowed, isTrue);
      expect(decision.reason, isNull);
      expect(decision.remainingDailyForUser, 10);
      expect(decision.remainingMonthlyGlobal, 79);
      expect(decision.projectedMonthlySpendUsd, closeTo(2.52, 0.0001));
    });
  });
}
