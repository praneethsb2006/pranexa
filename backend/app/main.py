import os
from collections.abc import AsyncIterator, Awaitable, Callable
from contextlib import AsyncExitStack, asynccontextmanager
from typing import Protocol

from dotenv import load_dotenv
from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from app.config import get_cors_middleware_options
from app.database.assistant_writer import AssistantMessageWriter
from app.database.postgres_assistant_writer import (
    create_postgres_assistant_message_writer,
)
from app.database.postgres_lifecycle_writer import (
    PostgresLifecycleWriter,
    create_postgres_account_deletion_writer,
    create_postgres_lifecycle_writer,
)
from app.database.supabase_client import (
    AdminSupabaseClientResource,
    UserSupabaseClientResource,
    create_admin_supabase_client,
    create_user_supabase_client,
)
from app.services.ai_service import AIProvider, create_gemini_provider


class _ManagedAssistantMessageWriter(AssistantMessageWriter, Protocol):
    async def close(self) -> None:
        ...


class _ManagedLifecycleWriter(Protocol):
    async def close(self) -> None:
        ...


class _ManagedAccountDeletionWriter(Protocol):
    async def close(self) -> None:
        ...


def create_app(
    *,
    ai_provider_factory: Callable[[], AIProvider] = create_gemini_provider,
    assistant_message_writer: AssistantMessageWriter | None = None,
    assistant_message_writer_factory: Callable[
        [], Awaitable[_ManagedAssistantMessageWriter | None]
    ] = create_postgres_assistant_message_writer,
    lifecycle_writer: PostgresLifecycleWriter | None = None,
    lifecycle_writer_factory: Callable[
        [], Awaitable[_ManagedLifecycleWriter | None]
    ] = create_postgres_lifecycle_writer,
    account_deletion_writer: PostgresLifecycleWriter | None = None,
    account_deletion_writer_factory: Callable[
        [], Awaitable[_ManagedAccountDeletionWriter | None]
    ] = create_postgres_account_deletion_writer,
    user_supabase_client_factory: Callable[
        [str], UserSupabaseClientResource
    ] = create_user_supabase_client,
    admin_supabase_client_factory: Callable[
        [], AdminSupabaseClientResource
    ] = create_admin_supabase_client,
) -> FastAPI:
    load_dotenv()

    from app.api.routes.chat import router as chat_router
    from app.api.routes.account import router as account_router
    from app.api.routes.conversations import router as conversations_router

    @asynccontextmanager
    async def lifespan(app: FastAPI) -> AsyncIterator[None]:
        async with AsyncExitStack() as stack:
            ai_provider = ai_provider_factory()
            stack.push_async_callback(ai_provider.close)
            app.state.ai_provider = ai_provider

            if assistant_message_writer is None:
                active_writer = await assistant_message_writer_factory()
                if active_writer is not None:
                    stack.push_async_callback(active_writer.close)
            else:
                active_writer = assistant_message_writer
            app.state.assistant_message_writer = active_writer

            if lifecycle_writer is None:
                active_lifecycle_writer = await lifecycle_writer_factory()
                if active_lifecycle_writer is not None:
                    stack.push_async_callback(active_lifecycle_writer.close)
            else:
                active_lifecycle_writer = lifecycle_writer
            app.state.lifecycle_writer = active_lifecycle_writer

            if account_deletion_writer is None:
                active_account_deletion_writer = (
                    await account_deletion_writer_factory()
                )
                if active_account_deletion_writer is not None:
                    stack.push_async_callback(active_account_deletion_writer.close)
            else:
                active_account_deletion_writer = account_deletion_writer
            app.state.account_deletion_writer = active_account_deletion_writer

            yield

    app = FastAPI(
        title="Pranexa API",
        version="0.1.0",
        lifespan=lifespan,
    )

    app.state.user_supabase_client_factory = user_supabase_client_factory
    app.state.admin_supabase_client_factory = admin_supabase_client_factory
    app.state.assistant_message_writer = assistant_message_writer
    app.state.lifecycle_writer = lifecycle_writer
    app.state.account_deletion_writer = account_deletion_writer

    app.add_middleware(
        CORSMiddleware,
        **get_cors_middleware_options(
            app_env=os.getenv("APP_ENV"),
            configured_origins=os.getenv("CORS_ORIGINS"),
        ),
    )

    app.include_router(chat_router)
    app.include_router(conversations_router)
    app.include_router(account_router)

    @app.get("/")
    async def root():
        return {
            "service": "Pranexa API",
            "version": "0.1.0",
            "status": "running",
        }

    return app


app = create_app()
