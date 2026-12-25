"""Standalone Peel Studio Beta Auth FastAPI application.

Exposes ONLY 6 endpoints (with /docs, /redoc, and /openapi.json disabled):
1. GET  /healthz
2. POST /api/v1/auth/apple/challenge
3. POST /api/v1/auth/apple
4. POST /api/v1/auth/review-login
5. GET  /api/v1/auth/session
6. POST /api/v1/auth/logout
"""

from __future__ import annotations

import hashlib
import logging
import re
from datetime import datetime, timezone
from typing import Any

from fastapi import Depends, FastAPI, HTTPException, Request, status
from fastapi.responses import JSONResponse
from pydantic import BaseModel, ConfigDict, Field
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from app.apple_auth import AppleTokenVerificationError, AppleTokenVerifier
from app.config import Settings
from app.security import (
    AppleChallengeStore,
    SessionClaims,
    SessionError,
    SessionManager,
    SlidingWindowRateLimiter,
    constant_time_equals,
    dummy_password_work,
    verify_password,
)

logger = logging.getLogger("peel_beta_auth")

REVIEW_USERNAME = "peel-review"
DEMO_USER_ID = "demo-apple-review"
DEMO_TENANT_ID = "demo-apple-review"
DEMO_ROLE = "reviewer_demo"
DEMO_DISPLAY_NAME = "App Review Demo"
DEFAULT_APPLE_DISPLAY_NAME = "Apple Studio Account"

_SENSITIVE_PATTERNS = (
    re.compile(r"(Bearer\s+)[A-Za-z0-9\-._~+/]+=*", re.IGNORECASE),
    re.compile(r"\beyJ[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+\.[A-Za-z0-9\-_]+"),
    re.compile(r"\$argon2id\$[^\s\"']+", re.IGNORECASE),
    re.compile(r"scrypt\$\d+\$\d+\$\d+\$[^\s\"']+", re.IGNORECASE),
    re.compile(
        r"((?:password|identity_token|id_token|access_token|authorization|session_secret|nonce|nonce_sha256|hash|secret)\s*[:=]\s*)[^\s,;\"']+",
        re.IGNORECASE,
    ),
)


class CredentialRedactingFilter(logging.Filter):
    """Defense-in-depth log filter scrubbing tokens, passwords, nonces, hashes, and secrets."""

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
    app_logger = logging.getLogger("peel_beta_auth")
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


class MaxBodySizeMiddleware:
    """Pure ASGI middleware rejecting requests whose body exceeds max_body_bytes with 413."""

    def __init__(self, app: ASGIApp, *, max_body_bytes: int) -> None:
        self.app = app
        self.max_body_bytes = max_body_bytes

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        for header_name, header_value in scope.get("headers", []):
            if header_name.lower() == b"content-length":
                try:
                    if int(header_value.decode("ascii")) > self.max_body_bytes:
                        await self._send_413(scope, receive, send)
                        return
                except (ValueError, UnicodeDecodeError):
                    pass

        received_bytes = 0
        body_chunks: list[bytes] = []
        while True:
            message = await receive()
            if message["type"] == "http.request":
                chunk = message.get("body", b"")
                received_bytes += len(chunk)
                if received_bytes > self.max_body_bytes:
                    await self._send_413(scope, receive, send)
                    return
                body_chunks.append(chunk)
                if not message.get("more_body", False):
                    break
            elif message["type"] == "http.disconnect":
                return

        full_body = b"".join(body_chunks)
        body_sent = False

        async def replay_receive() -> Message:
            nonlocal body_sent
            if not body_sent:
                body_sent = True
                return {
                    "type": "http.request",
                    "body": full_body,
                    "more_body": False,
                }
            return {"type": "http.disconnect"}

        await self.app(scope, replay_receive, send)

    async def _send_413(self, scope: Scope, receive: Receive, send: Send) -> None:
        response = JSONResponse(
            status_code=413,
            content={"detail": "Request body too large"},
            headers={
                "Cache-Control": "no-store",
                "Pragma": "no-cache",
                "X-Content-Type-Options": "nosniff",
            },
        )
        await response(scope, receive, send)


class SecurityHeadersMiddleware:
    """Pure ASGI middleware attaching strict no-store and nosniff headers to all responses."""

    def __init__(self, app: ASGIApp) -> None:
        self.app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        async def send_with_headers(message: Message) -> None:
            if message["type"] == "http.response.start":
                headers = list(message.get("headers", []))
                existing = {k.lower() for k, _ in headers}
                if b"cache-control" not in existing:
                    headers.append((b"cache-control", b"no-store"))
                if b"pragma" not in existing:
                    headers.append((b"pragma", b"no-cache"))
                if b"x-content-type-options" not in existing:
                    headers.append((b"x-content-type-options", b"nosniff"))
                message["headers"] = headers
            await send(message)

        await self.app(scope, receive, send_with_headers)


class AppleChallengeResponse(BaseModel):
    challenge_id: str
    nonce: str
    nonce_sha256: str
    expires_at: str


class AppleSignInRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    challenge_id: str = Field(..., min_length=1, max_length=256)
    identity_token: str = Field(..., min_length=1, max_length=8192)
    nonce: str = Field(..., min_length=1, max_length=256)
    display_name: str | None = Field(default=None, max_length=128)


class ReviewLoginRequest(BaseModel):
    model_config = ConfigDict(extra="ignore")

    username: str = Field(..., min_length=1, max_length=128)
    password: str = Field(..., min_length=1, max_length=256)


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


def _client_ip(request: Request, trusted_proxy_ips: frozenset[str]) -> str:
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


def _extract_bearer_token(request: Request) -> str | None:
    auth_header = request.headers.get("authorization", "")
    if not auth_header:
        return None
    parts = auth_header.split(None, 1)
    if len(parts) != 2 or parts[0].lower() != "bearer":
        return None
    token = parts[1].strip()
    return token or None


def _enforce_rate_limit(
    request: Request,
    *,
    scope_name: str,
    settings: Settings,
    rate_limiter: SlidingWindowRateLimiter,
) -> None:
    client_ip = _client_ip(request, settings.trusted_proxy_ips)
    allowed, retry_after = rate_limiter.check_and_record(
        ip_key=f"{scope_name}:ip:{client_ip}",
        global_key=f"{scope_name}:global",
    )
    if not allowed:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many requests. Please try again shortly.",
            headers={"Retry-After": str(retry_after)},
        )


def _sanitize_display_name(raw_name: str | None) -> str:
    if not raw_name or not isinstance(raw_name, str):
        return DEFAULT_APPLE_DISPLAY_NAME
    cleaned = " ".join(raw_name.strip().split())
    if not cleaned:
        return DEFAULT_APPLE_DISPLAY_NAME
    return cleaned[:80]


def create_app(
    *,
    settings: Settings | None = None,
    apple_verifier: AppleTokenVerifier | None = None,
    session_manager: SessionManager | None = None,
    challenge_store: AppleChallengeStore | None = None,
    rate_limiter: SlidingWindowRateLimiter | None = None,
) -> FastAPI:
    """Create and configure the standalone Peel Studio Beta Auth FastAPI app."""
    configure_safe_logging()
    resolved_settings = settings or Settings.from_env()

    application = FastAPI(
        title="Peel Studio Beta Auth",
        version="1.0.0",
        docs_url=None,
        redoc_url=None,
        openapi_url=None,
    )

    application.state.settings = resolved_settings
    application.state.apple_verifier = apple_verifier or AppleTokenVerifier(
        bundle_id=resolved_settings.apple_bundle_id,
        jwks_ttl_seconds=resolved_settings.apple_jwks_ttl_seconds,
        jwks_timeout_seconds=resolved_settings.apple_jwks_timeout_seconds,
        refresh_cooldown_seconds=resolved_settings.apple_jwks_refresh_cooldown_seconds,
        iat_max_skew_seconds=resolved_settings.apple_iat_max_skew_seconds,
    )
    application.state.session_manager = session_manager or SessionManager(
        max_revocations=resolved_settings.revocation_max_entries,
    )
    application.state.challenge_store = challenge_store or AppleChallengeStore(
        ttl_seconds=resolved_settings.challenge_ttl_seconds,
        max_entries=resolved_settings.challenge_max_entries,
    )
    application.state.rate_limiter = rate_limiter or SlidingWindowRateLimiter(
        per_ip_max_attempts=resolved_settings.rate_limit_per_ip_max,
        global_max_attempts=resolved_settings.rate_limit_global_max,
        window_seconds=resolved_settings.rate_limit_window_seconds,
    )

    # Order matters: SecurityHeaders wraps MaxBodySize wraps routes.
    application.add_middleware(
        MaxBodySizeMiddleware,
        max_body_bytes=resolved_settings.max_body_bytes,
    )
    application.add_middleware(SecurityHeadersMiddleware)

    def get_settings(request: Request) -> Settings:
        return request.app.state.settings

    def get_apple_verifier(request: Request) -> AppleTokenVerifier:
        return request.app.state.apple_verifier

    def get_session_manager(request: Request) -> SessionManager:
        return request.app.state.session_manager

    def get_challenge_store(request: Request) -> AppleChallengeStore:
        return request.app.state.challenge_store

    def get_rate_limiter(request: Request) -> SlidingWindowRateLimiter:
        return request.app.state.rate_limiter

    def get_current_session(
        request: Request,
        app_settings: Settings = Depends(get_settings),
        mgr: SessionManager = Depends(get_session_manager),
    ) -> SessionClaims:
        if not app_settings.is_session_configured:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Authentication service is not configured",
            )
        token = _extract_bearer_token(request)
        if not token:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Authentication required",
                headers={"WWW-Authenticate": "Bearer"},
            )
        try:
            return mgr.verify_token(token, secret=app_settings.session_secret)
        except SessionError as exc:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid or expired session",
                headers={"WWW-Authenticate": "Bearer"},
            ) from exc

    @application.get("/healthz")
    def healthz() -> dict[str, str]:
        return {"status": "ok"}

    @application.post(
        "/api/v1/auth/apple/challenge",
        response_model=AppleChallengeResponse,
    )
    def apple_challenge(
        request: Request,
        app_settings: Settings = Depends(get_settings),
        store: AppleChallengeStore = Depends(get_challenge_store),
        limiter: SlidingWindowRateLimiter = Depends(get_rate_limiter),
    ) -> AppleChallengeResponse:
        _enforce_rate_limit(
            request,
            scope_name="apple_challenge",
            settings=app_settings,
            rate_limiter=limiter,
        )
        if not app_settings.is_session_configured:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Authentication service is not configured",
            )
        record = store.issue_challenge()
        return AppleChallengeResponse(
            challenge_id=record.challenge_id,
            nonce=record.nonce,
            nonce_sha256=record.nonce_sha256,
            expires_at=_format_utc(record.expires_at),
        )

    @application.post(
        "/api/v1/auth/apple",
        response_model=AuthTokenResponse,
    )
    def apple_sign_in(
        payload: AppleSignInRequest,
        request: Request,
        app_settings: Settings = Depends(get_settings),
        verifier: AppleTokenVerifier = Depends(get_apple_verifier),
        store: AppleChallengeStore = Depends(get_challenge_store),
        mgr: SessionManager = Depends(get_session_manager),
        limiter: SlidingWindowRateLimiter = Depends(get_rate_limiter),
    ) -> AuthTokenResponse:
        _enforce_rate_limit(
            request,
            scope_name="apple_signin",
            settings=app_settings,
            rate_limiter=limiter,
        )
        if not app_settings.is_session_configured:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Authentication service is not configured",
            )

        if not store.consume_challenge(payload.challenge_id, payload.nonce):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid or expired sign-in challenge",
            )

        try:
            identity = verifier.verify_identity_token(
                payload.identity_token,
                raw_nonce=payload.nonce,
            )
        except AppleTokenVerificationError as exc:
            logger.warning("Apple identity verification failed")
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid Apple identity token",
            ) from exc

        sub_digest = hashlib.sha256(identity.sub.encode("utf-8")).hexdigest()[:24]
        user_id = f"apple-{sub_digest}"
        tenant_id = user_id
        display_name = _sanitize_display_name(payload.display_name)

        token, claims = mgr.mint_token(
            secret=app_settings.session_secret,
            user_id=user_id,
            tenant_id=tenant_id,
            role="editor",
            is_admin=False,
            auth_provider="apple",
            display_name=display_name,
            email=None,
            ttl_seconds=app_settings.apple_session_ttl_seconds,
        )
        logger.info("Apple login succeeded user_id=%s", claims.user_id)
        return AuthTokenResponse(
            access_token=token,
            expires_at=_format_utc(claims.exp),
            session=_claims_to_response(claims),
        )

    @application.post(
        "/api/v1/auth/review-login",
        response_model=AuthTokenResponse,
    )
    def review_login(
        payload: ReviewLoginRequest,
        request: Request,
        app_settings: Settings = Depends(get_settings),
        mgr: SessionManager = Depends(get_session_manager),
        limiter: SlidingWindowRateLimiter = Depends(get_rate_limiter),
    ) -> AuthTokenResponse:
        _enforce_rate_limit(
            request,
            scope_name="review_login",
            settings=app_settings,
            rate_limiter=limiter,
        )
        if not app_settings.is_review_login_configured:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Review authentication is not configured",
            )

        trimmed_username = payload.username.strip()
        if not constant_time_equals(trimmed_username, REVIEW_USERNAME):
            dummy_password_work(payload.password)
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid credentials",
            )

        if not verify_password(payload.password, app_settings.review_password_hash):
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="Invalid credentials",
            )

        token, claims = mgr.mint_token(
            secret=app_settings.session_secret,
            user_id=DEMO_USER_ID,
            tenant_id=DEMO_TENANT_ID,
            role=DEMO_ROLE,
            is_admin=False,
            auth_provider="review_password",
            display_name=DEMO_DISPLAY_NAME,
            email=None,
            ttl_seconds=app_settings.review_session_ttl_seconds,
        )
        logger.info("Review login succeeded user_id=%s", claims.user_id)
        return AuthTokenResponse(
            access_token=token,
            expires_at=_format_utc(claims.exp),
            session=_claims_to_response(claims),
        )

    @application.get(
        "/api/v1/auth/session",
        response_model=SessionInfoResponse,
    )
    def get_session(
        claims: SessionClaims = Depends(get_current_session),
    ) -> SessionInfoResponse:
        return _claims_to_response(claims)

    @application.post(
        "/api/v1/auth/logout",
        response_model=LogoutResponse,
    )
    def logout(
        request: Request,
        app_settings: Settings = Depends(get_settings),
        mgr: SessionManager = Depends(get_session_manager),
    ) -> LogoutResponse:
        token = _extract_bearer_token(request)
        if token and app_settings.is_session_configured:
            try:
                claims = mgr.verify_token(
                    token,
                    secret=app_settings.session_secret,
                    check_revocation=False,
                )
                mgr.revoke(claims.jti, exp=claims.exp)
                logger.info("Session revoked user_id=%s", claims.user_id)
            except SessionError:
                pass
        return LogoutResponse(status="logged_out")

    return application


app = create_app()
