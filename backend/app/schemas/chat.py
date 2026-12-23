from typing import Literal
from uuid import UUID, uuid4

from pydantic import BaseModel, Field
from pydantic import ConfigDict, field_validator


class ChatMessage(BaseModel):
    role: Literal["user", "assistant"]
    content: str = Field(..., min_length=1, max_length=10000)


class ChatRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")

    request_id: UUID = Field(default_factory=uuid4)
    message: str = Field(..., min_length=1, max_length=10000)
    mode: Literal["explain", "learn", "solve"] = "explain"
    conversation_id: UUID | None = None

    @field_validator("message")
    @classmethod
    def reject_whitespace_only(cls, value: str) -> str:
        if not value or value.strip() == "":
            raise ValueError("Message must contain non-whitespace characters.")
        return value


class ChatResponse(BaseModel):
    response: str
    mode: str
    conversation_id: str