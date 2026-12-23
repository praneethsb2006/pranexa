# Pranexa Phase 5 Account Deletion Architecture Decision

Status: **Architecture decision prepared; hosted role provisioning explicitly pending approval.**

This decision does not create a PostgreSQL role, credential, grant, or deployment
state. The name `<approved-account-deletion-role>` is symbolic only.

## Dedicated principal

Symbolic setting: `app.pranexa_account_deletion_role`

Symbolic deployment principal: `<approved-account-deletion-role>`

The dedicated principal has one purpose: execute the two account-deletion
coordinator functions:

- `private.begin_account_deletion(uuid)`
- `private.verify_account_deletion(uuid)`

It must not substitute for or inherit from:

- `app.pranexa_chat_writer_role`
- `app.pranexa_chat_cleanup_role`
- `app.pranexa_chat_function_owner_role`

The chat lifecycle writer remains restricted to the six chat lifecycle RPCs.
The cleanup role remains restricted to cleanup metadata operations. The function
owner remains restricted to migration/runtime ownership and SECURITY DEFINER
implementation.

## PostgreSQL role properties

The approved deployment principal must:

- Be a real LOGIN role for backend DSN authentication.
- Be `NOSUPERUSER`.
- Be `NOBYPASSRLS`.
- Be `NOINHERIT`.
- Not be a member of the chat writer, cleanup, or restricted function-owner roles.
- Receive no direct `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `TRUNCATE`,
  `REFERENCES`, or `TRIGGER` privileges on lifecycle guards, reservations,
  leases, conversations, messages, or `auth.users`.
- Receive `EXECUTE` only for the two account-deletion coordinator functions.
- Receive no EXECUTE privileges for chat lifecycle, archive, cleanup, or helper
  functions.
- Use the existing restricted function-owner role as owner of the SECURITY
  DEFINER account-deletion functions.

The principal's `NOINHERIT` property is compatible with login authentication
but does not remove `EXECUTE` or direct privileges that are intentionally
granted to it. Effective inherited privileges must still be reviewed.
`NOINHERIT` prevents implicit membership privileges and `NOBYPASSRLS` prevents
bypass of RLS policies.

## SECURITY DEFINER requirements

The account-deletion functions must remain owned by the existing restricted
function-owner principal and use:

- Fixed safe `search_path = pg_catalog, private, public, pg_temp`.
- `pg_temp` last.
- Schema-qualified object references.
- The dedicated-principal executor assertion.
- A migration preflight that rejects missing, shared, inherited, privileged,
  or direct-DML-capable role configurations.

The migration must fail closed if:

- `app.pranexa_account_deletion_role` is missing or points to no role.
- The role equals the owner, chat writer, or cleanup role.
- The role can log in only if it has the approved provisioning properties.
- The role is `SUPERUSER`, `BYPASSRLS`, or `INHERIT`.
- It is a member of owner/writer/cleanup roles.
- It has direct protected-table privileges.

The chat writer role must not receive account-deletion EXECUTE. Cleanup and
ordinary application roles must not receive account-deletion EXECUTE.

## Backend authentication

The backend may use a dedicated DSN and connection pool:

- `ACCOUNT_DELETION_WRITER_DSN`
- `ACCOUNT_DELETION_WRITER_ROLE`

`ACCOUNT_DELETION_WRITER_ROLE` must be the approved deployment name represented
by `<approved-account-deletion-role>`. The backend must reject chat writer,
cleanup, owner, or empty role values.

The account pool must:

- Use `autocommit=False`.
- Verify the acquired connection is idle.
- Verify `session_user`.
- Execute account RPCs only through a separate allowlist.
- Use one top-level `READ COMMITTED` transaction per RPC.
- Return an RPC result only after successful commit confirmation.
- Remain independent of the chat lifecycle and assistant pools.

## Credential provisioning

The dedicated DSN is server-side secret configuration only.

- Store it in the deployment secret manager or protected backend environment.
- Never place it in frontend environment variables or source.
- Never expose it in logs or API responses.
- Rotate it through the approved operations process.
- Revoke it for services that no longer own account-deletion recovery.

The existing Supabase service/secret key remains server-only and is used
only for Phase B Auth administrative verification/deletion.

## Runtime approval gate

Before Phase 5 deployment, the infrastructure owner must:

1. Approve the final PostgreSQL role name.
2. Provision the dedicated LOGIN role with no superuser, bypass-RLS,
   inheritance, or shared role membership.
3. Set `app.pranexa_account_deletion_role` to that approved role name.
4. Provision the dedicated account-writer DSN.
5. Verify migration preflight, effective privileges, and role memberships.
6. Verify Auth deletion cascades and Phase A/Phase B recovery in an authorized
   disposable database and non-production hosted environment.

No runtime operation may proceed until these approvals are complete.
