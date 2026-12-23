import os
import unittest
from contextlib import asynccontextmanager
from unittest.mock import patch

from app.database import postgres_lifecycle_writer as lifecycle_module


class FakeDatabaseError(Exception):
    pass


class FakeConnectionError(FakeDatabaseError):
    pass


class FakePoolError(Exception):
    pass


class FakePoolTimeout(FakePoolError):
    pass


class FakePoolClosed(FakePoolError):
    pass


class FakeTooManyRequests(FakePoolError):
    pass


class FakeStatus:
    def __init__(self, name):
        self.name = name


class FakeInfo:
    def __init__(self, status="IDLE"):
        self.transaction_status = FakeStatus(status)


class FakeCursor:
    def __init__(
        self,
        *,
        session_user="lifecycle_writer",
        rpc_result=("CLAIMED", 1),
        rpc_error=None,
    ):
        self.session_user = session_user
        self.rpc_result = rpc_result
        self.rpc_error = rpc_error
        self.executions = []

    async def __aenter__(self):
        return self

    async def __aexit__(self, *_args):
        return None

    async def execute(self, query, params=None):
        self.executions.append((query, params))
        if (
            self.rpc_error is not None
            and query.startswith("SELECT * FROM private.")
        ):
            raise self.rpc_error

    async def fetchone(self):
        if self.executions[-1][0] == "SELECT session_user":
            return (self.session_user,)
        if self.executions[-1][0].startswith(
            "SELECT current_setting('transaction_isolation')"
        ):
            return ("read committed",)
        return self.rpc_result


class FakeTransaction:
    def __init__(self, connection, *, commit_error=None):
        self.connection = connection
        self.commit_error = commit_error

    async def __aenter__(self):
        self.connection.info.transaction_status = FakeStatus("INTRANS")
        return self

    async def __aexit__(self, exc_type, *_args):
        if exc_type is not None:
            self.connection.info.transaction_status = FakeStatus("INERROR")
            return False
        if self.commit_error is not None:
            self.connection.info.transaction_status = FakeStatus("UNKNOWN")
            raise self.commit_error
        self.connection.info.transaction_status = FakeStatus("IDLE")
        return None


class FakeConnection:
    def __init__(
        self,
        cursor,
        *,
        status="IDLE",
        commit_error=None,
    ):
        self.info = FakeInfo(status)
        self._cursor = cursor
        self.commit_error = commit_error
        self.autocommit = False

    def cursor(self):
        return self._cursor

    def transaction(self, *, isolation):
        self.last_isolation = isolation
        return FakeTransaction(
            self,
            commit_error=self.commit_error,
        )


class FakePool:
    def __init__(
        self,
        *,
        connection=None,
        connection_error=None,
        close_error=None,
        open_error=None,
    ):
        self._connection = connection
        self.connection_error = connection_error
        self.close_error = close_error
        self.open_error = open_error
        self.open_calls = []
        self.close_calls = 0
        self.connection_calls = []

    async def open(self, *, wait=False):
        self.open_calls.append(wait)
        if self.open_error is not None:
            raise self.open_error

    async def close(self):
        self.close_calls += 1
        if self.close_error is not None:
            raise self.close_error

    def connection(self, *, timeout):
        self.connection_calls.append(timeout)

        @asynccontextmanager
        async def acquire():
            if self.connection_error is not None:
                raise self.connection_error
            yield self._connection

        return acquire()


def make_writer(pool, *, role="lifecycle_writer"):
    return lifecycle_module.PostgresLifecycleWriter(
        pool=pool,
        expected_role=role,
        pool_timeout_seconds=3,
        pool_errors=(FakePoolTimeout, FakePoolClosed, FakeTooManyRequests),
        connection_errors=(FakeConnectionError,),
        database_error=FakeDatabaseError,
    )


class LifecycleWriterTests(unittest.IsolatedAsyncioTestCase):
    async def test_pool_is_configured_with_autocommit_false(self):
        pool = FakePool(connection=FakeConnection(FakeCursor()))

        class FakePoolConstructor:
            def __new__(cls, **kwargs):
                pool.constructor_args = kwargs
                return pool

        driver = lifecycle_module._DriverComponents(
            pool_class=FakePoolConstructor,
            pool_errors=(FakePoolTimeout, FakePoolClosed, FakeTooManyRequests),
            connection_errors=(FakeConnectionError,),
            database_error=FakeDatabaseError,
        )
        environment = {
            "LIFECYCLE_WRITER_DSN": "dsn",
            "LIFECYCLE_WRITER_ROLE": "lifecycle_writer",
        }
        with (
            patch.dict(os.environ, environment, clear=True),
            patch.object(
                lifecycle_module,
                "_load_driver_components",
                return_value=driver,
            ),
        ):
            writer = await lifecycle_module.create_postgres_lifecycle_writer()

        self.assertIsNotNone(writer)
        self.assertIs(pool.constructor_args["kwargs"]["autocommit"], False)
        await writer.close()

    async def test_missing_configuration_is_not_configured(self):
        with patch.dict(os.environ, {}, clear=True):
            writer = await lifecycle_module.create_postgres_lifecycle_writer()
        self.assertIsNone(writer)

    async def test_partial_configuration_fails_closed(self):
        with patch.dict(
            os.environ,
            {"LIFECYCLE_WRITER_DSN": "sensitive-value"},
            clear=True,
        ):
            with self.assertRaises(
                lifecycle_module.LifecycleWriterConfigurationError
            ):
                await lifecycle_module.create_postgres_lifecycle_writer()

    async def test_wrong_session_role_fails_closed(self):
        cursor = FakeCursor(session_user="unexpected_role")
        connection = FakeConnection(cursor)
        writer = make_writer(FakePool(connection=connection))

        with self.assertRaises(
            lifecycle_module.LifecycleWriterRoleMismatch
        ):
            await writer.call_rpc(
                "get_chat_request_status",
                ("user-a", "request-a"),
            )
        self.assertFalse(connection.autocommit)
        self.assertEqual(connection.info.transaction_status.name, "IDLE")

    async def test_ambient_transaction_is_rejected(self):
        cursor = FakeCursor()
        connection = FakeConnection(cursor, status="INTRANS")
        writer = make_writer(FakePool(connection=connection))

        with self.assertRaises(
            lifecycle_module.LifecycleAmbientTransactionError
        ):
            await writer.call_rpc(
                "get_chat_request_status",
                ("user-a", "request-a"),
            )

    async def test_read_committed_is_enforced_and_rpc_is_allowlisted(self):
        cursor = FakeCursor(rpc_result=("COMPLETED",))
        connection = FakeConnection(cursor)
        writer = make_writer(FakePool(connection=connection))

        result = await writer.call_rpc(
            "get_chat_request_status",
            ("user-a", "request-a"),
        )

        self.assertEqual(result, ("COMPLETED",))
        self.assertEqual(connection.last_isolation, "read committed")
        self.assertEqual(len(cursor.executions), 3)
        self.assertIn(
            "get_chat_request_status",
            cursor.executions[-1][0],
        )

    async def test_arbitrary_rpc_is_rejected(self):
        writer = make_writer(
            FakePool(connection=FakeConnection(FakeCursor()))
        )
        with self.assertRaises(
            lifecycle_module.LifecycleRPCExecutionError
        ):
            await writer.call_rpc(
                "DROP_TABLE",
                (),
            )

    async def test_rpc_execution_failure_is_not_commit_confirmation(self):
        cursor = FakeCursor(rpc_error=FakeDatabaseError("database detail"))
        connection = FakeConnection(cursor)
        writer = make_writer(FakePool(connection=connection))

        with self.assertRaises(
            lifecycle_module.LifecycleRPCExecutionError
        ):
            await writer.call_rpc(
                "claim_chat_request",
                ("user-a", "request-a", "message", "explain", None),
            )

    async def test_commit_failure_is_unknown(self):
        cursor = FakeCursor(rpc_result=("CLAIMED",))
        connection = FakeConnection(
            cursor,
            commit_error=FakeConnectionError("network detail"),
        )
        writer = make_writer(FakePool(connection=connection))

        with self.assertRaises(
            lifecycle_module.LifecycleCommitUnknown
        ):
            await writer.call_rpc(
                "claim_chat_request",
                ("user-a", "request-a", "message", "explain", None),
            )

    async def test_pool_close(self):
        pool = FakePool(connection=FakeConnection(FakeCursor()))
        writer = make_writer(pool)
        await writer.close()
        self.assertEqual(pool.close_calls, 1)


if __name__ == "__main__":
    unittest.main()
