# Pranexa Stage 0 baseline report

## Scope and status

This report records prior read-only observations from 11-12 November 2026 of the
dedicated local Docker PostgreSQL container. Observations were made at different
times and are not an atomic snapshot. No database or container operation was
performed to prepare this report. Container health and catalog state may have
changed since the checks below.

**These are local Stage 0 findings, not hosted Supabase findings.** Hosted
Supabase was not accessed or verified in this assessment. The previously
supplied `ensure_rls` event-trigger row is not evidence that the same trigger
exists locally or that hosted RLS is correctly configured.

Stage 0 integration is **not complete**. The first application migration was
not executed: its approved execution attempt stopped when the container was
found exited. The container was subsequently restarted with explicit approval.
No application migration was executed during the recorded recovery and
inspection sequence. Missing migration history alone does not prove that no SQL
was ever applied by another method.

## Container and database

| Item | Recorded observation |
|---|---|
| Container | `pranexa-stage0-db-20261111` |
| Container ID | `06ba5c870d98f8e80d42bc23896840932b5072e3f34729dcbd11e186caf6a86d` |
| Image | `public.ecr.aws/supabase/postgres:17.11.0.011` |
| Database / query user | `postgres` / `supabase_admin` |
| PostgreSQL | 17.11, x86_64 Linux, compiled with GCC 15.2.0 |
| Volume | `pranexa-stage0-volume-20261111`, mounted read-write at `/var/lib/postgresql/data` |
| Host port | `127.0.0.1:55432` mapped to container port 5432 |
| Last reported container status | Running and healthy; `docker ps` observation at approximately 17:55 IST on 12 November |
| Recovery check | `pg_is_in_recovery()` returned `false`; health check reported accepting connections |
| Restart policy | `no` at prior inspection |

The matching container ID establishes continuity with the previously inspected
container. Volume metadata showed creation on 11 November and is consistent
with the original setup, but does not independently prove its full history or
data integrity. PostgreSQL logs on recovery reported an unclean prior shutdown
and completed automatic recovery. The exit code 255's underlying cause was not
established; Docker logs showed container restoration and stale-state cleanup.
No database-wide integrity check was recorded.

## Schemas, tables and functions

The schema inventory in database `postgres` contained:
`auth`, `extensions`, `graphql`, `graphql_public`, `information_schema`,
`pg_catalog`, `pg_toast`, `pgbouncer`, `public`, `realtime`, `storage`, and
`vault`. No `private` or `supabase_migrations` schema was found.

- Catalog queries returned no `public` or `private` relations and no functions
  in those schemas. The `information_schema.tables` base-table query likewise
  returned no public/private tables.
- The table/RLS catalog query returned five `auth` tables: `audit_log_entries`,
  `instances`, `refresh_tokens`, `schema_migrations`, and `users`; four
  `information_schema` tables; PostgreSQL system catalog tables; and
  `vault.secrets`. The Auth `schema_migrations` table is distinct from the
  missing `supabase_migrations.schema_migrations` table.
- `auth.users`, `auth.uid()` and `gen_random_uuid()` were found during the
  prerequisite check. Six event-trigger functions in `extensions` are listed
  below. A complete inventory of all functions in all schemas was not captured.
- The local migration-history query failed because
  `supabase_migrations.schema_migrations` does not exist. Migration definitions
  are present in [`supabase/migrations/`](./supabase/migrations/), but files
  and absent history do not establish deployment elsewhere.

## Installed extensions

| Extension | Version | Schema |
|---|---|---|
| `pg_stat_statements` | 1.11 | `extensions` |
| `pgcrypto` | 1.3 | `extensions` |
| `plpgsql` | 1.0 | `pg_catalog` |
| `supabase_vault` | 0.3.1 | `vault` |
| `uuid-ossp` | 1.1 | `extensions` |

## Roles, memberships and schema ownership

The role query returned 29 roles. In the following list, omitted capability
flags (`superuser`, `create DB`, `create role`, `login`, `replication`) were
false:

| Role | True capability flags |
|---|---|
| `supabase_admin` | superuser, create DB, create role, login, replication |
| `postgres` | create DB, create role, login, replication |
| `dashboard_user` | create DB, create role, replication |
| `supabase_auth_admin`, `supabase_storage_admin` | create role, login |
| `supabase_etl_admin`, `supabase_replication_admin` | login, replication |
| `authenticator`, `pgbouncer`, `supabase_read_only_user` | login |
| `anon`, `authenticated`, `service_role`, `supabase_privileged_role` and the 16 listed `pg_*` roles | none of these five flags |

Separately, `postgres`, `service_role` and `supabase_admin` were observed to
have `BYPASSRLS`; the five-flag query above did not include that attribute.
Role flags alone do not describe effective inherited privileges.

The recorded membership query showed:

- `authenticator` can set, but does not inherit, `anon`, `authenticated` and
  `service_role`.
- `postgres` can set and inherits `anon`, `authenticated`, `authenticator`,
  `pg_create_subscription`, `pg_monitor`, `pg_read_all_data`,
  `pg_signal_backend`, `service_role`, and `supabase_privileged_role`. All
  except `supabase_privileged_role` were reported with admin option.
- `pg_monitor` inherits `pg_read_all_settings`, `pg_read_all_stats`, and
  `pg_stat_scan_tables`.
- `supabase_etl_admin` inherits `pg_monitor`, `pg_read_all_data`, and
  `supabase_privileged_role`; `supabase_read_only_user` inherits the first two.
- `supabase_storage_admin` can set, but does not inherit, `authenticator`.
  The memberships in these last three bullets had no admin option.

Schema owners were `supabase_admin` for `auth`, `graphql`, `graphql_public`,
`information_schema`, `pg_catalog`, `pg_toast`, `realtime`, `storage`, and
`vault`; `postgres` for `extensions`; `pgbouncer` for `pgbouncer`; and
`pg_database_owner` for `public`.

## Privileges and RLS

The `pg_default_acl` inspection returned 24 rows. In `public`, defaults for
objects created by both `postgres` and `supabase_admin` granted `anon`,
`authenticated`, and `service_role`:

- Table privileges `arwdDxtm`, including `TRUNCATE` and `MAINTAIN`.
- Sequence privileges `rwU`.
- Function `EXECUTE` (`X`).

Additional schema-specific default ACLs existed for `storage`, `extensions`,
`graphql`, `graphql_public`, `realtime`, and `auth`. A preliminary check found
no global table defaults for `postgres` or `supabase_admin` granting PUBLIC or
the three API roles. Default ACLs affect future objects and do not establish
effective rights on existing objects.

No public/private relation ACLs were returned because no such relations existed
at the time. Effective schema/table/column privileges on existing `auth` and
`vault` objects were not comprehensively verified. An earlier check found that
the three API roles had `USAGE` but not `CREATE` on `public`, and were not
members of `postgres` or `supabase_admin`.

`pg_policies` returned no policies in this database. The table catalog query
returned 74 tables, including system catalogs, Auth tables and `vault.secrets`;
all showed RLS disabled and not forced. This is not a conclusion that those
tables are accessible to API roles: schema and object grants and role
inheritance also matter. PostgreSQL table owners and roles with `BYPASSRLS`
may bypass RLS; superusers bypass it. RLS does not protect `TRUNCATE`.

## Event triggers

The local database had six enabled origin/normal-mode (`O`) event triggers,
all owned by `supabase_admin`:

| Trigger | Event | Function in `extensions` |
|---|---|---|
| `issue_graphql_placeholder` | `sql_drop` | `set_graphql_placeholder()` |
| `issue_pg_cron_access` | `ddl_command_end` | `grant_pg_cron_access()` |
| `issue_pg_graphql_access` | `ddl_command_end` | `grant_pg_graphql_access()` |
| `issue_pg_net_access` | `ddl_command_end` | `grant_pg_net_access()` |
| `pgrst_ddl_watch` | `ddl_command_end` | `pgrst_ddl_watch()` |
| `pgrst_drop_watch` | `sql_drop` | `pgrst_drop_watch()` |

All six functions were owned by `supabase_admin`, not `SECURITY DEFINER`, and
configured with `search_path=pg_catalog, pg_temp`. Their inspected definitions
cover extension-specific access, PostgREST schema-reload notifications, and a
GraphQL placeholder. The local `ensure_rls` trigger was absent.

## Configuration and connectivity

| Setting | Recorded value |
|---|---|
| `config_file` | `/etc/postgresql/postgresql.conf` |
| `data_directory` | `/var/lib/postgresql/data` |
| `hba_file` | `/etc/postgresql/pg_hba.conf` |
| `ident_file` | `/etc/postgresql/pg_ident.conf` |
| `listen_addresses` | `*` |
| `port` | `5432` |
| `ssl` | `off` |
| `ssl_min_protocol_version` | `TLSv1.2` |
| `ssl_max_protocol_version` | empty |
| `password_encryption` | `scram-sha-256` |

The protocol settings do not enable SSL. PostgreSQL listens on all container
interfaces; the observed published host port was loopback-only. This does not
assess access from other Docker networks or prove full host isolation.

Parsed `pg_hba_file_rules`, in order, showed no parse errors:

| Lines | Connection / scope | Authentication |
|---|---|---|
| 85 | local, all databases, `supabase_admin` | `trust` |
| 86 | local, all databases and users | `peer`, `supabase_map` |
| 87-88 | host, all databases and users, IPv4/IPv6 loopback | `trust` |
| 91-93 | host, all databases and users, private IPv4 ranges | `scram-sha-256` |
| 94, 97 | host, all databases and users, all IPv4/IPv6 addresses | `scram-sha-256` |

These are parsed file rules, not independent proof of the currently loaded
rules or the source address presented by Docker networking. Trust
authentication and disabled SSL are important local-environment risks; no
production security conclusion can be drawn from these settings.

Queries of `pg_settings` for `pgrst.%` returned no rows. This does not exclude
PostgREST configuration outside that view or establish whether a separate
PostgREST service exists.

## Connection limits and timeouts

| Setting | Value | Source |
|---|---:|---|
| `max_connections` | 100 | default |
| `superuser_reserved_connections` | 3 | default |
| `reserved_connections` | 0 | default |
| `idle_in_transaction_session_timeout` | 0 ms | default |
| `statement_timeout` | 0 ms | default |
| `lock_timeout` | 0 ms | default |

Zero disables each listed timeout. Session- or role-specific overrides at
other connection times were not assessed.

## Remaining verification and limitations

- The observations are historical, not a current guarantee of health or
  privilege state. Revalidate the exact container, volume, target database,
  roles and migration contents before any future approved operation.
- Application migrations, expected resulting constraints and indexes,
  effective access, RLS policy enforcement and application runtime behavior
  have not been verified. Successful PostgreSQL recovery is not a Stage 0
  integration test.
- `supabase_migrations` tracking is absent. Any future direct SQL execution
  needs an explicitly reviewed migration-history strategy; do not infer history
  from missing tracking metadata.
- The local baseline's defaults and event triggers are not necessarily those
  of hosted Supabase. Hosted configuration, policies, privileges, database
  health and production readiness remain unverified.
- Do not apply a migration or alter database configuration based on this report
  without the required explicit approval and security preflight.
