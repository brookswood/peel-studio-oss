"""Tenant-scoped project endpoints and admin-gated status route.

Demonstrates strict per-tenant isolation:
- Demo reviewer (`tenant_id="demo-apple-review"`) sees ONLY isolated demo projects.
- User A can never list, read, or delete User B's projects (`404 Not Found`).
- Demo reviewer and standard beta creators receive `403 Forbidden` on admin routes.
"""

from __future__ import annotations

import secrets
import threading
from dataclasses import dataclass
from datetime import datetime, timezone

from fastapi import APIRouter, Depends, HTTPException, Request, status
from pydantic import BaseModel, Field

from app.routes.auth import DEMO_TENANT_ID, get_current_session
from app.security import SessionClaims

router = APIRouter(prefix="/api/v1", tags=["projects"])


@dataclass(frozen=True)
class ProjectRecord:
    project_id: str
    tenant_id: str
    title: str
    preset: str
    layer_count: int
    updated_at: str


class ProjectResponse(BaseModel):
    project_id: str
    tenant_id: str
    title: str
    preset: str
    layer_count: int
    updated_at: str


class ProjectListResponse(BaseModel):
    tenant_id: str
    projects: list[ProjectResponse]


class CreateProjectRequest(BaseModel):
    title: str = Field(..., min_length=1, max_length=120)
    preset: str = Field(default="1:1 Square", max_length=32)


class AdminStatusResponse(BaseModel):
    status: str
    total_projects: int


class ProjectStore:
    """Thread-safe in-memory project store strictly partitioned by tenant_id."""

    def __init__(self) -> None:
        self._lock = threading.Lock()
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self._projects: dict[str, ProjectRecord] = {
            "demo-proj-square-01": ProjectRecord(
                project_id="demo-proj-square-01",
                tenant_id=DEMO_TENANT_ID,
                title="Peel Studio Demo — Coffee Promo",
                preset="1:1 Square",
                layer_count=4,
                updated_at=now,
            ),
            "demo-proj-story-02": ProjectRecord(
                project_id="demo-proj-story-02",
                tenant_id=DEMO_TENANT_ID,
                title="Peel Studio Demo — Launch Story",
                preset="9:16 Story/Reel",
                layer_count=5,
                updated_at=now,
            ),
        }

    def list_for_tenant(self, tenant_id: str) -> list[ProjectRecord]:
        with self._lock:
            return [
                record
                for record in self._projects.values()
                if record.tenant_id == tenant_id
            ]

    def get_for_tenant(self, project_id: str, tenant_id: str) -> ProjectRecord | None:
        with self._lock:
            record = self._projects.get(project_id)
            if record is None or record.tenant_id != tenant_id:
                return None
            return record

    def create_for_tenant(
        self, *, tenant_id: str, title: str, preset: str
    ) -> ProjectRecord:
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        record = ProjectRecord(
            project_id=f"proj-{secrets.token_hex(6)}",
            tenant_id=tenant_id,
            title=title.strip(),
            preset=preset.strip(),
            layer_count=1,
            updated_at=now,
        )
        with self._lock:
            self._projects[record.project_id] = record
        return record

    def delete_for_tenant(self, project_id: str, tenant_id: str) -> bool:
        with self._lock:
            record = self._projects.get(project_id)
            if record is None or record.tenant_id != tenant_id:
                return False
            del self._projects[project_id]
            return True

    def count_all(self) -> int:
        with self._lock:
            return len(self._projects)


def _get_project_store(request: Request) -> ProjectStore:
    return request.app.state.project_store


def _to_response(record: ProjectRecord) -> ProjectResponse:
    return ProjectResponse(
        project_id=record.project_id,
        tenant_id=record.tenant_id,
        title=record.title,
        preset=record.preset,
        layer_count=record.layer_count,
        updated_at=record.updated_at,
    )


@router.get("/projects", response_model=ProjectListResponse)
def list_projects(
    claims: SessionClaims = Depends(get_current_session),
    store: ProjectStore = Depends(_get_project_store),
) -> ProjectListResponse:
    records = store.list_for_tenant(claims.tenant_id)
    return ProjectListResponse(
        tenant_id=claims.tenant_id,
        projects=[_to_response(r) for r in records],
    )


@router.post(
    "/projects", response_model=ProjectResponse, status_code=status.HTTP_201_CREATED
)
def create_project(
    payload: CreateProjectRequest,
    claims: SessionClaims = Depends(get_current_session),
    store: ProjectStore = Depends(_get_project_store),
) -> ProjectResponse:
    record = store.create_for_tenant(
        tenant_id=claims.tenant_id,
        title=payload.title,
        preset=payload.preset,
    )
    return _to_response(record)


@router.get("/projects/{project_id}", response_model=ProjectResponse)
def get_project(
    project_id: str,
    claims: SessionClaims = Depends(get_current_session),
    store: ProjectStore = Depends(_get_project_store),
) -> ProjectResponse:
    record = store.get_for_tenant(project_id, claims.tenant_id)
    if record is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )
    return _to_response(record)


@router.delete("/projects/{project_id}", status_code=status.HTTP_204_NO_CONTENT)
def delete_project(
    project_id: str,
    claims: SessionClaims = Depends(get_current_session),
    store: ProjectStore = Depends(_get_project_store),
) -> None:
    deleted = store.delete_for_tenant(project_id, claims.tenant_id)
    if not deleted:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Project not found",
        )


@router.get("/admin/status", response_model=AdminStatusResponse)
def admin_status(
    claims: SessionClaims = Depends(get_current_session),
    store: ProjectStore = Depends(_get_project_store),
) -> AdminStatusResponse:
    """Admin-only operational status endpoint; demo & beta users receive 403."""
    if not claims.is_admin or claims.role != "admin":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Admin access required",
        )
    return AdminStatusResponse(status="ok", total_projects=store.count_all())
