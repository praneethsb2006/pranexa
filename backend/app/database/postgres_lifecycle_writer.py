import math
import os
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from typing import AsyncContextManager, Protocol


_SESSION_USER_SQL = "SELECT session_user"
_ISOLATION_SQL = "SELECT current_setting('transaction_isolation')"
_MAX_POOL_SIZE = 20
_MAX_TIMEOUT_SECONDS = 60.0

_RPC_ALLOWLIST = {
    "reserve_chat_request": (
        "SELECT * FROM private.reserve_chat_request("
        "%s::uuid,%s::uuid,%s::text,%s::text,%s::uuid)",
        5,
    ),
    "claim_chat_request": (
        "SELECT * FROM private.claim_chat_request("
        "%s::uuid,%s::uuid,%s::text,%s::text,%s::uuid)",
        5,
    ),
    "renew_chat_request_lease": (
        "SELECT * FROM private.renew_chat_request_lease("
        "%s::uuid,%s::uuid,%s::uuid)",
        3,
    ),
    "complete_chat_request": (
        "SELECT * FROM private.complete_chat_request("
        "%s::uuid,%s::uuid,%s::uuid,%s::text)",
        4,
    ),
    "fail_chat_request": (
        "SELECT * FROM private.fail_chat_request("
        "%s::uuid,%s::uuid,%s::uuid,%s::text)",
        4,
    ),
    "get_chat_request_status": (
        "SELECT * FROM private.get_chat_request_status("
        "%s::uuid,%s::uuid)",
        2,
    ),
}

_ACCOUNT_DELETION_RPC_ALLOWLIST = {
    "begin_account_deletion": (
        "SELECT * FROM private.begin_account_deletion(%s::uuid)",
        1,
    ),
    "verify_account_deletion": (
        "SELECT * FROM private.verify_account_deletion(%s::uuid)",
        1,
    ),
}


class LifecycleWriterError(Exception):
    pass


class LifecycleWriterUnavailable(LifecycleWriterError):
    pass


class LifecycleWriterConfigurationError(LifecycleWriterError):
    pass


class LifecycleWriterRoleMismatch(LifecycleWriterError):
    pass


class LifecycleAmbientTransactionError(LifecycleWriterError):
    pass


class LifecycleIsolationError(LifecycleWriterError):
    pass


class LifecycleRPCExecutionError(LifecycleWriterError):
    pass


class LifecycleCommitUnknown(LifecycleWriterError):
    pass


class _Cursor(Protocol):
    async def __aenter__(self) -> "_Cursor": ...

    async def __aexit__(self, *args: object) -> None: ...

    async def execute(
        self,
        query: str,
        params: tuple[object, ...] | None = None,
    ) -> None: ...

    async def fetchone(self) -> tuple[object, ...] | None: ...


class _Transaction(Protocol):
    async def __aenter__(self) -> "_Transaction": ...

    async def __aexit__(self, *args: object) -> bool | None: ...


class _Connection(Protocol):
    @property
    def info(self) -> object: ...

    @property
    def autocommit(self) -> bool: ...

    @autocommit.setter
    def autocommit(self, value: bool) -> None: ...

    def transaction(
        self,
        *,
        isolation: str,
    ) -> AsyncContextManager[_Transaction]: ...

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
class _LifecycleWriterSettings:
    dsn: str
    expected_role: str
    pool_min_size: int
    pool_max_size: int
    pool_timeout_seconds: float
    connection_timeout_seconds: int


class PostgresLifecycleWriter:
    def __init__(
        self,
        *,
        pool: _ConnectionPool,
        expected_role: str,
        pool_timeout_seconds: float,
        pool_errors: tuple[type[BaseException], ...],
        connection_errors: tuple[type[BaseException], ...],
        database_error: type[BaseException],
        rpc_allowlist: Mapping[
            str,
            tuple[str, int],
        ] | None = None,
    ) -> None:
        self._pool = pool
        self._expected_role = expected_role
        self._pool_timeout_seconds = pool_timeout_seconds
        self._rpc_allowlist = rpc_allowlist or _RPC_ALLOWLIST
        self._unavailable_errors = (
            *pool_errors,
            TimeoutError,
            *connection_errors,
        )
        self._database_error = database_error

    async def call_rpc(
        self,
        function_name: str,
        args: tuple[object, ...],
    ) -> tuple[object, ...]:
        allowed = self._rpc_allowlist.get(function_name)
        if allowed is None:
            raise LifecycleRPCExecutionError(
                "Lifecycle RPC is not allowlisted."
            )

        sql, expected_argument_count = allowed
        if len(args) != expected_argument_count:
            raise LifecycleRPCExecutionError(
                "Lifecycle RPC argument count is invalid."
            )

        try:
            async with self._pool.connection(
                timeout=self._pool_timeout_seconds,
            ) as connection:
                transaction_status = getattr(
                    getattr(connection, "info", None),
                    "transaction_status",
                    None,
                )
                transaction_status_name = getattr(
                    transaction_status,
                    "name",
                    str(transaction_status),
                ).upper()
                if transaction_status_name != "IDLE":
                    raise LifecycleAmbientTransactionError(
                        "Lifecycle connection has an ambient transaction."
                    )

                try:
                    connection.autocommit = True
                    async with connection.cursor() as cursor:
                        await cursor.execute(_SESSION_USER_SQL)
                        session = await cursor.fetchone()
                finally:
                    connection.autocommit = False

                transaction_status = getattr(
                    getattr(connection, "info", None),
                    "transaction_status",
                    None,
                )
                transaction_status_name = getattr(
                    transaction_status,
                    "name",
                    str(transaction_status),
                ).upper()
                if transaction_status_name != "IDLE":
                    raise LifecycleAmbientTransactionError(
                        "Role verification left an ambient transaction."
                    )

                if not session or session[0] != self._expected_role:
                    raise LifecycleWriterRoleMismatch(
                        "Lifecycle writer session role is invalid."
                    )

                result: tuple[object, ...] | None = None
                try:
                    async with connection.transaction(
                        isolation="read committed",
                    ):
                        async with connection.cursor() as cursor:
                            await cursor.execute(_ISOLATION_SQL)
                            isolation = await cursor.fetchone()
                            if (
                                not isolation
                                or str(isolation[0]).lower()
                                != "read committed"
                            ):
                                raise LifecycleIsolationError(
                                    "Lifecycle transaction isolation is invalid."
                                )

                            try:
                                await cursor.execute(sql, args)
                                result = await cursor.fetchone()
                            except self._database_error as error:
                                raise LifecycleRPCExecutionError(
                                    "Lifecycle RPC execution failed."
                                ) from error
                except LifecycleRPCExecutionError:
                    raise
                except LifecycleIsolationError:
                    raise
                except (*self._unavailable_errors,):
                    raise LifecycleCommitUnknown(
                        "Lifecycle RPC commit outcome is unknown."
                    ) from None
                except self._database_error:
                    raise LifecycleCommitUnknown(
                        "Lifecycle RPC commit outcome is unknown."
                    ) from None

                transaction_status = getattr(
                    getattr(connection, "info", None),
                    "transaction_status",
                    None,
                )
                transaction_status_name = getattr(
                    transaction_status,
                    "name",
                    str(transaction_status),
                ).upper()
                if transaction_status_name != "IDLE":
                    raise LifecycleCommitUnknown(
                        "Lifecycle RPC commit was not confirmed."
                    )

                if result is None:
                    raise LifecycleRPCExecutionError(
                        "Lifecycle RPC returned no result."
                    )
                return result
        except LifecycleWriterError:
            raise
        except (*self._unavailable_errors,):
            raise LifecycleWriterUnavailable(
                "Lifecycle writer service is unavailable."
            ) from None
        except self._database_error:
            raise LifecycleCommitUnknown(
                "Lifecycle RPC commit outcome is unknown."
            ) from None

    async def close(self) -> None:
        try:
            await self._pool.close()
        except (*self._unavailable_errors,):
            raise LifecycleWriterUnavailable(
                "Lifecycle writer could not be closed cleanly."
            ) from None
        except self._database_error:
            raise LifecycleWriterUnavailable(
                "Lifecycle writer could not be closed cleanly."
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


def _read_lifecycle_writer_settings(
    environment: Mapping[str, str],
) -> _LifecycleWriterSettings | None:
    dsn = environment.get("LIFECYCLE_WRITER_DSN", "")
    expected_role = environment.get("LIFECYCLE_WRITER_ROLE", "")
    if not dsn.strip() and not expected_role.strip():
        return None
    if not dsn.strip() or not expected_role.strip():
        raise LifecycleWriterConfigurationError(
            "Lifecycle writer DSN and role must be configured together."
        )

    def read_int(name: str, default: int) -> int:
        value = environment.get(name, str(default))
        try:
            return int(value)
        except ValueError:
            raise LifecycleWriterConfigurationError(
                f"{name} must be an integer."
            ) from None

    def read_timeout(name: str, default: float) -> float:
        value = environment.get(name, str(default))
        try:
            parsed = float(value)
        except ValueError:
            raise LifecycleWriterConfigurationError(
                f"{name} must be a number."
            ) from None
        if not math.isfinite(parsed) or not 0 < parsed <= _MAX_TIMEOUT_SECONDS:
            raise LifecycleWriterConfigurationError(
                f"{name} must be greater than 0 and no more than "
                f"{_MAX_TIMEOUT_SECONDS:g}."
            )
        return parsed

    pool_min_size = read_int("LIFECYCLE_WRITER_POOL_MIN_SIZE", 1)
    pool_max_size = read_int("LIFECYCLE_WRITER_POOL_MAX_SIZE", 4)
    if (
        pool_min_size < 0
        or pool_max_size < 1
        or pool_min_size > pool_max_size
        or pool_max_size > _MAX_POOL_SIZE
    ):
        raise LifecycleWriterConfigurationError(
            "Lifecycle writer pool sizes are invalid."
        )

    connection_timeout = read_timeout(
        "LIFECYCLE_WRITER_CONNECTION_TIMEOUT_SECONDS",
        5,
    )
    if not connection_timeout.is_integer():
        raise LifecycleWriterConfigurationError(
            "LIFECYCLE_WRITER_CONNECTION_TIMEOUT_SECONDS must be an integer."
        )

    return _LifecycleWriterSettings(
        dsn=dsn,
        expected_role=expected_role,
        pool_min_size=pool_min_size,
        pool_max_size=pool_max_size,
        pool_timeout_seconds=read_timeout(
            "LIFECYCLE_WRITER_POOL_TIMEOUT_SECONDS",
            5,
        ),
        connection_timeout_seconds=int(connection_timeout),
    )


async def create_postgres_lifecycle_writer() -> PostgresLifecycleWriter | None:
    settings = _read_lifecycle_writer_settings(os.environ)
    if settings is None:
        return None

    try:
        driver = _load_driver_components()
    except ImportError:
        raise LifecycleWriterUnavailable(
            "Lifecycle writer is unavailable."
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
                "autocommit": False,
            },
            open=False,
            name="pranexa-lifecycle-writer",
        )
        await pool.open(wait=False)
    except (*driver.pool_errors, *driver.connection_errors, TimeoutError):
        if pool is not None:
            try:
                await pool.close()
            except BaseException:
                pass
        raise LifecycleWriterUnavailable(
            "Lifecycle writer is unavailable."
        ) from None
    except BaseException:
        if pool is not None:
            try:
                await pool.close()
            except BaseException:
                pass
        raise

    return PostgresLifecycleWriter(
        pool=pool,
        expected_role=settings.expected_role,
        pool_timeout_seconds=settings.pool_timeout_seconds,
        pool_errors=driver.pool_errors,
        connection_errors=driver.connection_errors,
        database_error=driver.database_error,
        rpc_allowlist=_RPC_ALLOWLIST,
    )


def _read_account_deletion_writer_settings(
    environment: Mapping[str, str],
) -> _LifecycleWriterSettings | None:
    dsn = environment.get("ACCOUNT_DELETION_WRITER_DSN", "")
    expected_role = environment.get("ACCOUNT_DELETION_WRITER_ROLE", "")
    if not dsn.strip() and not expected_role.strip():
        return None
    if not dsn.strip() or not expected_role.strip():
        raise LifecycleWriterConfigurationError(
            "Account deletion writer DSN and role must be configured together."
        )
    if expected_role.strip() in {
        "app.pranexa_chat_writer_role",
        "app.pranexa_chat_cleanup_role",
        "app.pranexa_chat_function_owner_role",
    }:
        raise LifecycleWriterConfigurationError(
            "Account deletion writer role must be a dedicated approved principal."
        )

    def read_int(name: str, default: int) -> int:
        value = environment.get(name, str(default))
        try:
            return int(value)
        except ValueError:
            raise LifecycleWriterConfigurationError(
                f"{name} must be an integer."
            ) from None

    def read_timeout(name: str, default: float) -> float:
        value = environment.get(name, str(default))
        try:
            parsed = float(value)
        except ValueError:
            raise LifecycleWriterConfigurationError(
                f"{name} must be a number."
            ) from None
        if not math.isfinite(parsed) or not 0 < parsed <= _MAX_TIMEOUT_SECONDS:
            raise LifecycleWriterConfigurationError(
                f"{name} must be greater than 0 and no more than "
                f"{_MAX_TIMEOUT_SECONDS:g}."
            )
        return parsed

    pool_min_size = read_int(
        "ACCOUNT_DELETION_WRITER_POOL_MIN_SIZE",
        1,
    )
    pool_max_size = read_int(
        "ACCOUNT_DELETION_WRITER_POOL_MAX_SIZE",
        4,
    )
    if (
        pool_min_size < 0
        or pool_max_size < 1
        or pool_min_size > pool_max_size
        or pool_max_size > _MAX_POOL_SIZE
    ):
        raise LifecycleWriterConfigurationError(
            "Account deletion writer pool sizes are invalid."
        )

    connection_timeout = read_timeout(
        "ACCOUNT_DELETION_WRITER_CONNECTION_TIMEOUT_SECONDS",
        5,
    )
    if not connection_timeout.is_integer():
        raise LifecycleWriterConfigurationError(
            "ACCOUNT_DELETION_WRITER_CONNECTION_TIMEOUT_SECONDS must be an integer."
        )

    return _LifecycleWriterSettings(
        dsn=dsn,
        expected_role=expected_role,
        pool_min_size=pool_min_size,
        pool_max_size=pool_max_size,
        pool_timeout_seconds=read_timeout(
            "ACCOUNT_DELETION_WRITER_POOL_TIMEOUT_SECONDS",
            5,
        ),
        connection_timeout_seconds=int(connection_timeout),
    )


async def create_postgres_account_deletion_writer() -> PostgresLifecycleWriter | None:
    settings = _read_account_deletion_writer_settings(os.environ)
    if settings is None:
        return None

    try:
        driver = _load_driver_components()
    except ImportError:
        raise LifecycleWriterUnavailable(
            "Account deletion writer is unavailable."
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
                "autocommit": False,
            },
            open=False,
            name="pranexa-account-deletion-writer",
        )
        await pool.open(wait=False)
    except (*driver.pool_errors, *driver.connection_errors, TimeoutError):
        if pool is not None:
            try:
                await pool.close()
            except BaseException:
                pass
        raise LifecycleWriterUnavailable(
            "Account deletion writer is unavailable."
        ) from None
    except BaseException:
        if pool is not None:
            try:
                await pool.close()
            except BaseException:
                pass
        raise

    return PostgresLifecycleWriter(
        pool=pool,
        expected_role=settings.expected_role,
        pool_timeout_seconds=settings.pool_timeout_seconds,
        pool_errors=driver.pool_errors,
        connection_errors=driver.connection_errors,
        database_error=driver.database_error,
        rpc_allowlist=_ACCOUNT_DELETION_RPC_ALLOWLIST,
    )
