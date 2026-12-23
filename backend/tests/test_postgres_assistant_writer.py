import os
import unittest
from contextlib import asynccontextmanager
from unittest.mock import patch

from fastapi.testclient import TestClient

from app.database.assistant_writer import (
    AssistantMessageWriteError,
    AssistantMessageWriterUnavailable,
)
from app.database import postgres_assistant_writer as writer_module
from app.main import create_app


class FakeDriverError(Exception):
    pass


class FakeConnectionError(FakeDriverError):
    pass


class FakePoolError(Exception):
    pass


class FakePoolTimeout(FakePoolError):
    pass


class FakePoolClosed(FakePoolError):
    pass


class FakeTooManyRequests(FakePoolError):
    pass


class FakeFunctionError(FakeDriverError):
    pass


class FakeCursor:
    def __init__(self, *, session_user="assistant_writer", error=None):
        self.session_user = session_user
        self.error = error
        self.executions = []

    async def __aenter__(self):
        return self

    async def __aexit__(self, *_args):
        return None

    async def execute(self, query, params=None):
        self.executions.append((query, params))
        if self.error is not None and query.startswith(
            "SELECT private.write_assistant_message"
        ):
            raise self.error

    async def fetchone(self):
        return (self.session_user,)


class FakeConnection:
    def __init__(self, cursor):
        self._cursor = cursor

    def cursor(self):
        return self._cursor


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


def make_writer(pool, *, role="assistant_writer"):
    return writer_module.PostgresAssistantMessageWriter(
        pool=pool,
        expected_role=role,
        pool_timeout_seconds=3,
        pool_errors=(FakePoolTimeout, FakePoolClosed, FakeTooManyRequests),
        connection_errors=(FakeConnectionError,),
        database_error=FakeDriverError,
    )


class PostgresAssistantMessageWriterTests(unittest.IsolatedAsyncioTestCase):
    async def test_verifies_session_user_and_executes_fixed_parameterized_call(self):
        cursor = FakeCursor()
        pool = FakePool(connection=FakeConnection(cursor))
        writer = make_writer(pool)

        await writer.write_assistant_message(
            conversation_id="conversation-a",
            user_id="verified-user-a",
            content="A response",
        )

        self.assertEqual(
            cursor.executions,
            [
                ("SELECT session_user", None),
                (
                    "SELECT private.write_assistant_message(%s::uuid, %s::uuid, %s)",
                    ("conversation-a", "verified-user-a", "A response"),
                ),
            ],
        )
        self.assertEqual(pool.connection_calls, [3])

    async def test_rejects_unexpected_session_user_without_writing(self):
        cursor = FakeCursor(session_user="unexpected_role")
        writer = make_writer(FakePool(connection=FakeConnection(cursor)))

        with self.assertRaises(AssistantMessageWriteError):
            await writer.write_assistant_message(
                conversation_id="conversation-a",
                user_id="verified-user-a",
                content="A response",
            )

        self.assertEqual(len(cursor.executions), 1)

    async def test_maps_pool_connection_and_authentication_failures(self):
        for error in (
            FakePoolTimeout("pool timeout"),
            FakePoolClosed("pool closed"),
            FakeTooManyRequests("pool queue full"),
            FakeConnectionError("authentication failure"),
            TimeoutError("connection timeout"),
        ):
            with self.subTest(error_type=type(error).__name__):
                writer = make_writer(
                    FakePool(connection_error=error),
                )
                with self.assertRaises(AssistantMessageWriterUnavailable) as caught:
                    await writer.write_assistant_message(
                        conversation_id="conversation-a",
                        user_id="verified-user-a",
                        content="A response",
                    )
                self.assertEqual(
                    str(caught.exception),
                    "Assistant message storage is unavailable.",
                )

    async def test_maps_permission_and_function_failures_without_details(self):
        for error in (
            FakeDriverError("permission denied"),
            FakeFunctionError("function rejected request"),
        ):
            with self.subTest(error_type=type(error).__name__):
                cursor = FakeCursor(error=error)
                writer = make_writer(FakePool(connection=FakeConnection(cursor)))
                with self.assertRaises(AssistantMessageWriteError) as caught:
                    await writer.write_assistant_message(
                        conversation_id="conversation-a",
                        user_id="verified-user-a",
                        content="A response",
                    )
                self.assertEqual(
                    str(caught.exception),
                    "Assistant message could not be saved.",
                )
                self.assertNotIn("permission denied", str(caught.exception))

    async def test_close_releases_the_pool_and_sanitizes_driver_failures(self):
        pool = FakePool()
        await make_writer(pool).close()
        self.assertEqual(pool.close_calls, 1)

        failing_writer = make_writer(
            FakePool(close_error=FakeConnectionError("internal detail")),
        )
        with self.assertRaises(AssistantMessageWriterUnavailable) as caught:
            await failing_writer.close()
        self.assertNotIn("internal detail", str(caught.exception))


class PostgresAssistantMessageWriterFactoryTests(unittest.IsolatedAsyncioTestCase):
    async def test_missing_writer_configuration_leaves_writer_unconfigured(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertIsNone(
                await writer_module.create_postgres_assistant_message_writer()
            )

    async def test_partial_configuration_fails_without_exposing_values(self):
        with patch.dict(
            os.environ,
            {"ASSISTANT_WRITER_DSN": "sensitive-value"},
            clear=True,
        ):
            with self.assertRaisesRegex(ValueError, "must be configured together") as caught:
                await writer_module.create_postgres_assistant_message_writer()
            self.assertNotIn("sensitive-value", str(caught.exception))

    async def test_pool_is_bounded_and_lifecycle_managed(self):
        pool = FakePool(connection=FakeConnection(FakeCursor()))

        class FakePoolConstructor:
            def __new__(cls, **kwargs):
                pool.constructor_args = kwargs
                return pool

        driver = writer_module._DriverComponents(
            pool_class=FakePoolConstructor,
            pool_errors=(FakePoolTimeout, FakePoolClosed, FakeTooManyRequests),
            connection_errors=(FakeConnectionError,),
            database_error=FakeDriverError,
        )
        environment = {
            "ASSISTANT_WRITER_DSN": "postgresql://user:password@localhost/db",
            "ASSISTANT_WRITER_ROLE": "assistant_writer",
            "ASSISTANT_WRITER_POOL_MIN_SIZE": "2",
            "ASSISTANT_WRITER_POOL_MAX_SIZE": "6",
            "ASSISTANT_WRITER_POOL_TIMEOUT_SECONDS": "4",
            "ASSISTANT_WRITER_CONNECTION_TIMEOUT_SECONDS": "8",
        }
        with (
            patch.dict(os.environ, environment, clear=True),
            patch.object(writer_module, "_load_driver_components", return_value=driver),
        ):
            writer = await writer_module.create_postgres_assistant_message_writer()

        self.assertIsNotNone(writer)
        self.assertEqual(pool.open_calls, [False])
        self.assertEqual(pool.constructor_args["min_size"], 2)
        self.assertEqual(pool.constructor_args["max_size"], 6)
        self.assertEqual(pool.constructor_args["timeout"], 4)
        self.assertEqual(
            pool.constructor_args["kwargs"],
            {"connect_timeout": 8},
        )
        self.assertEqual(pool.constructor_args["open"], False)
        await writer.close()
        self.assertEqual(pool.close_calls, 1)

    async def test_pool_open_failure_is_sanitized_and_pool_is_closed(self):
        pool = FakePool(open_error=FakeConnectionError("authentication detail"))

        class FakePoolConstructor:
            def __new__(cls, **_kwargs):
                return pool

        driver = writer_module._DriverComponents(
            pool_class=FakePoolConstructor,
            pool_errors=(FakePoolTimeout, FakePoolClosed, FakeTooManyRequests),
            connection_errors=(FakeConnectionError,),
            database_error=FakeDriverError,
        )
        with (
            patch.dict(
                os.environ,
                {
                    "ASSISTANT_WRITER_DSN": "dsn",
                    "ASSISTANT_WRITER_ROLE": "assistant_writer",
                },
                clear=True,
            ),
            patch.object(
                writer_module,
                "_load_driver_components",
                return_value=driver,
            ),
        ):
            with self.assertRaises(AssistantMessageWriterUnavailable) as caught:
                await writer_module.create_postgres_assistant_message_writer()

        self.assertEqual(pool.close_calls, 1)
        self.assertNotIn("authentication detail", str(caught.exception))

    async def test_unexpected_database_error_during_pool_open_is_not_unavailable(self):
        pool = FakePool(open_error=FakeDriverError("permission detail"))

        class FakePoolConstructor:
            def __new__(cls, **_kwargs):
                return pool

        driver = writer_module._DriverComponents(
            pool_class=FakePoolConstructor,
            pool_errors=(FakePoolTimeout, FakePoolClosed, FakeTooManyRequests),
            connection_errors=(FakeConnectionError,),
            database_error=FakeDriverError,
        )
        with (
            patch.dict(
                os.environ,
                {
                    "ASSISTANT_WRITER_DSN": "dsn",
                    "ASSISTANT_WRITER_ROLE": "assistant_writer",
                },
                clear=True,
            ),
            patch.object(
                writer_module,
                "_load_driver_components",
                return_value=driver,
            ),
        ):
            with self.assertRaises(AssistantMessageWriteError) as caught:
                await writer_module.create_postgres_assistant_message_writer()

        self.assertNotIsInstance(
            caught.exception,
            AssistantMessageWriterUnavailable,
        )
        self.assertEqual(
            str(caught.exception),
            "Assistant message storage could not be initialized.",
        )
        self.assertNotIn("permission detail", str(caught.exception))
        self.assertEqual(pool.close_calls, 1)

    async def test_invalid_pool_configuration_is_rejected(self):
        with patch.dict(
            os.environ,
            {
                "ASSISTANT_WRITER_DSN": "dsn",
                "ASSISTANT_WRITER_ROLE": "assistant_writer",
                "ASSISTANT_WRITER_POOL_MIN_SIZE": "5",
                "ASSISTANT_WRITER_POOL_MAX_SIZE": "4",
            },
            clear=True,
        ):
            with self.assertRaisesRegex(ValueError, "pool sizes"):
                await writer_module.create_postgres_assistant_message_writer()


class ApplicationWriterLifecycleTests(unittest.TestCase):
    def _create_app(self, *, provider, writer):
        async def create_writer():
            return writer

        return create_app(
            ai_provider_factory=lambda: provider,
            assistant_message_writer_factory=create_writer,
            user_supabase_client_factory=lambda token: token,
        )

    def test_writer_cleanup_runs_when_ai_cleanup_fails(self):
        provider = FakeLifecycleResource(
            close_error=RuntimeError("AI cleanup failed.")
        )
        writer = FakeLifecycleResource()
        app = self._create_app(provider=provider, writer=writer)

        with (
            patch.dict(
                os.environ,
                {
                    "APP_ENV": "development",
                    "PYTHON_DOTENV_DISABLED": "1",
                },
                clear=True,
            ),
            self.assertRaisesRegex(RuntimeError, "AI cleanup failed"),
        ):
            with TestClient(app):
                pass

        self.assertEqual(writer.close_calls, 1)

    def test_ai_cleanup_runs_when_writer_cleanup_fails(self):
        provider = FakeLifecycleResource()
        writer = FakeLifecycleResource(
            close_error=RuntimeError("Writer cleanup failed.")
        )
        app = self._create_app(provider=provider, writer=writer)

        with (
            patch.dict(
                os.environ,
                {
                    "APP_ENV": "development",
                    "PYTHON_DOTENV_DISABLED": "1",
                },
                clear=True,
            ),
            self.assertRaisesRegex(RuntimeError, "Writer cleanup failed"),
        ):
            with TestClient(app):
                pass

        self.assertEqual(provider.close_calls, 1)


class SanitizedPoolLoggerTests(unittest.TestCase):
    def test_driver_messages_and_exception_details_are_not_logged(self):
        with self.assertLogs(
            "psycopg.pool",
            level="ERROR",
        ) as captured:
            writer_module._POOL_LOGGER.error(
                "connection password=%s",
                "sensitive-detail",
                exc_info=RuntimeError("driver detail"),
            )

        self.assertNotIn("sensitive-detail", captured.output[0])
        self.assertNotIn("driver detail", captured.output[0])
        self.assertEqual(
            captured.records[0].getMessage(),
            "Psycopg pool reported an internal event.",
        )


class FakeLifecycleResource:
    def __init__(self, *, close_error=None):
        self.close_calls = 0
        self.close_error = close_error

    async def close(self):
        self.close_calls += 1
        if self.close_error is not None:
            raise self.close_error


if __name__ == "__main__":
    unittest.main()
