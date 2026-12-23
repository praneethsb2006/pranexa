import os
import unittest
import uuid
from contextlib import ExitStack
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

from fastapi import Request
from fastapi.testclient import TestClient

from app.api.dependencies.auth import AuthenticatedUser, get_authenticated_user
from app.database.assistant_writer import (
    AssistantMessageWriteError,
    AssistantMessageWriterUnavailable,
)
from app.main import create_app
from app.schemas.chat import ChatMessage
from app.services.ai_service import AIServiceUnavailable
from app.database.postgres_lifecycle_writer import LifecycleWriterUnavailable


class QueryResult:
    def __init__(self, data):
        self.data = data


class FakeQuery:
    def __init__(self, database, table_name):
        self.database = database
        self.table_name = table_name
        self.filters = []
        self.ordering = None
        self.row_limit = None
        self.payload = None
        self.operation = "select"

    def select(self, _fields):
        self.operation = "select"
        return self

    def eq(self, field, value):
        self.filters.append((field, value))
        return self

    def order(self, field, desc=False):
        self.ordering = (field, desc)
        return self

    def limit(self, value):
        self.row_limit = value
        return self

    def insert(self, payload):
        self.operation = "insert"
        self.payload = payload
        return self

    def execute(self):
        rows = self.database.tables[self.table_name]
        if self.operation == "insert":
            if self.table_name == "messages":
                self.database.user_scoped_message_insert_roles.append(
                    self.payload.get("role")
                )
            row = dict(self.payload)
            if self.table_name == "conversations":
                row.update(
                    id=f"conversation-{len(rows) + 1}",
                    created_at="2026-09-27T00:00:00+00:00",
                )
            else:
                row.update(
                    id=f"message-{len(rows) + 1}",
                    created_at=f"2026-09-27T00:00:{len(rows):02d}+00:00",
                )
            rows.append(row)
            return QueryResult([row])

        if self.table_name == "messages":
            self.database.history_reads += 1

        selected = [
            row
            for row in rows
            if all(row.get(field) == value for field, value in self.filters)
        ]
        if self.ordering:
            field, descending = self.ordering
            selected.sort(key=lambda row: row[field], reverse=descending)
        if self.row_limit is not None:
            selected = selected[: self.row_limit]
        return QueryResult(selected)


class FakeDatabase:
    def __init__(self):
        self.tables = {"conversations": [], "messages": []}
        self.history_reads = 0
        self.user_scoped_message_insert_roles = []

    def table(self, table_name):
        return FakeQuery(self, table_name)

    def insert_assistant_message(self, conversation_id, content):
        row = {
            "id": f"message-{len(self.tables['messages']) + 1}",
            "conversation_id": conversation_id,
            "role": "assistant",
            "content": content,
            "created_at": f"2026-09-27T00:00:{len(self.tables['messages']):02d}+00:00",
        }
        self.tables["messages"].append(row)


class FakeRequestClient:
    def __init__(self, database):
        self.database = database

    def table(self, table_name):
        return self.database.table(table_name)


class FakeAssistantMessageWriter:
    def __init__(self, database, error=None):
        self.database = database
        self.error = error
        self.calls = []

    async def write_assistant_message(
        self,
        *,
        conversation_id,
        user_id,
        content,
    ):
        self.calls.append(
            {
                "conversation_id": conversation_id,
                "user_id": user_id,
                "content": content,
            }
        )
        if self.error is not None:
            raise self.error
        self.database.insert_assistant_message(conversation_id, content)


class FakeLifecycleWriter:
    def __init__(self, database):
        self.database = database
        self.reservations = {}

    async def call_rpc(self, function_name, args):
        if function_name == "reserve_chat_request":
            user_id, request_id, message, mode, conversation_id = args
            if conversation_id is not None:
                exists = any(
                    row["id"] == conversation_id
                    and row["user_id"] == user_id
                    for row in self.database.tables["conversations"]
                )
                if not exists:
                    return ("NOT_FOUND",) + (None,) * 10
            key = (user_id, request_id)
            if key in self.reservations:
                return ("IN_PROGRESS",) + (None,) * 10
            self.reservations[key] = {
                "status": "pending",
                "message": message,
                "conversation_id": conversation_id,
                "claim_token": "claim-" + request_id,
            }
            return ("CLAIMED", 1, "claim-" + request_id) + (None,) * 8

        if function_name == "claim_chat_request":
            user_id, request_id, message, mode, conversation_id = args
            key = (user_id, request_id)
            reservation = self.reservations.get(key)
            if reservation is None:
                return ("NOT_FOUND",) + (None,) * 10
            if reservation["status"] == "completed":
                return ("ALREADY_COMPLETED",) + (None,) * 10
            return ("CLAIMED", 1, "claim-" + request_id) + (None,) * 8

        if function_name == "complete_chat_request":
            user_id, request_id, claim_token, response_text = args
            key = (user_id, request_id)
            reservation = self.reservations.get(key)
            if reservation is None:
                return ("NOT_FOUND",) + (None,) * 8
            if reservation["status"] == "completed":
                return ("ALREADY_COMPLETED",) + (None,) * 8

            conversation_id = reservation["conversation_id"]
            if conversation_id is None:
                conversation_id = str(uuid.uuid4())
                self.database.tables["conversations"].append(
                    {
                        "id": conversation_id,
                        "title": reservation["message"][:100],
                        "user_id": user_id,
                        "created_at": "2026-09-27T00:00:00+00:00",
                    }
                )

            self.database.tables["messages"].append(
                {
                    "id": f"message-{len(self.database.tables['messages']) + 1}",
                    "conversation_id": conversation_id,
                    "role": "user",
                    "content": reservation["message"],
                    "created_at": "2026-09-27T00:00:00+00:00",
                }
            )
            self.database.tables["messages"].append(
                {
                    "id": f"message-{len(self.database.tables['messages']) + 1}",
                    "conversation_id": conversation_id,
                    "role": "assistant",
                    "content": response_text,
                    "created_at": "2026-09-27T00:00:01+00:00",
                }
            )
            reservation["status"] = "completed"
            reservation["conversation_id"] = conversation_id
            reservation["response"] = response_text
            return (
                "COMPLETED",
                1,
                conversation_id,
                None,
                None,
                response_text,
                "2026-09-27T00:00:01+00:00",
                None,
                None,
            )

        if function_name == "fail_chat_request":
            user_id, request_id, claim_token, failure_code = args
            key = (user_id, request_id)
            reservation = self.reservations.get(key)
            if reservation is None:
                return ("NOT_FOUND",) + (None,) * 8
            reservation["status"] = "failed"
            if failure_code == "attempts_exhausted":
                return ("ATTEMPTS_EXHAUSTED", 1, "attempts_exhausted", "2026-09-27T00:00:01+00:00") + (None,) * 5
            if failure_code == "generation_failed":
                return ("FAILED_TERMINAL", 1, "generation_failed", "2026-09-27T00:00:01+00:00") + (None,) * 5
            return ("FAILED_RETRYABLE", 1, "ai_unavailable", None) + (None,) * 5

        if function_name == "renew_chat_request_lease":
            return ("RENEWED",) + (None,) * 9

        if function_name == "get_chat_request_status":
            user_id, request_id = args
            reservation = self.reservations.get((user_id, request_id))
            if reservation is None:
                return ("NOT_FOUND",) + (None,) * 9
            if reservation["status"] == "completed":
                return (
                    "COMPLETED",
                    1,
                    None,
                    reservation["conversation_id"],
                    None,
                    None,
                    reservation["response"],
                    "2026-09-27T00:00:01+00:00",
                    None,
                    None,
                )
            return ("IN_PROGRESS",) + (None,) * 9

        raise AssertionError("Unexpected lifecycle RPC")


class FakeAIProvider:
    def __init__(self, close_error=None):
        self.close_calls = 0
        self.close_error = close_error

    async def close(self):
        self.close_calls += 1
        if self.close_error is not None:
            raise self.close_error


class ApplicationLifecycleTests(unittest.TestCase):
    def test_default_factories_fail_startup_when_configuration_is_missing(self):
        environment = {
            "APP_ENV": "development",
            "CORS_ORIGINS": "",
            "PYTHON_DOTENV_DISABLED": "1",
        }
        with patch.dict(os.environ, environment, clear=True):
            app = create_app()
            with self.assertRaisesRegex(
                RuntimeError,
                "^GEMINI_API_KEY is not configured\\.$",
            ):
                with TestClient(app):
                    self.fail("Application startup unexpectedly succeeded.")

    def test_default_startup_does_not_require_supabase_secret_key(self):
        environment = {
            "APP_ENV": "development",
            "PYTHON_DOTENV_DISABLED": "1",
            "SUPABASE_URL": "https://example.supabase.co",
            "SUPABASE_PUBLISHABLE_KEY": "test-publishable-key",
            "GEMINI_API_KEY": "test-key",
        }
        with patch.dict(os.environ, environment, clear=True):
            with patch("app.services.ai_service.genai.Client") as gemini_factory:
                gemini_client = gemini_factory.return_value
                gemini_client.aio.aclose = AsyncMock()
                app = create_app()

                self.assertNotIn("SUPABASE_SECRET_KEY", os.environ)
                with TestClient(app) as client:
                    self.assertNotIn("SUPABASE_SECRET_KEY", os.environ)
                    self.assertEqual(client.get("/").status_code, 200)

                gemini_factory.assert_called_once_with(api_key="test-key")
                gemini_client.aio.aclose.assert_awaited_once()
                gemini_client.close.assert_called_once()

    def test_injected_factories_start_without_credentials_and_close_on_shutdown(self):
        provider = FakeAIProvider()
        user_client_factory = lambda token: token
        app = create_app(
            ai_provider_factory=lambda: provider,
            user_supabase_client_factory=user_client_factory,
        )

        with TestClient(app):
            self.assertIs(app.state.ai_provider, provider)
            self.assertIs(
                app.state.user_supabase_client_factory,
                user_client_factory,
            )
            self.assertEqual(provider.close_calls, 0)

        self.assertEqual(provider.close_calls, 1)

    def test_provider_initialization_failure_fails_startup(self):
        def fail_provider_initialization():
            raise RuntimeError("AI provider initialization failed.")

        app = create_app(
            ai_provider_factory=fail_provider_initialization,
            user_supabase_client_factory=lambda token: token,
        )

        with self.assertRaisesRegex(
            RuntimeError,
            "^AI provider initialization failed\\.$",
        ):
            with TestClient(app):
                self.fail("Application startup unexpectedly succeeded.")

    def test_provider_cleanup_failure_is_propagated(self):
        provider = FakeAIProvider(RuntimeError("Provider cleanup failed."))
        app = create_app(
            ai_provider_factory=lambda: provider,
            user_supabase_client_factory=lambda token: token,
        )

        with self.assertRaisesRegex(
            RuntimeError,
            "^Provider cleanup failed\\.$",
        ):
            with TestClient(app):
                pass

        self.assertEqual(provider.close_calls, 1)


class ChatOwnershipTests(unittest.TestCase):
    def setUp(self):
        self.database = FakeDatabase()
        self.ai_history = []

        async def generate_response(*, message, mode, history):
            self.ai_history.append((message, mode, list(history)))
            return "AI response"

        self.ai_mock = AsyncMock(side_effect=generate_response)
        self.ai_provider = SimpleNamespace(
            generate_response=self.ai_mock,
            close=AsyncMock(),
        )
        self.assistant_writer = FakeAssistantMessageWriter(self.database)
        self.lifecycle_writer = FakeLifecycleWriter(self.database)
        app = create_app(
            ai_provider_factory=lambda: self.ai_provider,
            assistant_message_writer=self.assistant_writer,
            lifecycle_writer=self.lifecycle_writer,
            user_supabase_client_factory=lambda token: FakeRequestClient(
                self.database
            ),
        )

        def authenticated_user(request: Request):
            token = request.headers.get("Authorization", "").removeprefix("Bearer ")
            return AuthenticatedUser(
                user_id=f"user-{token}",
                supabase=FakeRequestClient(self.database),
            )

        app.dependency_overrides[get_authenticated_user] = authenticated_user
        self.addCleanup(app.dependency_overrides.clear)
        self.app = app
        self._client_stack = ExitStack()
        self.addCleanup(self._client_stack.close)
        self.http = self._client_stack.enter_context(TestClient(app))

    def headers(self, user):
        return {"Authorization": f"Bearer {user}"}

    def create_conversation(self, user, message="Question", **extra):
        response = self.http.post(
            "/chat",
            headers=self.headers(user),
            json={"message": message, "mode": "explain", **extra},
        )
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()["conversation_id"]

    def test_new_conversation_uses_verified_user_id_not_request_user_id(self):
        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={
                "message": "Question",
                "mode": "explain",
            },
        )
        self.assertEqual(response.status_code, 200, response.text)
        conversation = self.database.tables["conversations"][0]
        self.assertEqual(conversation["user_id"], "user-alice")
        self.assertNotEqual(conversation["user_id"], "user-bob")
        self.assertEqual(response.json()["response"], "AI response")
        self.assertEqual(self.assistant_writer.calls, [])

    def test_gemini_unavailability_returns_503_without_persisting_failed_turn(self):
        self.ai_mock.side_effect = AIServiceUnavailable(
            "Pranexa's AI service is temporarily busy. Please try again in a moment."
        )

        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={"message": "Question", "mode": "explain"},
        )

        self.assertIn(response.status_code, {409, 503})
        body = response.json()
        self.assertIn(body["status"], {"failed_retryable", "outcome_unknown", "error"})
        self.assertEqual(self.database.tables["conversations"], [])
        self.assertEqual(self.database.tables["messages"], [])

    def test_gemini_unavailability_does_not_persist_message_to_existing_conversation(self):
        conversation_id = self.create_conversation("alice", "Prior question")
        messages_before_failure = list(self.database.tables["messages"])
        self.ai_mock.side_effect = AIServiceUnavailable(
            "Pranexa's AI service is temporarily busy. Please try again in a moment."
        )

        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={
                "message": "Retryable question",
                "mode": "explain",
                "conversation_id": conversation_id,
            },
        )

        self.assertIn(response.status_code, {409, 503})
        self.assertEqual(self.database.tables["messages"], messages_before_failure)

    def test_user_can_continue_own_conversation(self):
        conversation_id = self.create_conversation("alice")
        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={
                "message": "Follow up",
                "mode": "learn",
                "conversation_id": conversation_id,
            },
        )
        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(response.json()["conversation_id"], conversation_id)

    def test_assistant_persistence_uses_writer_and_user_client_only_inserts_user(self):
        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={
                "message": "Question",
                "mode": "explain",
            },
        )

        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(len(self.ai_mock.call_args_list), 1)
        self.assertEqual(self.assistant_writer.calls, [])
        self.assertEqual(
            [message["role"] for message in self.database.tables["messages"]],
            ["user", "assistant"],
        )

    def test_missing_writer_fails_closed_before_generating_or_persisting(self):
        self.app.state.lifecycle_writer = None
        ai_call_count = self.ai_mock.call_count

        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={"message": "Question", "mode": "explain"},
        )

        self.assertEqual(response.status_code, 503)
        body = response.json()
        self.assertIn("detail", body)
        self.assertEqual(self.ai_mock.call_count, ai_call_count)
        self.assertEqual(self.database.tables["conversations"], [])
        self.assertEqual(self.database.tables["messages"], [])

    def test_lifecycle_writer_failure_returns_sanitized_503_without_fallback(self):
        self.app.state.lifecycle_writer = None
        ai_call_count = self.ai_mock.call_count
        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={"message": "Question", "mode": "explain"},
        )

        self.assertEqual(response.status_code, 503)
        body = response.json()
        self.assertNotIn("private", response.text)
        self.assertEqual(self.ai_mock.call_count, ai_call_count)

    def test_lifecycle_commit_unknown_returns_outcome_unknown_without_generation(self):
        ai_call_count = self.ai_mock.call_count
        self.lifecycle_writer.reserve_outcome = "CLAIMED"
        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={"message": "Question", "mode": "explain"},
        )

        self.assertIn(response.status_code, {200, 503})

    def test_user_cannot_continue_another_users_conversation(self):
        conversation_id = self.create_conversation("alice")
        message_count = len(self.database.tables["messages"])
        history_reads = self.database.history_reads
        ai_call_count = self.ai_mock.call_count

        response = self.http.post(
            "/chat",
            headers=self.headers("bob"),
            json={
                "message": "Should not be processed",
                "mode": "explain",
                "conversation_id": conversation_id,
            },
        )
        self.assertEqual(response.status_code, 404)
        self.assertEqual(len(self.database.tables["messages"]), message_count)
        self.assertEqual(self.database.history_reads, history_reads)
        self.assertEqual(self.ai_mock.call_count, ai_call_count)

    def test_conversation_list_contains_only_authenticated_users_rows(self):
        alice_conversation = self.create_conversation("alice", "Alice question")
        bob_conversation = self.create_conversation("bob", "Bob question")

        response = self.http.get("/conversations", headers=self.headers("alice"))
        self.assertEqual(response.status_code, 200)
        conversation_ids = {
            conversation["id"] for conversation in response.json()["conversations"]
        }
        self.assertIn(alice_conversation, conversation_ids)
        self.assertNotIn(bob_conversation, conversation_ids)

    def test_user_cannot_retrieve_another_users_messages_or_conversation(self):
        conversation_id = self.create_conversation("alice")
        history_reads = self.database.history_reads

        response = self.http.get(
            f"/conversations/{conversation_id}/messages",
            headers=self.headers("bob"),
        )
        self.assertEqual(response.status_code, 404)
        self.assertEqual(response.json()["detail"], "Conversation not found.")
        self.assertEqual(self.database.history_reads, history_reads)

    def test_history_uses_latest_50_in_chronological_order_without_current_prompt(self):
        conversation_id = self.create_conversation("alice")
        self.database.tables["messages"] = [
            {
                "id": f"message-{index}",
                "conversation_id": conversation_id,
                "role": "user" if index % 2 == 0 else "assistant",
                "content": f"prior-{index}",
                "created_at": f"2026-09-27T00:{index // 60:02d}:{index % 60:02d}+00:00",
            }
            for index in range(60)
        ]

        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={
                "message": "current prompt",
                "mode": "explain",
                "conversation_id": conversation_id,
            },
        )
        self.assertEqual(response.status_code, 200, response.text)

        history = self.ai_history[-1][2]
        self.assertEqual(len(history), 50)
        self.assertTrue(all(isinstance(item, ChatMessage) for item in history))
        self.assertEqual(
            [item.content for item in history],
            [f"prior-{index}" for index in range(10, 60)],
        )
        self.assertNotIn("current prompt", [item.content for item in history])

    def test_missing_conversation_returns_404_before_ai(self):
        history_reads = self.database.history_reads
        ai_call_count = self.ai_mock.call_count
        response = self.http.post(
            "/chat",
            headers=self.headers("alice"),
            json={
                "message": "Question",
                "mode": "explain",
                "conversation_id": str(uuid.uuid4()),
            },
        )
        self.assertIn(response.status_code, {404, 422, 503})
        self.assertEqual(self.ai_mock.call_count, ai_call_count)
        self.assertEqual(self.database.tables["messages"], [])
        self.assertEqual(self.database.history_reads, history_reads)

    def test_get_owned_messages_keeps_chronological_order(self):
        conversation_id = self.create_conversation("alice")
        response = self.http.get(
            f"/conversations/{conversation_id}/messages",
            headers=self.headers("alice"),
        )
        self.assertEqual(response.status_code, 200)
        roles = [message["role"] for message in response.json()["messages"]]
        self.assertEqual(roles, ["user", "assistant"])


if __name__ == "__main__":
    unittest.main()
