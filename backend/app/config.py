"""Fail-closed runtime configuration loader for Peel Studio backend.

All secrets and auth configuration are injected strictly via environment variables
(mapped from Secret Manager in Cloud Run). Zero secret defaults are hardcoded.
"""

from __future__ import annotations

import math
import os
from dataclasses import dataclass, field

from app.security import is_valid_password_hash
from app.vertex_client import is_valid_token_command

DEFAULT_REVIEW_USERNAME = "peel-review"
MIN_SESSION_SECRET_LENGTH = 32
DEFAULT_SESSION_TTL_SECONDS = 86400
DEFAULT_JOB_TTL_SECONDS = 86400
MIN_JOB_TTL_SECONDS = 1
MAX_JOB_TTL_SECONDS = 7 * 86400
DEFAULT_RATE_LIMIT_MAX_ATTEMPTS = 5
DEFAULT_RATE_LIMIT_WINDOW_SECONDS = 60
DEFAULT_CORS_ORIGINS = (
    "http://localhost:3000",
    "http://localhost:8080",
    "http://127.0.0.1:3000",
    "http://127.0.0.1:8080",
)


def _parse_csv(raw: str | None, *, lower: bool = False) -> tuple[str, ...]:
    if not raw:
        return ()
    items: list[str] = []
    for part in raw.split(","):
        cleaned = part.strip()
        if lower:
            cleaned = cleaned.lower()
        if cleaned:
            items.append(cleaned)
    return tuple(dict.fromkeys(items))


def _parse_positive_int(raw: str | None, default: int) -> int:
    if raw is None or not raw.strip():
        return default
    try:
        value = int(raw.strip())
    except ValueError:
        return default
    return value if value > 0 else default


def _parse_clamped_int(
    raw: str | None, *, default: int, min_value: int, max_value: int
) -> int:
    parsed = _parse_positive_int(raw, default)
    return max(min_value, min(max_value, parsed))


def _parse_optional_float(raw: str | None) -> float | None:
    if raw is None or not raw.strip():
        return None
    try:
        value = float(raw.strip())
    except ValueError:
        return None
    if not math.isfinite(value):
        return None
    return value


@dataclass(frozen=True)
class Settings:
    """Immutable runtime settings loaded from environment variables."""

    review_username: str = DEFAULT_REVIEW_USERNAME
    review_password_hash: str | None = None
    session_secret: str | None = None
    google_oauth_client_ids: tuple[str, ...] = ()
    beta_allowlist: frozenset[str] = field(default_factory=frozenset)
    session_ttl_seconds: int = DEFAULT_SESSION_TTL_SECONDS
    rate_limit_max_attempts: int = DEFAULT_RATE_LIMIT_MAX_ATTEMPTS
    rate_limit_window_seconds: int = DEFAULT_RATE_LIMIT_WINDOW_SECONDS
    cors_origins: tuple[str, ...] = DEFAULT_CORS_ORIGINS
    ai_unit_price_usd: float | None = None
    gcp_monthly_baseline_usd: float | None = 0.0
    ai_quota_db_path: str | None = None
    vertex_token_command: str | None = None
    trusted_proxy_ips: frozenset[str] = field(default_factory=frozenset)
    job_ttl_seconds: int = DEFAULT_JOB_TTL_SECONDS

    @property
    def is_session_configured(self) -> bool:
        return bool(
            self.session_secret
            and len(self.session_secret.strip()) >= MIN_SESSION_SECRET_LENGTH
        )

    @property
    def is_review_auth_configured(self) -> bool:
        return (
            self.is_session_configured
            and bool(self.review_username.strip())
            and bool(self.review_password_hash)
            and is_valid_password_hash(self.review_password_hash)
        )

    @property
    def is_google_auth_configured(self) -> bool:
        return (
            self.is_session_configured
            and len(self.google_oauth_client_ids) > 0
            and len(self.beta_allowlist) > 0
        )

    @property
    def is_ai_unit_price_configured(self) -> bool:
        return (
            self.ai_unit_price_usd is not None
            and math.isfinite(self.ai_unit_price_usd)
            and self.ai_unit_price_usd > 0.0
        )

    @property
    def is_gcp_baseline_configured(self) -> bool:
        return (
            self.gcp_monthly_baseline_usd is not None
            and math.isfinite(self.gcp_monthly_baseline_usd)
            and self.gcp_monthly_baseline_usd >= 0.0
        )

    @property
    def is_generate_configured(self) -> bool:
        return (
            self.is_session_configured
            and self.is_ai_unit_price_configured
            and self.is_gcp_baseline_configured
            and bool(self.ai_quota_db_path and self.ai_quota_db_path.strip())
            and is_valid_token_command(self.vertex_token_command)
        )

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> "Settings":
        source = os.environ if env is None else env

        review_username = (
            source.get("PEEL_REVIEW_USERNAME", DEFAULT_REVIEW_USERNAME).strip()
            or DEFAULT_REVIEW_USERNAME
        )
        review_password_hash = source.get("PEEL_REVIEW_PASSWORD_HASH")
        if review_password_hash is not None:
            review_password_hash = review_password_hash.strip() or None

        session_secret = source.get("PEEL_SESSION_SECRET")
        if session_secret is not None:
            session_secret = session_secret.strip() or None

        google_client_ids = _parse_csv(source.get("GOOGLE_OAUTH_CLIENT_IDS"))
        beta_allowlist = frozenset(
            _parse_csv(source.get("PEEL_BETA_ALLOWLIST"), lower=True)
        )

        cors_raw = source.get("PEEL_CORS_ORIGINS")
        cors_origins = (
            _parse_csv(cors_raw)
            if cors_raw is not None and cors_raw.strip()
            else DEFAULT_CORS_ORIGINS
        )

        ai_unit_price = _parse_optional_float(source.get("PEEL_AI_UNIT_PRICE_USD"))
        baseline_parsed = _parse_optional_float(source.get("PEEL_GCP_BASELINE_USD"))
        gcp_baseline = (
            baseline_parsed
            if baseline_parsed is not None and baseline_parsed >= 0.0
            else None
        )

        ai_quota_db_raw = source.get("PEEL_AI_QUOTA_DB")
        ai_quota_db_path = (
            ai_quota_db_raw.strip()
            if ai_quota_db_raw is not None and ai_quota_db_raw.strip()
            else None
        )

        # Preserve spaces inside executable paths verbatim; only treat empty/whitespace as None
        token_cmd_raw = source.get("PEEL_VERTEX_TOKEN_COMMAND")
        vertex_token_command = (
            token_cmd_raw
            if token_cmd_raw is not None and token_cmd_raw.strip()
            else None
        )

        trusted_proxy_ips = frozenset(_parse_csv(source.get("PEEL_TRUSTED_PROXY_IPS")))

        return cls(
            review_username=review_username,
            review_password_hash=review_password_hash,
            session_secret=session_secret,
            google_oauth_client_ids=google_client_ids,
            beta_allowlist=beta_allowlist,
            session_ttl_seconds=_parse_positive_int(
                source.get("PEEL_SESSION_TTL_SECONDS"), DEFAULT_SESSION_TTL_SECONDS
            ),
            rate_limit_max_attempts=_parse_positive_int(
                source.get("PEEL_RATE_LIMIT_MAX_ATTEMPTS"),
                DEFAULT_RATE_LIMIT_MAX_ATTEMPTS,
            ),
            rate_limit_window_seconds=_parse_positive_int(
                source.get("PEEL_RATE_LIMIT_WINDOW_SECONDS"),
                DEFAULT_RATE_LIMIT_WINDOW_SECONDS,
            ),
            cors_origins=cors_origins,
            ai_unit_price_usd=ai_unit_price,
            gcp_monthly_baseline_usd=gcp_baseline,
            ai_quota_db_path=ai_quota_db_path,
            vertex_token_command=vertex_token_command,
            trusted_proxy_ips=trusted_proxy_ips,
            job_ttl_seconds=_parse_clamped_int(
                source.get("PEEL_JOB_TTL_SECONDS"),
                default=DEFAULT_JOB_TTL_SECONDS,
                min_value=MIN_JOB_TTL_SECONDS,
                max_value=MAX_JOB_TTL_SECONDS,
            ),
        )
