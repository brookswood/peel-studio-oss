"""Option B fail-closed AI budget and daily quota guard for Peel Studio.

Enforces founder-approved Option B guardrails:
- Per-user daily cap: 15 generations/user/day (resets at 00:00:00 UTC)
- Allowed resolution: 1K only (4K disabled in V1)
- Single-call decomposition only (rejects multi-call raster decomposition)
- Global monthly cap: 100 calls/month OR sooner if projected spend >= $20.00/month
- Fail-closed whenever unit price is unknown/unset/non-positive
"""

from __future__ import annotations

import math
import threading
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from typing import Callable

OPTION_B_DAILY_LIMIT = 15
OPTION_B_MONTHLY_GLOBAL_CAP = 100
OPTION_B_MONTHLY_BUDGET_CAP_USD = 20.0
ALLOWED_RESOLUTIONS = frozenset({"1K"})
SINGLE_CALL_MAX = 1


class QuotaConfigError(Exception):
    """Raised when pricing/budget configuration is missing (fail closed -> 503)."""


class QuotaPolicyViolationError(Exception):
    """Raised when a request violates V1 resolution or single-call rules (-> 400)."""


class DailyQuotaExceededError(Exception):
    """Raised when a user reaches the 15/user/day cap (-> 429)."""

    def __init__(self, *, limit: int, used: int, reset_at: str) -> None:
        super().__init__("Daily AI generation quota exceeded")
        self.limit = limit
        self.used = used
        self.reset_at = reset_at


class GlobalBudgetCapReachedError(Exception):
    """Raised when the 100/mo global cap or <$20/mo budget ceiling is hit (-> 503)."""


def is_monthly_budget_exceeded(
    *,
    calls_count: int,
    unit_price_usd: float | None,
    gcp_monthly_baseline_usd: float | None,
    monthly_budget_cap_usd: float,
) -> bool:
    """Return True if baseline + calls_count * unit_price >= monthly_budget_cap_usd."""
    if (
        unit_price_usd is None
        or not math.isfinite(unit_price_usd)
        or unit_price_usd <= 0.0
        or gcp_monthly_baseline_usd is None
        or not math.isfinite(gcp_monthly_baseline_usd)
        or gcp_monthly_baseline_usd < 0.0
        or not math.isfinite(monthly_budget_cap_usd)
        or monthly_budget_cap_usd <= 0.0
    ):
        return True
    projected = Decimal(str(gcp_monthly_baseline_usd)) + (
        Decimal(calls_count) * Decimal(str(unit_price_usd))
    )
    return projected >= Decimal(str(monthly_budget_cap_usd))


def compute_monthly_remaining(
    *,
    monthly_used: int,
    monthly_global_cap: int,
    monthly_budget_cap_usd: float,
    unit_price_usd: float | None,
    gcp_monthly_baseline_usd: float | None,
) -> int:
    """Compute exact remaining global calls under both 100/mo cap and strict <$20/mo budget."""
    if (
        unit_price_usd is None
        or not math.isfinite(unit_price_usd)
        or unit_price_usd <= 0.0
        or gcp_monthly_baseline_usd is None
        or not math.isfinite(gcp_monthly_baseline_usd)
        or gcp_monthly_baseline_usd < 0.0
        or not math.isfinite(monthly_budget_cap_usd)
        or monthly_budget_cap_usd <= 0.0
    ):
        return 0

    used = max(0, monthly_used)
    cap_remaining = max(0, monthly_global_cap - used)
    if cap_remaining == 0:
        return 0

    cap_dec = Decimal(str(monthly_budget_cap_usd))
    base_dec = Decimal(str(gcp_monthly_baseline_usd))
    price_dec = Decimal(str(unit_price_usd))
    current_spend = base_dec + (Decimal(used) * price_dec)
    if current_spend >= cap_dec:
        return 0

    headroom = cap_dec - current_spend
    quotient, remainder = divmod(headroom, price_dec)
    budget_remaining = int(quotient) if remainder > 0 else int(quotient) - 1
    return max(0, min(cap_remaining, budget_remaining))


@dataclass(frozen=True)
class QuotaStatus:
    """Snapshot of a user's Option B quota and global budget guardrails."""

    policy: str
    daily_limit: int
    daily_used: int
    daily_remaining: int
    reset_at: str
    allowed_resolutions: list[str]
    resolution_4k_enabled: bool
    single_call_decomposition_only: bool
    monthly_global_cap: int
    monthly_global_used: int
    monthly_remaining: int
    monthly_budget_cap_usd: float
    unit_price_configured: bool
    generation_enabled: bool
    fail_closed_reason: str | None = None


class OptionBQuotaGuard:
    """Thread-safe in-memory Option B quota & budget enforcer."""

    def __init__(
        self,
        *,
        unit_price_usd: float | None,
        gcp_monthly_baseline_usd: float = 0.0,
        daily_limit: int = OPTION_B_DAILY_LIMIT,
        monthly_global_cap: int = OPTION_B_MONTHLY_GLOBAL_CAP,
        monthly_budget_cap_usd: float = OPTION_B_MONTHLY_BUDGET_CAP_USD,
        now_fn: Callable[[], datetime] | None = None,
    ) -> None:
        self.unit_price_usd = unit_price_usd
        self.gcp_monthly_baseline_usd = max(0.0, gcp_monthly_baseline_usd)
        self.daily_limit = daily_limit
        self.monthly_global_cap = monthly_global_cap
        self.monthly_budget_cap_usd = monthly_budget_cap_usd
        self._now_fn = now_fn or (lambda: datetime.now(timezone.utc))
        self._daily_usage: dict[tuple[str, str], int] = {}
        self._monthly_usage: dict[str, int] = {}
        self._lock = threading.Lock()

    def _current_utc(self) -> datetime:
        dt = self._now_fn()
        if dt.tzinfo is None:
            return dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)

    def _day_key(self, dt: datetime) -> str:
        return dt.strftime("%Y-%m-%d")

    def _month_key(self, dt: datetime) -> str:
        return dt.strftime("%Y-%m")

    def _next_utc_midnight_iso(self, dt: datetime) -> str:
        next_day = (dt + timedelta(days=1)).replace(
            hour=0, minute=0, second=0, microsecond=0
        )
        return next_day.strftime("%Y-%m-%dT%H:%M:%SZ")

    def _is_unit_price_valid(self) -> bool:
        return (
            self.unit_price_usd is not None
            and math.isfinite(self.unit_price_usd)
            and self.unit_price_usd > 0.0
        )

    def _projected_monthly_spend(self, calls_count: int) -> float:
        assert self.unit_price_usd is not None
        return self.gcp_monthly_baseline_usd + (calls_count * self.unit_price_usd)

    def _check_global_capacity_locked(self, month_key: str) -> str | None:
        if not self._is_unit_price_valid():
            return "unit_price_unknown"
        monthly_used = self._monthly_usage.get(month_key, 0)
        if monthly_used >= self.monthly_global_cap:
            return "monthly_call_cap_reached"
        if is_monthly_budget_exceeded(
            calls_count=monthly_used + 1,
            unit_price_usd=self.unit_price_usd,
            gcp_monthly_baseline_usd=self.gcp_monthly_baseline_usd,
            monthly_budget_cap_usd=self.monthly_budget_cap_usd,
        ):
            return "monthly_budget_cap_reached"
        return None

    def get_status(self, user_id: str) -> QuotaStatus:
        now = self._current_utc()
        day_key = self._day_key(now)
        month_key = self._month_key(now)

        with self._lock:
            daily_used = self._daily_usage.get((user_id, day_key), 0)
            monthly_used = self._monthly_usage.get(month_key, 0)
            fail_reason = self._check_global_capacity_locked(month_key)

        remaining = max(0, self.daily_limit - daily_used)
        monthly_remaining = compute_monthly_remaining(
            monthly_used=monthly_used,
            monthly_global_cap=self.monthly_global_cap,
            monthly_budget_cap_usd=self.monthly_budget_cap_usd,
            unit_price_usd=self.unit_price_usd,
            gcp_monthly_baseline_usd=self.gcp_monthly_baseline_usd,
        )
        generation_enabled = (
            fail_reason is None and remaining > 0 and monthly_remaining > 0
        )

        return QuotaStatus(
            policy="option_b",
            daily_limit=self.daily_limit,
            daily_used=daily_used,
            daily_remaining=remaining,
            reset_at=self._next_utc_midnight_iso(now),
            allowed_resolutions=sorted(ALLOWED_RESOLUTIONS),
            resolution_4k_enabled=False,
            single_call_decomposition_only=True,
            monthly_global_cap=self.monthly_global_cap,
            monthly_global_used=monthly_used,
            monthly_remaining=monthly_remaining,
            monthly_budget_cap_usd=self.monthly_budget_cap_usd,
            unit_price_configured=self._is_unit_price_valid(),
            generation_enabled=generation_enabled,
            fail_closed_reason=fail_reason,
        )

    def reserve_generation(
        self,
        *,
        user_id: str,
        resolution: str = "1K",
        decomposition_calls: int = 1,
    ) -> QuotaStatus:
        """Atomically validate Option B rules and reserve 1 AI generation unit."""
        normalized_res = resolution.strip().upper()
        if normalized_res == "4K":
            raise QuotaPolicyViolationError("4K resolution is disabled in V1")
        if normalized_res not in ALLOWED_RESOLUTIONS:
            raise QuotaPolicyViolationError(
                "Only 1K resolution is supported under Option B in V1"
            )
        if decomposition_calls != SINGLE_CALL_MAX:
            raise QuotaPolicyViolationError(
                "Single-call decomposition is required in V1 (multi-call disabled)"
            )

        if not self._is_unit_price_valid():
            raise QuotaConfigError("AI unit price is unknown; failing closed")

        now = self._current_utc()
        day_key = self._day_key(now)
        month_key = self._month_key(now)
        reset_at = self._next_utc_midnight_iso(now)

        with self._lock:
            monthly_used = self._monthly_usage.get(month_key, 0)
            if monthly_used >= self.monthly_global_cap:
                raise GlobalBudgetCapReachedError(
                    "Global monthly AI generation cap (100/mo) reached"
                )
            if is_monthly_budget_exceeded(
                calls_count=monthly_used + 1,
                unit_price_usd=self.unit_price_usd,
                gcp_monthly_baseline_usd=self.gcp_monthly_baseline_usd,
                monthly_budget_cap_usd=self.monthly_budget_cap_usd,
            ):
                raise GlobalBudgetCapReachedError(
                    "Monthly budget ceiling (<$20/mo) reached"
                )

            daily_used = self._daily_usage.get((user_id, day_key), 0)
            if daily_used >= self.daily_limit:
                raise DailyQuotaExceededError(
                    limit=self.daily_limit,
                    used=daily_used,
                    reset_at=reset_at,
                )

            self._daily_usage[(user_id, day_key)] = daily_used + 1
            self._monthly_usage[month_key] = monthly_used + 1

        return self.get_status(user_id)
