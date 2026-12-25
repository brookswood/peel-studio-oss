"""Peel Studio independent, hardened FastAPI web gateway."""

from __future__ import annotations

import hmac
import html
import json
import math
import stat
import threading
import time
from collections import OrderedDict, deque
from pathlib import Path
from typing import Any, Callable

from fastapi import FastAPI, Request, Response
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse
from starlette.types import ASGIApp, Message, Receive, Scope, Send

from app.config import ConfigError, SiteConfig
from app.google_auth import (
    GoogleIdTokenVerifier,
    GoogleTokenError,
    JwksFetchError,
    JwksFetcher,
)
from app.sessions import NonceStore, SessionStore

NONCE_COOKIE_NAME = "__Host-peel_nonce"
SESSION_COOKIE_NAME = "__Host-peel_session"

PUBLIC_EXCLUDED_STATIC_FILES = frozenset({"privacy.html", "terms.html", "landing.html"})
RESERVED_ROOT_PATHS = frozenset({"api", "healthz", "web", "site"})

CSP_LANDING = (
    "default-src 'self'; "
    "script-src 'self' https://accounts.google.com/gsi/client; "
    "style-src 'self' 'unsafe-inline' https://accounts.google.com/gsi/style; "
    "frame-src https://accounts.google.com/gsi/; "
    "connect-src 'self' https://accounts.google.com/gsi/; "
    "img-src 'self' data: https:; "
    "font-src 'self' data:; "
    "base-uri 'self'; "
    "form-action 'self'; "
    "frame-ancestors 'none'; "
    "object-src 'none'"
)

CSP_LEGAL = (
    "default-src 'self'; "
    "script-src 'none'; "
    "style-src 'self' 'unsafe-inline'; "
    "img-src 'self' data:; "
    "font-src 'self' data:; "
    "base-uri 'self'; "
    "form-action 'none'; "
    "frame-ancestors 'none'; "
    "object-src 'none'"
)

CSP_STUDIO = (
    "default-src 'self'; "
    "script-src 'self' 'unsafe-inline' 'wasm-unsafe-eval'; "
    "style-src 'self' 'unsafe-inline'; "
    "img-src 'self' data: blob:; "
    "font-src 'self' data:; "
    "connect-src 'self' https:; "
    "worker-src 'self' blob:; "
    "base-uri 'self'; "
    "form-action 'self'; "
    "frame-ancestors 'none'; "
    "object-src 'none'"
)

CSP_API = "default-src 'none'; frame-ancestors 'none'; base-uri 'none'"

BASE_SECURITY_HEADERS: tuple[tuple[bytes, bytes], ...] = (
    (b"x-content-type-options", b"nosniff"),
    (b"x-frame-options", b"DENY"),
    (b"referrer-policy", b"strict-origin-when-cross-origin"),
    (b"strict-transport-security", b"max-age=31536000; includeSubDomains"),
    (b"permissions-policy", b"camera=(), microphone=(), geolocation=()"),
)


def _csp_for_path(path: str) -> str:
    if path == "/landing":
        return CSP_LANDING
    if path in ("/privacy", "/terms"):
        return CSP_LEGAL
    if path.startswith("/web/") or path == "/web" or path.startswith("/api/") or path == "/api" or path == "/healthz":
        return CSP_API
    if path.startswith("/site/"):
        return CSP_LEGAL
    return CSP_STUDIO


def _has_unsafe_raw_path(raw_path: bytes) -> bool:
    if not raw_path:
        return False
    lowered = raw_path.lower()
    if b".." in lowered or b"%2e" in lowered or b"\\" in lowered or b"%5c" in lowered or b"%00" in lowered or b"\x00" in lowered:
        return True
    return False


def _resolve_safe_file(
    root_dir: Path,
    rel_path: str,
    *,
    excluded_top_level: frozenset[str] = frozenset(),
) -> Path | None:
    if not rel_path or rel_path.startswith("/") or "\\" in rel_path or "\x00" in rel_path:
        return None

    parts = rel_path.split("/")
    for part in parts:
        if not part or part in (".", "..") or part.startswith("."):
            return None

    if len(parts) == 1 and parts[0] in excluded_top_level:
        return None

    try:
        root_real = root_dir.resolve(strict=True)
    except OSError:
        return None

    candidate = root_real.joinpath(*parts)
    try:
        resolved = candidate.resolve(strict=True)
    except OSError:
        return None

    if resolved == root_real or not resolved.is_relative_to(root_real):
        return None

    try:
        rel_resolved = resolved.relative_to(root_real)
    except ValueError:
        return None

    if any(part.startswith(".") for part in rel_resolved.parts):
        return None

    try:
        file_stat = resolved.stat()
    except OSError:
        return None

    if not stat.S_ISREG(file_stat.st_mode):
        return None

    return resolved


def _apply_no_store(response: Response) -> Response:
    response.headers["Cache-Control"] = "no-store"
    response.headers["Pragma"] = "no-cache"
    return response


def _clear_cookie(response: Response, name: str) -> None:
    response.set_cookie(
        key=name,
        value="",
        max_age=0,
        expires=0,
        path="/",
        secure=True,
        httponly=True,
        samesite="lax",
    )


class SlidingWindowRateLimiter:
    """Thread-safe bounded sliding-window rate limiter keyed by client IP."""

    def __init__(
        self,
        *,
        max_requests: int,
        window_seconds: int,
        max_keys: int = 4096,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self._max_requests = max_requests
        self._window_seconds = window_seconds
        self._max_keys = max_keys
        self._clock = clock
        self._lock = threading.Lock()
        self._buckets: OrderedDict[str, deque[float]] = OrderedDict()

    def check(self, key: str) -> tuple[bool, int]:
        now = self._clock()
        cutoff = now - self._window_seconds

        with self._lock:
            bucket = self._buckets.get(key)
            if bucket is None:
                while len(self._buckets) >= self._max_keys:
                    self._buckets.popitem(last=False)
                bucket = deque()
                self._buckets[key] = bucket
            else:
                self._buckets.move_to_end(key)

            while bucket and bucket[0] <= cutoff:
                bucket.popleft()

            if len(bucket) >= self._max_requests:
                retry_after = max(1, math.ceil(bucket[0] + self._window_seconds - now))
                return False, retry_after

            bucket.append(now)
            return True, 0


class SecurityHeadersMiddleware:
    """ASGI middleware that enforces security headers on every response."""

    def __init__(self, app: ASGIApp) -> None:
        self._app = app

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self._app(scope, receive, send)
            return

        path = scope.get("path", "")
        csp_bytes = _csp_for_path(path).encode("ascii")

        async def send_with_headers(message: Message) -> None:
            if message["type"] == "http.response.start":
                raw_headers = list(message.get("headers", []))
                existing = {name.lower() for name, _ in raw_headers}
                for name, value in BASE_SECURITY_HEADERS:
                    if name not in existing:
                        raw_headers.append((name, value))
                if b"content-security-policy" not in existing:
                    raw_headers.append((b"content-security-policy", csp_bytes))
                message = {**message, "headers": raw_headers}
            await send(message)

        await self._app(scope, receive, send_with_headers)


class _BodyTooLargeError(Exception):
    """Internal signal raised when streamed request body exceeds max_body_bytes."""


class BodySizeLimitMiddleware:
    """ASGI middleware enforcing a strict upper bound on HTTP request body size."""

    def __init__(self, app: ASGIApp, *, max_body_bytes: int) -> None:
        self._app = app
        self._max_body_bytes = max_body_bytes

    async def __call__(self, scope: Scope, receive: Receive, send: Send) -> None:
        if scope["type"] != "http":
            await self._app(scope, receive, send)
            return

        for header_name, header_value in scope.get("headers", []):
            if header_name.lower() == b"content-length":
                try:
                    declared_length = int(header_value.decode("ascii").strip())
                except (UnicodeDecodeError, ValueError):
                    response = _apply_no_store(
                        JSONResponse({"detail": "Invalid Content-Length"}, status_code=400)
                    )
                    await response(scope, receive, send)
                    return
                if declared_length < 0:
                    response = _apply_no_store(
                        JSONResponse({"detail": "Invalid Content-Length"}, status_code=400)
                    )
                    await response(scope, receive, send)
                    return
                if declared_length > self._max_body_bytes:
                    response = _apply_no_store(
                        JSONResponse({"detail": "Request body too large"}, status_code=413)
                    )
                    await response(scope, receive, send)
                    return

        received_bytes = 0
        response_started = False

        async def limited_receive() -> Message:
            nonlocal received_bytes
            message = await receive()
            if message["type"] == "http.request":
                chunk = message.get("body", b"")
                received_bytes += len(chunk)
                if received_bytes > self._max_body_bytes:
                    raise _BodyTooLargeError()
            return message

        async def tracking_send(message: Message) -> None:
            nonlocal response_started
            if message["type"] == "http.response.start":
                response_started = True
            await send(message)

        try:
            await self._app(scope, limited_receive, tracking_send)
        except _BodyTooLargeError:
            if not response_started:
                response = _apply_no_store(
                    JSONResponse({"detail": "Request body too large"}, status_code=413)
                )
                await response(scope, receive, send)


def create_unconfigured_app() -> FastAPI:
    """Fail-closed app returned when required environment configuration is missing."""
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    app.add_middleware(SecurityHeadersMiddleware)

    @app.api_route(
        "/{full_path:path}",
        methods=["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
    )
    async def fail_closed(full_path: str) -> Response:
        return _apply_no_store(
            JSONResponse({"detail": "Service unavailable"}, status_code=503)
        )

    return app


def create_app(
    config: SiteConfig | None = None,
    *,
    jwks_fetcher: JwksFetcher | None = None,
    clock: Callable[[], float] = time.time,
) -> FastAPI:
    """Build the configured Peel Studio web gateway FastAPI application."""
    cfg = config if config is not None else SiteConfig.from_env()

    nonce_store = NonceStore(
        ttl_seconds=cfg.nonce_ttl_seconds,
        max_entries=cfg.nonce_max_entries,
        clock=clock,
    )
    session_store = SessionStore(
        cfg.data_dir / "sessions.db",
        ttl_seconds=cfg.session_ttl_seconds,
        clock=clock,
    )
    google_verifier = GoogleIdTokenVerifier(
        client_id=cfg.google_client_id,
        jwks_fetcher=jwks_fetcher,
        clock=clock,
    )
    rate_limiter = SlidingWindowRateLimiter(
        max_requests=cfg.auth_rate_limit_max_requests,
        window_seconds=cfg.auth_rate_limit_window_seconds,
        clock=clock,
    )

    escaped_contact_email = html.escape(cfg.contact_email, quote=True)

    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    # Middleware wraps in reverse order of addition: SecurityHeadersMiddleware is outermost.
    app.add_middleware(BodySizeLimitMiddleware, max_body_bytes=cfg.max_body_bytes)
    app.add_middleware(SecurityHeadersMiddleware)

    def _client_key(request: Request) -> str:
        if request.client and request.client.host:
            return request.client.host
        return "unknown"

    def _check_auth_rate_limit(request: Request) -> Response | None:
        allowed, retry_after = rate_limiter.check(_client_key(request))
        if not allowed:
            response = JSONResponse(
                {"detail": "Too many requests"},
                status_code=429,
                headers={"Retry-After": str(retry_after)},
            )
            return _apply_no_store(response)
        return None

    def _is_trusted_origin(request: Request) -> bool:
        origin = request.headers.get("origin")
        if not origin:
            return False
        return hmac.compare_digest(origin.strip(), cfg.public_origin)

    def _has_valid_session(request: Request) -> bool:
        token = request.cookies.get(SESSION_COOKIE_NAME)
        return session_store.validate_session(token)

    def _render_legal_page(filename: str) -> Response:
        resolved = _resolve_safe_file(cfg.public_dir, filename)
        if resolved is None:
            return JSONResponse({"detail": "Not found"}, status_code=404)
        content = resolved.read_text(encoding="utf-8")
        rendered = content.replace("{{CONTACT_EMAIL}}", escaped_contact_email)
        return HTMLResponse(
            content=rendered,
            status_code=200,
            media_type="text/html; charset=utf-8",
        )

    # Explicitly reject edge-owned routes (/api/* and /healthz) with 404.
    @app.api_route(
        "/healthz",
        methods=["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
    )
    async def reject_root_healthz() -> Response:
        return JSONResponse({"detail": "Not found"}, status_code=404)

    @app.api_route(
        "/api",
        methods=["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
    )
    @app.api_route(
        "/api/{rest:path}",
        methods=["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"],
    )
    async def reject_api_routes(rest: str = "") -> Response:
        return JSONResponse({"detail": "Not found"}, status_code=404)

    @app.get("/web/healthz")
    async def web_healthz() -> Response:
        return JSONResponse({"status": "ok"}, status_code=200)

    @app.get("/privacy")
    async def privacy_page() -> Response:
        return _render_legal_page("privacy.html")

    @app.get("/terms")
    async def terms_page() -> Response:
        return _render_legal_page("terms.html")

    @app.get("/site/{asset_path:path}")
    async def public_site_asset(request: Request, asset_path: str) -> Response:
        if _has_unsafe_raw_path(request.scope.get("raw_path", b"")):
            return JSONResponse({"detail": "Not found"}, status_code=404)
        resolved = _resolve_safe_file(
            cfg.public_dir,
            asset_path,
            excluded_top_level=PUBLIC_EXCLUDED_STATIC_FILES,
        )
        if resolved is None:
            return JSONResponse({"detail": "Not found"}, status_code=404)
        return FileResponse(resolved)

    @app.get("/landing")
    async def landing_page(request: Request) -> Response:
        if _has_valid_session(request):
            return _apply_no_store(RedirectResponse(url="/", status_code=302))
        resolved = _resolve_safe_file(cfg.public_dir, "landing.html")
        if resolved is None:
            return _apply_no_store(JSONResponse({"detail": "Not found"}, status_code=404))
        content = resolved.read_text(encoding="utf-8")
        return _apply_no_store(
            HTMLResponse(
                content=content,
                status_code=200,
                media_type="text/html; charset=utf-8",
            )
        )

    @app.get("/")
    async def studio_root(request: Request) -> Response:
        if not _has_valid_session(request):
            return _apply_no_store(RedirectResponse(url="/landing", status_code=302))
        resolved = _resolve_safe_file(cfg.studio_dir, "index.html")
        if resolved is None:
            return _apply_no_store(JSONResponse({"detail": "Not found"}, status_code=404))
        content = resolved.read_text(encoding="utf-8")
        return _apply_no_store(
            HTMLResponse(
                content=content,
                status_code=200,
                media_type="text/html; charset=utf-8",
            )
        )

    @app.get("/web/auth/config")
    async def auth_config(request: Request) -> Response:
        limited = _check_auth_rate_limit(request)
        if limited is not None:
            return limited

        nonce_id, nonce = nonce_store.issue()
        response = JSONResponse(
            {"client_id": cfg.google_client_id, "nonce": nonce},
            status_code=200,
        )
        response.set_cookie(
            key=NONCE_COOKIE_NAME,
            value=nonce_id,
            max_age=cfg.nonce_ttl_seconds,
            path="/",
            secure=True,
            httponly=True,
            samesite="lax",
        )
        return _apply_no_store(response)

    @app.post("/web/auth/google")
    async def auth_google(request: Request) -> Response:
        limited = _check_auth_rate_limit(request)
        if limited is not None:
            return limited

        if not _is_trusted_origin(request):
            return _apply_no_store(
                JSONResponse({"detail": "Forbidden origin"}, status_code=403)
            )

        raw_body = await request.body()
        try:
            payload = json.loads(raw_body.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError):
            return _apply_no_store(
                JSONResponse({"detail": "Invalid JSON body"}, status_code=400)
            )

        if not isinstance(payload, dict):
            return _apply_no_store(
                JSONResponse({"detail": "Invalid request payload"}, status_code=400)
            )

        credential = payload.get("credential")
        if not isinstance(credential, str) or not credential.strip():
            return _apply_no_store(
                JSONResponse({"detail": "Missing credential"}, status_code=400)
            )

        nonce_id = request.cookies.get(NONCE_COOKIE_NAME)
        if not nonce_id:
            return _apply_no_store(
                JSONResponse({"detail": "Missing authentication nonce"}, status_code=401)
            )

        try:
            identity = google_verifier.verify(credential.strip())
        except JwksFetchError:
            response = JSONResponse(
                {"detail": "Authentication service temporarily unavailable"},
                status_code=503,
            )
            return _apply_no_store(response)
        except GoogleTokenError:
            # Consume nonce so failed attempts cannot replay the same nonce cookie.
            nonce_store.consume_and_verify(nonce_id, None)
            response = JSONResponse({"detail": "Invalid Google ID token"}, status_code=401)
            _clear_cookie(response, NONCE_COOKIE_NAME)
            return _apply_no_store(response)

        if not nonce_store.consume_and_verify(nonce_id, identity.nonce):
            response = JSONResponse(
                {"detail": "Invalid or expired authentication nonce"},
                status_code=401,
            )
            _clear_cookie(response, NONCE_COOKIE_NAME)
            return _apply_no_store(response)

        if identity.email not in cfg.google_allowed_emails:
            response = JSONResponse(
                {"detail": "Account is not invited to beta access"},
                status_code=403,
            )
            _clear_cookie(response, NONCE_COOKIE_NAME)
            return _apply_no_store(response)

        session_token, _ = session_store.create_session()
        response = JSONResponse({"authenticated": True}, status_code=200)
        response.set_cookie(
            key=SESSION_COOKIE_NAME,
            value=session_token,
            max_age=cfg.session_ttl_seconds,
            path="/",
            secure=True,
            httponly=True,
            samesite="lax",
        )
        _clear_cookie(response, NONCE_COOKIE_NAME)
        return _apply_no_store(response)

    @app.get("/web/auth/session")
    async def auth_session(request: Request) -> Response:
        limited = _check_auth_rate_limit(request)
        if limited is not None:
            return limited

        if _has_valid_session(request):
            return _apply_no_store(JSONResponse({"authenticated": True}, status_code=200))
        return _apply_no_store(JSONResponse({"authenticated": False}, status_code=401))

    @app.post("/web/auth/logout")
    async def auth_logout(request: Request) -> Response:
        limited = _check_auth_rate_limit(request)
        if limited is not None:
            return limited

        if not _is_trusted_origin(request):
            return _apply_no_store(
                JSONResponse({"detail": "Forbidden origin"}, status_code=403)
            )

        session_store.revoke_session(request.cookies.get(SESSION_COOKIE_NAME))
        response = JSONResponse({"authenticated": False}, status_code=200)
        _clear_cookie(response, SESSION_COOKIE_NAME)
        return _apply_no_store(response)

    @app.get("/{asset_path:path}")
    async def protected_studio_asset(request: Request, asset_path: str) -> Response:
        if _has_unsafe_raw_path(request.scope.get("raw_path", b"")):
            return JSONResponse({"detail": "Not found"}, status_code=404)

        first_segment = asset_path.split("/", 1)[0]
        if first_segment in RESERVED_ROOT_PATHS:
            return JSONResponse({"detail": "Not found"}, status_code=404)

        resolved = _resolve_safe_file(cfg.studio_dir, asset_path)
        if resolved is None:
            return JSONResponse({"detail": "Not found"}, status_code=404)

        if not _has_valid_session(request):
            return _apply_no_store(
                JSONResponse({"detail": "Authentication required"}, status_code=401)
            )

        return _apply_no_store(FileResponse(resolved))

    return app


def _create_default_app() -> FastAPI:
    try:
        config = SiteConfig.from_env()
    except ConfigError:
        return create_unconfigured_app()
    return create_app(config)


app = _create_default_app()
