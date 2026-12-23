import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000600_refactor_fail_chat_request.sql"
)


def _source() -> str:
    text = MIGRATION_PATH.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", text, flags=re.MULTILINE).lower()


def _function_body(sql: str) -> str:
    match = re.search(
        r"create or replace function private\.fail_chat_request"
        r"\(.*?\).*?"
        r"as \$function\$(.*?)\$function\$;",
        sql,
        flags=re.DOTALL,
    )
    if match is None:
        raise AssertionError("fail_chat_request contract not found")
    return match.group(1)


class FailChatRequestRefactorMigrationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sql = _source()
        cls.body = _function_body(cls.sql)

    def test_fail_signature_and_lock_order(self):
        self.assertIn(
            "create or replace function private.fail_chat_request",
            self.sql,
        )
        writer_pos = self.body.find("private._assert_chat_writer")
        guard_pos = self.body.find("private._assert_chat_lifecycle_active")
        request_pos = self.body.find("private._lifecycle_advisory_lock")
        conversation_pos = self.body.find(
            "'conversation'",
            request_pos + 1,
        )
        reservation_pos = self.body.find(
            "for update",
            conversation_pos + 1,
        )
        lease_pos = self.body.find(
            "for update",
            reservation_pos + 1,
        )
        self.assertLess(writer_pos, guard_pos)
        self.assertLess(guard_pos, request_pos)
        self.assertLess(request_pos, conversation_pos)
        self.assertLess(conversation_pos, reservation_pos)
        self.assertLess(reservation_pos, lease_pos)

    def test_archive_terminal_already_failed_replay(self):
        self.assertIn("failure_code = 'conversation_archived'", self.body)
        self.assertIn("'already_failed'::text", self.body)
        self.assertIn("'conversation_archived'::text", self.body)
        self.assertIn("v_reservation.failed_at", self.body)
        self.assertIn("claim_token is not null", self.body)
        self.assertIn("lease_expires_at is not null", self.body)

    def test_caller_cannot_submit_archive_failure_code(self):
        self.assertIn(
            "p_failure_code not in ('ai_unavailable', 'generation_failed')",
            self.body,
        )
        self.assertNotRegex(
            self.body,
            r"p_failure_code\s*=\s*'conversation_archived'",
        )

    def test_completed_and_ordinary_failure_replays(self):
        self.assertIn("v_reservation.status = 'completed'", self.body)
        self.assertIn("'already_completed'::text", self.body)
        self.assertIn("v_reservation.status = 'failed'", self.body)
        self.assertIn("'already_failed'::text", self.body)
        self.assertIn("ai_unavailable", self.body)
        self.assertIn("generation_failed", self.body)
        self.assertIn("attempts_exhausted", self.body)

    def test_atomic_failure_update_and_reservation_lease_order(self):
        self.assertIn(
            "set status = 'failed'",
            self.body,
        )
        self.assertIn("failed_at = v_failed_at", self.body)
        self.assertIn("updated_at = v_now", self.body)
        self.assertGreaterEqual(
            self.body.count("select reservation.*"),
            3,
        )
        reservation_pos = self.body.find(
            "update private.chat_request_reservations"
        )
        lease_pos = self.body.find(
            "delete from private.conversation_generation_leases"
        )
        lease_lock_pos = self.body.find(
            "from private.conversation_generation_leases as lease"
        )
        self.assertLess(lease_lock_pos, reservation_pos)
        self.assertLess(reservation_pos, lease_pos)

    def test_security_search_path_and_grants(self):
        self.assertIn(
            "set search_path = pg_catalog, private, public, pg_temp",
            self.sql,
        )
        self.assertIn(
            "alter function private.fail_chat_request",
            self.sql,
        )
        self.assertIn(
            "grant execute on function private.fail_chat_request",
            self.sql,
        )
        self.assertIn(
            "revoke all privileges on table private.chat_request_reservations",
            self.sql,
        )

    def test_no_explicit_transaction_control(self):
        self.assertNotRegex(
            self.sql,
            r"^\s*(begin|commit|rollback)\s*;",
            re.IGNORECASE | re.MULTILINE,
        )


if __name__ == "__main__":
    unittest.main()
