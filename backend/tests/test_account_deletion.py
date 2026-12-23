import os
import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

from fastapi.testclient import TestClient
from supabase import AuthApiError

from app.database.supabase_client import AdminSupabaseClientResource
from app.main import create_app


class AccountDeletionRouteTests(unittest.TestCase):
    def setUp(self):
        self.provider = Mock()
        self.provider.close = AsyncMock()
        self.writer = Mock()
        self.writer.call_rpc = AsyncMock()
        self.writer.close = AsyncMock()

        self.user_client = Mock()
        self.user_transport = Mock()
        self.user_client.auth.get_user.return_value = SimpleNamespace(
            user=SimpleNamespace(id="verified-user-id"),
        )
        self.user_resource = SimpleNamespace(
            client=self.user_client,
            transport=self.user_transport,
            close=Mock(),
        )

        self.admin_client = Mock()
        self.admin_transport = Mock()
        self.admin_resource = AdminSupabaseClientResource(
            self.admin_client,
            self.admin_transport,
        )

        self.app = create_app(
            ai_provider_factory=lambda: self.provider,
            lifecycle_writer=self.writer,
            account_deletion_writer=self.writer,
            user_supabase_client_factory=lambda _token: self.user_resource,
            admin_supabase_client_factory=lambda: self.admin_resource,
        )
        self.client = TestClient(self.app)
        self.client.__enter__()
        self.addCleanup(self.client.__exit__, None, None, None)

    def test_delete_uses_authenticated_id_not_client_id(self):
        self.writer.call_rpc.side_effect = [
            ("DELETING_STARTED",),
            ("COMPLETE",),
        ]
        self.admin_client.auth.admin.get_user_by_id.return_value = SimpleNamespace(
            user=None,
        )

        response = self.client.delete(
            "/account",
            headers={"Authorization": "Bearer valid-token"},
        )

        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json(), {"status": "deleted"})
        first_call = self.writer.call_rpc.await_args_list[0]
        self.assertEqual(first_call.args, ("begin_account_deletion", ("verified-user-id",)))
        self.admin_client.auth.admin.delete_user.assert_not_called()

    def test_phase_a_failure_is_sanitized_and_non_mutating(self):
        self.writer.call_rpc.side_effect = RuntimeError("secret database detail")

        with patch.dict(
            os.environ,
            {"APP_ENV": "development"},
            clear=False,
        ):
            response = self.client.delete(
                "/account",
                headers={"Authorization": "Bearer valid-token"},
            )

        self.assertEqual(response.status_code, 503)
        self.assertNotIn("secret database detail", response.text)
        self.admin_client.auth.admin.delete_user.assert_not_called()

    def test_phase_b_failure_preserves_deleting_state_and_is_retryable(self):
        self.writer.call_rpc.return_value = ("DELETING_STARTED",)
        self.admin_client.auth.admin.get_user_by_id.side_effect = AuthApiError(
            "unavailable",
            503,
            None,
        )

        response = self.client.delete(
            "/account",
            headers={"Authorization": "Bearer valid-token"},
        )

        self.assertEqual(response.status_code, 503)
        self.assertIn("account_deletion_pending", response.text)

    def test_admin_client_requires_secret_only_in_backend(self):
        source_path = os.path.join(
            os.path.dirname(__file__),
            "..",
            "app",
            "database",
            "supabase_client.py",
        )
        with open(source_path, "r", encoding="utf-8") as source:
            self.assertIn("_required_setting(\"SUPABASE_SECRET_KEY\")", source.read())

    def test_account_rpc_allowlist_is_dedicated(self):
        from app.database import postgres_lifecycle_writer as writer_module

        self.assertNotIn(
            "begin_account_deletion",
            writer_module._RPC_ALLOWLIST,
        )
        self.assertNotIn(
            "verify_account_deletion",
            writer_module._RPC_ALLOWLIST,
        )
        self.assertIn(
            "begin_account_deletion",
            writer_module._ACCOUNT_DELETION_RPC_ALLOWLIST,
        )
        self.assertIn(
            "verify_account_deletion",
            writer_module._ACCOUNT_DELETION_RPC_ALLOWLIST,
        )

    def test_account_writer_role_cannot_be_chat_writer_or_cleanup_role(self):
        from app.database.postgres_lifecycle_writer import (
            LifecycleWriterConfigurationError,
            _read_account_deletion_writer_settings,
        )

        with self.assertRaises(LifecycleWriterConfigurationError):
            _read_account_deletion_writer_settings(
                {
                    "ACCOUNT_DELETION_WRITER_DSN": "postgresql://unused",
                    "ACCOUNT_DELETION_WRITER_ROLE": "app.pranexa_chat_writer_role",
                }
            )


if __name__ == "__main__":
    unittest.main()
