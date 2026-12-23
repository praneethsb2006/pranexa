import logging
import math
import os
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import AsyncContextManager, Protocol

from app.database.assistant_writer import (
    AssistantMessageWriteError,
    AssistantMessageWriter,
    AssistantMessageWriterUnavailable,
)


_SESSION_USER_SQL = "SELECT session_user"
_WRITE_ASSISTANT_MESSAGE_SQL = (
    "SELECT private.write_assistant_message(%s::uuid, %s::uuid, %s)"
)
_MAX_POOL_SIZE = 20
_MAX_TIMEOUT_SECONDS = 60.0
class _SanitizedPoolLogFilter(logging.Filter):
    def filter(self, record: logging.LogRecord) -> bool:
        record.msg = "Psycopg pool reported an internal event."
        record.args = ()
        record.exc_info = None
        record.exc_text = None
        record.stack_info = None
        return True


_POOL_LOGGER = logging.getLogger("psycopg.pool")
if not any(
    isinstance(log_filter, _SanitizedPoolLogFilter)
    for log_filter in _POOL_LOGGER.filters
):
    _POOL_LOGGER.addFilter(_SanitizedPoolLogFilter())
if not any(
    isinstance(handler, logging.NullHandler)
    for handler in _POOL_LOGGER.handlers
):
    _POOL_LOGGER.addHandler(logging.NullHandler())
_POOL_LOGGER.propagate = False


class _Cursor(Protocol):
    async def __aenter__(self) -> "_Cursor": ...

    async def __aexit__(self, *args: object) -> None: ...

    async def execute(
        self,
        query: str,
        params: tuple[str, ...] | None = None,
    ) -> None: ...

    async def fetchone(self) -> tuple[object, ...] | None: ...


class _Connection(Protocol):
    def cursor(self) -> AsyncContextManager[_Cursor]: ...


class _ConnectionPool(Protocol):
    async def open(self, *, wait: bool = False) -> None: ...

    async def close(self) -> None: ...

    def connection(
        self,
        *,
        timeout: float,
    ) -> AsyncContextManager[_Connection]: ...


@dataclass(frozen=True)
class _DriverComponents:
    pool_class: Callable[..., _ConnectionPool]
    pool_errors: tuple[type[BaseException], ...]
    connection_errors: tuple[type[BaseException], ...]
    database_error: type[BaseException]


@dataclass(frozen=True)
class _WriterSettings:
    dsn: str
    expected_role: str
    pool_min_size: int
    pool_max_size: int
    pool_timeout_seconds: float
    connection_timeout_seconds: int


class PostgresAssistantMessageWriter(AssistantMessageWriter):
    def __init__(
        self,
        *,
        pool: _ConnectionPool,
        expected_role: str,
        pool_timeout_seconds: float,
        pool_errors: tuple[type[BaseException], ...],
        connection_errors: tuple[type[BaseException], ...],
        database_error: type[BaseException],
    ) -> None:
        self._pool = pool
        self._expected_role = expected_role
        self._pool_timeout_seconds = pool_timeout_seconds
        self._unavailable_errors = (
            *pool_errors,
            TimeoutError,
            *connection_errors,
        )
        self._database_error = database_error

    async def write_assistant_message(
        self,
        *,
        conversation_id: str,
        user_id: str,
        content: str,
    ) -> None:
        try:
            async with self._pool.connection(
                timeout=self._pool_timeout_seconds,
            ) as connection:
                async with connection.cursor() as cursor:
                    await cursor.execute(_SESSION_USER_SQL)
                    session = await cursor.fetchone()
                    if not session or session[0] != self._expected_role:
                        raise AssistantMessageWriteError(
                            "Trusted assistant-message writer identity is invalid."
                        )

                    await cursor.execute(
                        _WRITE_ASSISTANT_MESSAGE_SQL,
                        (conversation_id, user_id, content),
                    )
        except AssistantMessageWriteError:
            raise
        except self._unavailable_errors:
            raise AssistantMessageWriterUnavailable(
                "Assistant message storage is unavailable."
            ) from None
        except self._database_error:
            raise AssistantMessageWriteError(
                "Assistant message could not be saved."
            ) from None

    async def close(self) -> None:
        try:
            await self._pool.close()
        except self._unavailable_errors:
            raise AssistantMessageWriterUnavailable(
                "Assistant message storage could not be closed cleanly."
            ) from None
        except self._database_error:
            raise AssistantMessageWriterUnavailable(
                "Assistant message storage could not be closed cleanly."
            ) from None


def _load_driver_components() -> _DriverComponents:
    from psycopg import Error, InterfaceError, OperationalError
    from psycopg_pool import (
        AsyncConnectionPool,
        PoolClosed,
        PoolTimeout,
        TooManyRequests,
    )

    return _DriverComponents(
        pool_class=AsyncConnectionPool,
        pool_errors=(PoolTimeout, PoolClosed, TooManyRequests),
        connection_errors=(OperationalError, InterfaceError),
        database_error=Error,
    )


def _read_writer_settings(
    environment: Mapping[str, str],
) -> _WriterSettings | None:
    dsn = environment.get("ASSISTANT_WRITER_DSN", "")
    expected_role = environment.get("ASSISTANT_WRITER_ROLE", "")
    if not dsn.strip() and not expected_role.strip():
        return None
    if not dsn.strip() or not expected_role.strip():
        raise ValueError(
            "ASSISTANT_WRITER_DSN and ASSISTANT_WRITER_ROLE must be configured together."
        )

    def read_int(name: str, default: int) -> int:
        value = environment.get(name, str(default))
        try:
            return int(value)
        except ValueError:
            raise ValueError(f"{name} must be an integer.") from None

    def read_timeout(name: str, default: float) -> float:
        value = environment.get(name, str(default))
        try:
            timeout = float(value)
        except ValueError:
            raise ValueError(f"{name} must be a number.") from None
        if not math.isfinite(timeout) or not 0 < timeout <= _MAX_TIMEOUT_SECONDS:
            raise ValueError(
                f"{name} must be greater than 0 and no more than "
                f"{_MAX_TIMEOUT_SECONDS:g} seconds."
            )
        return timeout

    pool_min_size = read_int("ASSISTANT_WRITER_POOL_MIN_SIZE", 1)
    pool_max_size = read_int("ASSISTANT_WRITER_POOL_MAX_SIZE", 4)
    if (
        pool_min_size < 0
        or pool_max_size < 1
        or pool_min_size > pool_max_size
        or pool_max_size > _MAX_POOL_SIZE
    ):
        raise ValueError(
            "Assistant writer pool sizes must satisfy "
            "0 <= minimum <= maximum <= 20."
        )

    connection_timeout = read_timeout(
        "ASSISTANT_WRITER_CONNECTION_TIMEOUT_SECONDS",
        5,
    )
    if not connection_timeout.is_integer():
        raise ValueError(
            "ASSISTANT_WRITER_CONNECTION_TIMEOUT_SECONDS must be an integer."
        )

    return _WriterSettings(
        dsn=dsn,
        expected_role=expected_role,
        pool_min_size=pool_min_size,
        pool_max_size=pool_max_size,
        pool_timeout_seconds=read_timeout(
            "ASSISTANT_WRITER_POOL_TIMEOUT_SECONDS",
            5,
        ),
        connection_timeout_seconds=int(connection_timeout),
    )


async def create_postgres_assistant_message_writer() -> (
    PostgresAssistantMessageWriter | None
):
    settings = _read_writer_settings(os.environ)
    if settings is None:
        return None

    try:
        driver = _load_driver_components()
    except ImportError:
        raise AssistantMessageWriterUnavailable(
            "Assistant message storage is unavailable."
        ) from None

    pool: _ConnectionPool | None = None
    try:
        pool = driver.pool_class(
            conninfo=settings.dsn,
            min_size=settings.pool_min_size,
            max_size=settings.pool_max_size,
            timeout=settings.pool_timeout_seconds,
            kwargs={
                "connect_timeout": settings.connection_timeout_seconds,
            },
            open=False,
            name="pranexa-assistant-writer",
        )
        await pool.open(wait=False)
    except (*driver.pool_errors, *driver.connection_errors, TimeoutError):
        if pool is not None:
            try:
                await pool.close()
            except (
                *driver.pool_errors,
                *driver.connection_errors,
                driver.database_error,
                TimeoutError,
            ):
                pass
        raise AssistantMessageWriterUnavailable(
            "Assistant message storage is unavailable."
        ) from None
    except driver.database_error:
        if pool is not None:
            try:
                await pool.close()
            except (
                *driver.pool_errors,
                *driver.connection_errors,
                driver.database_error,
                TimeoutError,
            ):
                pass
        raise AssistantMessageWriteError(
            "Assistant message storage could not be initialized."
        ) from None

    return PostgresAssistantMessageWriter(
        pool=pool,
        expected_role=settings.expected_role,
        pool_timeout_seconds=settings.pool_timeout_seconds,
        pool_errors=driver.pool_errors,
        connection_errors=driver.connection_errors,
        database_error=driver.database_error,
    )
