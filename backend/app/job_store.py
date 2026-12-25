"""Owner-only persistent SQLite store for Build 1.0 (5) background generation jobs.

Shares the same SQLite database file as `SqliteQuotaStore` (`PEEL_AI_QUOTA_DB`)
using WAL mode, `BEGIN IMMEDIATE`, and `CREATE TABLE IF NOT EXISTS` (zero DB
migrations).

Security & reliability invariants:
- Strictly partitioned by `user_id`, with `UNIQUE(user_id, idempotency_key)`.
- Stores metadata diagnostics and sanitized `result_json` ONLY when
  `status == "succeeded"`. Never stores raw Vertex responses, source upload
  bytes, OAuth tokens, or secrets.
- On startup, atomically marks leftover `queued` or `running` rows from a prior
  process as `failed` (`error_code = "interrupted"`) without re-invoking Vertex.
- Enforces bounded active work (`<= 2` per user, `<= 8` globally) BEFORE quota
  debit.
- Automatically purges expired jobs (`expires_at <= now_utc`) on init, submit,
  and list; `get_job` returns `None` for expired or non-owner rows.
"""

from __future__ import annotations

import secrets
import sqlite3
import threading
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Callable, TypeVar

from app.config import DEFAULT_JOB_TTL_SECONDS, MAX_JOB_TTL_SECONDS, MIN_JOB_TTL_SECONDS

MAX_ACTIVE_JOBS_PER_USER = 2
MAX_ACTIVE_JOBS_GLOBAL = 8
MAX_JOBS_LIST_LIMIT = 20
CONCURRENCY_RETRY_AFTER_SECONDS = 10

INTERRUPTED_ERROR_CODE = "interrupted"
INTERRUPTED_ERROR_MESSAGE = (
    "Generation was interrupted before finishing. Please start a new generation."
)

_T = TypeVar("_T")


class JobStoreConfigError(Exception):
    """Raised when the job SQLite store is unconfigured or unavailable (-> 503)."""


class JobConcurrencyLimitError(Exception):
    """Raised when per-user or global active job concurrency limits are exceeded (-> 429)."""

    def __init__(
        self,
        message: str = "Too many generations are already in progress. Please wait a moment and try again.",
        *,
        retry_after_seconds: int = CONCURRENCY_RETRY_AFTER_SECONDS,
    ) -> None:
        super().__init__(message)
        self.retry_after_seconds = retry_after_seconds


@dataclass(frozen=True)
class JobRecord:
    job_id: str
    user_id: str
    idempotency_key: str
    status: str
    mode: str
    aspect_ratio: str
    prompt_preview: str
    style_preset: str | None
    has_upload: bool
    created_at: str
    updated_at: str
    started_at: str | None
    completed_at: str | None
    expires_at: str
    duration_ms: int | None
    layer_count: int | None
    error_code: str | None
    error_message: str | None
    target_project_id: str | None = None
    target_layer_id: str | None = None
    target_layer_name: str | None = None
    result_json: str | None = None


_SELECT_SUMMARY_COLUMNS = (
    "job_id, user_id, idempotency_key, status, mode, aspect_ratio, "
    "prompt_preview, style_preset, has_upload, created_at, updated_at, "
    "started_at, completed_at, expires_at, duration_ms, layer_count, "
    "error_code, error_message, target_project_id, target_layer_id, "
    "target_layer_name"
)

_SELECT_DETAIL_COLUMNS = f"{_SELECT_SUMMARY_COLUMNS}, result_json"

_TARGET_METADATA_COLUMNS: tuple[str, ...] = (
    "target_project_id",
    "target_layer_id",
    "target_layer_name",
)


def _row_to_record(row: sqlite3.Row | tuple, *, include_result: bool) -> JobRecord:
    return JobRecord(
        job_id=str(row[0]),
        user_id=str(row[1]),
        idempotency_key=str(row[2]),
        status=str(row[3]),
        mode=str(row[4]),
        aspect_ratio=str(row[5]),
        prompt_preview=str(row[6]),
        style_preset=str(row[7]) if row[7] is not None else None,
        has_upload=bool(row[8]),
        created_at=str(row[9]),
        updated_at=str(row[10]),
        started_at=str(row[11]) if row[11] is not None else None,
        completed_at=str(row[12]) if row[12] is not None else None,
        expires_at=str(row[13]),
        duration_ms=int(row[14]) if row[14] is not None else None,
        layer_count=int(row[15]) if row[15] is not None else None,
        error_code=str(row[16]) if row[16] is not None else None,
        error_message=str(row[17]) if row[17] is not None else None,
        target_project_id=str(row[18]) if row[18] is not None else None,
        target_layer_id=str(row[19]) if row[19] is not None else None,
        target_layer_name=str(row[20]) if row[20] is not None else None,
        result_json=(
            str(row[21]) if include_result and row[21] is not None else None
        ),
    )


class SqliteJobStore:
    """Owner-only SQLite job store with idempotency, TTL cleanup, and crash recovery."""

    def __init__(
        self,
        *,
        db_path: str,
        ttl_seconds: int = DEFAULT_JOB_TTL_SECONDS,
        max_active_per_user: int = MAX_ACTIVE_JOBS_PER_USER,
        max_active_global: int = MAX_ACTIVE_JOBS_GLOBAL,
        now_fn: Callable[[], datetime] | None = None,
    ) -> None:
        self.db_path = db_path.strip() if isinstance(db_path, str) else ""
        self.ttl_seconds = max(
            MIN_JOB_TTL_SECONDS, min(MAX_JOB_TTL_SECONDS, int(ttl_seconds))
        )
        self.max_active_per_user = max(1, int(max_active_per_user))
        self.max_active_global = max(1, int(max_active_global))
        self._now_fn = now_fn or (lambda: datetime.now(timezone.utc))
        self._submit_lock = threading.Lock()
        self._initialized = False

        if self.db_path:
            try:
                self._ensure_schema_and_recover()
            except JobStoreConfigError:
                # Fail closed at request time rather than crashing app startup
                self._initialized = False

    def _current_utc(self) -> datetime:
        dt = self._now_fn()
        if dt.tzinfo is None:
            return dt.replace(tzinfo=timezone.utc)
        return dt.astimezone(timezone.utc)

    @staticmethod
    def _format_utc(dt: datetime) -> str:
        return dt.strftime("%Y-%m-%dT%H:%M:%SZ")

    def _connect(self) -> sqlite3.Connection:
        if not self.db_path or self.db_path == ":memory:":
            raise JobStoreConfigError("Job database path is not configured")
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
            raise JobStoreConfigError("Job database is unavailable") from exc

    def _ensure_schema_and_recover(self) -> None:
        now_iso = self._format_utc(self._current_utc())
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS generate_jobs (
                    job_id TEXT PRIMARY KEY,
                    user_id TEXT NOT NULL,
                    idempotency_key TEXT NOT NULL,
                    status TEXT NOT NULL,
                    mode TEXT NOT NULL,
                    aspect_ratio TEXT NOT NULL,
                    prompt_preview TEXT NOT NULL,
                    style_preset TEXT,
                    has_upload INTEGER NOT NULL DEFAULT 0,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL,
                    started_at TEXT,
                    completed_at TEXT,
                    expires_at TEXT NOT NULL,
                    duration_ms INTEGER,
                    layer_count INTEGER,
                    error_code TEXT,
                    error_message TEXT,
                    target_project_id TEXT,
                    target_layer_id TEXT,
                    target_layer_name TEXT,
                    result_json TEXT,
                    UNIQUE(user_id, idempotency_key)
                )
                """
            )
            # Idempotently add B6 layer-targeting columns to existing B5 SQLite files
            existing_columns = {
                str(col_row[1])
                for col_row in conn.execute("PRAGMA table_info(generate_jobs)").fetchall()
            }
            for col_name in _TARGET_METADATA_COLUMNS:
                if col_name not in existing_columns:
                    conn.execute(
                        f"ALTER TABLE generate_jobs ADD COLUMN {col_name} TEXT"
                    )
            conn.execute(
                """
                CREATE INDEX IF NOT EXISTS idx_generate_jobs_user_created
                ON generate_jobs (user_id, created_at DESC)
                """
            )
            conn.execute(
                """
                CREATE INDEX IF NOT EXISTS idx_generate_jobs_expires_at
                ON generate_jobs (expires_at)
                """
            )
            conn.execute(
                """
                CREATE INDEX IF NOT EXISTS idx_generate_jobs_status_user
                ON generate_jobs (status, user_id)
                """
            )
            # Purge expired rows on startup
            conn.execute(
                "DELETE FROM generate_jobs WHERE expires_at <= ?",
                (now_iso,),
            )
            # Recover any interrupted jobs from a prior process without retrying Vertex
            conn.execute(
                """
                UPDATE generate_jobs
                SET status = 'failed',
                    error_code = ?,
                    error_message = ?,
                    completed_at = COALESCE(completed_at, ?),
                    updated_at = ?,
                    result_json = NULL
                WHERE status IN ('queued', 'running')
                """,
                (
                    INTERRUPTED_ERROR_CODE,
                    INTERRUPTED_ERROR_MESSAGE,
                    now_iso,
                    now_iso,
                ),
            )
            conn.execute("COMMIT")
            self._initialized = True
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise JobStoreConfigError("Job database initialization failed") from exc
        finally:
            conn.close()

    def _ensure_ready(self) -> None:
        if not self._initialized:
            self._ensure_schema_and_recover()

    def purge_expired(self) -> int:
        """Delete all expired job rows (`expires_at <= now_utc`)."""
        self._ensure_ready()
        now_iso = self._format_utc(self._current_utc())
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            cursor = conn.execute(
                "DELETE FROM generate_jobs WHERE expires_at <= ?",
                (now_iso,),
            )
            deleted = cursor.rowcount if cursor.rowcount is not None else 0
            conn.execute("COMMIT")
            return deleted
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise JobStoreConfigError("Job cleanup transaction failed") from exc
        finally:
            conn.close()

    def create_or_get_job(
        self,
        *,
        user_id: str,
        idempotency_key: str,
        mode: str,
        aspect_ratio: str,
        prompt_preview: str,
        style_preset: str | None,
        has_upload: bool,
        reserve_quota_fn: Callable[[], _T],
        target_project_id: str | None = None,
        target_layer_id: str | None = None,
        target_layer_name: str | None = None,
    ) -> tuple[JobRecord, _T | None, bool]:
        """Atomically enforce idempotency and concurrency limits, debit quota, and create a queued job.

        Returns `(job_record, quota_result_or_none, created_new)`:
        - If an existing non-expired job matches `(user_id, idempotency_key)`,
          returns `(existing_job, None, False)` without calling `reserve_quota_fn`.
        - If active job limits (`<= 2` per user, `<= 8` globally) are exceeded,
          raises `JobConcurrencyLimitError` without calling `reserve_quota_fn`.
        - Otherwise calls `reserve_quota_fn()` and persists the new `queued` row,
          returning `(new_job, quota_result, True)`.
        """
        self._ensure_ready()

        with self._submit_lock:
            now = self._current_utc()
            now_iso = self._format_utc(now)
            expires_iso = self._format_utc(now + timedelta(seconds=self.ttl_seconds))

            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                # Purge expired rows so expired idempotency keys can be cleanly reused
                conn.execute(
                    "DELETE FROM generate_jobs WHERE expires_at <= ?",
                    (now_iso,),
                )
                existing_row = conn.execute(
                    f"""
                    SELECT {_SELECT_SUMMARY_COLUMNS}
                    FROM generate_jobs
                    WHERE user_id = ? AND idempotency_key = ? AND expires_at > ?
                    """,
                    (user_id, idempotency_key, now_iso),
                ).fetchone()
                if existing_row is not None:
                    conn.execute("COMMIT")
                    return (
                        _row_to_record(existing_row, include_result=False),
                        None,
                        False,
                    )

                user_active = int(
                    conn.execute(
                        """
                        SELECT COUNT(*)
                        FROM generate_jobs
                        WHERE user_id = ? AND status IN ('queued', 'running')
                        """,
                        (user_id,),
                    ).fetchone()[0]
                )
                if user_active >= self.max_active_per_user:
                    conn.execute("ROLLBACK")
                    raise JobConcurrencyLimitError(
                        "You already have too many generations in progress. Please wait for one to finish."
                    )

                global_active = int(
                    conn.execute(
                        """
                        SELECT COUNT(*)
                        FROM generate_jobs
                        WHERE status IN ('queued', 'running')
                        """
                    ).fetchone()[0]
                )
                if global_active >= self.max_active_global:
                    conn.execute("ROLLBACK")
                    raise JobConcurrencyLimitError(
                        "Generation queue is temporarily busy. Please try again shortly."
                    )
                conn.execute("COMMIT")
            except (JobConcurrencyLimitError, JobStoreConfigError):
                raise
            except sqlite3.Error as exc:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                raise JobStoreConfigError("Job pre-check transaction failed") from exc
            finally:
                conn.close()

            # Debit quota atomically BEFORE inserting the queued job
            quota_result = reserve_quota_fn()

            job_id = f"job_{secrets.token_hex(16)}"
            conn = self._connect()
            try:
                conn.execute("BEGIN IMMEDIATE")
                conn.execute(
                    """
                    INSERT INTO generate_jobs (
                        job_id, user_id, idempotency_key, status, mode, aspect_ratio,
                        prompt_preview, style_preset, has_upload,
                        created_at, updated_at, started_at, completed_at, expires_at,
                        duration_ms, layer_count, error_code, error_message,
                        target_project_id, target_layer_id, target_layer_name, result_json
                    )
                    VALUES (?, ?, ?, 'queued', ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, NULL, NULL, NULL, NULL, ?, ?, ?, NULL)
                    """,
                    (
                        job_id,
                        user_id,
                        idempotency_key,
                        mode,
                        aspect_ratio,
                        prompt_preview,
                        style_preset,
                        1 if has_upload else 0,
                        now_iso,
                        now_iso,
                        expires_iso,
                        target_project_id,
                        target_layer_id,
                        target_layer_name,
                    ),
                )
                conn.execute("COMMIT")
            except sqlite3.IntegrityError:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                # Defensive fallback if another process inserted the same key concurrently
                row = conn.execute(
                    f"""
                    SELECT {_SELECT_SUMMARY_COLUMNS}
                    FROM generate_jobs
                    WHERE user_id = ? AND idempotency_key = ? AND expires_at > ?
                    """,
                    (user_id, idempotency_key, now_iso),
                ).fetchone()
                if row is not None:
                    return (_row_to_record(row, include_result=False), None, False)
                raise JobStoreConfigError("Failed to persist generation job")
            except sqlite3.Error as exc:
                try:
                    conn.execute("ROLLBACK")
                except sqlite3.Error:
                    pass
                raise JobStoreConfigError("Job insert transaction failed") from exc
            finally:
                conn.close()

            record = JobRecord(
                job_id=job_id,
                user_id=user_id,
                idempotency_key=idempotency_key,
                status="queued",
                mode=mode,
                aspect_ratio=aspect_ratio,
                prompt_preview=prompt_preview,
                style_preset=style_preset,
                has_upload=has_upload,
                created_at=now_iso,
                updated_at=now_iso,
                started_at=None,
                completed_at=None,
                expires_at=expires_iso,
                duration_ms=None,
                layer_count=None,
                error_code=None,
                error_message=None,
                target_project_id=target_project_id,
                target_layer_id=target_layer_id,
                target_layer_name=target_layer_name,
                result_json=None,
            )
            return (record, quota_result, True)

    def mark_running(self, *, job_id: str, user_id: str) -> None:
        self._ensure_ready()
        now_iso = self._format_utc(self._current_utc())
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute(
                """
                UPDATE generate_jobs
                SET status = 'running',
                    started_at = COALESCE(started_at, ?),
                    updated_at = ?
                WHERE job_id = ? AND user_id = ? AND status = 'queued'
                """,
                (now_iso, now_iso, job_id, user_id),
            )
            conn.execute("COMMIT")
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise JobStoreConfigError("Failed to update job to running") from exc
        finally:
            conn.close()

    def mark_succeeded(
        self,
        *,
        job_id: str,
        user_id: str,
        result_json: str,
        duration_ms: int,
        layer_count: int,
    ) -> None:
        self._ensure_ready()
        now_iso = self._format_utc(self._current_utc())
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute(
                """
                UPDATE generate_jobs
                SET status = 'succeeded',
                    completed_at = ?,
                    updated_at = ?,
                    duration_ms = ?,
                    layer_count = ?,
                    error_code = NULL,
                    error_message = NULL,
                    result_json = ?
                WHERE job_id = ? AND user_id = ? AND status IN ('queued', 'running')
                """,
                (
                    now_iso,
                    now_iso,
                    max(0, int(duration_ms)),
                    max(0, int(layer_count)),
                    result_json,
                    job_id,
                    user_id,
                ),
            )
            conn.execute("COMMIT")
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise JobStoreConfigError("Failed to persist succeeded job") from exc
        finally:
            conn.close()

    def mark_failed(
        self,
        *,
        job_id: str,
        user_id: str,
        error_code: str,
        error_message: str,
        duration_ms: int | None = None,
    ) -> None:
        self._ensure_ready()
        now_iso = self._format_utc(self._current_utc())
        safe_duration = max(0, int(duration_ms)) if duration_ms is not None else None
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute(
                """
                UPDATE generate_jobs
                SET status = 'failed',
                    completed_at = ?,
                    updated_at = ?,
                    duration_ms = COALESCE(?, duration_ms),
                    error_code = ?,
                    error_message = ?,
                    result_json = NULL
                WHERE job_id = ? AND user_id = ? AND status IN ('queued', 'running')
                """,
                (
                    now_iso,
                    now_iso,
                    safe_duration,
                    error_code,
                    error_message,
                    job_id,
                    user_id,
                ),
            )
            conn.execute("COMMIT")
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise JobStoreConfigError("Failed to persist failed job") from exc
        finally:
            conn.close()

    def list_jobs(
        self, *, user_id: str, limit: int = MAX_JOBS_LIST_LIMIT
    ) -> list[JobRecord]:
        """Purge expired rows and return up to `limit` owner-only job summaries (newest first)."""
        self._ensure_ready()
        capped_limit = max(1, min(MAX_JOBS_LIST_LIMIT, int(limit)))
        now_iso = self._format_utc(self._current_utc())
        conn = self._connect()
        try:
            conn.execute("BEGIN IMMEDIATE")
            conn.execute(
                "DELETE FROM generate_jobs WHERE expires_at <= ?",
                (now_iso,),
            )
            rows = conn.execute(
                f"""
                SELECT {_SELECT_SUMMARY_COLUMNS}
                FROM generate_jobs
                WHERE user_id = ? AND expires_at > ?
                ORDER BY created_at DESC, rowid DESC
                LIMIT ?
                """,
                (user_id, now_iso, capped_limit),
            ).fetchall()
            conn.execute("COMMIT")
            return [_row_to_record(row, include_result=False) for row in rows]
        except sqlite3.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except sqlite3.Error:
                pass
            raise JobStoreConfigError("Failed to list generation jobs") from exc
        finally:
            conn.close()

    def get_job(self, *, job_id: str, user_id: str) -> JobRecord | None:
        """Fetch an owner-only non-expired job detail record, or `None` if missing/expired/other owner."""
        self._ensure_ready()
        now_iso = self._format_utc(self._current_utc())
        conn = self._connect()
        try:
            row = conn.execute(
                f"""
                SELECT {_SELECT_DETAIL_COLUMNS}
                FROM generate_jobs
                WHERE job_id = ? AND user_id = ? AND expires_at > ?
                """,
                (job_id, user_id, now_iso),
            ).fetchone()
            if row is None:
                return None
            return _row_to_record(row, include_result=True)
        except sqlite3.Error as exc:
            raise JobStoreConfigError("Failed to fetch generation job") from exc
        finally:
            conn.close()
