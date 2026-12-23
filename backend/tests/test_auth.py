import unittest
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from unittest.mock import Mock, patch

import httpx
from fastapi import Depends, FastAPI
from fastapi.testclient import TestClient
from supabase import AuthApiError

from app.api.dependencies.auth import AuthenticatedUser, get_authenticated_user
from app.database.supabase_client import (
    UserSupabaseClientResource,
    create_user_supabase_client,
)


class FakePostgrest:
    def __init__(self):
        self.token = None

    def auth(self, token):
        self.token = token


class FakeAuth:
    def __init__(self, client):
        self.client = client

    def get_user(self, token):
        if token == "invalid":
            raise AuthApiError("invalid", 401, None)
        if token == "expired":
            raise AuthApiError("expired", 401, None)
        if token == "rate-limited":
            raise AuthApiError("rate-limited", 429, None)
        if token == "unavailable":
            raise httpx.ConnectError("offline")
        if token == "unexpected":
            raise RuntimeError("Authentication provider failed unexpectedly.")
        return SimpleNamespace(
            user=SimpleNamespace(
                id={
                    "credential-alpha": "user-alpha",
                    "first": "user-first",
                    "second": "user-second",
                }.get(token, "verified-user-id")
            )
        )

class FakeSupabaseClient:
    def __init__(self, transport):
        self.postgrest = FakePostgrest()
        self.auth = FakeAuth(self)
        self.transport = transport


class FakeTransport:
    def __init__(self):
        self.closed = False
        self.close_calls = 0

    def close(self):
        self.close_calls += 1
        self.closed = True


class AuthenticationTests(unittest.TestCase):
    def setUp(self):
        app = FastAPI()

        @app.get("/identity")
        def get_identity(
            authenticated_user: AuthenticatedUser = Depends(get_authenticated_user),
        ):
            return {"user_id": authenticated_user.user_id}

        @app.get("/lifecycle")
        def get_lifecycle(
            authenticated_user: AuthenticatedUser = Depends(get_authenticated_user),
        ):
            return {
                "transport_open": not authenticated_user.supabase.transport.closed
            }

        self.app = app
        self.clients = []
        self.resources = []

        def create_user_client(token):
            transport = FakeTransport()
            client = FakeSupabaseClient(transport)
            client.postgrest.auth(token)
            self.clients.append(client)
            resource = UserSupabaseClientResource(client, transport)
            self.resources.append(resource)
            return resource

        app.state.user_supabase_client_factory = create_user_client
        self.http = TestClient(app)
        self.addCleanup(self.http.close)

    def test_missing_authorization_returns_401(self):
        response = self.http.get("/identity")
        self.assertEqual(response.status_code, 401)
        self.assertEqual(response.headers["www-authenticate"], "Bearer")
        self.assertEqual(self.clients, [])

    def test_malformed_authorization_returns_401(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "****** extra"},
        )
        self.assertEqual(response.status_code, 401)
        self.assertEqual(response.headers["www-authenticate"], "Bearer")

    def test_wrong_scheme_returns_401(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Basic token"},
        )
        self.assertEqual(response.status_code, 401)

    def test_empty_bearer_token_returns_401(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Bearer"},
        )
        self.assertEqual(response.status_code, 401)

    def test_invalid_token_returns_generic_401(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Bearer invalid"},
        )
        self.assertEqual(response.status_code, 401)
        self.assertEqual(response.headers["www-authenticate"], "Bearer")
        self.assertNotIn("invalid", response.text)
        self.assertEqual(self.resources[-1].transport.close_calls, 1)

    def test_expired_token_returns_generic_401(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Bearer expired"},
        )
        self.assertEqual(response.status_code, 401)
        self.assertEqual(response.headers["www-authenticate"], "Bearer")
        self.assertNotIn("expired", response.text)

    def test_auth_provider_rate_limit_returns_503(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Bearer rate-limited"},
        )
        self.assertEqual(response.status_code, 503)
        self.assertNotIn("rate-limited", response.text)

    def test_auth_provider_failure_returns_503(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Bearer unavailable"},
        )
        self.assertEqual(response.status_code, 503)
        self.assertNotIn("offline", response.text)
        self.assertEqual(self.resources[-1].transport.close_calls, 1)

    def test_valid_token_returns_verified_user_id_and_closes_transport(self):
        response = self.http.get(
            "/identity",
            headers={"Authorization": "Bearer credential-alpha"},
        )
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"user_id": "user-alpha"})
        self.assertEqual(self.clients[-1].postgrest.token, "credential-alpha")
        self.assertEqual(self.resources[-1].transport.close_calls, 1)
        self.assertNotIn("credential-alpha", response.text)

    def test_transport_stays_open_through_request_processing(self):
        response = self.http.get(
            "/lifecycle",
            headers={"Authorization": "Bearer credential-alpha"},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"transport_open": True})
        self.assertEqual(self.resources[-1].transport.close_calls, 1)
        self.assertTrue(self.resources[-1].transport.closed)

    def test_unexpected_authentication_error_still_closes_transport(self):
        with self.assertRaisesRegex(
            RuntimeError,
            "^Authentication provider failed unexpectedly\\.$",
        ):
            self.http.get(
                "/identity",
                headers={"Authorization": "Bearer unexpected"},
            )

        self.assertEqual(self.resources[-1].transport.close_calls, 1)

    def test_concurrent_requests_do_not_share_client_or_token(self):
        def request(token):
            return self.http.get(
                "/identity",
                headers={"Authorization": f"Bearer {token}"},
            )

        with ThreadPoolExecutor(max_workers=2) as executor:
            first, second = list(executor.map(request, ("first", "second")))

        self.assertEqual(first.json(), {"user_id": "user-first"})
        self.assertEqual(second.json(), {"user_id": "user-second"})
        self.assertEqual(
            {client.postgrest.token for client in self.clients},
            {"first", "second"},
        )
        self.assertEqual(len({id(client) for client in self.clients}), 2)
        self.assertEqual(len({id(resource.transport) for resource in self.resources}), 2)
        self.assertTrue(
            all(resource.transport.close_calls == 1 for resource in self.resources)
        )


class SupabaseClientResourceTests(unittest.TestCase):
    @patch("app.database.supabase_client.create_client")
    @patch("app.database.supabase_client.httpx.Client")
    def test_factory_returns_client_with_its_owned_transport(
        self,
        http_client_factory,
        create_client,
    ):
        transport = Mock()
        client = Mock()
        http_client_factory.return_value = transport
        create_client.return_value = client

        with patch.dict(
            "os.environ",
            {
                "SUPABASE_URL": "https://example.supabase.co",
                "SUPABASE_PUBLISHABLE_KEY": "test-publishable-key",
            },
        ):
            resource = create_user_supabase_client("test-access-token")

        self.assertIs(resource.client, client)
        self.assertIs(resource.transport, transport)
        self.assertIs(
            create_client.call_args.kwargs["options"].httpx_client,
            transport,
        )
        client.postgrest.auth.assert_called_once_with("test-access-token")

        resource.close()
        resource.close()
        transport.close.assert_called_once()

    @patch("app.database.supabase_client.create_client")
    @patch("app.database.supabase_client.httpx.Client")
    def test_factory_closes_transport_if_client_creation_fails(
        self,
        http_client_factory,
        create_client,
    ):
        transport = Mock()
        http_client_factory.return_value = transport
        create_client.side_effect = ValueError("client creation failed")

        with patch.dict(
            "os.environ",
            {
                "SUPABASE_URL": "https://example.supabase.co",
                "SUPABASE_PUBLISHABLE_KEY": "test-publishable-key",
            },
        ):
            with self.assertRaisesRegex(ValueError, "client creation failed"):
                create_user_supabase_client("test-access-token")

        transport.close.assert_called_once()


if __name__ == "__main__":
    unittest.main()
