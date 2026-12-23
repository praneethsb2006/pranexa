import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000800_coordinated_account_deletion.sql"
)


def _source() -> str:
    text = MIGRATION_PATH.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", text, flags=re.MULTILINE).lower()


class AccountDeletionMigrationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sql = _source()

    def test_phase_a_uses_exclusive_guard_and_database_time(self):
        self.assertIn("where guard.user_id = p_user_id", self.sql)
        self.assertIn("for update", self.sql)
        self.assertIn("lifecycle_state = 'deleting'", self.sql)
        self.assertIn("pg_catalog.clock_timestamp()", self.sql)
        self.assertIn("deletion_started_at", self.sql)

    def test_already_deleting_is_resumable_and_idempotent(self):
        self.assertIn("deletion_resumed", self.sql)
        self.assertIn("lifecycle_state = 'active'", self.sql)

    def test_reservations_and_lease_cascade_cleanup(self):
        self.assertIn(
            "delete from private.chat_request_reservations",
            self.sql,
        )
        self.assertIn(
            "where reservation.user_id = p_user_id",
            self.sql,
        )
        self.assertIn(
            "from private.conversation_generation_leases",
            self.sql,
        )
        self.assertIn(
            "chat_request_reservations_user_id_fkey",
            Path(
                ROOT
                / "supabase"
                / "migrations"
                / "20261123170000_add_atomic_chat_request_lifecycle.sql"
            ).read_text(encoding="utf-8").lower(),
        )

    def test_missing_guard_and_invalid_state_fail_closed(self):
        self.assertIn("if not found", self.sql)
        self.assertIn("account deletion coordination failed", self.sql)
        self.assertGreaterEqual(self.sql.count("raise exception"), 7)

    def test_no_direct_auth_users_dml(self):
        self.assertNotRegex(
            self.sql,
            r"\b(delete|update|insert)\s+from\s+auth\.users",
        )

    def test_security_definer_owner_writer_grants_and_revokes(self):
        self.assertIn("security definer", self.sql)
        self.assertIn("set search_path = pg_catalog, private, public, pg_temp", self.sql)
        self.assertIn("app.pranexa_chat_function_owner_role", self.sql)
        self.assertIn("app.pranexa_chat_writer_role", self.sql)
        self.assertIn("app.pranexa_account_deletion_role", self.sql)
        self.assertIn(
            "grant execute on function private.begin_account_deletion(uuid) to %i",
            self.sql,
        )
        self.assertIn(
            "grant execute on function private.verify_account_deletion(uuid) to %i",
            self.sql,
        )
        self.assertIn("revoke all on function private.begin_account_deletion", self.sql)
        self.assertIn("revoke all on function private.verify_account_deletion", self.sql)

    def test_phase_b_is_not_performed_by_sql(self):
        self.assertNotIn("auth.admin", self.sql)
        self.assertIn("verify_account_deletion", self.sql)

    def test_chat_writer_is_not_authorized_for_account_rpc(self):
        account_grant = re.findall(
            r"grant execute on function private\.(?:begin_account_deletion|verify_account_deletion)\(uuid\)\s+to\s+%i",
            self.sql,
        )
        self.assertGreaterEqual(len(account_grant), 2)
        self.assertIn(
            "revoke all on function private.begin_account_deletion(uuid)",
            self.sql,
        )
        self.assertIn(
            "revoke all on function private.verify_account_deletion(uuid)",
            self.sql,
        )


if __name__ == "__main__":
    unittest.main()
