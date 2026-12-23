import re
import unittest
from pathlib import Path


MIGRATION_PATH = (
    Path(__file__).resolve().parents[2]
    / "supabase"
    / "migrations"
    / "20261104194500_create_chat_request_reservations.sql"
)


def migration_source():
    return MIGRATION_PATH.read_text(encoding="utf-8")


def migration_sql():
    sql = migration_source()
    sql = re.sub(r"/\*.*?\*/", "", sql, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", sql, flags=re.MULTILINE).lower()


class ChatReservationMigrationContractTests(unittest.TestCase):
    """Static SQL contract checks; these tests do not connect to PostgreSQL."""

    @classmethod
    def setUpClass(cls):
        cls.source = migration_source()
        cls.sql = migration_sql()

    def test_migration_is_forward_only_and_transaction_wrapped(self):
        self.assertIn("begin;", self.sql)
        self.assertIn("commit;", self.sql)
        self.assertIn(
            "create table private.chat_request_reservations",
            self.sql,
        )

    def test_request_identity_is_scoped_by_user_and_request_key(self):
        self.assertRegex(
            self.sql,
            r"primary key\s*\(\s*user_id\s*,\s*request_id\s*\)",
        )
        self.assertRegex(
            self.sql,
            r"user_id uuid not null\s+references auth\.users\s*"
            r"\(id\) on delete cascade",
        )

    def test_table_columns_payload_hash_message_and_mode_are_constrained(self):
        for column in (
            "user_id uuid not null",
            "request_id uuid not null",
            "payload_hash bytea not null",
            "requested_conversation_id uuid",
            "user_message text",
            "mode text not null",
            "status text not null",
            "claim_token uuid",
            "lease_expires_at timestamptz",
            "attempt_count smallint not null",
            "completed_conversation_id uuid",
            "user_message_id uuid",
            "assistant_message_id uuid",
            "response_text text",
            "completed_at timestamptz",
            "failure_code text",
            "created_at timestamptz not null default now()",
            "updated_at timestamptz not null default now()",
        ):
            self.assertIn(column, self.sql)

        self.assertIn("payload_hash bytea not null", self.sql)
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*octet_length\(payload_hash\)\s*=\s*32\s*\)",
        )
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*char_length\(user_message\)\s+between\s+1\s+and\s+10000\s*\)",
        )
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*mode in\s*\(\s*'explain'\s*,\s*'learn'\s*,\s*'solve'\s*\)\s*\)",
        )
        self.assertNotRegex(
            self.sql,
            r"\b(?:exception|stack_trace|api_response|secret)\s+(?:text|varchar)",
        )

    def test_statuses_attempts_and_claim_fields_are_constrained(self):
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*status in\s*"
            r"\(\s*'pending'\s*,\s*'completed'\s*,\s*'failed'\s*\)\s*\)",
        )
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*attempt_count between 1 and 5\s*\)",
        )
        state_shape = re.search(
            r"constraint chat_request_reservations_state_shape\s+"
            r"check\s*\((.*?)\),\s*"
            r"constraint chat_request_reservations_timestamp_consistency",
            self.sql,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(state_shape)
        state_constraint = state_shape.group(1)
        self.assertRegex(
            state_constraint,
            r"status = 'pending'\s+"
            r"and user_message is not null\s+"
            r"and claim_token is not null\s+"
            r"and lease_expires_at is not null",
        )
        self.assertNotIn("lease_expires_at > created_at", state_constraint)

    def test_completed_and_failed_states_require_safe_replay_fields(self):
        for field in (
            "completed_conversation_id is not null",
            "user_message_id is not null",
            "assistant_message_id is not null",
            "response_text is not null",
            "completed_at is not null",
        ):
            self.assertIn(field, self.sql)

        self.assertRegex(
            self.sql,
            r"char_length\(response_text\) between 1 and 100000",
        )
        self.assertIn("status = 'failed'", self.sql)
        self.assertIn("failure_code is not null", self.sql)
        self.assertIn("user_message is null", self.sql)
        self.assertIn("updated_at >= created_at", self.sql)
        self.assertIn("completed_at >= created_at", self.sql)
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*failure_code is null\s+or failure_code in\s*"
            r"\(\s*'ai_unavailable'\s*,\s*'generation_failed'\s*,\s*"
            r"'attempts_exhausted'\s*\)\s*\)",
        )

    def test_existing_user_conversation_and_message_relationships_are_referenced(self):
        relationships = {
            "user_id": (
                r"user_id uuid not null\s+references auth\.users\s*"
                r"\(id\) on delete cascade"
            ),
            "requested_conversation_id": (
                r"foreign key \(requested_conversation_id\)\s+"
                r"references public\.conversations \(id\) on delete restrict"
            ),
            "completed_conversation_id": (
                r"foreign key \(completed_conversation_id\)\s+"
                r"references public\.conversations \(id\) on delete restrict"
            ),
            "user_message_id": (
                r"foreign key \(user_message_id\)\s+"
                r"references public\.messages \(id\) on delete restrict"
            ),
            "assistant_message_id": (
                r"foreign key \(assistant_message_id\)\s+"
                r"references public\.messages \(id\) on delete restrict"
            ),
        }
        for relationship in relationships.values():
            self.assertRegex(self.sql, relationship)
        self.assertNotRegex(
            self.sql,
            r"references public\.(?:conversations|messages)\s*"
            r"\(id\) on delete cascade",
        )
        self.assertIn(
            "Foreign keys establish existence only. C2 must validate conversation",
            self.source,
        )
        self.assertIn(
            "ownership by user_id, message-to-conversation ownership, and message roles.",
            self.source,
        )

    def test_retention_and_stale_lease_indexes_are_present(self):
        self.assertRegex(
            self.sql,
            r"on private\.chat_request_reservations\s*"
            r"\(lease_expires_at\)\s*where status = 'pending'",
        )
        self.assertRegex(
            self.sql,
            r"on private\.chat_request_reservations\s*"
            r"\(created_at\)\s*where status in \('completed', 'failed'\)",
        )

    def test_reservation_schema_and_table_are_not_granted_to_browser_roles(self):
        self.assertRegex(
            self.sql,
            r"revoke all privileges on schema private\s+"
            r"from public, anon, authenticated, service_role",
        )
        self.assertRegex(
            self.sql,
            r"revoke all privileges on table private\.chat_request_reservations\s+"
            r"from public, anon, authenticated, service_role",
        )
        self.assertIn(
            "alter table private.chat_request_reservations\n"
            "    enable row level security",
            self.sql,
        )
        self.assertIn(
            "alter table private.chat_request_reservations\n"
            "    force row level security",
            self.sql,
        )
        self.assertNotRegex(self.sql, r"create\s+policy")
        self.assertNotRegex(self.sql, r"(?<!re)grant\s+")
        self.assertIn(
            "create schema if not exists private authorization current_user",
            self.sql,
        )
        self.assertIn("if private_owner is null", self.sql)
        self.assertIn(
            "pg_has_role(current_user, private_owner, 'usage')",
            self.sql,
        )
        self.assertIn(
            "has_schema_privilege(current_user, 'private', 'usage')",
            self.sql,
        )
        self.assertIn(
            "has_schema_privilege(current_user, 'private', 'create')",
            self.sql,
        )
        self.assertIn(
            "api_role_record.oid = private_owner",
            self.sql,
        )
        self.assertIn(
            "pg_has_role(api_role_record.oid, private_owner, 'member')",
            self.sql,
        )
        self.assertIn("has_schema_privilege(api_role, 'private', 'usage')", self.sql)
        self.assertIn("has_schema_privilege(api_role, 'private', 'create')", self.sql)
        self.assertIn(
            "has_table_privilege(\n"
            "                api_role,\n"
            "                'private.chat_request_reservations',\n"
            "                table_privilege\n"
            "            )",
            self.sql,
        )
        self.assertIn(
            "pg_has_role(api_role_record.oid, private_owner, 'member')",
            self.sql,
        )


if __name__ == "__main__":
    unittest.main()
