import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000500_refactor_canonical_lifecycle_rpcs.sql"
)


def _source() -> str:
    text = MIGRATION_PATH.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", text, flags=re.MULTILINE).lower()


def _function_body(sql: str, name: str) -> str:
    match = re.search(
        rf"create or replace function private\.{re.escape(name)}"
        rf"\(.*?\).*?as \$function\$(.*?)\$function\$;",
        sql,
        flags=re.DOTALL,
    )
    if match is None:
        raise AssertionError(f"Function contract not found: {name}")
    return match.group(1)


class CanonicalLifecycleRefactorMigrationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sql = _source()

    def test_five_rpc_signatures_are_present(self):
        for name in (
            "reserve_chat_request",
            "claim_chat_request",
            "renew_chat_request_lease",
            "complete_chat_request",
            "get_chat_request_status",
        ):
            with self.subTest(function=name):
                self.assertIn(
                    f"create or replace function private.{name}",
                    self.sql,
                )

    def test_advisory_lock_derivation_is_canonical(self):
        self.assertIn("pranexa:c2.5c:lock:v1:request", self.sql)
        self.assertIn("pranexa:c2.5c:lock:v1:conversation", self.sql)
        self.assertIn("pg_catalog.uuid_send(p_user_id)", self.sql)
        self.assertIn("pg_catalog.uuid_send(p_identity_id)", self.sql)
        self.assertIn("2147483648", self.sql)
        self.assertIn("4294967296", self.sql)
        self.assertIn("pg_catalog.pg_advisory_xact_lock(", self.sql)
        self.assertIn("_lifecycle_advisory_lock_pair", self.sql)

    def test_mutating_rpcs_acquire_guard_and_request_lock(self):
        for name in (
            "reserve_chat_request",
            "claim_chat_request",
            "renew_chat_request_lease",
            "complete_chat_request",
        ):
            body = _function_body(self.sql, name)
            with self.subTest(function=name):
                self.assertIn(
                    "private._assert_chat_lifecycle_active",
                    body,
                )
                writer_pos = body.find("private._assert_chat_writer")
                guard_pos = body.find(
                    "private._assert_chat_lifecycle_active"
                )
                request_pos = body.find(
                    "private._lifecycle_advisory_lock"
                )
                self.assertNotEqual(writer_pos, -1)
                self.assertLess(writer_pos, guard_pos)
                self.assertLess(guard_pos, request_pos)
                self.assertIn("private._lifecycle_advisory_lock", body)
                self.assertIn("'request'", body)

    def test_status_is_one_statement_without_lifecycle_locks(self):
        body = _function_body(self.sql, "get_chat_request_status")
        status_signature = re.search(
            r"create or replace function private\.get_chat_request_status"
            r".*?language sql",
            self.sql,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(status_signature)
        self.assertNotIn("_assert_chat_lifecycle_active", body)
        self.assertNotRegex(body, r"\bfor\s+(?:share|update|key share)\b")
        self.assertNotIn("pg_advisory", body)
        self.assertIn("conversation_archived", body)
        self.assertIn("statement_timestamp()", body)

    def test_reserve_and_claim_archive_outcomes(self):
        reserve = _function_body(self.sql, "reserve_chat_request")
        claim = _function_body(self.sql, "claim_chat_request")
        self.assertIn("archived_target", reserve)
        self.assertIn("conversation_archived", reserve)
        self.assertIn("conversation_archived", claim)
        self.assertIn("payload_mismatch", reserve)
        self.assertIn("payload_mismatch", claim)

    def test_renew_and_complete_archive_replay(self):
        renew = _function_body(self.sql, "renew_chat_request_lease")
        complete = _function_body(self.sql, "complete_chat_request")
        self.assertIn("already_failed", renew)
        self.assertIn("conversation_archived", renew)
        self.assertIn("v_reservation.status is distinct from 'completed'", renew)
        self.assertIn("already_completed", complete)
        self.assertIn("already_failed", complete)
        self.assertIn("conversation_archived", complete)

    def test_null_completion_uses_three_candidate_and_no_lease(self):
        complete = _function_body(self.sql, "complete_chat_request")
        self.assertIn("for v_attempt in 1..3", complete)
        self.assertIn("v_candidate_ids", complete)
        self.assertIn("v_requested_was_null", complete)
        self.assertIn("v_pair_first", complete)
        self.assertIn("v_pair_second", complete)
        self.assertIn("for v_pair_index", complete)
        self.assertIn("v_candidate_id <> all(v_candidate_ids)", complete)
        self.assertIn("v_pair_seen", complete)
        self.assertIn("for v_i in 1..cardinality(v_pair_first)", complete)
        self.assertIn("for v_j in (v_i + 1)..cardinality(v_pair_first)", complete)
        self.assertIn("on conflict (id) do nothing", complete)
        self.assertIn("get diagnostics v_rows = row_count", complete)
        self.assertIn("pg_catalog.pg_advisory_xact_lock", complete)
        self.assertIn("pg_catalog.gen_random_uuid()", complete)
        self.assertIn(
            "private._lifecycle_advisory_lock(\n            'conversation'",
            complete,
        )
        self.assertIn(
            "where lease.user_id = p_user_id",
            complete,
        )
        self.assertIn(
            "and lease.request_id = p_request_id",
            complete,
        )

    def test_reserve_attempt_five_persists_exhaustion(self):
        reserve = _function_body(self.sql, "reserve_chat_request")
        self.assertIn("attempt_count = 5", reserve)
        self.assertIn("attempts_exhausted", reserve)
        self.assertIn("failed_at = v_now", reserve)

    def test_security_owner_grants_and_no_explicit_transaction_control(self):
        self.assertIn(
            "alter function %s owner to %i",
            self.sql,
        )
        self.assertIn(
            "grant execute on function private.reserve_chat_request",
            self.sql,
        )
        self.assertIn(
            "revoke all privileges on table private.chat_request_reservations",
            self.sql,
        )
        self.assertNotRegex(
            self.sql,
            r"^\s*(begin|commit|rollback)\s*;",
            re.IGNORECASE | re.MULTILINE,
        )


if __name__ == "__main__":
    unittest.main()
