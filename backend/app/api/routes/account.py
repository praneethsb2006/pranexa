import asyncio

import httpx
from fastapi import APIRouter, Depends, HTTPException, Request
from fastapi.responses import JSONResponse
from supabase import AuthApiError

from app.api.dependencies.auth import AuthenticatedUser, get_authenticated_user
from app.database.postgres_lifecycle_writer import (
    LifecycleCommitUnknown,
    LifecycleWriterError,
    PostgresLifecycleWriter,
)
from app.database.supabase_client import AdminSupabaseClientResource


router = APIRouter(prefix="/account", tags=["Account"])


def get_account_deletion_writer(request: Request) -> PostgresLifecycleWriter:
    account_deletion_writer = getattr(
        request.app.state,
        "account_deletion_writer",
        None,
    )
    if account_deletion_writer is None:
        raise HTTPException(
            status_code=503,
            detail="Account deletion is unavailable.",
        )
    return account_deletion_writer


def get_admin_supabase_client(
    request: Request,
) -> AdminSupabaseClientResource:
    factory = getattr(
        request.app.state,
        "admin_supabase_client_factory",
        None,
    )
    if factory is None:
        raise HTTPException(
            status_code=503,
            detail="Account deletion is unavailable.",
        )
    try:
        return factory()
    except RuntimeError:
        raise HTTPException(
            status_code=503,
            detail="Account deletion is unavailable.",
        ) from None


def _auth_user_exists(admin_resource: AdminSupabaseClientResource, user_id: str) -> bool:
    try:
        response = admin_resource.client.auth.admin.get_user_by_id(user_id)
        return response.user is not None
    except AuthApiError as error:
        if error.status == 404:
            return False
        raise


def _delete_auth_user(
    admin_resource: AdminSupabaseClientResource,
    user_id: str,
) -> None:
    try:
        admin_resource.client.auth.admin.delete_user(user_id)
    except AuthApiError as error:
        if error.status == 404:
            return
        raise


@router.delete("")
async def delete_account(
    request: Request,
    authenticated_user: AuthenticatedUser = Depends(get_authenticated_user),
    account_deletion_writer: PostgresLifecycleWriter = Depends(
        get_account_deletion_writer
    ),
) -> JSONResponse:
    try:
        phase_a = await account_deletion_writer.call_rpc(
            "begin_account_deletion",
            (authenticated_user.user_id,),
        )
        if not phase_a or phase_a[0] not in {
            "DELETING_STARTED",
            "DELETION_RESUMED",
        }:
            raise LifecycleWriterError(
                "Account deletion coordination failed."
            )
    except LifecycleCommitUnknown:
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "error": {
                    "code": "account_deletion_pending",
                    "message": "Account deletion could not be confirmed. Retry safely.",
                },
                "retryable": True,
            },
        )
    except (LifecycleWriterError, RuntimeError):
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "error": {
                    "code": "account_deletion_unavailable",
                    "message": "Account deletion is unavailable. Try again later.",
                },
                "retryable": True,
            },
        )

    try:
        admin_resource = get_admin_supabase_client(request)
    except HTTPException:
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "error": {
                    "code": "account_deletion_pending",
                    "message": "Account deletion is pending retry.",
                },
                "retryable": True,
            },
        )

    try:
        if await asyncio.to_thread(
            _auth_user_exists,
            admin_resource,
            authenticated_user.user_id,
        ):
            await asyncio.to_thread(
                _delete_auth_user,
                admin_resource,
                authenticated_user.user_id,
            )

        still_exists = await asyncio.to_thread(
            _auth_user_exists,
            admin_resource,
            authenticated_user.user_id,
        )
        if still_exists:
            return JSONResponse(
                status_code=503,
                content={
                    "status": "error",
                    "error": {
                        "code": "account_deletion_pending",
                        "message": "Account deletion could not be confirmed. Retry safely.",
                    },
                    "retryable": True,
                },
            )

        verification = await account_deletion_writer.call_rpc(
            "verify_account_deletion",
            (authenticated_user.user_id,),
        )
        if not verification or verification[0] not in {
            "COMPLETE",
            "AUTH_USER_ABSENT",
        }:
            raise LifecycleWriterError(
                "Account deletion cascade could not be verified."
            )
    except (AuthApiError, httpx.HTTPError, TimeoutError, OSError):
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "error": {
                    "code": "account_deletion_pending",
                    "message": "Account deletion could not be confirmed. Retry safely.",
                },
                "retryable": True,
            },
        )
    except LifecycleWriterError:
        return JSONResponse(
            status_code=503,
            content={
                "status": "error",
                "error": {
                    "code": "account_deletion_pending",
                    "message": "Account deletion is pending cascade verification.",
                },
                "retryable": True,
            },
        )
    finally:
        admin_resource.close()

    return JSONResponse(
        status_code=200,
        content={
            "status": "deleted",
        },
    )
