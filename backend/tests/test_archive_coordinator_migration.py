import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000400_create_archive_coordinator.sql"
)
C2_STATUS_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261123170000_add_atomic_chat_request_lifecycle.sql"
)
FORWARD_ARCHIVE_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000000_add_archived_chat_request_reservation.sql"
)


def _source(path: Path) -> str:
    text = path.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", text, flags=re.MULTILINE).lower()


class ArchiveCoordinatorMigrationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sql = _source(MIGRATION_PATH)
        cls.c2_sql = _source(C2_STATUS_PATH)
        cls.archive_state_sql = _source(FORWARD_ARCHIVE_PATH)

    def test_archive_state_and_exact_result_contract(self):
        self.assertIn("add column archived_at timestamptz", self.sql)
        self.assertIn("status = 'failed'", self.sql)
        self.assertIn("failure_code = 'conversation_archived'", self.sql)
        self.assertIn("failed_at = v_now", self.sql)
        self.assertIn("updated_at = v_now", self.sql)
        self.assertIn("user_message = null", self.sql)
        self.assertIn("user_message_id = null", self.sql)
        self.assertIn("assistant_message_id = null", self.sql)
        self.assertIn("response_text = null", self.sql)
        self.assertIn("completed_conversation_id = null", self.sql)
        self.assertIn("completed_at = null", self.sql)
        self.assertIn("claim_token = null", self.sql)
        self.assertIn("lease_expires_at = null", self.sql)
        self.assertIn("'archived'::text", self.sql)
        self.assertIn("'already_archived'::text", self.sql)
        self.assertIn("'not_found'::text", self.sql)

    def test_archive_lock_order_and_fresh_revalidation(self):
        guard_pos = self.sql.find(
            "perform private._assert_chat_lifecycle_active"
        )
        advisory_pos = self.sql.find(
            "perform private._archive_conversation_advisory_lock"
        )
        conversation_lock_pos = self.sql.find(
            "for update"
        )
        reservation_lock_pos = self.sql.find(
            "for v_request_id in"
        )
        lease_lock_pos = self.sql.find(
            "for v_lease in"
        )
        revalidation_pos = self.sql.find(
            "foreach v_request_id"
        )
        self.assertNotEqual(guard_pos, -1)
        self.assertLess(guard_pos, advisory_pos)
        self.assertLess(advisory_pos, conversation_lock_pos)
        self.assertLess(conversation_lock_pos, reservation_lock_pos)
        self.assertLess(reservation_lock_pos, lease_lock_pos)
        self.assertLess(lease_lock_pos, revalidation_pos)
        self.assertIn("order by reservation.request_id", self.sql)
        self.assertIn("order by lease.request_id, lease.conversation_id", self.sql)

    def test_idempotent_already_archived_and_not_found(self):
        self.assertIn("if v_conversation.archived_at is not null", self.sql)
        self.assertIn("'already_archived'::text", self.sql)
        self.assertIn("v_conversation.archived_at", self.sql)
        self.assertIn("'not_found'::text", self.sql)
        self.assertIn("null::timestamptz", self.sql)
        self.assertIn("0::integer", self.sql)

    def test_security_definer_owner_and_grants(self):
        archive_signature = re.search(
            r"create function private\.archive_conversation.*?"
            r"as \$function\$",
            self.sql,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(archive_signature)
        self.assertIn("security definer", archive_signature.group(0))
        self.assertIn(
            "set search_path = pg_catalog, private, public, pg_temp",
            self.sql,
        )
        self.assertIn(
            "alter function private.archive_conversation(uuid,uuid) owner to",
            self.sql,
        )
        self.assertIn(
            "revoke all on function private.archive_conversation",
            self.sql,
        )
        self.assertIn(
            "grant execute on function private.archive_conversation",
            self.sql,
        )
        self.assertIn(
            "revoke all privileges on table private.user_lifecycle_guards",
            self.sql,
        )
        self.assertIn(
            "revoke all privileges on table public.conversations",
            self.sql,
        )
        self.assertIn(
            "function owner is a protected table owner",
            self.sql,
        )

    def test_no_explicit_transaction_control(self):
        self.assertNotRegex(
            self.sql,
            r"^\s*(begin|commit|rollback)\s*;",
            re.IGNORECASE | re.MULTILINE,
        )

    def test_other_fail_rpc_rejects_caller_archive_code(self):
        fail_match = re.search(
            r"create function private\.fail_chat_request"
            r"\(.*?\).*?"
            r"as \$function\$(.*?)\$function\$;",
            self.c2_sql,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(fail_match)
        fail_body = fail_match.group(1)
        self.assertIn("p_failure_code not in ('ai_unavailable', 'generation_failed')", fail_body)
        self.assertNotIn("'conversation_archived'", fail_body)


if __name__ == "__main__":
    unittest.main()
