import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000200_create_lifecycle_guards.sql"
)
BACKFILL_MIGRATION_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261223000300_backfill_lifecycle_guards.sql"
)
C2_STATUS_PATH = (
    ROOT
    / "supabase"
    / "migrations"
    / "20261123170000_add_atomic_chat_request_lifecycle.sql"
)


def _source(path: Path) -> str:
    text = path.read_text(encoding="utf-8")
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.DOTALL)
    return re.sub(r"--.*?$", "", text, flags=re.MULTILINE).lower()


class LifecycleGuardMigrationContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.sql = _source(MIGRATION_PATH)
        cls.backfill_sql = _source(BACKFILL_MIGRATION_PATH)
        cls.c2_sql = _source(C2_STATUS_PATH)

    def test_guard_table_shape_and_constraints(self):
        self.assertRegex(
            self.sql,
            r"create table private\.user_lifecycle_guards\s*\(",
        )
        self.assertRegex(
            self.sql,
            r"user_id uuid primary key\s+references auth\.users\s*\(id\)"
            r"\s+on delete cascade",
        )
        self.assertIn("lifecycle_state text not null", self.sql)
        self.assertIn("deletion_started_at timestamptz", self.sql)
        self.assertRegex(
            self.sql,
            r"check\s*\(\s*lifecycle_state in\s*\("
            r"'active',\s*'deleting'\)",
        )
        self.assertIn(
            "lifecycle_state = 'active'\n                and deletion_started_at is null",
            self.sql,
        )
        self.assertIn(
            "lifecycle_state = 'deleting'\n                and deletion_started_at is not null",
            self.sql,
        )

    def test_registration_trigger_and_shared_advisory_lock(self):
        self.assertRegex(
            self.sql,
            r"create trigger auth_user_lifecycle_guard_after_insert\s+"
            r"after insert on auth\.users\s+"
            r"for each row",
        )
        self.assertIn(
            "pg_catalog.pg_advisory_xact_lock_shared(721045019834221)",
            self.sql,
        )
        self.assertIn(
            "insert into private.user_lifecycle_guards",
            self.sql,
        )
        self.assertIn("on conflict (user_id) do nothing", self.sql)
        self.assertNotRegex(
            self.sql,
            r"set\s+lifecycle_state\s*=\s*'active'",
        )

    def test_security_definer_owner_search_path_and_direct_dml_restrictions(self):
        self.assertRegex(
            self.sql,
            r"(?s)create function private\._provision_user_lifecycle_guard\(\)"
            r".*?returns trigger.*?security definer",
        )
        self.assertRegex(
            self.sql,
            r"(?s)create function private\._assert_chat_lifecycle_active\(p_user_id uuid\)"
            r".*?returns boolean.*?security definer",
        )
        self.assertRegex(
            self.sql,
            r"set search_path\s*=\s*pg_catalog,\s*private",
        )
        self.assertIn(
            "alter function private._provision_user_lifecycle_guard() owner to",
            self.sql,
        )
        self.assertIn(
            "alter function private._assert_chat_lifecycle_active(uuid) owner to",
            self.sql,
        )
        self.assertIn(
            "revoke all on table private.user_lifecycle_guards",
            self.sql,
        )
        self.assertIn(
            "revoke all privileges on table auth.users",
            self.sql,
        )
        self.assertIn(
            "revoke trigger on table auth.users",
            self.sql,
        )
        self.assertIn(
            "force row level security",
            self.sql,
        )

    def test_installation_barrier_and_separate_backfill_transaction(self):
        self.assertIn(
            "lock table auth.users in share row exclusive mode",
            self.sql,
        )
        self.assertNotRegex(
            self.sql,
            r"^\s*(begin|commit|rollback)\s*;",
        )
        self.assertNotRegex(
            self.backfill_sql,
            r"^\s*(begin|commit|rollback)\s*;",
        )
        self.assertNotIn(
            "guard backfill verification failed",
            self.sql,
        )
        self.assertIn(
            "select pg_catalog.pg_advisory_xact_lock",
            self.backfill_sql,
        )
        self.assertIn(
            "(721045019834221)",
            self.backfill_sql,
        )
        self.assertIn(
            "left join private.user_lifecycle_guards",
            self.backfill_sql,
        )
        self.assertIn(
            "guard backfill verification failed: missing guard row",
            self.backfill_sql,
        )
        self.assertIn(
            "guard backfill verification failed: orphan guard row",
            self.backfill_sql,
        )
        self.assertIn(
            "guard backfill verification failed: invalid guard state",
            self.backfill_sql,
        )

    def test_guard_helper_fails_closed_and_status_is_not_locked(self):
        self.assertRegex(
            self.sql,
            r"(?s)select guard\.lifecycle_state\s+into v_state.*?"
            r"from private\.user_lifecycle_guards as guard.*?"
            r"where guard\.user_id\s*=\s*p_user_id.*?"
            r"for share",
        )
        self.assertIn(
            "if not found or v_state is distinct from 'active'",
            self.sql,
        )
        status_match = re.search(
            r"create function private\.get_chat_request_status"
            r"\(.*?\)\s*returns table.*?"
            r"as \$function\$(.*?)\$function\$;",
            self.c2_sql,
            flags=re.DOTALL,
        )
        self.assertIsNotNone(status_match)
        status_body = status_match.group(1)
        self.assertNotRegex(
            status_body,
            r"\bfor\s+(?:share|update|key share)\b",
        )
        self.assertNotRegex(
            status_body,
            r"\bpg_advisory",
        )
        self.assertIn("with authz as materialized", status_body)


if __name__ == "__main__":
    unittest.main()
