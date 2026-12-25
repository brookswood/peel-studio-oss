"""Peel Studio FastAPI application entrypoint with safe structured logging."""

from __future__ import annotations

from contextlib import asynccontextmanager
import logging
import re
from collections.abc import AsyncIterator

import httpx
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from app.config import Settings
from app.google_auth import GoogleTokenVerifier, RealGoogleTokenVerifier
from app.job_runner import BackgroundJobRunner
from app.job_store import SqliteJobStore
from app.quota import OptionBQuotaGuard
from app.quota_store import SqliteQuotaStore
from app.routes.auth import router as auth_router
from app.routes.generate import router as generate_router
from app.routes.projects import ProjectStore, router as projects_router
from app.security import SessionManager, SlidingWindowRateLimiter
from app.vertex_client import VertexGenerateClient

_SENSITIVE_PATTERNS = (
    re.compile(r"(Bearer\s+)[A-Za-z0-9\-._~+/]+=*", re.IGNORECASE),
    re.compile(r"\bya29\.[A-Za-z0-9\-._~+/]+=*"),
    re.compile(r"(\$argon2id\$[^\s\"']+)", re.IGNORECASE),
    re.compile(r"(scrypt\$\d+\$\d+\$\d+\$[^\s\"']+)", re.IGNORECASE),
    re.compile(
        r"((?:password|id_token|access_token|authorization|session_secret)\s*[:=]\s*)[^\s,;\"']+",
        re.IGNORECASE,
    ),
)


class CredentialRedactingFilter(logging.Filter):
    """Defense-in-depth log filter ensuring credentials/tokens never reach logs."""

    def filter(self, record: logging.LogRecord) -> bool:
        message = record.getMessage()
        redacted = message
        for pattern in _SENSITIVE_PATTERNS:
            redacted = pattern.sub(
                r"\1[REDACTED]" if pattern.groups else "[REDACTED]", redacted
            )
        if redacted != message:
            record.msg = redacted
            record.args = ()
        return True


def configure_safe_logging() -> None:
    app_logger = logging.getLogger("peel_studio")
    if not any(isinstance(f, CredentialRedactingFilter) for f in app_logger.filters):
        app_logger.addFilter(CredentialRedactingFilter())
    if not app_logger.handlers:
        handler = logging.StreamHandler()
        handler.setFormatter(
            logging.Formatter("%(asctime)s %(levelname)s %(name)s %(message)s")
        )
        handler.addFilter(CredentialRedactingFilter())
        app_logger.addHandler(handler)
    app_logger.setLevel(logging.INFO)


def create_app(
    *,
    settings: Settings | None = None,
    google_verifier: GoogleTokenVerifier | None = None,
    session_manager: SessionManager | None = None,
    rate_limiter: SlidingWindowRateLimiter | None = None,
    quota_guard: OptionBQuotaGuard | SqliteQuotaStore | None = None,
    job_store: SqliteJobStore | None = None,
    job_runner: BackgroundJobRunner | None = None,
    project_store: ProjectStore | None = None,
    vertex_client: VertexGenerateClient | None = None,
    vertex_transport: httpx.BaseTransport | None = None,
) -> FastAPI:
    """Create and configure the Peel Studio FastAPI application."""
    configure_safe_logging()
    resolved_settings = settings or Settings.from_env()

    resolved_job_runner = job_runner or BackgroundJobRunner()

    @asynccontextmanager
    async def lifespan(_app: FastAPI) -> AsyncIterator[None]:
        try:
            yield
        finally:
            resolved_job_runner.shutdown(wait=True)

    application = FastAPI(
        title="Peel Studio API",
        version="0.1.0",
        description="Authentication, tenant isolation, AI generation, and quota service for Peel Studio.",
        lifespan=lifespan,
    )

    application.add_middleware(
        CORSMiddleware,
        allow_origins=list(resolved_settings.cors_origins),
        allow_credentials=True,
        allow_methods=["GET", "POST", "DELETE", "OPTIONS"],
        allow_headers=["Authorization", "Content-Type", "Idempotency-Key"],
    )

    if quota_guard is not None:
        resolved_quota_guard: OptionBQuotaGuard | SqliteQuotaStore = quota_guard
    elif resolved_settings.ai_quota_db_path:
        resolved_quota_guard = SqliteQuotaStore(
            db_path=resolved_settings.ai_quota_db_path,
            unit_price_usd=resolved_settings.ai_unit_price_usd,
            gcp_monthly_baseline_usd=resolved_settings.gcp_monthly_baseline_usd,
        )
    else:
        resolved_quota_guard = OptionBQuotaGuard(
            unit_price_usd=resolved_settings.ai_unit_price_usd,
            gcp_monthly_baseline_usd=resolved_settings.gcp_monthly_baseline_usd or 0.0,
        )

    if job_store is not None:
        resolved_job_store: SqliteJobStore | None = job_store
    elif resolved_settings.ai_quota_db_path:
        resolved_job_store = SqliteJobStore(
            db_path=resolved_settings.ai_quota_db_path,
            ttl_seconds=resolved_settings.job_ttl_seconds,
        )
    else:
        resolved_job_store = None

    application.state.settings = resolved_settings
    application.state.google_verifier = google_verifier or RealGoogleTokenVerifier()
    application.state.session_manager = session_manager or SessionManager()
    application.state.rate_limiter = rate_limiter or SlidingWindowRateLimiter(
        max_attempts=resolved_settings.rate_limit_max_attempts,
        window_seconds=resolved_settings.rate_limit_window_seconds,
    )
    application.state.quota_guard = resolved_quota_guard
    application.state.job_store = resolved_job_store
    application.state.job_runner = resolved_job_runner
    application.state.project_store = project_store or ProjectStore()
    application.state.vertex_client = vertex_client
    application.state.vertex_transport = vertex_transport

    application.include_router(auth_router)
    application.include_router(projects_router)
    application.include_router(generate_router)

    @application.get("/healthz", tags=["health"])
    def healthz() -> dict[str, str]:
        return {"status": "ok"}

    return application


app = create_app()
