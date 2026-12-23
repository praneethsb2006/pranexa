-- C2.5C forward migration: two-phase coordinated account deletion.

DO $account_deletion_preflight$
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
    account_role_name text := current_setting(
        'app.pranexa_account_deletion_role',
        true
    );
BEGIN
    IF owner_name IS NULL
       OR writer_name IS NULL
       OR to_regrole(owner_name) IS NULL
       OR to_regrole(writer_name) IS NULL
       OR to_regrole(owner_name) = to_regrole(writer_name)
    THEN
        RAISE EXCEPTION
            'Account deletion migration preflight failed: required owner/writer roles are missing or invalid.';
    END IF;

    IF account_role_name IS NULL
       OR account_role_name = ''
       OR to_regrole(account_role_name) IS NULL
       OR to_regrole(account_role_name) = to_regrole(owner_name)
       OR to_regrole(account_role_name) = to_regrole(writer_name)
       OR (
           cleanup_name IS NOT NULL
           AND to_regrole(cleanup_name) IS NOT NULL
           AND to_regrole(account_role_name) = to_regrole(cleanup_name)
       )
    THEN
        RAISE EXCEPTION
            'Account deletion migration preflight failed: approved dedicated account-deletion role is missing or invalid.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_roles AS role_row
        WHERE role_row.rolname = account_role_name
          AND (
              NOT role_row.rolcanlogin
              OR role_row.rolbypassrls
              OR role_row.rolsuper
              OR role_row.rolinherit
          )
    )
       OR pg_catalog.pg_has_role(
           account_role_name,
           owner_name,
           'MEMBER'
       ) IS DISTINCT FROM false
       OR pg_catalog.pg_has_role(
           account_role_name,
           writer_name,
           'MEMBER'
       ) IS DISTINCT FROM false
       OR (
           cleanup_name IS NOT NULL
           AND pg_catalog.pg_has_role(
               account_role_name,
               cleanup_name,
               'MEMBER'
           ) IS DISTINCT FROM false
       )
    THEN
        RAISE EXCEPTION
            'Account deletion migration preflight failed: dedicated role security constraints are invalid.';
    END IF;

    IF has_table_privilege(account_role_name, 'private.user_lifecycle_guards', 'SELECT')
       OR has_table_privilege(account_role_name, 'private.user_lifecycle_guards', 'INSERT')
       OR has_table_privilege(account_role_name, 'private.user_lifecycle_guards', 'UPDATE')
       OR has_table_privilege(account_role_name, 'private.user_lifecycle_guards', 'DELETE')
       OR has_table_privilege(account_role_name, 'private.chat_request_reservations', 'SELECT')
       OR has_table_privilege(account_role_name, 'private.chat_request_reservations', 'INSERT')
       OR has_table_privilege(account_role_name, 'private.chat_request_reservations', 'UPDATE')
       OR has_table_privilege(account_role_name, 'private.chat_request_reservations', 'DELETE')
       OR has_table_privilege(account_role_name, 'private.conversation_generation_leases', 'SELECT')
       OR has_table_privilege(account_role_name, 'private.conversation_generation_leases', 'INSERT')
       OR has_table_privilege(account_role_name, 'private.conversation_generation_leases', 'UPDATE')
       OR has_table_privilege(account_role_name, 'private.conversation_generation_leases', 'DELETE')
       OR has_table_privilege(account_role_name, 'public.conversations', 'SELECT')
       OR has_table_privilege(account_role_name, 'public.conversations', 'INSERT')
       OR has_table_privilege(account_role_name, 'public.conversations', 'UPDATE')
       OR has_table_privilege(account_role_name, 'public.conversations', 'DELETE')
       OR has_table_privilege(account_role_name, 'public.messages', 'SELECT')
       OR has_table_privilege(account_role_name, 'public.messages', 'INSERT')
       OR has_table_privilege(account_role_name, 'public.messages', 'UPDATE')
       OR has_table_privilege(account_role_name, 'public.messages', 'DELETE')
       OR has_table_privilege(account_role_name, 'auth.users', 'SELECT')
       OR has_table_privilege(account_role_name, 'auth.users', 'INSERT')
       OR has_table_privilege(account_role_name, 'auth.users', 'UPDATE')
       OR has_table_privilege(account_role_name, 'auth.users', 'DELETE')
    THEN
        RAISE EXCEPTION
            'Account deletion migration preflight failed: dedicated role has unintended direct table privileges.';
    END IF;

    IF to_regclass('auth.users') IS NULL
       OR to_regclass('private.user_lifecycle_guards') IS NULL
       OR to_regclass('private.chat_request_reservations') IS NULL
       OR to_regclass('private.conversation_generation_leases') IS NULL
       OR to_regclass('private.chat_lifecycle_execution_config') IS NULL
    THEN
        RAISE EXCEPTION
            'Account deletion migration preflight failed: required lifecycle objects are missing.';
    END IF;
END
$account_deletion_preflight$;

CREATE OR REPLACE FUNCTION private._assert_account_deletion_writer(
    p_user_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, pg_temp
AS $function$
DECLARE
    v_configured_account_role text;
BEGIN
    IF p_user_id IS NULL THEN
        RAISE EXCEPTION 'Account deletion coordination failed.'
            USING ERRCODE = '55000';
    END IF;

    v_configured_account_role := pg_catalog.current_setting(
        'app.pranexa_account_deletion_role',
        true
    );

    IF v_configured_account_role IS NULL
       OR v_configured_account_role IS DISTINCT FROM session_user::text
    THEN
        RAISE EXCEPTION 'Account deletion coordination failed.'
            USING ERRCODE = '42501';
    END IF;

    RETURN true;
END
$function$;

CREATE OR REPLACE FUNCTION private.begin_account_deletion(
    p_user_id uuid
)
RETURNS TABLE (
    outcome text,
    deletion_started_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
DECLARE
    v_guard private.user_lifecycle_guards%ROWTYPE;
    v_reservation_count integer;
    v_lease_count integer;
BEGIN
    PERFORM private._assert_account_deletion_writer(p_user_id);

    SELECT guard.*
      INTO v_guard
    FROM private.user_lifecycle_guards AS guard
    WHERE guard.user_id = p_user_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Account deletion coordination failed.'
            USING ERRCODE = '55000';
    END IF;

    IF v_guard.lifecycle_state IS DISTINCT FROM 'active'
       AND v_guard.lifecycle_state IS DISTINCT FROM 'deleting'
    THEN
        RAISE EXCEPTION 'Account deletion coordination failed.'
            USING ERRCODE = '55000';
    END IF;

    IF v_guard.lifecycle_state = 'active' THEN
        IF v_guard.deletion_started_at IS NOT NULL THEN
            RAISE EXCEPTION 'Account deletion coordination failed.'
                USING ERRCODE = '55000';
        END IF;

        UPDATE private.user_lifecycle_guards AS guard
        SET lifecycle_state = 'deleting',
            deletion_started_at = pg_catalog.clock_timestamp()
        WHERE guard.user_id = p_user_id
        RETURNING guard.* INTO v_guard;

        RETURN QUERY
        SELECT 'DELETING_STARTED'::text,
               v_guard.deletion_started_at;
    ELSE
        IF v_guard.deletion_started_at IS NULL THEN
            RAISE EXCEPTION 'Account deletion coordination failed.'
                USING ERRCODE = '55000';
        END IF;

        RETURN QUERY
        SELECT 'DELETION_RESUMED'::text,
               v_guard.deletion_started_at;
    END IF;

    DELETE FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id;

    SELECT count(*)::integer
      INTO v_reservation_count
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id;

    SELECT count(*)::integer
      INTO v_lease_count
    FROM private.conversation_generation_leases AS lease
    WHERE lease.user_id = p_user_id;

    IF v_reservation_count <> 0 OR v_lease_count <> 0 THEN
        RAISE EXCEPTION 'Account deletion coordination failed.'
            USING ERRCODE = '55000';
    END IF;
END
$function$;

CREATE OR REPLACE FUNCTION private.verify_account_deletion(
    p_user_id uuid
)
RETURNS TABLE (
    outcome text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, pg_temp
AS $function$
DECLARE
    v_auth_exists boolean;
    v_guard_state text;
    v_reservation_count integer;
    v_lease_count integer;
BEGIN
    PERFORM private._assert_account_deletion_writer(p_user_id);

    SELECT EXISTS (
        SELECT 1
        FROM auth.users AS auth_user
        WHERE auth_user.id = p_user_id
    )
    INTO v_auth_exists;

    SELECT guard.lifecycle_state
      INTO v_guard_state
    FROM private.user_lifecycle_guards AS guard
    WHERE guard.user_id = p_user_id;

    SELECT count(*)::integer
      INTO v_reservation_count
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id;

    SELECT count(*)::integer
      INTO v_lease_count
    FROM private.conversation_generation_leases AS lease
    WHERE lease.user_id = p_user_id;

    IF NOT v_auth_exists THEN
        IF v_guard_state IS NOT NULL
           OR v_reservation_count <> 0
           OR v_lease_count <> 0
        THEN
            RAISE EXCEPTION 'Account deletion verification failed.'
                USING ERRCODE = '55000';
        END IF;

        RETURN QUERY SELECT 'COMPLETE'::text;
        RETURN;
    END IF;

    IF v_guard_state IS DISTINCT FROM 'deleting'
       OR v_reservation_count <> 0
       OR v_lease_count <> 0
    THEN
        RAISE EXCEPTION 'Account deletion verification failed.'
            USING ERRCODE = '55000';
    END IF;

    RETURN QUERY SELECT 'DELETING'::text;
END
$function$;

DO $account_deletion_security$
DECLARE
    owner_name text := current_setting(
        'app.pranexa_chat_function_owner_role'
    );
    writer_name text := current_setting(
        'app.pranexa_chat_writer_role'
    );
    cleanup_name text := current_setting(
        'app.pranexa_chat_cleanup_role',
        true
    );
BEGIN
    EXECUTE format(
        'ALTER FUNCTION private._assert_account_deletion_writer(uuid) OWNER TO %I',
        owner_name
    );
    EXECUTE format(
        'ALTER FUNCTION private.begin_account_deletion(uuid) OWNER TO %I',
        owner_name
    );
    EXECUTE format(
        'ALTER FUNCTION private.verify_account_deletion(uuid) OWNER TO %I',
        owner_name
    );

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._assert_account_deletion_writer(uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I, %I',
        writer_name,
        cleanup_name,
        account_role_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.begin_account_deletion(uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I, %I',
        writer_name,
        cleanup_name,
        account_role_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.begin_account_deletion(uuid) TO %I',
        account_role_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.verify_account_deletion(uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I, %I',
        writer_name,
        cleanup_name,
        account_role_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.verify_account_deletion(uuid) TO %I',
        account_role_name
    );

    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE private.user_lifecycle_guards, private.chat_request_reservations, private.conversation_generation_leases FROM PUBLIC, anon, authenticated, service_role, %I, %I, %I',
        writer_name,
        cleanup_name,
        account_role_name
    );
END
$account_deletion_security$;
