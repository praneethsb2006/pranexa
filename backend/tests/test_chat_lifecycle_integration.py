import unittest
from types import SimpleNamespace
from uuid import uuid4

from app.services.chat_service import (
    canonical_chat_payload_hash,
    process_chat,
)
from app.schemas.chat import ChatRequest


class FakeLifecycleWriter:
    def __init__(self):
        self.calls = []
        self.reserve_outcome = "CLAIMED"
        self.complete_outcome = "COMPLETED"

    async def call_rpc(self, function_name, args):
        self.calls.append((function_name, args))
        if function_name == "reserve_chat_request":
            if self.reserve_outcome == "CLAIMED":
                return (
                    "CLAIMED",
                    1,
                    "claim-token",
                    None,
                    None,
                    None,
                    None,
                    None,
                    None,
                    None,
                    None,
                )
            return (self.reserve_outcome,) + (None,) * 10
        if function_name == "complete_chat_request":
            if self.complete_outcome == "COMPLETED":
                return (
                    "COMPLETED",
                    1,
                    "conversation-complete",
                    "user-message",
                    "assistant-message",
                    "AI response",
                    "2026-09-27T00:00:01+00:00",
                    None,
                    None,
                )
            return ("LOST_CLAIM",) + (None,) * 8
        if function_name == "fail_chat_request":
            return (
                "FAILED_TERMINAL",
                1,
                "generation_failed",
                "2026-09-27T00:00:01+00:00",
            ) + (None,) * 5
        if function_name == "get_chat_request_status":
            return ("COMPLETED",) + (None,) * 9
        raise AssertionError(function_name)


class FakeProvider:
    def __init__(self):
        self.calls = []
        self.result = "AI response"
        self.error = None

    async def generate_response(self, *, message, mode, history):
        self.calls.append((message, mode, history))
        if self.error is not None:
            raise self.error
        return self.result


class FakeSupabaseClient:
    def table(self, _name):
        return SimpleNamespace(
            select=lambda *_args, **_kwargs: self,
            eq=lambda *_args, **_kwargs: self,
            limit=lambda *_args, **_kwargs: self,
            order=lambda *_args, **_kwargs: self,
            execute=lambda: SimpleNamespace(data=[]),
        )


class ChatLifecycleIntegrationTests(unittest.IsolatedAsyncioTestCase):
    async def test_confirmed_claim_precedes_provider(self):
        lifecycle = FakeLifecycleWriter()
        provider = FakeProvider()
        request = ChatRequest(
            request_id=uuid4(),
            message="Hello",
            mode="explain",
            conversation_id=None,
        )

        result = await process_chat(
            request,
            user_id="verified-user",
            supabase_client=FakeSupabaseClient(),
            ai_provider=provider,
            lifecycle_writer=lifecycle,
        )

        self.assertEqual(result.status_code, 200)
        self.assertEqual(result.envelope["status"], "completed")
        self.assertEqual(
            [call[0] for call in lifecycle.calls],
            ["reserve_chat_request", "complete_chat_request"],
        )
        self.assertEqual(len(provider.calls), 1)
        reserve_args = lifecycle.calls[0][1]
        complete_args = lifecycle.calls[-1][1]
        self.assertEqual(reserve_args[1], str(request.request_id))
        self.assertEqual(complete_args[1], str(request.request_id))

    async def test_provider_failure_calls_fail_rpc(self):
        lifecycle = FakeLifecycleWriter()
        provider = FakeProvider()
        provider.error = RuntimeError("provider failure")
        request = ChatRequest(
            request_id=uuid4(),
            message="Hello",
            mode="explain",
            conversation_id=None,
        )

        result = await process_chat(
            request,
            user_id="verified-user",
            supabase_client=FakeSupabaseClient(),
            ai_provider=provider,
            lifecycle_writer=lifecycle,
        )

        self.assertEqual(
            [call[0] for call in lifecycle.calls],
            ["reserve_chat_request", "fail_chat_request"],
        )
        self.assertEqual(result.status_code, 409)

    async def test_completed_replay_has_no_provider_call(self):
        lifecycle = FakeLifecycleWriter()
        lifecycle.reserve_outcome = "ALREADY_COMPLETED"
        provider = FakeProvider()
        request = ChatRequest(
            request_id=uuid4(),
            message="Hello",
            mode="explain",
            conversation_id=None,
        )

        result = await process_chat(
            request,
            user_id="verified-user",
            supabase_client=FakeSupabaseClient(),
            ai_provider=provider,
            lifecycle_writer=lifecycle,
        )

        self.assertEqual(result.status_code, 200)
        self.assertEqual(provider.calls, [])
        self.assertEqual(
            [call[0] for call in lifecycle.calls],
            ["reserve_chat_request"],
        )

    def test_canonical_payload_hash_vector(self):
        request_id = uuid4()
        digest = canonical_chat_payload_hash(
            message="Hello",
            mode="explain",
            conversation_id=None,
        )
        self.assertEqual(
            digest.hex(),
            "0b5e0fccdf5d1af3497077e31608cbd334c4b2f98f0cb624353aadd7a654eb60",
        )
        self.assertIsInstance(request_id, type(request_id))


if __name__ == "__main__":
    unittest.main()
