"""Opt-in integration/concurrency tests for a disposable local PostgreSQL database.

These tests never run unless PRANEXA_RUN_LOCAL_CHAT_LIFECYCLE_TESTS=1. Both
connection strings must point to a loopback host and a database named
``pranexa_test``. The writer connection must authenticate directly as
the configured writer role. The admin connection is used only to expire test
leases and must never target a hosted service.
"""

import ipaddress
import os
import threading
import uuid
from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest
from psycopg.conninfo import conninfo_to_dict


_RUN = os.environ.get("PRANEXA_RUN_LOCAL_CHAT_LIFECYCLE_TESTS") == "1"
pytestmark = pytest.mark.skipif(
    not _RUN,
    reason="Set the explicit opt-in flag to run against disposable local PostgreSQL.",
)

_LOCAL_HOSTS = {"", "localhost", "127.0.0.1", "::1"}


def _database_settings():
    writer_dsn = os.environ.get("PRANEXA_LOCAL_TEST_DSN")
    user_id = os.environ.get("PRANEXA_LOCAL_TEST_USER_ID")
    writer_role = os.environ.get("PRANEXA_LOCAL_TEST_WRITER_ROLE")
    if not writer_dsn or not user_id or not writer_role:
        pytest.skip(
            "Local writer DSN, role name, and disposable test user ID are required."
        )
    try:
        parsed_user_id = uuid.UUID(user_id)
    except ValueError:
        pytest.fail("The local test user ID must be a UUID.")

    _require_local_test_database(writer_dsn)
    admin_dsn = os.environ.get("PRANEXA_LOCAL_TEST_ADMIN_DSN")
    if admin_dsn:
        _require_local_test_database(admin_dsn)
    return writer_dsn, admin_dsn, parsed_user_id, writer_role


def _require_local_test_database(dsn):
    settings = conninfo_to_dict(dsn)
    hosts = (settings.get("host") or "").split(",")
    addresses = (settings.get("hostaddr") or "").split(",")
    if (
        settings.get("dbname") != "pranexa_test"
        or any(host not in _LOCAL_HOSTS for host in hosts)
        or any(address not in _LOCAL_HOSTS for address in addresses)
    ):
        pytest.fail(
            "Lifecycle integration tests require loopback PostgreSQL database "
            "'pranexa_test'; refusing any other target."
        )


def _assert_connected_to_local_test_database(connection):
    database_name, server_address = connection.execute(
        "SELECT current_database(), inet_server_addr()::text"
    ).fetchone()
    if database_name != "pranexa_test":
        pytest.fail("Lifecycle integration tests require database 'pranexa_test'.")
    if server_address and not ipaddress.ip_address(server_address).is_loopback:
        pytest.fail("Lifecycle integration tests refuse non-loopback PostgreSQL servers.")


def _call(dsn, function, *args):
    with psycopg.connect(dsn) as connection:
        _assert_connected_to_local_test_database(connection)
        expected_writer = os.environ["PRANEXA_LOCAL_TEST_WRITER_ROLE"]
        if connection.execute("SELECT session_user").fetchone()[0] != expected_writer:
            pytest.fail("Writer connection did not authenticate as the lifecycle writer.")
        return connection.execute(
            f"SELECT * FROM private.{function}({','.join(['%s'] * len(args))})",
            args,
        ).fetchone()


def _reserve(dsn, user_id, request_id, message="lifecycle test", conversation_id=None):
    return _call(
        dsn,
        "reserve_chat_request",
        user_id,
        request_id,
        message,
        "explain",
        conversation_id,
    )


def _create_conversation(dsn, user_id):
    request_id = uuid.uuid4()
    claim = _reserve(dsn, user_id, request_id)
    assert claim[0] == "CLAIMED"
    completed = _call(
        dsn,
        "complete_chat_request",
        user_id,
        request_id,
        claim[2],
        "A completed local integration-test answer.",
    )
    assert completed[0] == "COMPLETED"
    return completed[2]


def _expire_pending(admin_dsn, user_id, request_id):
    with psycopg.connect(admin_dsn) as connection:
        _assert_connected_to_local_test_database(connection)
        connection.execute(
            """
            UPDATE private.chat_request_reservations
            SET lease_expires_at = clock_timestamp() - interval '1 second'
            WHERE user_id = %s AND request_id = %s AND status = 'pending'
            """,
            (user_id, request_id),
        )
        connection.execute(
            """
            UPDATE private.conversation_generation_leases AS lease
            SET lease_expires_at = clock_timestamp() - interval '1 second'
            WHERE lease.user_id = %s AND lease.request_id = %s
            """,
            (user_id, request_id),
        )


def _reservation_snapshot(admin_dsn, user_id, request_id):
    with psycopg.connect(admin_dsn) as connection:
        _assert_connected_to_local_test_database(connection)
        return connection.execute(
            """
            SELECT status, attempt_count, claim_token, lease_expires_at,
                   failure_code, failed_at
            FROM private.chat_request_reservations
            WHERE user_id = %s AND request_id = %s
            """,
            (user_id, request_id),
        ).fetchone()


def test_duplicate_payload_mismatch_and_completed_replay():
    writer_dsn, _, user_id, _ = _database_settings()
    request_id = uuid.uuid4()

    first = _reserve(writer_dsn, user_id, request_id)
    assert first[0:2] == ("CLAIMED", 1)
    assert _reserve(writer_dsn, user_id, request_id)[0] == "IN_PROGRESS"

    mismatch = _call(
        writer_dsn,
        "reserve_chat_request",
        user_id,
        request_id,
        "different payload",
        "explain",
        None,
    )
    assert mismatch[0] == "PAYLOAD_MISMATCH"

    completed = _call(
        writer_dsn,
        "complete_chat_request",
        user_id,
        request_id,
        first[2],
        "Stored answer",
    )
    assert completed[0] == "COMPLETED"
    replay = _call(
        writer_dsn,
        "complete_chat_request",
        user_id,
        request_id,
        uuid.uuid4(),
        "Must not replace the answer",
    )
    assert replay[0] == "ALREADY_COMPLETED"
    assert replay[2:7] == completed[2:7]
    assert _call(writer_dsn, "get_chat_request_status", user_id, request_id)[0] == "COMPLETED"


def test_concurrent_duplicate_reservations_commit_only_one_claim():
    writer_dsn, _, user_id, _ = _database_settings()
    request_id = uuid.uuid4()
    barrier = threading.Barrier(2)

    def reserve_concurrently():
        barrier.wait(timeout=10)
        return _reserve(writer_dsn, user_id, request_id)

    with ThreadPoolExecutor(max_workers=2) as executor:
        results = list(executor.map(lambda _: reserve_concurrently(), range(2)))

    assert sorted(result[0] for result in results) == ["CLAIMED", "IN_PROGRESS"]
    claimed = next(result for result in results if result[0] == "CLAIMED")
    assert claimed[1] == 1
    assert sum(result[1] == 1 for result in results) == 2
    assert sum(result[2] is not None for result in results) == 1


def test_retryable_failures_stop_at_attempt_five():
    writer_dsn, _, user_id, _ = _database_settings()
    request_id = uuid.uuid4()
    claim = _reserve(writer_dsn, user_id, request_id)
    assert claim[0:2] == ("CLAIMED", 1)

    for attempt in range(1, 6):
        failure = _call(
            writer_dsn,
            "fail_chat_request",
            user_id,
            request_id,
            claim[2],
            "ai_unavailable",
        )
        if attempt < 5:
            assert failure[0:3] == ("FAILED_RETRYABLE", attempt, "ai_unavailable")
            assert failure[3] is None
            assert failure[4:] == (None, None, None, None, None)
            retry_required = _reserve(writer_dsn, user_id, request_id)
            assert retry_required[0:2] == ("RETRY_REQUIRED", attempt)
            assert retry_required[2:] == (
                None, None, None, None, None, None, None,
                "ai_unavailable", None,
            )
            claim = _call(
                writer_dsn,
                "claim_chat_request",
                user_id,
                request_id,
                "lifecycle test",
                "explain",
                None,
            )
            assert claim[0:2] == ("CLAIMED", attempt + 1)
        else:
            assert failure[0:3] == ("ATTEMPTS_EXHAUSTED", 5, "attempts_exhausted")
            assert failure[3] is not None

    no_sixth_claim = _call(
        writer_dsn,
        "claim_chat_request",
        user_id,
        request_id,
        "lifecycle test",
        "explain",
        None,
    )
    assert no_sixth_claim[0:2] == ("ATTEMPTS_EXHAUSTED", 5)
    assert no_sixth_claim[2] is None


def test_generation_failure_remains_terminal_at_attempt_one():
    writer_dsn, _, user_id, _ = _database_settings()
    request_id = uuid.uuid4()
    claim = _reserve(writer_dsn, user_id, request_id)
    failure = _call(
        writer_dsn,
        "fail_chat_request",
        user_id,
        request_id,
        claim[2],
        "generation_failed",
    )
    assert failure[0:3] == ("FAILED_TERMINAL", 1, "generation_failed")
    assert failure[3] is not None
    assert _reserve(writer_dsn, user_id, request_id)[0] == "FAILED_TERMINAL"
    assert _call(
        writer_dsn,
        "claim_chat_request",
        user_id,
        request_id,
        "lifecycle test",
        "explain",
        None,
    )[0] == "FAILED_TERMINAL"


def test_expired_pending_recovery_and_read_only_attempt_five_status():
    writer_dsn, admin_dsn, user_id, _ = _database_settings()
    if not admin_dsn:
        pytest.skip("A loopback admin DSN is required only to expire test leases.")

    retry_id = uuid.uuid4()
    conversation_id = _create_conversation(writer_dsn, user_id)
    initial = _reserve(
        writer_dsn,
        user_id,
        retry_id,
        conversation_id=conversation_id,
    )
    assert initial[0:2] == ("CLAIMED", 1)
    _expire_pending(admin_dsn, user_id, retry_id)
    recovery = _call(writer_dsn, "get_chat_request_status", user_id, retry_id)
    assert recovery[0] == "RECOVERY_AVAILABLE"
    assert recovery[1] == 1
    assert recovery[8] is None and recovery[9] is None

    reserved = _reserve(writer_dsn, user_id, retry_id)
    assert reserved[0] == "RETRY_REQUIRED"
    assert reserved[1] == 1
    assert reserved[2:] == (None, None, None, None, None, None, None, None, None)
    reclaimed = _call(
        writer_dsn,
        "claim_chat_request",
        user_id,
        retry_id,
        "lifecycle test",
        "explain",
        conversation_id,
    )
    assert reclaimed[0:2] == ("CLAIMED", 2)

    exhausted_id = uuid.uuid4()
    claim = _reserve(writer_dsn, user_id, exhausted_id)
    for attempt in range(1, 5):
        failure = _call(
            writer_dsn,
            "fail_chat_request",
            user_id,
            exhausted_id,
            claim[2],
            "ai_unavailable",
        )
        assert failure[0] == "FAILED_RETRYABLE"
        claim = _call(
            writer_dsn,
            "claim_chat_request",
            user_id,
            exhausted_id,
            "lifecycle test",
            "explain",
            None,
        )
    assert claim[0:2] == ("CLAIMED", 5)
    _expire_pending(admin_dsn, user_id, exhausted_id)

    before_status = _reservation_snapshot(admin_dsn, user_id, exhausted_id)
    effective = _call(writer_dsn, "get_chat_request_status", user_id, exhausted_id)
    assert effective[0:2] == ("ATTEMPTS_EXHAUSTED", 5)
    assert effective[8] == "attempts_exhausted"
    assert effective[9] is None
    assert _reservation_snapshot(admin_dsn, user_id, exhausted_id) == before_status

    persisted = _reserve(writer_dsn, user_id, exhausted_id)
    assert persisted[0:3] == ("ATTEMPTS_EXHAUSTED", 5, None)
    assert persisted[9] == "attempts_exhausted"
    assert persisted[10] is not None


def test_distinct_concurrent_requests_cannot_share_a_conversation_lease():
    writer_dsn, _, user_id, _ = _database_settings()
    conversation_id = _create_conversation(writer_dsn, user_id)
    request_ids = (uuid.uuid4(), uuid.uuid4())
    barrier = threading.Barrier(2)

    def reserve_concurrently(request_id):
        barrier.wait(timeout=10)
        return _reserve(writer_dsn, user_id, request_id, conversation_id=conversation_id)

    with ThreadPoolExecutor(max_workers=2) as executor:
        results = list(executor.map(reserve_concurrently, request_ids))

    assert sorted(result[0] for result in results) == [
        "CLAIMED",
        "CONVERSATION_BUSY",
    ]
