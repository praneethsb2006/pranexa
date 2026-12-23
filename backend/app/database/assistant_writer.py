from typing import Protocol

from fastapi import HTTPException, Request


class AssistantMessageWriteError(Exception):
    """Base error for sanitized assistant-message persistence failures."""


class AssistantMessageWriterUnavailable(AssistantMessageWriteError):
    """Raised when the trusted writer cannot connect to its database service."""


class AssistantMessageWriter(Protocol):
    async def write_assistant_message(
        self,
        *,
        conversation_id: str,
        user_id: str,
        content: str,
    ) -> None:
        ...


def get_assistant_message_writer(request: Request) -> AssistantMessageWriter:
    writer = getattr(request.app.state, "assistant_message_writer", None)
    if writer is None:
        raise HTTPException(
            status_code=503,
            detail="Assistant message storage is unavailable.",
        )
    return writer
