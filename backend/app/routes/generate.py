"""Authenticated AI generation endpoints (`POST /api/v1/generate` & Build 1.0 (5) background jobs).

Enforces:
- Authenticated Google allowlisted sessions ONLY (reviewer demo -> 403).
- Peer-IP sliding-window rate limiting (reusing trusted proxy IP resolution).
- Fail-closed 503 when any required AI config / quota DB / token command is missing.
- Strict input bounds (prompt 1..1500 trimmed, image <= 5 MB & <= 4096x4096).
- Atomic persistent SQLite quota debit BEFORE calling Vertex (no refunds on failure).
- Single-call Vertex AI v1 REST invocation (zero retries, >= 300s timeout).
- Strict SVG sanitization + layer extraction, or 3..6 validated PNG layers for raster decompose.
- Owner-only persistent SQLite background jobs (`POST/GET /api/v1/generate/jobs`,
  `GET /api/v1/generate/jobs/{job_id}`) with user-scoped idempotency and bounded concurrency.
"""

from __future__ import annotations

import logging
import re
from typing import Literal

from fastapi import APIRouter, Depends, HTTPException, Request, status
from fastapi.responses import JSONResponse
from pydantic import BaseModel, ConfigDict, Field

from app.config import Settings
from app.generate_service import (
    ASPECT_RATIO_DIMENSIONS,
    GenerateInputValidationError,
    GenerateModeLiteral,
    GeneratedLayerResponse,
    GenerateQuotaResponse,
    GenerateResponse,
    execute_generation,
    make_prompt_preview,
    quota_status_to_response,
    validate_generate_input,
)
from app.job_runner import BackgroundJobRunner
from app.job_store import (
    MAX_JOBS_LIST_LIMIT,
    JobConcurrencyLimitError,
    JobRecord,
    JobStoreConfigError,
    SqliteJobStore,
)
from app.quota import (
    DailyQuotaExceededError,
    GlobalBudgetCapReachedError,
    QuotaConfigError,
    QuotaPolicyViolationError,
)
from app.quota_store import SqliteQuotaStore
from app.routes.auth import (
    _client_ip,
    _get_rate_limiter,
    _get_settings,
    get_current_session,
)
from app.security import SessionClaims, SlidingWindowRateLimiter
from app.svg_sanitizer import SvgSanitizationError
from app.vertex_client import (
    SubprocessTokenProvider,
    VertexConfigError,
    VertexGenerateClient,
    VertexResponseError,
    VertexTimeoutError,
)

logger = logging.getLogger("peel_studio.generate")

router = APIRouter(prefix="/api/v1", tags=["generate"])

IDEMPOTENCY_KEY_RE = re.compile(r"^[A-Za-z0-9._:-]{8,128}$")

JobStatusLiteral = Literal["queued", "running", "succeeded", "failed"]
JobErrorCodeLiteral = Literal[
    "timeout",
    "provider_error",
    "sanitization_error",
    "interrupted",
    "validation_error",
]


class GenerateRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    mode: Literal["svg_layering", "raster_decompose"]
    prompt: str = Field(..., min_length=1, max_length=2000)
    aspect_ratio: Literal["1:1", "4:5", "9:16", "16:9"]
    style_preset: str | None = Field(default=None, max_length=64)
    image_base64: str | None = None
    image_mime_type: Literal["image/png", "image/jpeg"] | None = None


class GenerateJobRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    idempotency_key: str | None = Field(
        default=None,
        min_length=8,
        max_length=128,
        pattern=r"^[A-Za-z0-9._:-]{8,128}$",
    )
    mode: GenerateModeLiteral
    prompt: str = Field(..., min_length=1, max_length=2000)
    aspect_ratio: Literal["1:1", "4:5", "9:16", "16:9"]
    style_preset: str | None = Field(default=None, max_length=64)
    image_base64: str | None = None
    image_mime_type: Literal["image/png", "image/jpeg"] | None = None
    target_project_id: str | None = Field(
        default=None,
        min_length=1,
        max_length=128,
        pattern=r"^[A-Za-z0-9._:-]{1,128}$",
    )
    target_layer_id: str | None = Field(
        default=None,
        min_length=1,
        max_length=128,
        pattern=r"^[A-Za-z0-9._:-]{1,128}$",
    )
    target_layer_name: str | None = Field(default=None, max_length=120)


class GenerateJobSummary(BaseModel):
    job_id: str
    idempotency_key: str
    status: JobStatusLiteral
    mode: GenerateModeLiteral
    aspect_ratio: Literal["1:1", "4:5", "9:16", "16:9"]
    prompt_preview: str
    style_preset: str | None = None
    has_upload: bool
    created_at: str
    updated_at: str
    started_at: str | None = None
    completed_at: str | None = None
    expires_at: str
    duration_ms: int | None = None
    layer_count: int | None = None
    error_code: JobErrorCodeLiteral | None = None
    error_message: str | None = None
    target_project_id: str | None = None
    target_layer_id: str | None = None
    target_layer_name: str | None = None
    quota: GenerateQuotaResponse | None = None


class GenerateJobDetail(GenerateJobSummary):
    result: GenerateResponse | None = None


class GenerateJobListResponse(BaseModel):
    jobs: list[GenerateJobSummary]


def _require_google_beta_session(claims: SessionClaims, settings: Settings) -> None:
    if (
        claims.role != "beta_creator"
        or claims.auth_provider != "google"
        or not (claims.email and claims.email.strip())
    ):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="AI generation is available only for invited Google accounts.",
        )
    if claims.email.strip().lower() not in settings.beta_allowlist:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Beta access for this account is currently paused.",
        )


def _resolve_vertex_client(request: Request, settings: Settings) -> VertexGenerateClient:
    injected = getattr(request.app.state, "vertex_client", None)
    if injected is not None:
        return injected
    if not settings.vertex_token_command:
        raise VertexConfigError("Vertex token command is not configured")
    provider = SubprocessTokenProvider(settings.vertex_token_command)
    transport = getattr(request.app.state, "vertex_transport", None)
    return VertexGenerateClient(token_provider=provider, transport=transport)


def _resolve_idempotency_key(
    payload: GenerateJobRequest, request: Request
) -> str:
    raw = (
        payload.idempotency_key
        if payload.idempotency_key is not None
        else request.headers.get("Idempotency-Key")
    )
    if raw is None or not IDEMPOTENCY_KEY_RE.fullmatch(raw):
        raise HTTPException(
            status_code=422,
            detail="A valid idempotency_key (8-128 chars: A-Za-z0-9._:-) is required in body or Idempotency-Key header",
        )
    return raw


def _record_to_summary(
    record: JobRecord, *, quota: GenerateQuotaResponse | None
) -> GenerateJobSummary:
    return GenerateJobSummary(
        job_id=record.job_id,
        idempotency_key=record.idempotency_key,
        status=record.status,  # type: ignore[arg-type]
        mode=record.mode,  # type: ignore[arg-type]
        aspect_ratio=record.aspect_ratio,  # type: ignore[arg-type]
        prompt_preview=record.prompt_preview,
        style_preset=record.style_preset,
        has_upload=record.has_upload,
        created_at=record.created_at,
        updated_at=record.updated_at,
        started_at=record.started_at,
        completed_at=record.completed_at,
        expires_at=record.expires_at,
        duration_ms=record.duration_ms,
        layer_count=record.layer_count,
        error_code=record.error_code,  # type: ignore[arg-type]
        error_message=record.error_message,
        target_project_id=record.target_project_id,
        target_layer_id=record.target_layer_id,
        target_layer_name=record.target_layer_name,
        quota=quota,
    )


def _record_to_detail(
    record: JobRecord,
    *,
    quota: GenerateQuotaResponse | None,
    result: GenerateResponse | None,
) -> GenerateJobDetail:
    return GenerateJobDetail(
        job_id=record.job_id,
        idempotency_key=record.idempotency_key,
        status=record.status,  # type: ignore[arg-type]
        mode=record.mode,  # type: ignore[arg-type]
        aspect_ratio=record.aspect_ratio,  # type: ignore[arg-type]
        prompt_preview=record.prompt_preview,
        style_preset=record.style_preset,
        has_upload=record.has_upload,
        created_at=record.created_at,
        updated_at=record.updated_at,
        started_at=record.started_at,
        completed_at=record.completed_at,
        expires_at=record.expires_at,
        duration_ms=record.duration_ms,
        layer_count=record.layer_count,
        error_code=record.error_code,  # type: ignore[arg-type]
        error_message=record.error_message,
        target_project_id=record.target_project_id,
        target_layer_id=record.target_layer_id,
        target_layer_name=record.target_layer_name,
        quota=quota,
        result=result,
    )


@router.post("/generate", response_model=GenerateResponse)
def generate_layers(
    payload: GenerateRequest,
    request: Request,
    claims: SessionClaims = Depends(get_current_session),
    settings: Settings = Depends(_get_settings),
    rate_limiter: SlidingWindowRateLimiter = Depends(_get_rate_limiter),
) -> GenerateResponse | JSONResponse:
    """Generate editable SVG or decomposed PNG layers via Vertex AI (synchronous B4 path)."""
    # 1. Strict role, Google provider, and live allowlist gate
    _require_google_beta_session(claims, settings)

    # 2. Peer-IP rate limiter
    client_ip = _client_ip(request, settings.trusted_proxy_ips)
    allowed, retry_after = rate_limiter.check_and_record([f"generate:ip:{client_ip}"])
    if not allowed:
        logger.warning("Generate rate-limited for client_ip=%s", client_ip)
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many generation requests. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    # 3. Fail-closed server configuration check
    quota_guard = request.app.state.quota_guard
    if not settings.is_generate_configured or not isinstance(
        quota_guard, SqliteQuotaStore
    ):
        logger.warning("Generate rejected: AI generation service not configured")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    # 4. Validate trimmed prompt & uploaded image bounds before debiting quota
    try:
        validated = validate_generate_input(
            mode=payload.mode,
            prompt=payload.prompt,
            aspect_ratio=payload.aspect_ratio,
            style_preset=payload.style_preset,
            image_base64=payload.image_base64,
            image_mime_type=payload.image_mime_type,
        )
    except GenerateInputValidationError as exc:
        raise HTTPException(status_code=422, detail=str(exc))

    # 5. Resolve Vertex client (validating token command before debit if invalid)
    try:
        vertex_client = _resolve_vertex_client(request, settings)
    except VertexConfigError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    # 6. Atomically debit SQLite quota BEFORE calling provider (no refund on failure)
    try:
        quota_status = quota_guard.reserve_generation(
            user_id=claims.user_id,
            resolution="1K",
            decomposition_calls=1,
        )
    except QuotaConfigError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )
    except GlobalBudgetCapReachedError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Monthly AI generation budget limit reached",
        )
    except DailyQuotaExceededError as exc:
        return JSONResponse(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            content={
                "detail": "Daily AI generation quota exceeded",
                "reset_at": exc.reset_at,
            },
        )
    except QuotaPolicyViolationError as exc:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=str(exc),
        )

    quota_response = quota_status_to_response(quota_status)

    # 7. Single Vertex AI REST call (zero retries, fail closed)
    try:
        return execute_generation(
            vertex_client=vertex_client,
            validated=validated,
            quota_response=quota_response,
        )
    except VertexConfigError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )
    except VertexTimeoutError:
        raise HTTPException(
            status_code=status.HTTP_504_GATEWAY_TIMEOUT,
            detail="AI generation timed out. Please try again.",
        )
    except (VertexResponseError, SvgSanitizationError) as exc:
        logger.warning("Generation failed with invalid upstream output: %s", exc)
        raise HTTPException(
            status_code=status.HTTP_502_BAD_GATEWAY,
            detail="AI generation returned invalid output. Please try again.",
        )


@router.post(
    "/generate/jobs",
    response_model=GenerateJobSummary,
    status_code=status.HTTP_202_ACCEPTED,
)
def create_generate_job(
    payload: GenerateJobRequest,
    request: Request,
    claims: SessionClaims = Depends(get_current_session),
    settings: Settings = Depends(_get_settings),
    rate_limiter: SlidingWindowRateLimiter = Depends(_get_rate_limiter),
) -> GenerateJobSummary | JSONResponse:
    """Enqueue an authenticated background generation job and return 202 Accepted immediately."""
    # 1. Pre-debit auth & live allowlist gate
    _require_google_beta_session(claims, settings)

    # 2. Peer-IP rate limiter
    client_ip = _client_ip(request, settings.trusted_proxy_ips)
    allowed, retry_after = rate_limiter.check_and_record([f"generate:ip:{client_ip}"])
    if not allowed:
        logger.warning("Generate job rate-limited for client_ip=%s", client_ip)
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail="Too many generation requests. Please try again later.",
            headers={"Retry-After": str(retry_after)},
        )

    # 3. Fail-closed server configuration check
    quota_guard = request.app.state.quota_guard
    job_store = getattr(request.app.state, "job_store", None)
    job_runner = getattr(request.app.state, "job_runner", None)
    if (
        not settings.is_generate_configured
        or not isinstance(quota_guard, SqliteQuotaStore)
        or not isinstance(job_store, SqliteJobStore)
        or not isinstance(job_runner, BackgroundJobRunner)
    ):
        logger.warning("Generate job rejected: AI generation service not configured")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    # 4. Validate idempotency key and generation input BEFORE idempotency lookup or debit
    idempotency_key = _resolve_idempotency_key(payload, request)
    try:
        validated = validate_generate_input(
            mode=payload.mode,
            prompt=payload.prompt,
            aspect_ratio=payload.aspect_ratio,
            style_preset=payload.style_preset,
            image_base64=payload.image_base64,
            image_mime_type=payload.image_mime_type,
            target_project_id=payload.target_project_id,
            target_layer_id=payload.target_layer_id,
            target_layer_name=payload.target_layer_name,
        )
    except GenerateInputValidationError as exc:
        raise HTTPException(status_code=422, detail=str(exc))

    # 5. Resolve Vertex client (validates token command before debit)
    try:
        vertex_client = _resolve_vertex_client(request, settings)
    except VertexConfigError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    # 6. Atomically check idempotency + bounded concurrency, debit quota, and persist queued job
    prompt_preview = make_prompt_preview(validated.prompt)
    try:
        record, quota_status, created_new = job_store.create_or_get_job(
            user_id=claims.user_id,
            idempotency_key=idempotency_key,
            mode=validated.mode,
            aspect_ratio=validated.aspect_ratio,
            prompt_preview=prompt_preview,
            style_preset=validated.style_preset,
            has_upload=validated.image_base64 is not None,
            target_project_id=validated.target_project_id,
            target_layer_id=validated.target_layer_id,
            target_layer_name=validated.target_layer_name,
            reserve_quota_fn=lambda: quota_guard.reserve_generation(
                user_id=claims.user_id,
                resolution="1K",
                decomposition_calls=1,
            ),
        )
    except JobConcurrencyLimitError as exc:
        raise HTTPException(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            detail=str(exc),
            headers={"Retry-After": str(exc.retry_after_seconds)},
        )
    except (JobStoreConfigError, QuotaConfigError):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )
    except GlobalBudgetCapReachedError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Monthly AI generation budget limit reached",
        )
    except DailyQuotaExceededError as exc:
        return JSONResponse(
            status_code=status.HTTP_429_TOO_MANY_REQUESTS,
            content={
                "detail": "Daily AI generation quota exceeded",
                "reset_at": exc.reset_at,
            },
        )
    except QuotaPolicyViolationError as exc:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail=str(exc),
        )

    if not created_new:
        current_quota = quota_status_to_response(quota_guard.get_status(claims.user_id))
        return _record_to_summary(record, quota=current_quota)

    assert quota_status is not None
    quota_response = quota_status_to_response(quota_status)

    # 7. Dispatch background job detached from HTTP request lifecycle
    job_runner.submit(
        job_id=record.job_id,
        user_id=claims.user_id,
        job_store=job_store,
        vertex_client=vertex_client,
        validated=validated,
        quota_response=quota_response,
    )
    return _record_to_summary(record, quota=quota_response)


@router.get("/generate/jobs", response_model=GenerateJobListResponse)
def list_generate_jobs(
    request: Request,
    claims: SessionClaims = Depends(get_current_session),
    settings: Settings = Depends(_get_settings),
) -> GenerateJobListResponse:
    """List non-expired background generation jobs owned by the authenticated user."""
    _require_google_beta_session(claims, settings)

    job_store = getattr(request.app.state, "job_store", None)
    if not isinstance(job_store, SqliteJobStore):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    try:
        records = job_store.list_jobs(
            user_id=claims.user_id, limit=MAX_JOBS_LIST_LIMIT
        )
    except JobStoreConfigError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    return GenerateJobListResponse(
        jobs=[_record_to_summary(record, quota=None) for record in records]
    )


@router.get("/generate/jobs/{job_id}", response_model=GenerateJobDetail)
def get_generate_job(
    job_id: str,
    request: Request,
    claims: SessionClaims = Depends(get_current_session),
    settings: Settings = Depends(_get_settings),
) -> GenerateJobDetail:
    """Fetch owner-only detail for a single non-expired background generation job."""
    _require_google_beta_session(claims, settings)

    job_store = getattr(request.app.state, "job_store", None)
    quota_guard = request.app.state.quota_guard
    if not isinstance(job_store, SqliteJobStore):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    try:
        record = job_store.get_job(job_id=job_id, user_id=claims.user_id)
    except JobStoreConfigError:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="AI generation service not configured",
        )

    if record is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Generation job not found",
        )

    result_obj: GenerateResponse | None = None
    if record.status == "succeeded" and record.result_json:
        result_obj = GenerateResponse.model_validate_json(record.result_json)

    current_quota = quota_status_to_response(quota_guard.get_status(claims.user_id))
    return _record_to_detail(record, quota=current_quota, result=result_obj)


__all__ = [
    "ASPECT_RATIO_DIMENSIONS",
    "GeneratedLayerResponse",
    "GenerateJobDetail",
    "GenerateJobListResponse",
    "GenerateJobRequest",
    "GenerateJobSummary",
    "GenerateQuotaResponse",
    "GenerateRequest",
    "GenerateResponse",
    "router",
]
