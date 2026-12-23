import os
from dataclasses import dataclass, field
from threading import Lock

import httpx
from supabase import Client, ClientOptions, create_client


@dataclass(frozen=True)
class UserSupabaseClientResource:
    client: Client
    transport: httpx.Client
    _close_lock: Lock = field(default_factory=Lock, init=False, repr=False, compare=False)
    _closed: bool = field(default=False, init=False, repr=False, compare=False)

    def close(self) -> None:
        with self._close_lock:
            if self._closed:
                return
            object.__setattr__(self, "_closed", True)
            self.transport.close()


@dataclass(frozen=True)
class AdminSupabaseClientResource:
    client: Client
    transport: httpx.Client
    _close_lock: Lock = field(default_factory=Lock, init=False, repr=False, compare=False)
    _closed: bool = field(default=False, init=False, repr=False, compare=False)

    def close(self) -> None:
        with self._close_lock:
            if self._closed:
                return
            object.__setattr__(self, "_closed", True)
            self.transport.close()


def _required_setting(name: str) -> str:
    value = os.getenv(name)
    if not value:
        raise RuntimeError(f"{name} is not configured.")
    return value


def create_user_supabase_client(
    access_token: str,
) -> UserSupabaseClientResource:
    supabase_url = _required_setting("SUPABASE_URL")
    publishable_key = _required_setting("SUPABASE_PUBLISHABLE_KEY")

    http_client = httpx.Client()
    try:
        options = ClientOptions(
            auto_refresh_token=False,
            persist_session=False,
            httpx_client=http_client,
        )
        client = create_client(
            supabase_url,
            publishable_key,
            options=options,
        )
        client.postgrest.auth(access_token)
        return UserSupabaseClientResource(
            client=client,
            transport=http_client,
        )
    except BaseException:
        http_client.close()
        raise


def create_admin_supabase_client() -> AdminSupabaseClientResource:
    supabase_url = _required_setting("SUPABASE_URL")
    secret_key = _required_setting("SUPABASE_SECRET_KEY")

    http_client = httpx.Client()
    try:
        options = ClientOptions(
            auto_refresh_token=False,
            persist_session=False,
            httpx_client=http_client,
        )
        client = create_client(
            supabase_url,
            secret_key,
            options=options,
        )
        return AdminSupabaseClientResource(
            client=client,
            transport=http_client,
        )
    except BaseException:
        http_client.close()
        raise