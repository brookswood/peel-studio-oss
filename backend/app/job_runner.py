"""Bounded background job runner for Peel Studio generation jobs.

Executes generation jobs on a bounded ThreadPoolExecutor completely detached
from the FastAPI HTTP request lifecycle so client disconnect after `202 Accepted`
never cancels execution.

Invariants:
- Strictly one provider attempt per job (zero retries).
- Never refunds quota on failure.
- Uploaded source image bytes live only in memory for the single job execution
  and are dropped immediately after execution finishes.
- Never logs prompts, payloads, base64, tokens, or raw provider errors.
"""

from __future__ import annotations

import logging
import time
from concurrent.futures import Future, ThreadPoolExecutor

from app.generate_service import (
    GenerateQuotaResponse,
    ValidatedGenerateInput,
    execute_generation,
)
from app.image_validation import ImageValidationError, OutputImageSanitizationError
from app.job_store import SqliteJobStore
from app.svg_sanitizer import SvgSanitizationError
from app.vertex_client import (
    VertexConfigError,
    VertexGenerateClient,
    VertexResponseError,
    VertexTimeoutError,
)

logger = logging.getLogger("peel_studio.jobs")

DEFAULT_JOB_RUNNER_WORKERS = 2

_ERROR_MESSAGES: dict[str, str] = {
    "timeout": "Generation took too long and timed out. Please try again.",
    "provider_error": "Generation service could not complete this request. Please try again.",
    "sanitization_error": "Generated artwork could not be safely processed. Please try a different prompt.",
    "validation_error": "The uploaded image could not be processed. Please try another PNG or JPEG.",
}


def _classify_error(exc: Exception) -> tuple[str, str]:
    if isinstance(exc, VertexTimeoutError):
        return ("timeout", _ERROR_MESSAGES["timeout"])
    if isinstance(exc, (SvgSanitizationError, OutputImageSanitizationError)):
        return ("sanitization_error", _ERROR_MESSAGES["sanitization_error"])
    if isinstance(exc, ImageValidationError):
        return ("validation_error", _ERROR_MESSAGES["validation_error"])
    if isinstance(exc, (VertexResponseError, VertexConfigError)):
        return ("provider_error", _ERROR_MESSAGES["provider_error"])
    return ("provider_error", _ERROR_MESSAGES["provider_error"])


class BackgroundJobRunner:
    """Bounded ThreadPoolExecutor runner for authenticated generation jobs."""

    def __init__(self, *, max_workers: int = DEFAULT_JOB_RUNNER_WORKERS) -> None:
        self._max_workers = max(1, int(max_workers))
        self._executor = ThreadPoolExecutor(
            max_workers=self._max_workers,
            thread_name_prefix="peel-gen-job",
        )
        self._shutdown = False

    def submit(
        self,
        *,
        job_id: str,
        user_id: str,
        job_store: SqliteJobStore,
        vertex_client: VertexGenerateClient,
        validated: ValidatedGenerateInput,
        quota_response: GenerateQuotaResponse,
    ) -> Future[None]:
        """Enqueue a single generation job for background execution."""
        return self._executor.submit(
            self._run_job,
            job_id,
            user_id,
            job_store,
            vertex_client,
            validated,
            quota_response,
        )

    def _run_job(
        self,
        job_id: str,
        user_id: str,
        job_store: SqliteJobStore,
        vertex_client: VertexGenerateClient,
        validated: ValidatedGenerateInput | None,
        quota_response: GenerateQuotaResponse,
    ) -> None:
        started = time.monotonic()
        try:
            job_store.mark_running(job_id=job_id, user_id=user_id)
            assert validated is not None
            result = execute_generation(
                vertex_client=vertex_client,
                validated=validated,
                quota_response=quota_response,
            )
            duration_ms = max(0, int((time.monotonic() - started) * 1000))
            result_json = result.model_dump_json()
            job_store.mark_succeeded(
                job_id=job_id,
                user_id=user_id,
                result_json=result_json,
                duration_ms=duration_ms,
                layer_count=len(result.layers),
            )
            logger.info(
                "Generation job succeeded job_id=%s mode=%s duration_ms=%d layers=%d",
                job_id,
                result.mode,
                duration_ms,
                len(result.layers),
            )
        except Exception as exc:
            duration_ms = max(0, int((time.monotonic() - started) * 1000))
            error_code, safe_message = _classify_error(exc)
            logger.warning(
                "Generation job failed job_id=%s error_code=%s duration_ms=%d",
                job_id,
                error_code,
                duration_ms,
            )
            try:
                job_store.mark_failed(
                    job_id=job_id,
                    user_id=user_id,
                    error_code=error_code,
                    error_message=safe_message,
                    duration_ms=duration_ms,
                )
            except Exception:
                logger.error(
                    "Failed to persist terminal failure state for job_id=%s", job_id
                )
        finally:
            # Drop reference to in-memory upload bytes immediately after execution
            validated = None

    def shutdown(self, *, wait: bool = True) -> None:
        if not self._shutdown:
            self._shutdown = True
            self._executor.shutdown(wait=wait, cancel_futures=False)
