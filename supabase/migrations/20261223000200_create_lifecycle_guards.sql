-- C2.5C forward migration A: lifecycle guard table and Auth registration provisioning.
--
-- This migration only creates guard infrastructure. It does not backfill guards.
-- Backfill is performed separately by migration B.

LOCK TABLE auth.users IN SHARE ROW EXCLUSIVE MODE;

DO $guard_preflight$
DECLARE
    owner_name text := current_setting(
        'app.pranexa_chat_function_owner_role',
        true
    );
    writer_name text := current_setting(
        'app.pranexa_chat_writer_role',
        true
    );
    cleanup_name text := current_setting(
        'app.pranexa_chat_cleanup_role',
        true
    );
    owner_record record;
    writer_record record;
    cleanup_record record;
BEGIN
    IF to_regclass('private.user_lifecycle_guards') IS NOT NULL THEN
        RAISE EXCEPTION
            'Lifecycle guard migration preflight failed: guard table already exists.';
    END IF;

    IF to_regprocedure(
           'private._provision_user_lifecycle_guard()'
       ) IS NOT NULL
       OR to_regprocedure(
           'private._assert_chat_lifecycle_active(uuid)'
       ) IS NOT NULL
       OR EXISTS (
           SELECT 1
           FROM pg_catalog.pg_trigger AS trigger_row
           WHERE trigger_row.tgrelid = 'auth.users'::pg_catalog.regclass
             AND NOT trigger_row.tgisinternal
             AND trigger_row.tgname =
                 'auth_user_lifecycle_guard_after_insert'
       )
    THEN
        RAISE EXCEPTION
            'Lifecycle guard migration preflight failed: guard objects already exist.';
    END IF;

    IF owner_name IS NULL
       OR owner_name = ''
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles AS role_row
           WHERE role_row.rolname = owner_name
       )
       OR writer_name IS NULL
       OR writer_name = ''
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles AS role_row
           WHERE role_row.rolname = writer_name
       )
       OR cleanup_name IS NULL
       OR cleanup_name = ''
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles AS role_row
           WHERE role_row.rolname = cleanup_name
       )
    THEN
        RAISE EXCEPTION
            'Lifecycle guard migration requires validated owner, writer, and cleanup role settings.';
    END IF;

    IF owner_name = writer_name
       OR owner_name = cleanup_name
       OR writer_name = cleanup_name
    THEN
        RAISE EXCEPTION
            'Lifecycle guard migration requires distinct restricted owner and login roles.';
    END IF;

    SELECT
        rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
        rolbypassrls, rolinherit
      INTO owner_record
    FROM pg_catalog.pg_roles
    WHERE rolname = owner_name;

    SELECT
        rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
        rolbypassrls, rolinherit
      INTO writer_record
    FROM pg_catalog.pg_roles
    WHERE rolname = writer_name;

    SELECT
        rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
        rolbypassrls, rolinherit
      INTO cleanup_record
    FROM pg_catalog.pg_roles
    WHERE rolname = cleanup_name;

    IF writer_record.rolcanlogin IS NOT TRUE
       OR cleanup_record.rolcanlogin IS NOT TRUE
       OR owner_record.rolcanlogin IS NOT FALSE
       OR writer_record.rolsuper
       OR owner_record.rolsuper
       OR cleanup_record.rolsuper
       OR writer_record.rolcreatedb
       OR owner_record.rolcreatedb
       OR cleanup_record.rolcreatedb
       OR writer_record.rolcreaterole
       OR owner_record.rolcreaterole
       OR cleanup_record.rolcreaterole
       OR writer_record.rolreplication
       OR owner_record.rolreplication
       OR cleanup_record.rolreplication
       OR writer_record.rolbypassrls
       OR owner_record.rolbypassrls
       OR cleanup_record.rolbypassrls
       OR writer_record.rolinherit
       OR owner_record.rolinherit
       OR cleanup_record.rolinherit
    THEN
        RAISE EXCEPTION
            'Lifecycle guard migration requires LOGIN writer/cleanup and restricted NOLOGIN owner.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_roles
        WHERE rolname = current_user
          AND rolsuper
    ) THEN
        RAISE EXCEPTION
            'Lifecycle guard migration executor must be superuser.';
    END IF;

    IF to_regclass('auth.users') IS NULL THEN
        RAISE EXCEPTION
            'Lifecycle guard migration requires auth.users.';
    END IF;
END
$guard_preflight$;

CREATE TABLE private.user_lifecycle_guards (
    user_id uuid PRIMARY KEY
        REFERENCES auth.users (id) ON DELETE CASCADE,
    lifecycle_state text NOT NULL,
    deletion_started_at timestamptz,
    CONSTRAINT user_lifecycle_guards_state
        CHECK (lifecycle_state IN ('active', 'deleting')),
    CONSTRAINT user_lifecycle_guards_state_timestamp
        CHECK (
            (
                lifecycle_state = 'active'
                AND deletion_started_at IS NULL
            )
            OR
            (
                lifecycle_state = 'deleting'
                AND deletion_started_at IS NOT NULL
            )
        )
);

ALTER TABLE private.user_lifecycle_guards
    ENABLE ROW LEVEL SECURITY;

ALTER TABLE private.user_lifecycle_guards
    FORCE ROW LEVEL SECURITY;

CREATE FUNCTION private._provision_user_lifecycle_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
BEGIN
    IF NEW.id IS NULL THEN
        RAISE EXCEPTION 'Lifecycle guard requires a valid Auth user.'
            USING ERRCODE = '23502';
    END IF;

    PERFORM pg_catalog.pg_advisory_xact_lock_shared(721045019834221);

    INSERT INTO private.user_lifecycle_guards (
        user_id,
        lifecycle_state,
        deletion_started_at
    )
    VALUES (
        NEW.id,
        'active',
        NULL
    )
    ON CONFLICT (user_id) DO NOTHING;

    RETURN NEW;
END
$function$;

CREATE TRIGGER auth_user_lifecycle_guard_after_insert
AFTER INSERT ON auth.users
FOR EACH ROW
EXECUTE FUNCTION private._provision_user_lifecycle_guard();

CREATE FUNCTION private._assert_chat_lifecycle_active(p_user_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private
AS $function$
DECLARE
    v_state text;
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'Chat lifecycle is unavailable.'
            USING ERRCODE = '55000';
    END IF;

    SELECT guard.lifecycle_state
      INTO v_state
    FROM private.user_lifecycle_guards AS guard
    WHERE guard.user_id = p_user_id
    FOR SHARE;

    IF NOT FOUND OR v_state IS DISTINCT FROM 'active' THEN
        RAISE EXCEPTION 'Chat lifecycle is unavailable.'
            USING ERRCODE = '55000';
    END IF;

    RETURN true;
END
$function$;

DO $guard_security$
DECLARE
    owner_name text := current_setting(
        'app.pranexa_chat_function_owner_role'
    );
    writer_name text := current_setting(
        'app.pranexa_chat_writer_role',
        true
    );
    cleanup_name text := current_setting(
        'app.pranexa_chat_cleanup_role',
        true
    );
BEGIN
    EXECUTE format(
        'ALTER FUNCTION private._provision_user_lifecycle_guard() OWNER TO %I',
        owner_name
    );
    EXECUTE format(
        'ALTER FUNCTION private._assert_chat_lifecycle_active(uuid) OWNER TO %I',
        owner_name
    );

    EXECUTE format(
        'REVOKE ALL ON TABLE private.user_lifecycle_guards FROM PUBLIC, anon, authenticated, service_role, %I',
        writer_name
    );
    EXECUTE format(
        'REVOKE ALL ON TABLE private.user_lifecycle_guards FROM %I',
        cleanup_name
    );

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._provision_user_lifecycle_guard() FROM PUBLIC, anon, authenticated, service_role, %I',
        writer_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._assert_chat_lifecycle_active(uuid) FROM PUBLIC, anon, authenticated, service_role, %I',
        writer_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._provision_user_lifecycle_guard() FROM %I',
        cleanup_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._assert_chat_lifecycle_active(uuid) FROM %I',
        cleanup_name
    );

    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE auth.users FROM PUBLIC, anon, authenticated, service_role, %I',
        writer_name
    );
    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE auth.users FROM %I',
        cleanup_name
    );
    EXECUTE format(
        'REVOKE TRIGGER ON TABLE auth.users FROM PUBLIC, anon, authenticated, service_role, %I',
        writer_name
    );
    EXECUTE format(
        'REVOKE TRIGGER ON TABLE auth.users FROM %I',
        cleanup_name
    );

    EXECUTE format(
        'GRANT USAGE ON SCHEMA private, auth, public TO %I',
        owner_name
    );
    EXECUTE format(
        'GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE private.user_lifecycle_guards TO %I',
        owner_name
    );
    EXECUTE format(
        'CREATE POLICY user_lifecycle_guards_function_owner_access ON private.user_lifecycle_guards FOR ALL TO %I USING (true) WITH CHECK (true)',
        owner_name
    );
END
$guard_security$;
