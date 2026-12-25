"""Persistent atomic SQLite Option B quota and monthly budget store.

Enforces founder-approved Option B guardrails durably across restarts:
- WAL mode + BEGIN IMMEDIATE transactions for atomic concurrent debits.
- Debit BEFORE provider calls with NO refunds on failure/timeout/502.
- 15/user/day (UTC YYYY-MM-DD), 100/month global (UTC YYYY-MM), OR sooner
  whenever baseline + ((monthly_used + 1) * unit_price_usd) >= $20.00.
- Fails closed (QuotaConfigError -> 503) if unit price, baseline, or DB path
  is missing, invalid, or unwritable.
"""

from __future__ import annotations

import math
import sqlite3
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable

from app.quota import (
    ALLOWED_RESOLUTIONS,
    OPTION_B_DAILY_LIMIT,
    OPTION_B_MONTHLY_BUDGET_CAP_USD,
    OPTION_B_MONTHLY_GLOBAL_CAP,
    SINGLE_CALL_MAX,
    DailyQuotaExceededError,
    GlobalBudgetCapReachedError,
    QuotaConfigError,
    QuotaPolicyViolationError,
    QuotaStatus,
    compute_monthly_remaining,
    is_monthly_budget_exceeded,
)


class SqliteQuotaStore:
    """SQLite-backed atomic Option B quota and monthly budget enforcer."""

    def __init__(
        self,
        *,
        db_path: str,
        unit_price_usd: float | None,
        gcp_monthly_baseline_usd: float | None,
        daily_limit: int = OPTION_B_DAILY_LIMIT,
        monthly_global_cap: int = OPTION_B_MONTHLY_GLOBAL_CAP,
        monthly_budget_cap_usd: float = OPTION_B_MONTHLY_BUDGET_CAP_USD,
        now_fn: Callable[[], datetime] | None = None,
    ) -> None:
        self.db_path = db_path.strip() if isinstance(db_path, str) else ""
        self.unit_price_usd = unit_price_usd
        self.gcp_monthly_baseline_usd = gcp_monthly_baseline_usd
        self.daily_limit = daily_limit
        self.monthly_global_cap = monthly_global_cap
        self.monthly_budget_cap_usd = monthly_budget_cap_usd
        self._now_fn = now_fn or (lambda: datetime.now(timezone.utc))
        self._initialized = False

        if self.db_path:
            try:
                self._ensure_schema()
            except QuotaConfigError:
                # Fail closed at request time rather than crashing app startup
                self._initialized = False

    def _connect(self) -> sqlite3.Connection:
        if not self.db_path or self.db_path == ":memory:":
            raise QuotaConfigError("Quota database path is not configured")
        try:
            parent = Path(self.db_path).parent
            parent.mkdir(parents=True, exist_ok=True)
            conn = sqlite3.connect(
                self.db_path,
                timeout=10.0,
                isolation_level=None,
                check_same_thread=False,
            )
            conn.execute("PRAGMA journal_mode=WAL")
            conn.execute("PRAGMA busy_timeout=5000")
            conn.execute("PRAGMA synchronous=NORMAL")
            return conn
        except (OSError, sqlite3.Error) as exc:
            raise QuotaConfigError("Quota database is unavailable") from exc

    def _ensure_schema(self) -> None:
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS daily_usage (
                    user_id TEXT NOT NULL,
                    day_key TEXT NOT NULL,
                    used_count INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (user_id, day_key)
                )
                """
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS monthly_usage (
                    month_key TEXT NOT NULL PRIMARY KEY,
                    used_count INTEGER NOT NULL DEFAULT 0
                )
                """
            )
            conn.execute("COMMIT")
            self._initialized = True
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise QuotaConfigError("Quota database initialization failed") from exc
        finally:
            conn.close()

    def _current_utc(self) -> datetime:
        dt = self._now_fn()
        if dt.tzinfo is None:
            return dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)

    @staticmethod
    def _day_key(dt: datetime) -> str:
        return dt.strftime("%Y-%m-%d")

    @staticmethod
    def _month_key(dt: datetime) -> str:
        return dt.strftime("%Y-%m")

    @staticmethod
    def _next_utc_midnight_iso(dt: datetime) -> str:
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

    def _is_baseline_valid(self) -> bool:
        return (
            self.gcp_monthly_baseline_usd is not None
            and math.isfinite(self.gcp_monthly_baseline_usd)
            and self.gcp_monthly_baseline_usd >= 0.0
        )

    def _projected_monthly_spend(self, calls_count: int) -> float:
        assert self.unit_price_usd is not None
        assert self.gcp_monthly_baseline_usd is not None
        return self.gcp_monthly_baseline_usd + (calls_count * self.unit_price_usd)

    def _fail_reason(self, monthly_used: int) -> str | None:
        if not self._is_unit_price_valid():
            return "unit_price_unknown"
        if not self._is_baseline_valid():
            return "baseline_unknown"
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

        daily_used = 0
        monthly_used = 0
        db_error = False

        if self.db_path:
            try:
                if not self._initialized:
                    self._ensure_schema()
                conn = self._connect()
                try:
                    row_d = conn.execute(
                        "SELECT used_count FROM daily_usage WHERE user_id = ? AND day_key = ?",
                        (user_id, day_key),
                    ).fetchone()
                    row_m = conn.execute(
                        "SELECT used_count FROM monthly_usage WHERE month_key = ?",
                        (month_key,),
                    ).fetchone()
                    daily_used = int(row_d[0]) if row_d else 0
                    monthly_used = int(row_m[0]) if row_m else 0
                finally:
                    conn.close()
            except (QuotaConfigError, sqlite3.Error):
                db_error = True
        else:
            db_error = True

        fail_reason = "quota_db_unavailable" if db_error else self._fail_reason(monthly_used)
        remaining = max(0, self.daily_limit - daily_used)
        monthly_remaining = (
            0
            if db_error
            else compute_monthly_remaining(
                monthly_used=monthly_used,
                monthly_global_cap=self.monthly_global_cap,
                monthly_budget_cap_usd=self.monthly_budget_cap_usd,
                unit_price_usd=self.unit_price_usd,
                gcp_monthly_baseline_usd=self.gcp_monthly_baseline_usd,
            )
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
        """Atomically validate Option B limits and persist a 1-unit debit in SQLite."""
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
        if not self._is_baseline_valid():
            raise QuotaConfigError("Monthly baseline cost is unknown; failing closed")

        if not self._initialized:
            self._ensure_schema()

        now = self._current_utc()
        day_key = self._day_key(now)
        month_key = self._month_key(now)
        reset_at = self._next_utc_midnight_iso(now)

        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            row_m = conn.execute(
                "SELECT used_count FROM monthly_usage WHERE month_key = ?",
                (month_key,),
            ).fetchone()
            monthly_used = int(row_m[0]) if row_m else 0

            if monthly_used >= self.monthly_global_cap:
                conn.execute("ROLLBACK")
                raise GlobalBudgetCapReachedError(
                    "Global monthly AI generation cap (100/mo) reached"
                )
            if is_monthly_budget_exceeded(
                calls_count=monthly_used + 1,
                unit_price_usd=self.unit_price_usd,
                gcp_monthly_baseline_usd=self.gcp_monthly_baseline_usd,
                monthly_budget_cap_usd=self.monthly_budget_cap_usd,
            ):
                conn.execute("ROLLBACK")
                raise GlobalBudgetCapReachedError(
                    "Monthly budget ceiling (<$20/mo) reached"
                )

            row_d = conn.execute(
                "SELECT used_count FROM daily_usage WHERE user_id = ? AND day_key = ?",
                (user_id, day_key),
            ).fetchone()
            daily_used = int(row_d[0]) if row_d else 0

            if daily_used >= self.daily_limit:
                conn.execute("ROLLBACK")
                raise DailyQuotaExceededError(
                    limit=self.daily_limit,
                    used=daily_used,
                    reset_at=reset_at,
                )

            new_daily = daily_used + 1
            new_monthly = monthly_used + 1

            conn.execute(
                """
                INSERT INTO daily_usage (user_id, day_key, used_count)
                VALUES (?, ?, 1)
                ON CONFLICT(user_id, day_key)
                DO UPDATE SET used_count = used_count + 1
                """,
                (user_id, day_key),
            )
            conn.execute(
                """
                INSERT INTO monthly_usage (month_key, used_count)
                VALUES (?, 1)
                ON CONFLICT(month_key)
                DO UPDATE SET used_count = used_count + 1
                """,
                (month_key,),
            )
            conn.execute("COMMIT")
        except (DailyQuotaExceededError, GlobalBudgetCapReachedError, QuotaConfigError):
            raise
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise QuotaConfigError("Quota database transaction failed") from exc
        finally:
            conn.close()

        fail_reason = self._fail_reason(new_monthly)
        remaining = max(0, self.daily_limit - new_daily)
        monthly_remaining = compute_monthly_remaining(
            monthly_used=new_monthly,
            monthly_global_cap=self.monthly_global_cap,
            monthly_budget_cap_usd=self.monthly_budget_cap_usd,
            unit_price_usd=self.unit_price_usd,
            gcp_monthly_baseline_usd=self.gcp_monthly_baseline_usd,
        )
        return QuotaStatus(
            policy="option_b",
            daily_limit=self.daily_limit,
            daily_used=new_daily,
            daily_remaining=remaining,
            reset_at=reset_at,
            allowed_resolutions=sorted(ALLOWED_RESOLUTIONS),
            resolution_4k_enabled=False,
            single_call_decomposition_only=True,
            monthly_global_cap=self.monthly_global_cap,
            monthly_global_used=new_monthly,
            monthly_remaining=monthly_remaining,
            monthly_budget_cap_usd=self.monthly_budget_cap_usd,
            unit_price_configured=True,
            generation_enabled=(
                fail_reason is None and remaining > 0 and monthly_remaining > 0
            ),
            fail_closed_reason=fail_reason,
        )
