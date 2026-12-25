"""Configuration loading and validation for the Peel Studio web gateway."""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path
from typing import Mapping
from urllib.parse import urlsplit


class ConfigError(ValueError):
    """Raised when required gateway configuration is missing or invalid."""


def _require_non_empty(env: Mapping[str, str], name: str) -> str:
    raw = env.get(name, "").strip()
    if not raw:
        raise ConfigError(f"Missing required environment variable: {name}")
    return raw


def _validate_public_origin(raw: str) -> str:
    if raw.endswith("/"):
        raise ConfigError("PUBLIC_ORIGIN must not have a trailing slash")
    if any(ch.isspace() for ch in raw):
        raise ConfigError("PUBLIC_ORIGIN must not contain whitespace")
    parsed = urlsplit(raw)
    if parsed.scheme not in ("https", "http"):
        raise ConfigError("PUBLIC_ORIGIN must use https or http scheme")
    if not parsed.netloc or not parsed.hostname:
        raise ConfigError("PUBLIC_ORIGIN must include a valid host")
    if parsed.username is not None or parsed.password is not None:
        raise ConfigError("PUBLIC_ORIGIN must not contain userinfo")
    if parsed.path or parsed.query or parsed.fragment:
        raise ConfigError("PUBLIC_ORIGIN must contain only scheme and host[:port]")
    return f"{parsed.scheme}://{parsed.netloc}"


def _parse_allowed_emails(raw: str) -> frozenset[str]:
    emails: set[str] = set()
    for part in raw.split(","):
        normalized = part.strip().lower()
        if not normalized:
            continue
        if "@" not in normalized or normalized.startswith("@") or normalized.endswith("@"):
            raise ConfigError("GOOGLE_ALLOWED_EMAILS contains an invalid email entry")
        emails.add(normalized)
    if not emails:
        raise ConfigError("GOOGLE_ALLOWED_EMAILS must contain at least one email address")
    return frozenset(emails)


def _parse_positive_int(env: Mapping[str, str], name: str, default: int) -> int:
    raw = env.get(name)
    if raw is None or not raw.strip():
        return default
    try:
        value = int(raw.strip())
    except ValueError as exc:
        raise ConfigError(f"{name} must be an integer") from exc
    if value <= 0:
        raise ConfigError(f"{name} must be greater than 0")
    return value


@dataclass(frozen=True)
class SiteConfig:
    """Validated immutable configuration for the site gateway."""

    public_origin: str
    google_client_id: str
    google_allowed_emails: frozenset[str]
    contact_email: str
    data_dir: Path = Path("/data")
    public_dir: Path = Path("/srv/site/public")
    studio_dir: Path = Path("/srv/site/studio")
    session_ttl_seconds: int = 2592000  # 30 days
    nonce_ttl_seconds: int = 300
    nonce_max_entries: int = 2048
    max_body_bytes: int = 16384
    auth_rate_limit_max_requests: int = 20
    auth_rate_limit_window_seconds: int = 60

    @classmethod
    def from_env(cls, env: Mapping[str, str] | None = None) -> SiteConfig:
        source = os.environ if env is None else env
        public_origin = _validate_public_origin(_require_non_empty(source, "PUBLIC_ORIGIN"))
        google_client_id = _require_non_empty(source, "GOOGLE_CLIENT_ID")
        google_allowed_emails = _parse_allowed_emails(
            _require_non_empty(source, "GOOGLE_ALLOWED_EMAILS")
        )
        contact_email = _require_non_empty(source, "CONTACT_EMAIL")

        data_dir = Path(source.get("SITE_DATA_DIR", "/data").strip() or "/data")
        public_dir = Path(
            source.get("SITE_PUBLIC_DIR", "/srv/site/public").strip() or "/srv/site/public"
        )
        studio_dir = Path(
            source.get("SITE_STUDIO_DIR", "/srv/site/studio").strip() or "/srv/site/studio"
        )

        return cls(
            public_origin=public_origin,
            google_client_id=google_client_id,
            google_allowed_emails=google_allowed_emails,
            contact_email=contact_email,
            data_dir=data_dir,
            public_dir=public_dir,
            studio_dir=studio_dir,
            session_ttl_seconds=_parse_positive_int(source, "SESSION_TTL_SECONDS", 2592000),
            nonce_ttl_seconds=_parse_positive_int(source, "NONCE_TTL_SECONDS", 300),
            nonce_max_entries=_parse_positive_int(source, "NONCE_MAX_ENTRIES", 2048),
            max_body_bytes=_parse_positive_int(source, "MAX_BODY_BYTES", 16384),
            auth_rate_limit_max_requests=_parse_positive_int(
                source, "AUTH_RATE_LIMIT_MAX_REQUESTS", 20
            ),
            auth_rate_limit_window_seconds=_parse_positive_int(
                source, "AUTH_RATE_LIMIT_WINDOW_SECONDS", 60
            ),
        )
