"""Comprehensive pytest suite for Option B fail-closed quota and budget guard."""

from __future__ import annotations

from datetime import datetime, timedelta, timezone

import pytest
from fastapi.testclient import TestClient

from app.config import Settings
from app.main import create_app
from app.quota import (
    DailyQuotaExceededError,
    GlobalBudgetCapReachedError,
    OptionBQuotaGuard,
    QuotaConfigError,
    QuotaPolicyViolationError,
    compute_monthly_remaining,
)
from app.security import SessionManager, hash_password

TEST_SESSION_SECRET = "quota-test-session-secret-with-at-least-32-chars"
TEST_REVIEW_PASSWORD = "QuotaReviewPassword-12345!"


class MutableUtcClock:
    def __init__(self, start: datetime) -> None:
        self.current = start

    def __call__(self) -> datetime:
        return self.current

    def advance_days(self, days: int) -> None:
        self.current += timedelta(days=days)


@pytest.mark.parametrize("bad_price", [None, 0.0, -0.05, float("nan"), float("inf")])
def test_option_b_fails_closed_on_unknown_unit_price(bad_price: float | None) -> None:
    guard = OptionBQuotaGuard(unit_price_usd=bad_price)
    status = guard.get_status("user-1")
    assert status.policy == "option_b"
    assert status.unit_price_configured is False
    assert status.generation_enabled is False
    assert status.fail_closed_reason == "unit_price_unknown"

    with pytest.raises(QuotaConfigError):
        guard.reserve_generation(user_id="user-1", resolution="1K", decomposition_calls=1)


def test_option_b_enforces_1k_only_and_4k_disabled() -> None:
    guard = OptionBQuotaGuard(unit_price_usd=0.07)

    with pytest.raises(QuotaPolicyViolationError, match="4K"):
        guard.reserve_generation(user_id="user-1", resolution="4K", decomposition_calls=1)

    with pytest.raises(QuotaPolicyViolationError, match="1K"):
        guard.reserve_generation(user_id="user-1", resolution="2K", decomposition_calls=1)

    status = guard.reserve_generation(
        user_id="user-1", resolution="1k", decomposition_calls=1
    )
    assert status.daily_used == 1
    assert status.daily_remaining == 14
    assert status.allowed_resolutions == ["1K"]
    assert status.resolution_4k_enabled is False


def test_option_b_enforces_single_call_decomposition_only() -> None:
    guard = OptionBQuotaGuard(unit_price_usd=0.07)

    with pytest.raises(QuotaPolicyViolationError, match="Single-call"):
        guard.reserve_generation(user_id="user-1", resolution="1K", decomposition_calls=4)

    with pytest.raises(QuotaPolicyViolationError, match="Single-call"):
        guard.reserve_generation(user_id="user-1", resolution="1K", decomposition_calls=0)


def test_option_b_enforces_15_per_user_per_day_and_utc_reset() -> None:
    clock = MutableUtcClock(datetime(2026, 12, 24, 15, 30, tzinfo=timezone.utc))
    guard = OptionBQuotaGuard(unit_price_usd=0.07, now_fn=clock)

    for i in range(15):
        st = guard.reserve_generation(user_id="user-a")
        assert st.daily_used == i + 1
        assert st.daily_remaining == 15 - (i + 1)

    with pytest.raises(DailyQuotaExceededError) as exc_info:
        guard.reserve_generation(user_id="user-a")
    assert exc_info.value.limit == 15
    assert exc_info.value.used == 15
    assert exc_info.value.reset_at == "2026-12-25T00:00:00Z"

    # Separate user still has their own 15/day allowance
    other = guard.reserve_generation(user_id="user-b")
    assert other.daily_used == 1

    # Next UTC day resets user-a's daily count
    clock.advance_days(1)
    after_reset = guard.reserve_generation(user_id="user-a")
    assert after_reset.daily_used == 1
    assert after_reset.daily_remaining == 14


def test_option_b_enforces_100_monthly_global_cap() -> None:
    clock = MutableUtcClock(datetime(2026, 12, 1, 10, 0, tzinfo=timezone.utc))
    guard = OptionBQuotaGuard(
        unit_price_usd=0.07, gcp_monthly_baseline_usd=0.0, now_fn=clock
    )

    # Spread 100 calls across multiple users so daily cap (15) is not hit
    for idx in range(100):
        guard.reserve_generation(user_id=f"user-{idx // 10}")

    with pytest.raises(GlobalBudgetCapReachedError, match="100/mo"):
        guard.reserve_generation(user_id="user-new")

    st = guard.get_status("user-new")
    assert st.monthly_global_used == 100
    assert st.generation_enabled is False
    assert st.fail_closed_reason == "monthly_call_cap_reached"


def test_option_b_enforces_under_20_usd_monthly_ceiling_sooner_than_100_calls() -> None:
    clock = MutableUtcClock(datetime(2026, 12, 1, 10, 0, tzinfo=timezone.utc))
    # Baseline $19.50 + $0.20/call -> 2 calls ($19.90 < $20.00), 3rd call ($20.10 >= $20.00) blocked
    guard = OptionBQuotaGuard(
        unit_price_usd=0.20,
        gcp_monthly_baseline_usd=19.50,
        now_fn=clock,
    )

    guard.reserve_generation(user_id="user-1")
    guard.reserve_generation(user_id="user-1")

    with pytest.raises(GlobalBudgetCapReachedError, match=r"<\$20/mo"):
        guard.reserve_generation(user_id="user-1")

    st = guard.get_status("user-1")
    assert st.monthly_global_used == 2
    assert st.generation_enabled is False
    assert st.fail_closed_reason == "monthly_budget_cap_reached"


def test_quota_status_endpoint_authenticated_and_fail_closed() -> None:
    settings = Settings(
        review_username="peel-review",
        review_password_hash=hash_password(TEST_REVIEW_PASSWORD, algorithm="scrypt"),
        session_secret=TEST_SESSION_SECRET,
        ai_unit_price_usd=None,  # Unknown unit price -> fail closed
    )
    app = create_app(settings=settings, session_manager=SessionManager())
    client = TestClient(app)

    # Unauthenticated request rejected with 401
    assert client.get("/api/v1/quota/status").status_code == 401

    token = client.post(
        "/api/v1/auth/review-login",
        json={"username": "peel-review", "password": TEST_REVIEW_PASSWORD},
    ).json()["access_token"]

    resp = client.get(
        "/api/v1/quota/status",
        headers={"Authorization": f"Bearer {token}"},
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["policy"] == "option_b"
    assert body["daily_limit"] == 15
    assert body["allowed_resolutions"] == ["1K"]
    assert body["resolution_4k_enabled"] is False
    assert body["single_call_decomposition_only"] is True
    assert body["monthly_global_cap"] == 100
    assert body["monthly_budget_cap_usd"] == 20.0
    assert body["unit_price_configured"] is False
    assert body["monthly_remaining"] == 0
    assert body["generation_enabled"] is False
    assert (
        body["fail_closed_reason"]
        == "AI generation is available only for invited Google accounts."
    )


def test_compute_monthly_remaining_exact_budget_and_float_boundaries() -> None:
    # baseline = 19.00, unit_price = 0.50 -> 19.50 < 20.00 allowed, 20.00 >= 20.00 blocked
    assert (
        compute_monthly_remaining(
            monthly_used=0,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=0.50,
            gcp_monthly_baseline_usd=19.00,
        )
        == 1
    )
    assert (
        compute_monthly_remaining(
            monthly_used=1,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=0.50,
            gcp_monthly_baseline_usd=19.00,
        )
        == 0
    )

    # baseline = 0.0, unit_price = 0.05 -> capped by 100 calls/month
    assert (
        compute_monthly_remaining(
            monthly_used=0,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=0.05,
            gcp_monthly_baseline_usd=0.0,
        )
        == 100
    )
    assert (
        compute_monthly_remaining(
            monthly_used=37,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=0.05,
            gcp_monthly_baseline_usd=0.0,
        )
        == 63
    )

    # baseline = 19.80, unit_price = 0.25 -> 20.05 >= 20.00 -> 0
    assert (
        compute_monthly_remaining(
            monthly_used=0,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=0.25,
            gcp_monthly_baseline_usd=19.80,
        )
        == 0
    )

    # Floating-point boundary: 19.40 + 0.20*1=19.60, *2=19.80, *3=20.00 -> 2 calls
    clock = MutableUtcClock(datetime(2026, 12, 1, 10, 0, tzinfo=timezone.utc))
    guard = OptionBQuotaGuard(
        unit_price_usd=0.20,
        gcp_monthly_baseline_usd=19.40,
        now_fn=clock,
    )
    assert guard.get_status("u1").monthly_remaining == 2
    assert guard.reserve_generation(user_id="u1").monthly_remaining == 1
    assert guard.reserve_generation(user_id="u1").monthly_remaining == 0
    with pytest.raises(GlobalBudgetCapReachedError):
        guard.reserve_generation(user_id="u1")

    # Floating-point boundary: 19.10 + 0.30*3 == 20.00 (IEEE-754 float gives 19.999999999999996)
    guard2 = OptionBQuotaGuard(
        unit_price_usd=0.30,
        gcp_monthly_baseline_usd=19.10,
        now_fn=clock,
    )
    assert guard2.get_status("u1").monthly_remaining == 2
    assert guard2.reserve_generation(user_id="u1").monthly_remaining == 1
    assert guard2.reserve_generation(user_id="u1").monthly_remaining == 0
    with pytest.raises(GlobalBudgetCapReachedError):
        guard2.reserve_generation(user_id="u1")

    # Missing/invalid inputs -> 0
    assert (
        compute_monthly_remaining(
            monthly_used=0,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=None,
            gcp_monthly_baseline_usd=0.0,
        )
        == 0
    )
    assert (
        compute_monthly_remaining(
            monthly_used=0,
            monthly_global_cap=100,
            monthly_budget_cap_usd=20.0,
            unit_price_usd=0.10,
            gcp_monthly_baseline_usd=None,
        )
        == 0
    )
