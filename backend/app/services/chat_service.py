import asyncio
import hashlib
import struct
from dataclasses import dataclass
from uuid import UUID

from supabase import Client

from app.database.postgres_lifecycle_writer import (
    LifecycleCommitUnknown,
    LifecycleRPCExecutionError,
    LifecycleWriterUnavailable,
    PostgresLifecycleWriter,
)
from app.schemas.chat import ChatMessage, ChatRequest
from app.services.ai_service import (
    AIProvider,
    AIServiceUnavailable,
    generate_ai_response,
)


MAX_HISTORY_MESSAGES = 50


@dataclass(frozen=True)
class ChatServiceResult:
    status_code: int
    envelope: dict


def canonical_chat_payload_hash(
    *,
    message: str,
    mode: str,
    conversation_id: UUID | None,
) -> bytes:
    message_bytes = message.encode("utf-8")
    mode_marker = {
        "explain": b"\x01",
        "learn": b"\x02",
        "solve": b"\x03",
    }[mode]
    conversation_marker = (
        b"\x00"
        if conversation_id is None
        else b"\x01" + conversation_id.bytes
    )
    payload = (
        b"PRANEXA-CHAT-V1"
        + struct.pack(">I", len(message_bytes))
        + message_bytes
        + mode_marker
        + conversation_marker
    )
    return hashlib.sha256(payload).digest()


def _completed_envelope(
    *,
    request_id: str,
    mode: str,
    conversation_id: str,
    response: str,
) -> dict:
    return {
        "status": "completed",
        "request_id": request_id,
        "mode": mode,
        "conversation_id": conversation_id,
        "response": response,
    }


def _in_progress(request_id: str) -> ChatServiceResult:
    return ChatServiceResult(
        202,
        {
            "status": "in_progress",
            "request_id": request_id,
            "retry_after_seconds": 3,
        },
    )


def _retryable(request_id: str) -> ChatServiceResult:
    return ChatServiceResult(
        503,
        {
            "status": "failed_retryable",
            "request_id": request_id,
            "error": {
                "code": "ai_unavailable",
                "message": "Retry the original request with the same request ID and payload.",
            },
            "retryable": True,
        },
    )


def _ordinary_terminal(
    *,
    request_id: str,
    code: str,
    message: str,
) -> ChatServiceResult:
    return ChatServiceResult(
        409,
        {
            "status": "failed_terminal",
            "request_id": request_id,
            "error": {
                "code": code,
                "message": message,
            },
            "retryable": False,
        },
    )


def _archived_terminal(request_id: str) -> ChatServiceResult:
    return ChatServiceResult(
        200,
        {
            "status": "failed_terminal",
            "request_id": request_id,
            "error": {
                "code": "conversation_archived",
                "message": "The conversation was archived.",
            },
            "retryable": False,
        },
    )


def _error(
    *,
    request_id: str,
    status_code: int,
    code: str,
    message: str,
    retryable: bool | None = None,
) -> ChatServiceResult:
    body = {
        "status": "error",
        "request_id": request_id,
        "error": {
            "code": code,
            "message": message,
        },
    }
    if retryable is not None:
        body["retryable"] = retryable
    return ChatServiceResult(status_code, body)


def _outcome_unknown(request_id: str) -> ChatServiceResult:
    return ChatServiceResult(
        503,
        {
            "status": "outcome_unknown",
            "request_id": request_id,
            "error": {
                "code": "completion_outcome_unknown",
                "message": "The completion could not be confirmed. Check this request before retrying.",
            },
            "status_url": f"/chat/requests/{request_id}",
            "retryable": True,
        },
    )


def _database_unavailable(request_id: str) -> ChatServiceResult:
    return ChatServiceResult(
        503,
        {
            "status": "error",
            "request_id": request_id,
            "error": {
                "code": "database_unavailable",
                "message": "The request could not be checked. Retry with this same request ID.",
            },
            "retryable": True,
        },
    )


async def _read_history(
    supabase_client: Client,
    *,
    conversation_id: str,
    user_id: str,
) -> list[ChatMessage]:
    conversation = (
        supabase_client.table("conversations")
        .select("id")
        .eq("id", conversation_id)
        .eq("user_id", user_id)
        .limit(1)
        .execute()
    )
    if not conversation.data:
        raise LookupError

    history_result = (
        supabase_client.table("messages")
        .select("role,content")
        .eq("conversation_id", conversation_id)
        .order("created_at", desc=True)
        .limit(MAX_HISTORY_MESSAGES)
        .execute()
    )
    history = [
        ChatMessage.model_validate(message)
        for message in reversed(history_result.data or [])
    ]
    return history


async def _reconcile_status(
    *,
    lifecycle_writer: PostgresLifecycleWriter,
    user_id: str,
    request_id: str,
) -> ChatServiceResult:
    try:
        status = await lifecycle_writer.call_rpc(
            "get_chat_request_status",
            (user_id, request_id),
        )
    except (LifecycleCommitUnknown, LifecycleWriterUnavailable):
        return _database_unavailable(request_id)
    except LifecycleRPCExecutionError:
        return _outcome_unknown(request_id)

    outcome = status[0]
    if outcome == "COMPLETED":
        conversation_id = status[3]
        if conversation_id is None:
            return _outcome_unknown(request_id)
        return ChatServiceResult(
            200,
            {
                "status": "completed",
                "request_id": request_id,
                "conversation_id": str(conversation_id),
                "response": status[6],
            },
        )
    if outcome == "CONVERSATION_ARCHIVED":
        return _archived_terminal(request_id)
    if outcome in {"FAILED_TERMINAL", "ATTEMPTS_EXHAUSTED"}:
        code = "generation_failed"
        if outcome == "ATTEMPTS_EXHAUSTED":
            code = "attempts_exhausted"
        return _ordinary_terminal(
            request_id=request_id,
            code=code,
            message=(
                "This request could not be completed."
                if code == "generation_failed"
                else "This request has reached its retry limit."
            ),
        )
    if outcome == "NOT_FOUND":
        return _error(
            request_id=request_id,
            status_code=404,
            code="not_found",
            message="The request was not found.",
        )
    return _outcome_unknown(request_id)


async def _renew_while_generating(
    *,
    lifecycle_writer: PostgresLifecycleWriter,
    user_id: str,
    request_id: str,
    claim_token: str,
):
    while True:
        await asyncio.sleep(15)
        try:
            result = await lifecycle_writer.call_rpc(
                "renew_chat_request_lease",
                (user_id, request_id, claim_token),
            )
        except LifecycleCommitUnknown:
            return ("UNKNOWN", None)
        except LifecycleRPCExecutionError:
            return ("UNKNOWN", None)
        except LifecycleWriterUnavailable:
            return ("UNKNOWN", None)

        if result[0] == "LOST_CLAIM":
            return ("LOST_CLAIM", result)
        if result[0] == "ALREADY_COMPLETED":
            return ("ALREADY_COMPLETED", result)
        if result[0] == "ALREADY_FAILED":
            return ("ALREADY_FAILED", result)


async def process_chat(
    request: ChatRequest,
    *,
    user_id: str,
    supabase_client: Client,
    ai_provider: AIProvider,
    lifecycle_writer: PostgresLifecycleWriter,
) -> ChatServiceResult:
    request_id = str(request.request_id)
    conversation_id = (
        str(request.conversation_id)
        if request.conversation_id is not None
        else None
    )

    # Reserve is one committed lifecycle RPC.
    try:
        reserve = await lifecycle_writer.call_rpc(
            "reserve_chat_request",
            (
                user_id,
                request_id,
                request.message,
                request.mode,
                conversation_id,
            ),
        )
    except LifecycleCommitUnknown:
        return _outcome_unknown(request_id)
    except (LifecycleRPCExecutionError, LifecycleWriterUnavailable):
        return _database_unavailable(request_id)

    reserve_outcome = reserve[0]

    if reserve_outcome == "ALREADY_COMPLETED":
        conversation_id = str(reserve[4]) if reserve[4] is not None else conversation_id
        return ChatServiceResult(
            200,
            _completed_envelope(
                request_id=request_id,
                mode=request.mode,
                conversation_id=conversation_id or "",
                response=str(reserve[7]),
            ),
        )
    if reserve_outcome == "CONVERSATION_ARCHIVED":
        return _archived_terminal(request_id)
    if reserve_outcome == "ARCHIVED_TARGET":
        return _error(
            request_id=request_id,
            status_code=409,
            code="conversation_archived",
            message="The conversation is archived.",
        )
    if reserve_outcome == "PAYLOAD_MISMATCH":
        return _error(
            request_id=request_id,
            status_code=409,
            code="payload_mismatch",
            message="This request ID was already used with a different payload.",
        )
    if reserve_outcome == "CONVERSATION_BUSY":
        return _error(
            request_id=request_id,
            status_code=409,
            code="conversation_busy",
            message="This conversation has another request in progress.",
        )
    if reserve_outcome == "FAILED_TERMINAL":
        code = "generation_failed"
        if reserve[9] == "attempts_exhausted":
            code = "attempts_exhausted"
        message = (
            "This request could not be completed."
            if code == "generation_failed"
            else "This request has reached its retry limit."
        )
        return _ordinary_terminal(
            request_id=request_id,
            code=code,
            message=message,
        )
    if reserve_outcome == "ATTEMPTS_EXHAUSTED":
        return _ordinary_terminal(
            request_id=request_id,
            code="attempts_exhausted",
            message="This request has reached its retry limit.",
        )
    if reserve_outcome == "NOT_FOUND":
        return _error(
            request_id=request_id,
            status_code=404,
            code="not_found",
            message="The request was not found.",
        )
    if reserve_outcome == "IN_PROGRESS":
        return _in_progress(request_id)

    claim_result = reserve
    if reserve_outcome == "RETRY_REQUIRED":
        try:
            claim_result = await lifecycle_writer.call_rpc(
                "claim_chat_request",
                (
                    user_id,
                    request_id,
                    request.message,
                    request.mode,
                    conversation_id,
                ),
            )
        except LifecycleCommitUnknown:
            return _outcome_unknown(request_id)
        except (LifecycleRPCExecutionError, LifecycleWriterUnavailable):
            return _database_unavailable(request_id)

    claim_outcome = claim_result[0]
    if claim_outcome == "ALREADY_COMPLETED":
        conversation_id = (
            str(claim_result[4])
            if claim_result[4] is not None
            else conversation_id
        )
        return ChatServiceResult(
            200,
            _completed_envelope(
                request_id=request_id,
                mode=request.mode,
                conversation_id=conversation_id or "",
                response=str(claim_result[7]),
            ),
        )
    if claim_outcome == "CONVERSATION_ARCHIVED":
        return _archived_terminal(request_id)
    if claim_outcome == "PAYLOAD_MISMATCH":
        return _error(
            request_id=request_id,
            status_code=409,
            code="payload_mismatch",
            message="This request ID was already used with a different payload.",
        )
    if claim_outcome == "CONVERSATION_BUSY":
        return _error(
            request_id=request_id,
            status_code=409,
            code="conversation_busy",
            message="This conversation has another request in progress.",
        )
    if claim_outcome == "FAILED_TERMINAL":
        return _ordinary_terminal(
            request_id=request_id,
            code="generation_failed",
            message="This request could not be completed.",
        )
    if claim_outcome == "ATTEMPTS_EXHAUSTED":
        return _ordinary_terminal(
            request_id=request_id,
            code="attempts_exhausted",
            message="This request has reached its retry limit.",
        )
    if claim_outcome == "NOT_FOUND":
        return _error(
            request_id=request_id,
            status_code=404,
            code="not_found",
            message="The request was not found.",
        )
    if claim_outcome != "CLAIMED":
        if claim_outcome == "IN_PROGRESS":
            return _in_progress(request_id)
        return _outcome_unknown(request_id)

    claim_token = claim_result[2]
    if claim_token is None:
        return _outcome_unknown(request_id)

    history: list[ChatMessage] = []
    if conversation_id is not None:
        try:
            history = await _read_history(
                supabase_client,
                conversation_id=conversation_id,
                user_id=user_id,
            )
        except LookupError:
            return _error(
                request_id=request_id,
                status_code=404,
                code="not_found",
                message="The request was not found.",
            )

    renew_task = asyncio.create_task(
        _renew_while_generating(
            lifecycle_writer=lifecycle_writer,
            user_id=user_id,
            request_id=request_id,
            claim_token=str(claim_token),
        )
    )
    provider_task = asyncio.create_task(
        ai_provider.generate_response(
            message=request.message,
            mode=request.mode,
            history=history,
        )
    )

    done, pending = await asyncio.wait(
        {renew_task, provider_task},
        return_when=asyncio.FIRST_COMPLETED,
    )

    if renew_task in done:
        renew_state = renew_task.result()
        if renew_state[0] == "UNKNOWN":
            provider_task.cancel()
            try:
                await provider_task
            except asyncio.CancelledError:
                pass
            return _outcome_unknown(request_id)
        if renew_state[0] != "UNKNOWN":
            provider_task.cancel()
            try:
                await provider_task
            except asyncio.CancelledError:
                pass
            if renew_state[0] == "LOST_CLAIM":
                return _outcome_unknown(request_id)
            if renew_state[0] == "ALREADY_COMPLETED":
                return await _reconcile_status(
                    lifecycle_writer=lifecycle_writer,
                    user_id=user_id,
                    request_id=request_id,
                )
            if renew_state[0] == "ALREADY_FAILED":
                renew_result = renew_state[1]
                failure_code = (
                    renew_result[8]
                    if renew_result is not None
                    and len(renew_result) > 8
                    else None
                )
                if failure_code == "conversation_archived":
                    return _archived_terminal(request_id)
                if failure_code == "attempts_exhausted":
                    return _ordinary_terminal(
                        request_id=request_id,
                        code="attempts_exhausted",
                        message="This request has reached its retry limit.",
                    )
                return _ordinary_terminal(
                    request_id=request_id,
                    code="generation_failed",
                    message="This request could not be completed.",
                )

    if provider_task not in done:
        renew_task.cancel()
        try:
            await renew_task
        except asyncio.CancelledError:
            pass
        done, pending = await asyncio.wait(
            {provider_task},
            return_when=asyncio.FIRST_COMPLETED,
        )

    try:
        provider_response = await provider_task
    except asyncio.CancelledError:
        return _outcome_unknown(request_id)
    except AIServiceUnavailable:
        renew_task.cancel()
        try:
            await renew_task
        except asyncio.CancelledError:
            pass
        return await _fail_provider(
            lifecycle_writer=lifecycle_writer,
            user_id=user_id,
            request_id=request_id,
            claim_token=str(claim_token),
            failure_code="ai_unavailable",
            request_id_for_envelope=request_id,
        )
    except Exception:
        renew_task.cancel()
        try:
            await renew_task
        except asyncio.CancelledError:
            pass
        return await _fail_provider(
            lifecycle_writer=lifecycle_writer,
            user_id=user_id,
            request_id=request_id,
            claim_token=str(claim_token),
            failure_code="generation_failed",
            request_id_for_envelope=request_id,
        )

    renew_task.cancel()
    try:
        await renew_task
    except asyncio.CancelledError:
        pass

    try:
        complete = await lifecycle_writer.call_rpc(
            "complete_chat_request",
            (
                user_id,
                request_id,
                str(claim_token),
                provider_response,
            ),
        )
    except LifecycleCommitUnknown:
        return await _reconcile_status(
            lifecycle_writer=lifecycle_writer,
            user_id=user_id,
            request_id=request_id,
        )
    except (LifecycleRPCExecutionError, LifecycleWriterUnavailable):
        return _database_unavailable(request_id)

    complete_outcome = complete[0]
    if complete_outcome in {"COMPLETED", "ALREADY_COMPLETED"}:
        conversation_id = str(complete[2]) if complete[2] is not None else conversation_id
        if conversation_id is None:
            return _outcome_unknown(request_id)
        return ChatServiceResult(
            200,
            _completed_envelope(
                request_id=request_id,
                mode=request.mode,
                conversation_id=conversation_id,
                response=str(complete[5]),
            ),
        )
    if complete_outcome == "ALREADY_FAILED":
        if complete[7] == "conversation_archived":
            return _archived_terminal(request_id)
        code = str(complete[7])
        if code == "attempts_exhausted":
            return _ordinary_terminal(
                request_id=request_id,
                code="attempts_exhausted",
                message="This request has reached its retry limit.",
            )
        return _ordinary_terminal(
            request_id=request_id,
            code="generation_failed",
            message="This request could not be completed.",
        )
    if complete_outcome == "LOST_CLAIM":
        return _outcome_unknown(request_id)
    return _outcome_unknown(request_id)


async def _fail_provider(
    *,
    lifecycle_writer: PostgresLifecycleWriter,
    user_id: str,
    request_id: str,
    claim_token: str,
    failure_code: str,
    request_id_for_envelope: str,
) -> ChatServiceResult:
    try:
        failed = await lifecycle_writer.call_rpc(
            "fail_chat_request",
            (
                user_id,
                request_id,
                claim_token,
                failure_code,
            ),
        )
    except LifecycleCommitUnknown:
        return await _reconcile_status(
            lifecycle_writer=lifecycle_writer,
            user_id=user_id,
            request_id=request_id,
        )
    except (LifecycleRPCExecutionError, LifecycleWriterUnavailable):
        return _database_unavailable(request_id_for_envelope)

    outcome = failed[0]
    if outcome == "FAILED_RETRYABLE":
        return _retryable(request_id_for_envelope)
    if outcome == "ATTEMPTS_EXHAUSTED":
        return _ordinary_terminal(
            request_id=request_id_for_envelope,
            code="attempts_exhausted",
            message="This request has reached its retry limit.",
        )
    if outcome == "FAILED_TERMINAL":
        return _ordinary_terminal(
            request_id=request_id_for_envelope,
            code="generation_failed",
            message="This request could not be completed.",
        )
    if outcome == "ALREADY_COMPLETED":
        return await _reconcile_status(
            lifecycle_writer=lifecycle_writer,
            user_id=user_id,
            request_id=request_id,
        )
    if outcome == "ALREADY_FAILED":
        if failed[2] == "conversation_archived":
            return _archived_terminal(request_id_for_envelope)
        if failed[2] == "attempts_exhausted":
            return _ordinary_terminal(
                request_id=request_id_for_envelope,
                code="attempts_exhausted",
                message="This request has reached its retry limit.",
            )
        return _ordinary_terminal(
            request_id=request_id_for_envelope,
            code="generation_failed",
            message="This request could not be completed.",
        )
    if outcome == "LOST_CLAIM":
        return _outcome_unknown(request_id_for_envelope)
    return _outcome_unknown(request_id_for_envelope)


async def get_chat_status(
    *,
    lifecycle_writer: PostgresLifecycleWriter,
    user_id: str,
    request_id: str,
) -> ChatServiceResult:
    try:
        status = await lifecycle_writer.call_rpc(
            "get_chat_request_status",
            (user_id, request_id),
        )
    except LifecycleCommitUnknown:
        return _database_unavailable(request_id)
    except LifecycleRPCExecutionError:
        return _database_unavailable(request_id)
    except LifecycleWriterUnavailable:
        return _database_unavailable(request_id)

    outcome = status[0]
    if outcome == "NOT_FOUND":
        return _error(
            request_id=request_id,
            status_code=404,
            code="not_found",
            message="The request was not found.",
        )
    if outcome == "COMPLETED":
        if status[3] is None:
            return _outcome_unknown(request_id)
        return ChatServiceResult(
            200,
            {
                "status": "completed",
                "request_id": request_id,
                "conversation_id": str(status[3]),
                "response": status[6],
            },
        )
    if outcome == "CONVERSATION_ARCHIVED":
        return ChatServiceResult(
            200,
            {
                "status": "failed_terminal",
                "request_id": request_id,
                "error": {
                    "code": "conversation_archived",
                    "message": "The conversation was archived.",
                },
                "retryable": False,
            },
        )
    if outcome == "FAILED_RETRYABLE":
        return ChatServiceResult(
            200,
            {
                "status": "failed_retryable",
                "request_id": request_id,
                "retry_with_same_payload": True,
            },
        )
    if outcome == "RECOVERY_AVAILABLE":
        return ChatServiceResult(
            200,
            {
                "status": "recovery_available",
                "request_id": request_id,
                "retry_with_same_payload": True,
            },
        )
    if outcome == "FAILED_TERMINAL":
        return ChatServiceResult(
            200,
            {
                "status": "failed_terminal",
                "request_id": request_id,
                "error": {
                    "code": "generation_failed",
                    "message": "This request could not be completed.",
                },
                "retryable": False,
            },
        )
    if outcome == "ATTEMPTS_EXHAUSTED":
        return ChatServiceResult(
            200,
            {
                "status": "failed_terminal",
                "request_id": request_id,
                "error": {
                    "code": "attempts_exhausted",
                    "message": "This request has reached its retry limit.",
                },
                "retryable": False,
            },
        )
    if outcome == "IN_PROGRESS":
        return ChatServiceResult(
            200,
            {
                "status": "in_progress",
                "request_id": request_id,
            },
        )
    return _outcome_unknown(request_id)
