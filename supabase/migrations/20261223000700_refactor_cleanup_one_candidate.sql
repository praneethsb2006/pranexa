-- C2.5C forward migration: replace cleanup with one-candidate locking protocol.
--
-- This migration preserves private.cleanup_chat_request_reservations(integer)
-- and its integer return contract. It removes batch/SKIP LOCKED processing.

DO $cleanup_preflight$
BEGIN
    IF to_regprocedure(
           'private.cleanup_chat_request_reservations(integer)'
       ) IS NULL
       OR to_regprocedure(
           'private._assert_cleanup_executor()'
       ) IS NULL
       OR to_regprocedure(
           'private._lifecycle_advisory_lock(text,uuid,uuid)'
       ) IS NULL
       OR to_regclass(
           'private.user_lifecycle_guards'
       ) IS NULL
    THEN
        RAISE EXCEPTION
            'Cleanup migration preflight failed: required cleanup or lifecycle objects are missing.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_catalog.pg_constraint AS constraint_row
        WHERE constraint_row.conrelid =
                'private.chat_request_reservations'::pg_catalog.regclass
          AND constraint_row.conname =
                'chat_request_reservations_failure_code'
          AND pg_catalog.pg_get_constraintdef(
              constraint_row.oid,
              false
          ) LIKE '%conversation_archived%'
    )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_constraint AS constraint_row
           WHERE constraint_row.conrelid =
                   'private.chat_request_reservations'::pg_catalog.regclass
             AND constraint_row.conname =
                   'chat_request_reservations_state_shape'
             AND pg_catalog.pg_get_constraintdef(
                 constraint_row.oid,
                 false
             ) LIKE '%conversation_archived%'
       )
    THEN
        RAISE EXCEPTION
            'Cleanup migration preflight failed: archive failure state is not installed.';
    END IF;
END
$cleanup_preflight$;

CREATE OR REPLACE FUNCTION private.cleanup_chat_request_reservations(p_batch_size integer)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_candidate_user_id uuid;
    v_candidate_request_id uuid;
    v_hint private.chat_request_reservations%ROWTYPE;
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_guard_state text;
    v_canonical_conversation_id uuid;
    v_rows integer;
BEGIN
    PERFORM private._assert_cleanup_executor();

    IF p_batch_size IS NULL OR p_batch_size <> 1 THEN
        RAISE EXCEPTION 'Invalid cleanup batch size.'
            USING ERRCODE = '22023';
    END IF;

    SELECT reservation.user_id,
           reservation.request_id
      INTO v_candidate_user_id,
           v_candidate_request_id
    FROM private.chat_request_reservations AS reservation
    WHERE (
        reservation.status = 'completed'
        AND reservation.completed_at IS NOT NULL
        AND reservation.completed_at
            < pg_catalog.clock_timestamp() - interval '30 days'
    )
       OR
    (
        reservation.status = 'failed'
        AND reservation.failure_code IN (
            'generation_failed',
            'attempts_exhausted',
            'conversation_archived'
        )
        AND reservation.failed_at IS NOT NULL
        AND reservation.failed_at
            < pg_catalog.clock_timestamp() - interval '7 days'
    )
    ORDER BY reservation.created_at,
             reservation.user_id,
             reservation.request_id
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN 0;
    END IF;

    SELECT guard.lifecycle_state
      INTO v_guard_state
    FROM private.user_lifecycle_guards AS guard
    WHERE guard.user_id = v_candidate_user_id
    FOR SHARE;

    IF NOT FOUND OR v_guard_state IS DISTINCT FROM 'active' THEN
        RETURN 0;
    END IF;

    PERFORM private._lifecycle_advisory_lock(
        'REQUEST',
        v_candidate_user_id,
        v_candidate_request_id
    );

    SELECT reservation.*
      INTO v_hint
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = v_candidate_user_id
      AND reservation.request_id = v_candidate_request_id;

    IF NOT FOUND THEN
        RETURN 0;
    END IF;

    IF v_hint.status = 'completed' THEN
        v_canonical_conversation_id :=
            v_hint.completed_conversation_id;
    ELSE
        v_canonical_conversation_id :=
            v_hint.requested_conversation_id;
    END IF;

    IF v_canonical_conversation_id IS NOT NULL THEN
        PERFORM private._lifecycle_advisory_lock(
            'CONVERSATION',
            v_candidate_user_id,
            v_canonical_conversation_id
        );
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = v_candidate_user_id
      AND reservation.request_id = v_candidate_request_id;

    IF NOT FOUND THEN
        RETURN 0;
    END IF;

    IF v_reservation.status = 'completed' THEN
        v_canonical_conversation_id :=
            v_reservation.completed_conversation_id;
    ELSE
        v_canonical_conversation_id :=
            v_reservation.requested_conversation_id;
    END IF;

    IF v_canonical_conversation_id IS DISTINCT FROM v_hint.completed_conversation_id
       AND v_canonical_conversation_id IS DISTINCT FROM v_hint.requested_conversation_id
    THEN
        IF v_canonical_conversation_id IS NOT NULL THEN
            PERFORM private._lifecycle_advisory_lock(
                'CONVERSATION',
                v_candidate_user_id,
                v_canonical_conversation_id
            );
        END IF;
    END IF;

    IF v_reservation.status = 'completed' THEN
        IF v_reservation.completed_at IS NULL
           OR v_reservation.completed_at
              >= pg_catalog.clock_timestamp() - interval '30 days'
        THEN
            RETURN 0;
        END IF;
    ELSIF v_reservation.status = 'failed'
       AND v_reservation.failure_code IN (
           'generation_failed',
           'attempts_exhausted',
           'conversation_archived'
       )
    THEN
        IF v_reservation.failed_at IS NULL
           OR v_reservation.failed_at
              >= pg_catalog.clock_timestamp() - interval '7 days'
        THEN
            RETURN 0;
        END IF;
    ELSE
        RETURN 0;
    END IF;

    IF v_reservation.status = 'completed'
       AND v_reservation.completed_conversation_id IS NOT NULL
    THEN
        IF NOT EXISTS (
            SELECT 1
            FROM public.conversations AS conversation
            WHERE conversation.id =
                  v_reservation.completed_conversation_id
              AND conversation.user_id = v_candidate_user_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;
    ELSIF v_reservation.status <> 'completed'
       AND v_reservation.requested_conversation_id IS NOT NULL
    THEN
        IF NOT EXISTS (
            SELECT 1
            FROM public.conversations AS conversation
            WHERE conversation.id =
                  v_reservation.requested_conversation_id
              AND conversation.user_id = v_candidate_user_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;
    END IF;

    IF v_canonical_conversation_id IS NOT NULL THEN
        PERFORM 1
        FROM public.conversations AS conversation
        WHERE conversation.id = v_canonical_conversation_id
          AND conversation.user_id = v_candidate_user_id
        FOR KEY SHARE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = v_candidate_user_id
      AND reservation.request_id = v_candidate_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN 0;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = v_candidate_user_id
      AND reservation.request_id = v_candidate_request_id;

    IF v_reservation.status = 'completed' THEN
        IF v_reservation.completed_at IS NULL
           OR v_reservation.completed_at
              >= pg_catalog.clock_timestamp() - interval '30 days'
           OR v_reservation.completed_conversation_id IS NULL
           OR v_reservation.user_message IS NOT NULL
           OR v_reservation.claim_token IS NOT NULL
           OR v_reservation.lease_expires_at IS NOT NULL
           OR v_reservation.failure_code IS NOT NULL
           OR v_reservation.failed_at IS NOT NULL
           OR v_reservation.user_message_id IS NULL
           OR v_reservation.assistant_message_id IS NULL
           OR v_reservation.response_text IS NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;
    ELSIF v_reservation.status = 'failed'
       AND v_reservation.failure_code IN (
           'generation_failed',
           'attempts_exhausted',
           'conversation_archived'
       )
    THEN
        IF v_reservation.failed_at IS NULL
           OR v_reservation.failed_at
              >= pg_catalog.clock_timestamp() - interval '7 days'
           OR v_reservation.user_message IS NOT NULL
           OR v_reservation.claim_token IS NOT NULL
           OR v_reservation.lease_expires_at IS NOT NULL
           OR v_reservation.completed_conversation_id IS NOT NULL
           OR v_reservation.user_message_id IS NOT NULL
           OR v_reservation.assistant_message_id IS NOT NULL
           OR v_reservation.response_text IS NOT NULL
           OR v_reservation.completed_at IS NOT NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;

        IF v_reservation.failure_code = 'generation_failed'
           OR v_reservation.failure_code = 'attempts_exhausted'
        THEN
            IF v_reservation.failure_code = 'attempts_exhausted'
               AND v_reservation.attempt_count <> 5
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;
        ELSE
            IF v_reservation.requested_conversation_id IS NULL
               OR v_reservation.attempt_count NOT BETWEEN 1 AND 5
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;

            IF NOT EXISTS (
                SELECT 1
                FROM public.conversations AS conversation
                WHERE conversation.id =
                      v_reservation.requested_conversation_id
                  AND conversation.user_id = v_candidate_user_id
                  AND conversation.archived_at IS NOT NULL
            ) THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.'
                    USING ERRCODE = '55000';
            END IF;
        END IF;
    ELSE
        RETURN 0;
    END IF;

    IF v_canonical_conversation_id IS NOT NULL THEN
        SELECT lease.*
          INTO v_lease
        FROM private.conversation_generation_leases AS lease
        WHERE lease.user_id = v_candidate_user_id
          AND lease.conversation_id = v_canonical_conversation_id
        FOR UPDATE;

        IF FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.'
                USING ERRCODE = '55000';
        END IF;
    END IF;

    SELECT lease.*
      INTO v_lease
    FROM private.conversation_generation_leases AS lease
    WHERE lease.user_id = v_candidate_user_id
      AND lease.request_id = v_candidate_request_id
    FOR UPDATE;

    IF FOUND THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.'
            USING ERRCODE = '55000';
    END IF;

    DELETE FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = v_candidate_user_id
      AND reservation.request_id = v_candidate_request_id
      AND (
          (
              reservation.status = 'completed'
              AND reservation.completed_at IS NOT NULL
              AND reservation.completed_at
                  < pg_catalog.clock_timestamp() - interval '30 days'
          )
          OR
          (
              reservation.status = 'failed'
              AND reservation.failure_code IN (
                  'generation_failed',
                  'attempts_exhausted',
                  'conversation_archived'
              )
              AND reservation.failed_at IS NOT NULL
              AND reservation.failed_at
                  < pg_catalog.clock_timestamp() - interval '7 days'
          )
      );

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 1 THEN
        RETURN 1;
    END IF;

    RETURN 0;
END
$function$;

DO $cleanup_security$
DECLARE
    owner_name text := current_setting(
        'app.pranexa_chat_function_owner_role'
    );
    writer_name text := current_setting(
        'app.pranexa_chat_writer_role'
    );
    cleanup_name text := current_setting(
        'app.pranexa_chat_cleanup_role'
    );
BEGIN
    EXECUTE format(
        'ALTER FUNCTION private.cleanup_chat_request_reservations(integer) OWNER TO %I',
        owner_name
    );

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.cleanup_chat_request_reservations(integer) FROM PUBLIC, anon, authenticated, service_role, %I',
        writer_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.cleanup_chat_request_reservations(integer) TO %I',
        cleanup_name
    );

    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE private.chat_request_reservations, private.conversation_generation_leases, private.user_lifecycle_guards FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
END
$cleanup_security$;
