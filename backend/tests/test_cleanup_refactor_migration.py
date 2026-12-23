import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000700_refactor_cleanup_one_candidate.sql"
)


def _source() -> str:
    text = MIGRATION_PATH.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", text, flags=re.MULTILINE).lower()


def _function_body(sql: str) -> str:
    match = re.search(
        r"create or replace function private\.cleanup_chat_request_reservations"
        r"\(.*?\).*?"
        r"as \$function\$(.*?)\$function\$;",
        sql,
        flags=re.DOTALL,
    )
    if match is None:
        raise AssertionError("Cleanup function contract not found")
    return match.group(1)


class CleanupRefactorMigrationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sql = _source()
        cls.body = _function_body(cls.sql)

    def test_cleanup_signature_and_integer_contract(self):
        self.assertIn(
            "create or replace function private.cleanup_chat_request_reservations(p_batch_size integer)",
            self.sql,
        )
        self.assertIn("returns integer", self.sql)
        self.assertIn("p_batch_size <> 1", self.body)
        self.assertIn("return 1", self.body)
        self.assertIn("return 0", self.body)

    def test_nonlocking_discovery_and_no_skip_locked(self):
        self.assertIn("limit 1", self.body)
        self.assertNotIn("skip locked", self.body)
        self.assertIn("order by reservation.created_at", self.body)

    def test_retention_predicates_include_archive(self):
        self.assertIn("interval '30 days'", self.body)
        self.assertIn("interval '7 days'", self.body)
        self.assertIn("'conversation_archived'", self.body)
        self.assertNotIn("'ai_unavailable'", self.body)

    def test_canonical_lock_order(self):
        guard_pos = self.body.find("private.user_lifecycle_guards")
        request_pos = self.body.find(
            "private._lifecycle_advisory_lock(\n        'request'"
        )
        conversation_pos = self.body.find(
            "private._lifecycle_advisory_lock(\n            'conversation'"
        )
        reservation_pos = self.body.find(
            "from private.chat_request_reservations",
            conversation_pos,
        )
        lease_pos = self.body.find(
            "from private.conversation_generation_leases",
            reservation_pos,
        )
        delete_pos = self.body.find(
            "delete from private.chat_request_reservations"
        )
        self.assertNotEqual(guard_pos, -1)
        self.assertLess(guard_pos, request_pos)
        self.assertLess(request_pos, conversation_pos)
        self.assertLess(conversation_pos, reservation_pos)
        self.assertLess(reservation_pos, lease_pos)
        self.assertLess(lease_pos, delete_pos)
        self.assertIn(
            "v_canonical_conversation_id is distinct",
            self.body,
        )

    def test_no_conversation_or_message_delete(self):
        self.assertNotRegex(
            self.body,
            r"delete\s+from\s+(public\.conversations|public\.messages)",
        )

    def test_malformed_state_and_matching_lease_fail_closed(self):
        self.assertIn(
            "chat reservation invariant violation",
            self.body,
        )
        self.assertIn(
            "lease.conversation_id = v_canonical_conversation_id",
            self.body,
        )
        self.assertIn(
            "lease.request_id = v_candidate_request_id",
            self.body,
        )
        self.assertGreaterEqual(
            self.body.count("raise exception"),
            5,
        )

    def test_security_owner_and_grants(self):
        self.assertIn(
            "alter function private.cleanup_chat_request_reservations(integer)",
            self.sql,
        )
        self.assertIn(
            "revoke all on function private.cleanup_chat_request_reservations",
            self.sql,
        )
        self.assertIn(
            "grant execute on function private.cleanup_chat_request_reservations",
            self.sql,
        )
        self.assertNotRegex(
            self.sql,
            r"^\s*(begin|commit|rollback)\s*;",
            re.IGNORECASE | re.MULTILINE,
        )


if __name__ == "__main__":
    unittest.main()
