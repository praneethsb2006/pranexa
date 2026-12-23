import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

from fastapi.testclient import TestClient
from supabase import AuthApiError

from app.database.supabase_client import UserSupabaseClientResource
from app.main import create_app


class ProtectedRouteTests(unittest.TestCase):
    def setUp(self):
        self.provider = Mock()
        self.provider.generate_response = AsyncMock()
        self.provider.close = AsyncMock()
        self.clients = []
        self.resources = []
        self.valid_user = False
        self.unexpected_auth_error = False
        self.observed_transport_state = []

        def create_user_client(_token):
            client = Mock()
            transport = Mock()
            transport.closed = False
            if self.valid_user:
                client.auth.get_user.return_value = SimpleNamespace(
                    user=SimpleNamespace(id="verified-user-id"),
                )
            elif self.unexpected_auth_error:
                client.auth.get_user.side_effect = RuntimeError(
                    "Authentication provider failed unexpectedly."
                )
            else:
                client.auth.get_user.side_effect = AuthApiError("invalid", 401, None)

            def close_transport():
                transport.closed = True

            transport.close.side_effect = close_transport
            self.clients.append(client)
            resource = UserSupabaseClientResource(client, transport)
            self.resources.append(resource)
            query = Mock()
            for method in ("select", "eq", "order", "limit"):
                getattr(query, method).return_value = query
            client.table.return_value = query

            def execute():
                self.observed_transport_state.append(transport.closed)
                return SimpleNamespace(data=[])

            query.execute.side_effect = execute
            return resource

        app = create_app(
            ai_provider_factory=lambda: self.provider,
            user_supabase_client_factory=create_user_client,
        )
        self.client = TestClient(app)
        self.client.__enter__()
        self.addCleanup(self.client.__exit__, None, None, None)

    def requests(self, headers=None):
        return (
            lambda: self.client.post(
                "/chat", headers=headers, json={"message": "Question"}
            ),
            lambda: self.client.get("/conversations", headers=headers),
            lambda: self.client.get(
                "/conversations/conversation-id/messages", headers=headers
            ),
        )

    def test_missing_credentials_do_not_access_services(self):
        for request in self.requests():
            with self.subTest(request=request):
                response = request()
                self.assertEqual(response.status_code, 401)
                self.assertEqual(response.headers["www-authenticate"], "Bearer")

        self.assertEqual(self.clients, [])
        self.provider.generate_response.assert_not_awaited()

    def test_invalid_credentials_do_not_access_data_or_ai(self):
        for request in self.requests(headers={"Authorization": "Bearer invalid"}):
            with self.subTest(request=request):
                response = request()
                self.assertEqual(response.status_code, 401)
                self.assertEqual(response.headers["www-authenticate"], "Bearer")
                self.assertNotIn("invalid", response.text)

        self.assertEqual(len(self.clients), 3)
        for client, resource in zip(self.clients, self.resources):
            client.table.assert_not_called()
            client.auth.close.assert_not_called()
            resource.transport.close.assert_called_once()
        self.provider.generate_response.assert_not_awaited()

    def test_transport_remains_open_during_protected_database_operation(self):
        self.valid_user = True

        response = self.client.get(
            "/conversations",
            headers={"Authorization": "Bearer valid-token"},
        )

        self.assertEqual(response.status_code, 200, response.text)
        self.assertEqual(self.observed_transport_state, [False])
        self.resources[0].transport.close.assert_called_once()
        self.assertTrue(self.resources[0].transport.closed)

    def test_unexpected_auth_error_propagates_and_closes_without_downstream_work(self):
        self.unexpected_auth_error = True

        with self.assertRaisesRegex(
            RuntimeError,
            "^Authentication provider failed unexpectedly\\.$",
        ):
            self.client.post(
                "/chat",
                headers={"Authorization": "Bearer valid-token"},
                json={"message": "Question"},
            )

        self.assertEqual(len(self.clients), 1)
        self.clients[0].auth.get_user.assert_called_once_with("valid-token")
        self.clients[0].table.assert_not_called()
        self.resources[0].transport.close.assert_called_once()
        self.provider.generate_response.assert_not_awaited()


if __name__ == "__main__":
    unittest.main()
