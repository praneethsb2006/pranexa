import hashlib
import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261123170000_add_atomic_chat_request_lifecycle.sql"
)
FORWARD_ARCHIVE_MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000000_add_archived_chat_request_reservation.sql"
)
SPEC_PATH = ROOT / "docs" / "C2.5C-Revision-5-Final.md"
C1_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261104194500_create_chat_request_reservations.sql"
)


def _read_sql():
    sql = MIGRATION_PATH.read_text(encoding="utf-8")
    sql = re.sub(r"/\*.*?\*/", "", sql, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", sql, flags=re.MULTILINE).lower()


def _function_parts(sql, name):
    match = re.search(
        rf"create function private\.{re.escape(name)}\s*"
        r"\((.*?)\)\s*returns table\s*\((.*?)\)\s*"
        r"language\s+(?:plpgsql|sql).*?as \$function\$(.*?)\$function\$;",
        sql,
        flags=re.DOTALL,
    )
    if match is None:
        raise AssertionError(f"Function contract not found: {name}")
    return tuple(
        " ".join(part.split())
        for part in match.groups()
    )


def _outcomes(body):
    known = {
        "CLAIMED",
        "IN_PROGRESS",
        "RETRY_REQUIRED",
        "CONVERSATION_BUSY",
        "PAYLOAD_MISMATCH",
        "FAILED_TERMINAL",
        "FAILED_RETRYABLE",
        "ATTEMPTS_EXHAUSTED",
        "ALREADY_COMPLETED",
        "ALREADY_FAILED",
        "COMPLETED",
        "RECOVERY_AVAILABLE",
        "RENEWED",
        "LOST_CLAIM",
        "NOT_FOUND",
    }
    result_literals = re.findall(r"'([a-z_]+)'::text", body)
    case_results = re.findall(r"\bthen\s+'([a-z_]+)'", body)
    case_results.extend(re.findall(r"\belse\s+'([a-z_]+)'", body))
    assigned_results = re.findall(r":=\s*'([a-z_]+)'", body)
    return {
        match.upper()
        for match in result_literals + case_results + assigned_results
    } & known


class ChatLifecycleMigrationContractTests(unittest.TestCase):
    """Static contract checks. They read SQL text and never connect to PostgreSQL."""

    @classmethod
    def setUpClass(cls):
        cls.sql = _read_sql()
        cls.spec = SPEC_PATH.read_text(encoding="utf-8").lower()
        cls.c1_sql = C1_PATH.read_text(encoding="utf-8").lower()

    def test_six_signatures_and_ordered_result_columns_match_revision_5(self):
        expected = {
            "reserve_chat_request": (
                "p_user_id uuid, p_request_id uuid, p_message text, "
                "p_mode text, p_conversation_id uuid",
                "outcome text, attempt_count smallint, claim_token uuid, "
                "lease_expires_at timestamptz, completed_conversation_id uuid, "
                "user_message_id uuid, assistant_message_id uuid, response_text text, "
                "completed_at timestamptz, failure_code text, failed_at timestamptz",
            ),
            "claim_chat_request": (
                "p_user_id uuid, p_request_id uuid, p_message text, "
                "p_mode text, p_conversation_id uuid",
                "outcome text, attempt_count smallint, claim_token uuid, "
                "lease_expires_at timestamptz, completed_conversation_id uuid, "
                "user_message_id uuid, assistant_message_id uuid, response_text text, "
                "completed_at timestamptz, failure_code text, failed_at timestamptz",
            ),
            "renew_chat_request_lease": (
                "p_user_id uuid, p_request_id uuid, p_claim_token uuid",
                "outcome text, attempt_count smallint, lease_expires_at timestamptz, "
                "completed_conversation_id uuid, user_message_id uuid, "
                "assistant_message_id uuid, response_text text, completed_at timestamptz, "
                "failure_code text, failed_at timestamptz",
            ),
            "get_chat_request_status": (
                "p_user_id uuid, p_request_id uuid",
                "outcome text, attempt_count smallint, lease_expires_at timestamptz, "
                "completed_conversation_id uuid, user_message_id uuid, "
                "assistant_message_id uuid, response_text text, completed_at timestamptz, "
                "failure_code text, failed_at timestamptz",
            ),
            "fail_chat_request": (
                "p_user_id uuid, p_request_id uuid, p_claim_token uuid, "
                "p_failure_code text",
                "outcome text, attempt_count smallint, failure_code text, "
                "failed_at timestamptz, completed_conversation_id uuid, "
                "user_message_id uuid, assistant_message_id uuid, response_text text, "
                "completed_at timestamptz",
            ),
            "complete_chat_request": (
                "p_user_id uuid, p_request_id uuid, p_claim_token uuid, "
                "p_response_text text",
                "outcome text, attempt_count smallint, completed_conversation_id uuid, "
                "user_message_id uuid, assistant_message_id uuid, response_text text, "
                "completed_at timestamptz, failure_code text, failed_at timestamptz",
            ),
        }
        for name, (signature, result) in expected.items():
            with self.subTest(function=name):
                actual_signature, actual_result, _ = _function_parts(self.sql, name)
                self.assertEqual(actual_signature, signature)
                self.assertEqual(actual_result, result)

    def test_each_function_returns_only_its_approved_outcomes(self):
        expected = {
            "reserve_chat_request": {
                "CLAIMED",
                "ALREADY_COMPLETED",
                "IN_PROGRESS",
                "RETRY_REQUIRED",
                "CONVERSATION_BUSY",
                "PAYLOAD_MISMATCH",
                "FAILED_TERMINAL",
                "ATTEMPTS_EXHAUSTED",
                "NOT_FOUND",
            },
            "claim_chat_request": {
                "CLAIMED",
                "ALREADY_COMPLETED",
                "IN_PROGRESS",
                "CONVERSATION_BUSY",
                "PAYLOAD_MISMATCH",
                "FAILED_TERMINAL",
                "ATTEMPTS_EXHAUSTED",
                "NOT_FOUND",
            },
            "renew_chat_request_lease": {
                "RENEWED",
                "LOST_CLAIM",
                "ALREADY_COMPLETED",
                "ALREADY_FAILED",
                "NOT_FOUND",
            },
            "get_chat_request_status": {
                "IN_PROGRESS",
                "RECOVERY_AVAILABLE",
                "FAILED_RETRYABLE",
                "FAILED_TERMINAL",
                "ATTEMPTS_EXHAUSTED",
                "COMPLETED",
                "NOT_FOUND",
            },
            "fail_chat_request": {
                "FAILED_RETRYABLE",
                "FAILED_TERMINAL",
                "ATTEMPTS_EXHAUSTED",
                "ALREADY_FAILED",
                "LOST_CLAIM",
                "ALREADY_COMPLETED",
                "NOT_FOUND",
            },
            "complete_chat_request": {
                "COMPLETED",
                "ALREADY_COMPLETED",
                "ALREADY_FAILED",
                "LOST_CLAIM",
                "NOT_FOUND",
            },
        }
        for name, allowed in expected.items():
            with self.subTest(function=name):
                _, _, body = _function_parts(self.sql, name)
                self.assertEqual(_outcomes(body), allowed)

    def test_retry_required_shapes_and_claim_gate_are_distinct(self):
        _, _, body = _function_parts(self.sql, "reserve_chat_request")
        self.assertRegex(
            body,
            r"'retry_required'::text,\s*v_reservation\.attempt_count,"
            r"\s*null::uuid,\s*null::timestamptz,\s*null::uuid,\s*null::uuid,"
            r"\s*null::uuid,\s*null::text,\s*null::timestamptz,"
            r"\s*'ai_unavailable'::text,\s*null::timestamptz",
        )
        self.assertRegex(
            body,
            r"'retry_required'::text,\s*v_reservation\.attempt_count,"
            r"\s*null::uuid,\s*null::timestamptz,\s*null::uuid,\s*null::uuid,"
            r"\s*null::uuid,\s*null::text,\s*null::timestamptz,"
            r"\s*null::text,\s*null::timestamptz",
        )
        self.assertIn("attempt_count not between 1 and 4", body)
        self.assertIn("failure_code is null", self.sql)
        self.assertIn("only successful `claimed` authorizes", self.spec)

    def test_attempt_five_exhaustion_and_generation_failure_are_distinct(self):
        reserve = _function_parts(self.sql, "reserve_chat_request")[2]
        claim = _function_parts(self.sql, "claim_chat_request")[2]
        fail = _function_parts(self.sql, "fail_chat_request")[2]
        for body in (reserve, claim):
            self.assertIn("attempt_count = 5", body)
            self.assertIn("'attempts_exhausted'::text", body)
            self.assertIn("failed_at = v_now", body)
        self.assertIn("v_reservation.attempt_count = 5", fail)
        self.assertIn("v_outcome := 'attempts_exhausted'", fail)
        self.assertIn("v_stored_failure := 'generation_failed'", fail)
        self.assertIn("v_outcome := 'failed_terminal'", fail)
        self.assertIn("attempt_count between 1 and 5", self.c1_sql)
        self.assertIn("attempt_count = reservation.attempt_count + 1", claim)

    def test_status_is_single_read_only_statement_with_effective_exhaustion(self):
        status = _function_parts(self.sql, "get_chat_request_status")[2]
        self.assertNotRegex(status, r"\b(insert|update|delete)\s+(?:into|from)\b")
        self.assertNotRegex(status, r"\bfor\s+(?:update|key share)\b")
        self.assertIn("statement_timestamp()", status)
        self.assertIn("then 'attempts_exhausted'", status)
        self.assertIn("then state.failed_at else null::timestamptz", status)

    def test_hash_encoding_vectors_and_size_constraints_are_preserved(self):
        self.assertIn("pranexa-chat-v1", self.sql)
        self.assertIn("int4send(octet_length(message_bytes))", self.sql)
        self.assertIn("uuid_send(p_conversation_id)", self.sql)
        self.assertIn("decode('00', 'hex')", self.sql)
        self.assertIn("decode('01', 'hex')", self.sql)
        for mode, marker in (("explain", "01"), ("learn", "02"), ("solve", "03")):
            self.assertIn(f"when '{mode}' then decode('{marker}', 'hex')", self.sql)

        vectors = (
            ("Hello", "explain", None,
             "0b5e0fccdf5d1af3497077e31608cbd334c4b2f98f0cb624353aadd7a654eb60"),
            ("Hello", "learn", "123e4567-e89b-12d3-a456-426614174000",
             "66b9778e048200e93ddd1aaae14bdbe7c74d5b41ed7c391dc49c97e5e6497331"),
            ("café", "learn", "00000000-0000-4000-8000-000000000001",
             "96f5355976cf867db748dc78a9de05ea5af896593754326dad4b3d353efa2429"),
        )
        for message, mode, conversation_id, expected in vectors:
            prefix = b"PRANEXA-CHAT-V1"
            message_bytes = message.encode("utf-8")
            mode_byte = {"explain": b"\x01", "learn": b"\x02", "solve": b"\x03"}[mode]
            conversation = (
                b"\x00"
                if conversation_id is None
                else b"\x01" + bytes.fromhex(conversation_id.replace("-", ""))
            )
            payload = (
                prefix
                + len(message_bytes).to_bytes(4, "big")
                + message_bytes
                + mode_byte
                + conversation
            )
            self.assertEqual(hashlib.sha256(payload).hexdigest(), expected)
            self.assertIn(expected, self.spec)

        self.assertIn("octet_length(convert_to(response_text, 'utf8')) <= 400000", self.sql)
        self.assertIn("char_length(response_text) between 1 and 100000", self.c1_sql)

    def test_forward_archive_migration_contract_is_schema_canonical(self):
        source = FORWARD_ARCHIVE_MIGRATION_PATH.read_text(encoding="utf-8")
        sql = re.sub(r"/\*.*?\*/", "", source, flags=re.DOTALL)
        sql = re.sub(r"--.*?$", "", sql, flags=re.MULTILINE).lower()

        self.assertIn("begin;", sql)
        self.assertIn("lock table private.chat_request_reservations", sql)
        self.assertIn("commit;", sql)
        self.assertIn("conversation_archived", sql)
        self.assertIn("requested_conversation_id is not null", sql)
        self.assertIn("failed_at is not null", sql)
        self.assertIn("attempt_count between 1 and 5", sql)
        self.assertIn("user_message is null", sql)
        self.assertIn("user_message_id is null", sql)
        self.assertIn("assistant_message_id is null", sql)
        self.assertIn("response_text is null", sql)
        self.assertIn("completed_conversation_id is null", sql)
        self.assertIn("completed_at is null", sql)
        self.assertIn("claim_token is null", sql)
        self.assertIn("lease_expires_at is null", sql)
        self.assertEqual(sql.count("drop constraint"), 2)
        self.assertIn("join pg_catalog.pg_opclass as op on op.oid = k.opoid", sql)
        self.assertIn("op_namespace.nspname", sql)
        self.assertIn("failed_at is not null", sql)
        self.assertNotIn("failed_at is not not null", sql)
        self.assertNotRegex(
            sql,
            r"\b(insert\s+into\s+private\.|update\s+private\.|delete\s+from\s+private\.)",
        )

    def test_rls_ownership_execution_and_message_insert_guards(self):
        for function in (
            "reserve_chat_request",
            "claim_chat_request",
            "renew_chat_request_lease",
            "get_chat_request_status",
            "fail_chat_request",
            "complete_chat_request",
        ):
            _, _, body = _function_parts(self.sql, function)
            self.assertIn("security definer", self.sql)
            self.assertIn("set search_path = pg_catalog, private, public", self.sql)
            self.assertIn(f"'private.{function}(", self.sql)

        self.assertIn(
            "execute format('alter function %s owner to %i', function_signature, owner_name)",
            self.sql,
        )
        self.assertIn("alter table private.conversation_generation_leases\n    force row level security", self.sql)
        self.assertIn("create policy chat_leases_function_owner_access", self.sql)
        self.assertIn("revoke insert on table public.messages", self.sql)
        self.assertIn("revoke insert (%i) on table public.messages", self.sql)
        self.assertIn("has_column_privilege", self.sql)
        self.assertIn("app.pranexa_chat_writer_role", self.sql)
        self.assertIn("app.pranexa_chat_function_owner_role", self.sql)
        self.assertIn("app.pranexa_chat_cleanup_role", self.sql)
        self.assertNotRegex(self.sql, r"\bcreate role\b")
        self.assertIn("app.pranexa_chat_cutover_confirmed", self.sql)
        self.assertIn("force row level security", self.sql)

    def test_constraints_cleanup_and_unresolved_blockers_are_explicit(self):
        self.assertIn("failed_at timestamptz", self.sql)
        self.assertIn("attempt_count between 1 and 4", self.sql)
        self.assertIn("attempt_count = 5", self.sql)
        self.assertIn("conversation_generation_leases", self.sql)
        self.assertRegex(
            self.sql,
            r"create unique index chat_reservations_user_request_conversation_uq"
            r"\s+on private\.chat_request_reservations\s*"
            r"\(\s*user_id,\s*request_id,\s*requested_conversation_id\s*\)",
        )
        self.assertRegex(
            self.sql,
            r"foreign key \(user_id,\s*request_id,\s*conversation_id\)"
            r"\s+references private\.chat_request_reservations\s*"
            r"\(\s*user_id,\s*request_id,\s*requested_conversation_id\s*\)"
            r"\s+on delete cascade",
        )
        self.assertIn("on delete restrict", self.sql)
        self.assertIn("skip locked", self.sql)
        self.assertIn("interval '30 days'", self.sql)
        self.assertIn("interval '7 days'", self.sql)
        source = MIGRATION_PATH.read_text(encoding="utf-8").lower()
        self.assertIn("account deletion ordering", source)
        self.assertIn("in-flight gemini cancellation", source)
        self.assertIn("overlapping external gemini calls", self.spec)
        self.assertIn("account-deletion lock/cascade evidence", self.spec)

    def test_migration_is_forward_only_and_transaction_wrapped(self):
        self.assertTrue(self.sql.lstrip().startswith("begin;"))
        self.assertTrue(self.sql.rstrip().endswith("commit;"))
        self.assertNotIn("drop table", self.sql)
        self.assertNotIn("truncate", self.sql)


if __name__ == "__main__":
    unittest.main()
