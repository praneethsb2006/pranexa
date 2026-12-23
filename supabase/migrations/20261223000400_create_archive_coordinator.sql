-- C2.5C Phase 2 forward migration: trusted conversation archive coordinator.
--
-- This migration does not implement cleanup or conversation hard deletion.
-- It adds public.conversations.archived_at and the archive-only coordinator.

DO $archive_preflight$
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
    state_shape_definition text;
    failure_code_definition text;
BEGIN
    IF to_regclass('public.conversations') IS NULL
       OR to_regclass('private.chat_request_reservations') IS NULL
       OR to_regclass('private.conversation_generation_leases') IS NULL
       OR to_regclass('private.user_lifecycle_guards') IS NULL
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: required lifecycle relations are missing.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS attribute
        WHERE attribute.attrelid = 'public.conversations'::pg_catalog.regclass
          AND attribute.attname = 'archived_at'
          AND NOT attribute.attisdropped
    ) THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: archived_at already exists.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS attribute
        WHERE attribute.attrelid =
                'private.user_lifecycle_guards'::pg_catalog.regclass
          AND attribute.attname = 'user_id'
          AND attribute.attnotnull
          AND NOT attribute.attisdropped
    )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_trigger AS trigger_row
           WHERE trigger_row.tgrelid = 'auth.users'::pg_catalog.regclass
             AND NOT trigger_row.tgisinternal
             AND trigger_row.tgname =
                 'auth_user_lifecycle_guard_after_insert'
       )
       OR to_regprocedure(
           'private._assert_chat_lifecycle_active(uuid)'
       ) IS NULL
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: Phase 1 lifecycle guard is incomplete.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM auth.users AS auth_user
        LEFT JOIN private.user_lifecycle_guards AS guard
          ON guard.user_id = auth_user.id
        WHERE guard.user_id IS NULL
    ) THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: a user lifecycle guard is missing.';
    END IF;

    SELECT pg_catalog.pg_get_constraintdef(constraint_row.oid, false)
      INTO state_shape_definition
    FROM pg_catalog.pg_constraint AS constraint_row
    WHERE constraint_row.conrelid =
            'private.chat_request_reservations'::pg_catalog.regclass
      AND constraint_row.conname =
            'chat_request_reservations_state_shape';

    SELECT pg_catalog.pg_get_constraintdef(constraint_row.oid, false)
      INTO failure_code_definition
    FROM pg_catalog.pg_constraint AS constraint_row
    WHERE constraint_row.conrelid =
            'private.chat_request_reservations'::pg_catalog.regclass
      AND constraint_row.conname =
            'chat_request_reservations_failure_code';

    IF state_shape_definition IS NULL
       OR failure_code_definition IS NULL
       OR state_shape_definition NOT LIKE '%conversation_archived%'
       OR failure_code_definition NOT LIKE '%conversation_archived%'
       OR state_shape_definition NOT LIKE '%requested_conversation_id IS NOT NULL%'
       OR state_shape_definition NOT LIKE '%failed_at IS NOT NULL%'
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: archived reservation constraints are missing.';
    END IF;

    IF owner_name IS NULL
       OR owner_name = ''
       OR writer_name IS NULL
       OR writer_name = ''
       OR cleanup_name IS NULL
       OR cleanup_name = ''
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles AS role_row
           WHERE role_row.rolname = owner_name
       )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles AS role_row
           WHERE role_row.rolname = writer_name
       )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles AS role_row
           WHERE role_row.rolname = cleanup_name
       )
    THEN
        RAISE EXCEPTION
            'Archive migration requires owner, writer, and cleanup role settings.';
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

    IF owner_name = writer_name
       OR owner_name = cleanup_name
       OR writer_name = cleanup_name
       OR owner_record.rolcanlogin IS NOT FALSE
       OR writer_record.rolcanlogin IS NOT TRUE
       OR cleanup_record.rolcanlogin IS NOT TRUE
       OR owner_record.rolsuper
       OR writer_record.rolsuper
       OR cleanup_record.rolsuper
       OR owner_record.rolbypassrls
       OR writer_record.rolbypassrls
       OR cleanup_record.rolbypassrls
       OR owner_record.rolcreatedb
       OR writer_record.rolcreatedb
       OR cleanup_record.rolcreatedb
       OR owner_record.rolcreaterole
       OR writer_record.rolcreaterole
       OR cleanup_record.rolcreaterole
       OR owner_record.rolreplication
       OR writer_record.rolreplication
       OR cleanup_record.rolreplication
       OR owner_record.rolinherit
       OR writer_record.rolinherit
       OR cleanup_record.rolinherit
    THEN
        RAISE EXCEPTION
            'Archive migration requires a restricted NOLOGIN owner and distinct login roles.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_class AS relation
        WHERE relation.oid IN (
            'public.conversations'::pg_catalog.regclass,
            'private.chat_request_reservations'::pg_catalog.regclass,
            'private.conversation_generation_leases'::pg_catalog.regclass,
            'private.user_lifecycle_guards'::pg_catalog.regclass
        )
          AND relation.relowner = to_regrole(owner_name)
    ) THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: function owner is a protected table owner.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_policies AS policy_row
        WHERE policy_row.schemaname = 'public'
          AND policy_row.tablename = 'conversations'
          AND policy_row.policyname =
              'chat_conversations_function_owner_access'
          AND owner_name = ANY(policy_row.roles)
    )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_policies AS policy_row
           WHERE policy_row.schemaname = 'private'
             AND policy_row.tablename = 'chat_request_reservations'
             AND policy_row.policyname =
                 'chat_reservations_function_owner_access'
             AND owner_name = ANY(policy_row.roles)
       )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_policies AS policy_row
           WHERE policy_row.schemaname = 'private'
             AND policy_row.tablename = 'conversation_generation_leases'
             AND policy_row.policyname =
                 'chat_leases_function_owner_access'
             AND owner_name = ANY(policy_row.roles)
       )
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: lifecycle function-owner RLS policies are missing.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_extension AS extension_row
        JOIN pg_catalog.pg_namespace AS namespace
          ON namespace.oid = extension_row.extnamespace
        WHERE extension_row.extname = 'pgcrypto'
    ) THEN
        RAISE EXCEPTION
            'Archive migration requires pgcrypto.';
    END IF;

    IF to_regprocedure('private.archive_conversation(uuid,uuid)')
       IS NOT NULL
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: archive coordinator already exists.';
    END IF;
END
$archive_preflight$;

ALTER TABLE public.conversations
    ADD COLUMN archived_at timestamptz;

CREATE INDEX IF NOT EXISTS conversations_archived_at_idx
    ON public.conversations (archived_at)
    WHERE archived_at IS NOT NULL;

CREATE FUNCTION private._assert_archive_writer(p_user_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
BEGIN
    IF p_user_id IS NULL
       OR NOT EXISTS (
           SELECT 1
           FROM private.chat_lifecycle_execution_config AS config
           WHERE config.singleton
             AND config.writer_role = session_user::name
       )
       OR NOT EXISTS (
           SELECT 1
           FROM auth.users AS auth_user
           WHERE auth_user.id = p_user_id
       )
    THEN
        RAISE EXCEPTION 'Archive operation is unavailable.'
            USING ERRCODE = '42501';
    END IF;

    RETURN true;
END
$function$;

DO $archive_advisory_helper$
DECLARE
    crypto_schema name;
BEGIN
    SELECT namespace.nspname
      INTO crypto_schema
    FROM pg_catalog.pg_extension AS extension_row
    JOIN pg_catalog.pg_namespace AS namespace
      ON namespace.oid = extension_row.extnamespace
    WHERE extension_row.extname = 'pgcrypto';

    IF crypto_schema IS NULL THEN
        RAISE EXCEPTION 'Archive migration requires pgcrypto.';
    END IF;

    EXECUTE format($ddl$
        CREATE FUNCTION private._archive_conversation_advisory_lock(
            p_user_id uuid,
            p_conversation_id uuid
        )
        RETURNS void
        LANGUAGE plpgsql
        SECURITY DEFINER
        SET search_path = pg_catalog, private, public, pg_temp
        AS $body$
        DECLARE
            v_digest bytea;
            v_first_unsigned bigint;
            v_second_unsigned bigint;
            v_first_signed integer;
            v_second_signed integer;
        BEGIN
            IF p_user_id IS NULL OR p_conversation_id IS NULL THEN
                RAISE EXCEPTION 'Invalid archive advisory identity.';
            END IF;

            v_digest := %I.digest(
                pg_catalog.convert_to(
                    'PRANEXA:C2.5C:LOCK:V1:CONVERSATION',
                    'UTF8'
                )
                || pg_catalog.uuid_send(p_user_id)
                || pg_catalog.uuid_send(p_conversation_id),
                'sha256'
            );

            v_first_unsigned :=
                pg_catalog.get_byte(v_digest, 0)::bigint * 16777216
                + pg_catalog.get_byte(v_digest, 1)::bigint * 65536
                + pg_catalog.get_byte(v_digest, 2)::bigint * 256
                + pg_catalog.get_byte(v_digest, 3)::bigint;

            v_second_unsigned :=
                pg_catalog.get_byte(v_digest, 4)::bigint * 16777216
                + pg_catalog.get_byte(v_digest, 5)::bigint * 65536
                + pg_catalog.get_byte(v_digest, 6)::bigint * 256
                + pg_catalog.get_byte(v_digest, 7)::bigint;

            v_first_signed :=
                (v_first_unsigned
                 - CASE
                       WHEN v_first_unsigned >= 2147483648
                       THEN 4294967296
                       ELSE 0
                   END)::integer;

            v_second_signed :=
                (v_second_unsigned
                 - CASE
                       WHEN v_second_unsigned >= 2147483648
                       THEN 4294967296
                       ELSE 0
                   END)::integer;

            PERFORM pg_catalog.pg_advisory_xact_lock(
                v_first_signed,
                v_second_signed
            );
        END
        $body$
    $ddl$, crypto_schema);
END
$archive_advisory_helper$;

CREATE FUNCTION private.archive_conversation(
    p_user_id uuid,
    p_conversation_id uuid
)
RETURNS TABLE (
    outcome text,
    archived_at timestamptz,
    terminalized_request_count integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
DECLARE
    v_conversation public.conversations%ROWTYPE;
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_request_id uuid;
    v_request_ids uuid[] := ARRAY[]::uuid[];
    v_now timestamptz;
    v_count integer := 0;
BEGIN
    PERFORM private._assert_archive_writer(p_user_id);

    PERFORM private._assert_chat_lifecycle_active(p_user_id);

    IF p_conversation_id IS NULL THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text,
            NULL::timestamptz,
            0::integer;
        RETURN;
    END IF;

    PERFORM private._archive_conversation_advisory_lock(
        p_user_id,
        p_conversation_id
    );

    SELECT conversation.*
      INTO v_conversation
    FROM public.conversations AS conversation
    WHERE conversation.id = p_conversation_id
      AND conversation.user_id = p_user_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text,
            NULL::timestamptz,
            0::integer;
        RETURN;
    END IF;

    IF v_conversation.archived_at IS NOT NULL THEN
        RETURN QUERY SELECT
            'ALREADY_ARCHIVED'::text,
            v_conversation.archived_at,
            0::integer;
        RETURN;
    END IF;

    FOR v_request_id IN
        SELECT reservation.request_id
        FROM private.chat_request_reservations AS reservation
        WHERE reservation.user_id = p_user_id
          AND reservation.requested_conversation_id = p_conversation_id
          AND (
              reservation.status = 'pending'
              OR
              (
                  reservation.status = 'failed'
                  AND reservation.failure_code = 'ai_unavailable'
                  AND reservation.attempt_count BETWEEN 1 AND 4
                  AND reservation.failed_at IS NULL
              )
          )
        ORDER BY reservation.request_id
        FOR UPDATE
    LOOP
        v_request_ids := array_append(v_request_ids, v_request_id);
    END LOOP;

    FOR v_lease IN
        SELECT lease.*
        FROM private.conversation_generation_leases AS lease
        WHERE lease.user_id = p_user_id
          AND lease.request_id = ANY(v_request_ids)
        ORDER BY lease.request_id, lease.conversation_id
        FOR UPDATE
    LOOP
        NULL;
    END LOOP;

    v_now := pg_catalog.clock_timestamp();

    FOREACH v_request_id IN ARRAY v_request_ids
    LOOP
        SELECT reservation.*
          INTO v_reservation
        FROM private.chat_request_reservations AS reservation
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = v_request_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_reservation.requested_conversation_id
              IS DISTINCT FROM p_conversation_id
           OR v_reservation.attempt_count NOT BETWEEN 1 AND 5
        THEN
            RAISE EXCEPTION 'Archive reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;

        IF v_reservation.status = 'pending' THEN
            IF v_reservation.user_message IS NULL
               OR v_reservation.claim_token IS NULL
               OR v_reservation.lease_expires_at IS NULL
               OR v_reservation.completed_conversation_id IS NOT NULL
               OR v_reservation.user_message_id IS NOT NULL
               OR v_reservation.assistant_message_id IS NOT NULL
               OR v_reservation.response_text IS NOT NULL
               OR v_reservation.completed_at IS NOT NULL
               OR v_reservation.failure_code IS NOT NULL
               OR v_reservation.failed_at IS NOT NULL
            THEN
                RAISE EXCEPTION 'Archive reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;

            SELECT lease.*
              INTO v_lease
            FROM private.conversation_generation_leases AS lease
            WHERE lease.user_id = p_user_id
              AND lease.request_id = v_request_id
            FOR UPDATE;

            IF NOT FOUND
               OR v_lease.conversation_id IS DISTINCT FROM p_conversation_id
               OR v_lease.claim_token IS DISTINCT FROM v_reservation.claim_token
               OR v_lease.lease_expires_at
                  IS DISTINCT FROM v_reservation.lease_expires_at
            THEN
                RAISE EXCEPTION 'Archive reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;
        ELSIF v_reservation.status = 'failed'
           AND v_reservation.failure_code = 'ai_unavailable'
           AND v_reservation.attempt_count BETWEEN 1 AND 4
           AND v_reservation.failed_at IS NULL
        THEN
            IF v_reservation.user_message IS NOT NULL
               OR v_reservation.claim_token IS NOT NULL
               OR v_reservation.lease_expires_at IS NOT NULL
               OR v_reservation.completed_conversation_id IS NOT NULL
               OR v_reservation.user_message_id IS NOT NULL
               OR v_reservation.assistant_message_id IS NOT NULL
               OR v_reservation.response_text IS NOT NULL
               OR v_reservation.completed_at IS NOT NULL
            THEN
                RAISE EXCEPTION 'Archive reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;

            SELECT lease.*
              INTO v_lease
            FROM private.conversation_generation_leases AS lease
            WHERE lease.user_id = p_user_id
              AND lease.request_id = v_request_id
            FOR UPDATE;

            IF FOUND THEN
                RAISE EXCEPTION 'Archive reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;
        ELSE
            RAISE EXCEPTION 'Archive reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;

        UPDATE private.chat_request_reservations AS reservation
        SET status = 'failed',
            failure_code = 'conversation_archived',
            failed_at = v_now,
            updated_at = v_now,
            user_message = NULL,
            user_message_id = NULL,
            assistant_message_id = NULL,
            response_text = NULL,
            completed_conversation_id = NULL,
            completed_at = NULL,
            claim_token = NULL,
            lease_expires_at = NULL
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = v_request_id
          AND reservation.requested_conversation_id = p_conversation_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Archive reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;

        DELETE FROM private.conversation_generation_leases AS lease
        WHERE lease.user_id = p_user_id
          AND lease.request_id = v_request_id
          AND lease.conversation_id = p_conversation_id;

        v_count := v_count + 1;
    END LOOP;

    UPDATE public.conversations AS conversation
    SET archived_at = v_now
    WHERE conversation.id = p_conversation_id
      AND conversation.user_id = p_user_id
      AND conversation.archived_at IS NULL;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Archive conversation invariant violation.'
            USING ERRCODE = '55000';
    END IF;

    RETURN QUERY SELECT
        'ARCHIVED'::text,
        v_now,
        v_count;
END
$function$;

DO $archive_security$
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
        'ALTER FUNCTION private._assert_archive_writer(uuid) OWNER TO %I',
        owner_name
    );
    EXECUTE format(
        'ALTER FUNCTION private._archive_conversation_advisory_lock(uuid,uuid) OWNER TO %I',
        owner_name
    );
    EXECUTE format(
        'ALTER FUNCTION private.archive_conversation(uuid,uuid) OWNER TO %I',
        owner_name
    );

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._assert_archive_writer(uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._archive_conversation_advisory_lock(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.archive_conversation(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role, %I',
        cleanup_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.archive_conversation(uuid,uuid) TO %I',
        writer_name
    );

    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE private.user_lifecycle_guards, private.chat_request_reservations, private.conversation_generation_leases FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE public.conversations FROM PUBLIC, anon, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
END
$archive_security$;
