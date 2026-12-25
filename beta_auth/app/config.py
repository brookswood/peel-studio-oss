"""Environment-based configuration for the standalone Peel Studio Beta Auth service.

Contains zero Google, Vertex, AI, storage, or project configuration.
Apple issuer and JWKS URL are fixed constants and are never user-supplied.
"""

from __future__ import annotations

import os
from dataclasses import dataclass

from app.security import is_valid_password_hash

# Fixed Apple identity constants — NEVER configurable from environment or request input.
APPLE_ISSUER = "https://appleid.apple.com"
APPLE_JWKS_URL = "https://appleid.apple.com/auth/keys"

DEFAULT_APPLE_BUNDLE_ID = "com.peelstudio.app"
MIN_SESSION_SECRET_LENGTH = 32


def _parse_int_env(name: str, default: int, *, minimum: int = 1) -> int:
    raw = os.getenv(name, "").strip()
    if not raw:
        return default
    try:
        value = int(raw)
    except ValueError:
        return default
    return max(minimum, value)


def _parse_float_env(name: str, default: float, *, minimum: float = 0.5) -> float:
    raw = os.getenv(name, "").strip()
    if not raw:
        return default
    try:
        value = float(raw)
    except ValueError:
        return default
    return max(minimum, value)


def _parse_csv_set(raw: str) -> frozenset[str]:
    return frozenset(part.strip() for part in raw.split(",") if part.strip())


@dataclass(frozen=True)
class Settings:
    """Immutable runtime settings loaded from environment variables."""

    session_secret: str
    review_password_hash: str
    apple_bundle_id: str = DEFAULT_APPLE_BUNDLE_ID
    apple_session_ttl_seconds: int = 2592000
    review_session_ttl_seconds: int = 14400
    challenge_ttl_seconds: int = 300
    challenge_max_entries: int = 2048
    revocation_max_entries: int = 10000
    rate_limit_window_seconds: int = 60
    rate_limit_per_ip_max: int = 20
    rate_limit_global_max: int = 200
    max_body_bytes: int = 16384
    trusted_proxy_ips: frozenset[str] = frozenset()
    apple_jwks_ttl_seconds: int = 3600
    apple_jwks_timeout_seconds: float = 5.0
    apple_jwks_refresh_cooldown_seconds: int = 30
    apple_iat_max_skew_seconds: int = 60

    @property
    def is_session_configured(self) -> bool:
        return bool(
            self.session_secret
            and len(self.session_secret) >= MIN_SESSION_SECRET_LENGTH
        )

    @property
    def is_review_login_configured(self) -> bool:
        return self.is_session_configured and is_valid_password_hash(
            self.review_password_hash
        )

    @classmethod
    def from_env(cls) -> "Settings":
        return cls(
            session_secret=os.getenv("PEEL_SESSION_SECRET", "").strip(),
            review_password_hash=os.getenv("PEEL_REVIEW_PASSWORD_HASH", "").strip(),
            apple_bundle_id=(
                os.getenv("PEEL_APPLE_BUNDLE_ID", DEFAULT_APPLE_BUNDLE_ID).strip()
                or DEFAULT_APPLE_BUNDLE_ID
            ),
            apple_session_ttl_seconds=_parse_int_env(
                "PEEL_APPLE_SESSION_TTL_SECONDS", 2592000, minimum=60
            ),
            review_session_ttl_seconds=_parse_int_env(
                "PEEL_REVIEW_SESSION_TTL_SECONDS", 14400, minimum=60
            ),
            challenge_ttl_seconds=_parse_int_env(
                "PEEL_CHALLENGE_TTL_SECONDS", 300, minimum=30
            ),
            challenge_max_entries=_parse_int_env(
                "PEEL_CHALLENGE_MAX_ENTRIES", 2048, minimum=16
            ),
            revocation_max_entries=_parse_int_env(
                "PEEL_REVOCATION_MAX_ENTRIES", 10000, minimum=64
            ),
            rate_limit_window_seconds=_parse_int_env(
                "PEEL_RATE_LIMIT_WINDOW_SECONDS", 60, minimum=1
            ),
            rate_limit_per_ip_max=_parse_int_env(
                "PEEL_RATE_LIMIT_PER_IP_MAX", 20, minimum=1
            ),
            rate_limit_global_max=_parse_int_env(
                "PEEL_RATE_LIMIT_GLOBAL_MAX", 200, minimum=1
            ),
            max_body_bytes=_parse_int_env(
                "PEEL_MAX_BODY_BYTES", 16384, minimum=1024
            ),
            trusted_proxy_ips=_parse_csv_set(
                os.getenv("PEEL_TRUSTED_PROXY_IPS", "")
            ),
            apple_jwks_ttl_seconds=_parse_int_env(
                "PEEL_APPLE_JWKS_TTL_SECONDS", 3600, minimum=60
            ),
            apple_jwks_timeout_seconds=_parse_float_env(
                "PEEL_APPLE_JWKS_TIMEOUT_SECONDS", 5.0, minimum=1.0
            ),
            apple_jwks_refresh_cooldown_seconds=_parse_int_env(
                "PEEL_APPLE_JWKS_REFRESH_COOLDOWN_SECONDS", 30, minimum=1
            ),
            apple_iat_max_skew_seconds=_parse_int_env(
                "PEEL_APPLE_IAT_MAX_SKEW_SECONDS", 60, minimum=0
            ),
        )
