"""Authentication, session, and quota status endpoints for Peel Studio.

Implements the founder-mandated username-first sign-in flow:
1. Reserved App Review login (`peel-review`, trimmed) backed by a strong salted
   server-only password hash, constant-time verification, rate limiting, and an
   isolated non-admin demo tenant.
2. Real Google ID token verification + beta allowlist enforcement for all other
   users (never trusting client-supplied username/email strings; zero email
   enumeration).
3. Fail-closed 503 responses whenever required secrets/configuration are missing.
"""

from __future__ import annotations

import hashlib
import logging
from datetime import datetime, timezone

from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, ConfigDict, Field

from app.config import Settings
from app.google_auth import GoogleTokenVerificationError, GoogleTokenVerifier
from app.quota import OptionBQuotaGuard
from app.quota_store import SqliteQuotaStore
from app.security import (
    SessionClaims,
    SessionError,
    SessionManager,
    SlidingWindowRateLimiter,
    constant_time_equals,
    dummy_password_work,
    verify_password,
)
from app.vertex_client import is_valid_token_command

logger = logging.getLogger("peel_studio.auth")

router = APIRouter(prefix="/api/v1", tags=["auth"])

DEMO_USER_ID = "demo-apple-review"
DEMO_TENANT_ID = "demo-apple-review"
DEMO_ROLE = "reviewer_demo"
DEMO_DISPLAY_NAME = "App Review Demo"


class ReviewLoginRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    username: str = Field(..., min_length=1, max_length=128)
    password: str = Field(..., min_length=1, max_length=256)


class GoogleLoginRequest(BaseModel):
    """Client-supplied username/email fields are intentionally ignored."""

    model_config = ConfigDict(extra="ignore")

    id_token: str = Field(..., min_length=1, max_length=8192)


class SessionInfoResponse(BaseModel):
    user_id: str
    tenant_id: str
    role: str
    is_admin: bool
    auth_provider: str
    display_name: str
    email: str | None = None
    expires_at: str


class AuthTokenResponse(BaseModel):
    access_token: str
    token_type: str = "bearer"
    expires_at: str
    session: SessionInfoResponse


class LogoutResponse(BaseModel):
    status: str = "logged_out"


class QuotaStatusResponse(BaseModel):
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


def _get_settings(request: Request) -> Settings:
    return request.app.state.settings


def _get_session_manager(request: Request) -> SessionManager:
    return request.app.state.session_manager


def _get_rate_limiter(request: Request) -> SlidingWindowRateLimiter:
    return request.app.state.rate_limiter


def _get_google_verifier(request: Request) -> GoogleTokenVerifier:
    return request.app.state.google_verifier


def _get_quota_guard(request: Request) -> OptionBQuotaGuard:
    return request.app.state.quota_guard


def _client_ip(request: Request, trusted_proxy_ips: frozenset[str]) -> str:
    """Resolve client IP without trusting X-Forwarded-For from untrusted peers.

    Defaults strictly to the socket peer IP (`request.client.host`). Only honors
    `X-Forwarded-For` when `PEEL_TRUSTED_PROXY_IPS` is configured AND the peer IP
    is in that trusted allowlist, selecting the rightmost non-trusted IP.
    """
    peer_ip = (
        request.client.host
        if (request.client and request.client.host)
        else "unknown"
    )
    if not trusted_proxy_ips or peer_ip not in trusted_proxy_ips:
        return peer_ip

    forwarded = request.headers.get("x-forwarded-for", "")
    if forwarded:
        chain = [part.strip() for part in forwarded.split(",") if part.strip()]
        for ip in reversed(chain):
            if ip not in trusted_proxy_ips:
                return ip

    return peer_ip


def _format_utc(epoch_seconds: int) -> str:
    return datetime.fromtimestamp(epoch_seconds, tz=timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )


def _claims_to_response(claims: SessionClaims) -> SessionInfoResponse:
    return SessionInfoResponse(
        user_id=claims.user_id,
        tenant_id=claims.tenant_id,
        role=claims.role,
        is_admin=claims.is_admin,
        auth_provider=claims.auth_provider,
        display_name=claims.display_name,
        email=claims.email,
        expires_at=_format_utc(claims.exp),
    )


def get_current_session(
    request: Request,
    settings: Settings = Depends(_get_settings),
    session_manager: SessionManager = Depends(_get_session_manager),
) -> SessionClaims:
    """Validate Bearer session token; fail closed (503) if session secret is missing."""
    if not settings.is_session_configured or not settings.session_secret:
        logger.warning("Session validation rejected: auth service not configured")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Auth service not configured",
        )

    auth_header = request.headers.get("authorization", "")
    scheme, _, token = auth_header.partition(" ")
    if scheme.lower() != "bearer" or not token.strip():
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Authentication required",
            headers={"WWW-Authenticate": "Bearer"},
        )

    try:
        return session_manager.verify_token(
            token.strip(), secret=settings.session_secret
        )
    except SessionError:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired session",
            headers={"WWW-Authenticate": "Bearer"},
        )


@router.post("/auth/review-login", response_model=AuthTokenResponse)
def review_login(
    payload: ReviewLoginRequest,
    request: Request,
    settings: Settings = Depends(_get_settings),
    session_manager: SessionManager = Depends(_get_session_manager),
    rate_limiter: SlidingWindowRateLimiter = Depends(_get_rate_limiter),
) -> AuthTokenResponse:
    """Authenticate the reserved App Review demo account (`peel-review`)."""
    if (
        not settings.is_review_auth_configured
        or not settings.review_password_hash
        or not settings.session_secret
    ):
        logger.warning("Review login rejected: auth service not configured")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Auth service not configured",
        )

    normalized_username = payload.username.strip()
    client_ip = _client_ip(request, settings.trusted_proxy_ips)
    allowed, retry_after = rate_limiter.check_and_record(
        [
            f"review:ip:{client_ip}",
            f"review:user:{normalized_username.lower()}",
        ]
    )
    if not allowed:
        logger.warning("Review login rate-limited for client_ip=%s", client_ip)
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many authentication attempts. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    username_matches = constant_time_equals(
        normalized_username, settings.review_username
    )
    if not username_matches:
        # Equalize timing without revealing whether the username is reserved
        dummy_password_work(payload.password)
        logger.info("Review login rejected: invalid credentials")
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid credentials",
        )

    if not verify_password(payload.password, settings.review_password_hash):
        logger.info("Review login rejected: invalid credentials")
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid credentials",
        )

    token, claims = session_manager.mint_token(
        secret=settings.session_secret,
        user_id=DEMO_USER_ID,
        tenant_id=DEMO_TENANT_ID,
        role=DEMO_ROLE,
        is_admin=False,
        auth_provider="review_password",
        display_name=DEMO_DISPLAY_NAME,
        email=None,
        ttl_seconds=settings.session_ttl_seconds,
    )
    logger.info("Review login succeeded user_id=%s tenant_id=%s", claims.user_id, claims.tenant_id)
    return AuthTokenResponse(
        access_token=token,
        expires_at=_format_utc(claims.exp),
        session=_claims_to_response(claims),
    )


@router.post("/auth/google", response_model=AuthTokenResponse)
def google_login(
    payload: GoogleLoginRequest,
    request: Request,
    settings: Settings = Depends(_get_settings),
    session_manager: SessionManager = Depends(_get_session_manager),
    rate_limiter: SlidingWindowRateLimiter = Depends(_get_rate_limiter),
    google_verifier: GoogleTokenVerifier = Depends(_get_google_verifier),
) -> AuthTokenResponse:
    """Authenticate an invited beta creator using a verified Google ID token."""
    if not settings.is_google_auth_configured or not settings.session_secret:
        logger.warning("Google login rejected: auth service not configured")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Auth service not configured",
        )

    client_ip = _client_ip(request, settings.trusted_proxy_ips)
    # Hash token prefix solely for rate-limit bucketing; never log or store raw token
    token_bucket = hashlib.sha256(payload.id_token.encode("utf-8")).hexdigest()[:16]
    allowed, retry_after = rate_limiter.check_and_record(
        [
            f"google:ip:{client_ip}",
            f"google:tok:{token_bucket}",
        ]
    )
    if not allowed:
        logger.warning("Google login rate-limited for client_ip=%s", client_ip)
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many authentication attempts. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    try:
        identity = google_verifier.verify(
            payload.id_token, settings.google_oauth_client_ids
        )
    except GoogleTokenVerificationError:
        logger.info("Google login rejected: token verification failed")
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid Google ID token",
        )

    if identity.email not in settings.beta_allowlist:
        logger.info("Google login rejected: account not on invite-only allowlist")
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Account is not enabled for invite-only beta access",
        )

    user_id = f"google:{identity.sub}"
    tenant_id = f"tenant:{identity.sub}"
    token, claims = session_manager.mint_token(
        secret=settings.session_secret,
        user_id=user_id,
        tenant_id=tenant_id,
        role="beta_creator",
        is_admin=False,
        auth_provider="google",
        display_name=identity.name,
        email=identity.email,
        ttl_seconds=settings.session_ttl_seconds,
    )
    logger.info("Google login succeeded user_id=%s tenant_id=%s", claims.user_id, claims.tenant_id)
    return AuthTokenResponse(
        access_token=token,
        expires_at=_format_utc(claims.exp),
        session=_claims_to_response(claims),
    )


@router.get("/auth/session", response_model=SessionInfoResponse)
def get_session(
    claims: SessionClaims = Depends(get_current_session),
) -> SessionInfoResponse:
    """Return active authenticated session metadata."""
    return _claims_to_response(claims)


@router.post("/auth/logout", response_model=LogoutResponse)
def logout(
    claims: SessionClaims = Depends(get_current_session),
    session_manager: SessionManager = Depends(_get_session_manager),
) -> LogoutResponse:
    """Revoke the active session token immediately."""
    session_manager.revoke(claims.jti)
    logger.info("Session revoked user_id=%s", claims.user_id)
    return LogoutResponse(status="logged_out")


@router.get("/quota/status", response_model=QuotaStatusResponse)
def get_quota_status(
    request: Request,
    claims: SessionClaims = Depends(get_current_session),
    settings: Settings = Depends(_get_settings),
    quota_guard: OptionBQuotaGuard | SqliteQuotaStore = Depends(_get_quota_guard),
) -> QuotaStatusResponse:
    """Return truthful Option B daily quota and global budget guardrail status."""
    status_snapshot = quota_guard.get_status(claims.user_id)

    has_injected_vertex_client = (
        getattr(request.app.state, "vertex_client", None) is not None
    )
    token_cmd_ok = has_injected_vertex_client or is_valid_token_command(
        settings.vertex_token_command
    )
    service_configured = (
        settings.is_session_configured
        and settings.is_ai_unit_price_configured
        and settings.is_gcp_baseline_configured
        and bool(settings.ai_quota_db_path and settings.ai_quota_db_path.strip())
        and isinstance(quota_guard, SqliteQuotaStore)
        and token_cmd_ok
        and status_snapshot.fail_closed_reason
        not in {"quota_db_unavailable", "unit_price_unknown", "baseline_unknown"}
    )

    effective_monthly_remaining = (
        status_snapshot.monthly_remaining if service_configured else 0
    )

    if (
        claims.role != "beta_creator"
        or claims.auth_provider != "google"
        or not (claims.email and claims.email.strip())
    ):
        generation_enabled = False
        fail_closed_reason: str | None = (
            "AI generation is available only for invited Google accounts."
        )
    elif claims.email.strip().lower() not in settings.beta_allowlist:
        generation_enabled = False
        fail_closed_reason = "Beta access for this account is currently paused."
    elif not service_configured:
        generation_enabled = False
        fail_closed_reason = "Cloud AI generation is temporarily unavailable."
    elif status_snapshot.daily_remaining <= 0:
        generation_enabled = False
        fail_closed_reason = (
            "Daily generation limit reached. Resets at next UTC midnight."
        )
    elif effective_monthly_remaining <= 0:
        generation_enabled = False
        fail_closed_reason = "Monthly beta generation capacity has been reached."
    else:
        generation_enabled = True
        fail_closed_reason = None

    return QuotaStatusResponse(
        policy=status_snapshot.policy,
        daily_limit=status_snapshot.daily_limit,
        daily_used=status_snapshot.daily_used,
        daily_remaining=status_snapshot.daily_remaining,
        reset_at=status_snapshot.reset_at,
        allowed_resolutions=status_snapshot.allowed_resolutions,
        resolution_4k_enabled=status_snapshot.resolution_4k_enabled,
        single_call_decomposition_only=status_snapshot.single_call_decomposition_only,
        monthly_global_cap=status_snapshot.monthly_global_cap,
        monthly_global_used=status_snapshot.monthly_global_used,
        monthly_remaining=effective_monthly_remaining,
        monthly_budget_cap_usd=status_snapshot.monthly_budget_cap_usd,
        unit_price_configured=status_snapshot.unit_price_configured,
        generation_enabled=generation_enabled,
        fail_closed_reason=fail_closed_reason,
    )
