from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import JSONResponse

from app.api.dependencies.auth import AuthenticatedUser, get_authenticated_user
from app.database.postgres_lifecycle_writer import (
    PostgresLifecycleWriter,
)
from app.schemas.chat import ChatRequest
from app.services.ai_service import AIProvider
from app.services.chat_service import get_chat_status, process_chat


router = APIRouter()


def get_ai_provider(request: Request) -> AIProvider:
    provider = getattr(request.app.state, "ai_provider", None)
    if provider is None:
        raise RuntimeError("AI provider is not initialized.")
    return provider


def get_lifecycle_writer(
    request: Request,
) -> PostgresLifecycleWriter:
    lifecycle_writer = getattr(request.app.state, "lifecycle_writer", None)
    if lifecycle_writer is None:
        raise HTTPException(
            status_code=503,
            detail="Lifecycle database writer is not configured.",
        )
    return lifecycle_writer


@router.post("/chat")
async def chat(
    request: ChatRequest,
    authenticated_user: AuthenticatedUser = Depends(get_authenticated_user),
    ai_provider: AIProvider = Depends(get_ai_provider),
    lifecycle_writer: PostgresLifecycleWriter = Depends(get_lifecycle_writer),
) -> JSONResponse:
    try:
        result = await process_chat(
            request,
            user_id=authenticated_user.user_id,
            supabase_client=authenticated_user.supabase,
            ai_provider=ai_provider,
            lifecycle_writer=lifecycle_writer,
        )
    except RuntimeError as error:
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "request_id": str(request.request_id),
                "error": {
                    "code": "database_unavailable",
                    "message": "The request could not be checked. Retry with this same request ID.",
                },
                "retryable": True,
            },
        )

    return JSONResponse(
        status_code=result.status_code,
        content=result.envelope,
    )


@router.get("/chat/requests/{request_id}")
async def get_chat_request_status(
    request_id: UUID,
    authenticated_user: AuthenticatedUser = Depends(get_authenticated_user),
    lifecycle_writer: PostgresLifecycleWriter = Depends(get_lifecycle_writer),
) -> JSONResponse:
    try:
        result = await get_chat_status(
            lifecycle_writer=lifecycle_writer,
            user_id=authenticated_user.user_id,
            request_id=str(request_id),
        )
    except RuntimeError:
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "request_id": str(request_id),
                "error": {
                    "code": "database_unavailable",
                    "message": "The request could not be checked. Retry with this same request ID.",
                },
                "retryable": True,
            },
        )

    return JSONResponse(
        status_code=result.status_code,
        content=result.envelope,
    )