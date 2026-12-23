-- C2.5C forward migration: refactor fail_chat_request for canonical locking
-- and archived-terminal replay.

DO $fail_refactor_preflight$
BEGIN
    IF to_regclass('private.user_lifecycle_guards') IS NULL
       OR to_regprocedure('private._assert_chat_lifecycle_active(uuid)')
          IS NULL
       OR to_regprocedure(
           'private._lifecycle_advisory_lock(text,uuid,uuid)'
       ) IS NULL
    THEN
        RAISE EXCEPTION
            'Fail RPC refactor preflight failed: Phase 1/3A foundation is missing.';
    END IF;

    IF to_regprocedure('private.fail_chat_request(uuid,uuid,uuid,text)')
       IS NULL
    THEN
        RAISE EXCEPTION
            'Fail RPC refactor preflight failed: existing fail RPC is missing.';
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
           FROM pg_catalog.pg_attribute AS attribute
           WHERE attribute.attrelid =
                   'public.conversations'::pg_catalog.regclass
             AND attribute.attname = 'archived_at'
             AND NOT attribute.attisdropped
       )
    THEN
        RAISE EXCEPTION
            'Fail RPC refactor preflight failed: archive state is incomplete.';
    END IF;
END
$fail_refactor_preflight$;

CREATE OR REPLACE FUNCTION private.fail_chat_request(
    p_user_id uuid,
    p_request_id uuid,
    p_claim_token uuid,
    p_failure_code text
)
RETURNS TABLE (
    outcome text,
    attempt_count smallint,
    failure_code text,
    failed_at timestamptz,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
DECLARE
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_conversation public.conversations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_canonical_conversation_id uuid;
    v_now timestamptz;
    v_outcome text;
    v_stored_failure text;
    v_failed_at timestamptz;
BEGIN
    IF p_user_id IS NULL
       OR p_request_id IS NULL
    THEN
        RAISE EXCEPTION 'Invalid chat lifecycle identity.'
            USING ERRCODE = '42501';
    END IF;

    IF p_failure_code IS NULL
       OR p_failure_code NOT IN ('ai_unavailable', 'generation_failed')
    THEN
        RAISE EXCEPTION 'Invalid chat failure code.'
            USING ERRCODE = '22023';
    END IF;

    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    PERFORM private._assert_chat_lifecycle_active(p_user_id);
    PERFORM private._lifecycle_advisory_lock(
        'REQUEST',
        p_user_id,
        p_request_id
    );

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text,
            NULL::smallint,
            NULL::text,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'completed' THEN
        v_canonical_conversation_id :=
            v_reservation.completed_conversation_id;

        IF v_canonical_conversation_id IS NOT NULL THEN
            PERFORM private._lifecycle_advisory_lock(
                'CONVERSATION',
                p_user_id,
                v_canonical_conversation_id
            );
        END IF;

        SELECT reservation.*
          INTO v_reservation
        FROM private.chat_request_reservations AS reservation
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = p_request_id;

        IF NOT FOUND
           OR v_reservation.status IS DISTINCT FROM 'completed'
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text,
            v_reservation.attempt_count,
            NULL::text,
            NULL::timestamptz,
            v_reservation.completed_conversation_id,
            v_reservation.user_message_id,
            v_reservation.assistant_message_id,
            v_reservation.response_text,
            v_reservation.completed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'conversation_archived'
    THEN
        IF v_reservation.failed_at IS NULL
           OR v_reservation.requested_conversation_id IS NULL
           OR v_reservation.user_message IS NOT NULL
           OR v_reservation.claim_token IS NOT NULL
           OR v_reservation.lease_expires_at IS NOT NULL
           OR v_reservation.completed_conversation_id IS NOT NULL
           OR v_reservation.user_message_id IS NOT NULL
           OR v_reservation.assistant_message_id IS NOT NULL
           OR v_reservation.response_text IS NOT NULL
           OR v_reservation.completed_at IS NOT NULL
           OR v_reservation.attempt_count NOT BETWEEN 1 AND 5
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        RETURN QUERY SELECT
            'ALREADY_FAILED'::text,
            v_reservation.attempt_count,
            'conversation_archived'::text,
            v_reservation.failed_at,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF (v_reservation.failure_code = 'ai_unavailable'
            AND (
                v_reservation.attempt_count NOT BETWEEN 1 AND 4
                OR v_reservation.failed_at IS NOT NULL
            ))
           OR (v_reservation.failure_code = 'generation_failed'
               AND v_reservation.failed_at IS NULL)
           OR (v_reservation.failure_code = 'attempts_exhausted'
               AND (
                   v_reservation.attempt_count <> 5
                   OR v_reservation.failed_at IS NULL
               ))
           OR v_reservation.failure_code IS NULL
           OR v_reservation.failure_code NOT IN (
               'ai_unavailable',
               'generation_failed',
               'attempts_exhausted'
           )
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        RETURN QUERY SELECT
            'ALREADY_FAILED'::text,
            v_reservation.attempt_count,
            v_reservation.failure_code,
            v_reservation.failed_at,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS NULL
       OR v_reservation.lease_expires_at IS NULL
       OR p_claim_token IS NULL
       OR p_claim_token IS DISTINCT FROM v_reservation.claim_token
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::text,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    v_canonical_conversation_id :=
        v_reservation.requested_conversation_id;

    IF v_canonical_conversation_id IS NOT NULL THEN
        PERFORM private._lifecycle_advisory_lock(
            'CONVERSATION',
            p_user_id,
            v_canonical_conversation_id
        );

        SELECT conversation.*
          INTO v_conversation
        FROM public.conversations AS conversation
        WHERE conversation.id = v_canonical_conversation_id
          AND conversation.user_id = p_user_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_conversation.archived_at IS NOT NULL
        THEN
            RETURN QUERY SELECT
                'LOST_CLAIM'::text,
                NULL::smallint,
                NULL::text,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    IF NOT FOUND
       OR v_reservation.status IS DISTINCT FROM 'pending'
    THEN
        IF FOUND
           AND v_reservation.status = 'completed'
        THEN
            RETURN QUERY SELECT
                'ALREADY_COMPLETED'::text,
                v_reservation.attempt_count,
                NULL::text,
                NULL::timestamptz,
                v_reservation.completed_conversation_id,
                v_reservation.user_message_id,
                v_reservation.assistant_message_id,
                v_reservation.response_text,
                v_reservation.completed_at;
            RETURN;
        END IF;

        IF FOUND
           AND v_reservation.status = 'failed'
           AND v_reservation.failure_code = 'conversation_archived'
           AND v_reservation.failed_at IS NOT NULL
        THEN
            IF v_reservation.requested_conversation_id IS NULL
               OR v_reservation.user_message IS NOT NULL
               OR v_reservation.claim_token IS NOT NULL
               OR v_reservation.lease_expires_at IS NOT NULL
               OR v_reservation.completed_conversation_id IS NOT NULL
               OR v_reservation.user_message_id IS NOT NULL
               OR v_reservation.assistant_message_id IS NOT NULL
               OR v_reservation.response_text IS NOT NULL
               OR v_reservation.completed_at IS NOT NULL
               OR v_reservation.attempt_count NOT BETWEEN 1 AND 5
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;

            RETURN QUERY SELECT
                'ALREADY_FAILED'::text,
                v_reservation.attempt_count,
                'conversation_archived'::text,
                v_reservation.failed_at,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;

        IF FOUND
           AND v_reservation.status = 'failed'
        THEN
            IF (v_reservation.failure_code = 'ai_unavailable'
                AND (
                    v_reservation.attempt_count NOT BETWEEN 1 AND 4
                    OR v_reservation.failed_at IS NOT NULL
                ))
               OR (v_reservation.failure_code = 'generation_failed'
                   AND v_reservation.failed_at IS NULL)
               OR (v_reservation.failure_code = 'attempts_exhausted'
                   AND (
                       v_reservation.attempt_count <> 5
                       OR v_reservation.failed_at IS NULL
                   ))
               OR v_reservation.failure_code IS NULL
               OR v_reservation.failure_code NOT IN (
                   'ai_unavailable',
                   'generation_failed',
                   'attempts_exhausted'
               )
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;

            RETURN QUERY SELECT
                'ALREADY_FAILED'::text,
                v_reservation.attempt_count,
                v_reservation.failure_code,
                v_reservation.failed_at,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;

        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND
       OR v_reservation.status IS DISTINCT FROM 'pending'
       OR v_reservation.claim_token IS DISTINCT FROM p_claim_token
       OR v_reservation.requested_conversation_id
          IS DISTINCT FROM v_canonical_conversation_id
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::text,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_canonical_conversation_id IS NOT NULL THEN
        SELECT lease.*
          INTO v_lease
        FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_canonical_conversation_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_lease.user_id IS DISTINCT FROM p_user_id
           OR v_lease.request_id IS DISTINCT FROM p_request_id
           OR v_lease.claim_token IS DISTINCT FROM p_claim_token
           OR v_lease.lease_expires_at
              IS DISTINCT FROM v_reservation.lease_expires_at
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    ELSE
        IF EXISTS (
            SELECT 1
            FROM private.conversation_generation_leases AS lease
            WHERE lease.user_id = p_user_id
              AND lease.request_id = p_request_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant invariant violation.';
        END IF;
    END IF;

    v_now := pg_catalog.clock_timestamp();
    IF v_reservation.lease_expires_at <= v_now THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::text,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF p_failure_code = 'generation_failed' THEN
        v_outcome := 'FAILED_TERMINAL';
        v_stored_failure := 'generation_failed';
        v_failed_at := v_now;
    ELSIF v_reservation.attempt_count = 5 THEN
        v_outcome := 'ATTEMPTS_EXHAUSTED';
        v_stored_failure := 'attempts_exhausted';
        v_failed_at := v_now;
    ELSE
        v_outcome := 'FAILED_RETRYABLE';
        v_stored_failure := 'ai_unavailable';
        v_failed_at := NULL;
    END IF;

    UPDATE private.chat_request_reservations AS reservation
    SET status = 'failed',
        user_message = NULL,
        claim_token = NULL,
        lease_expires_at = NULL,
        failure_code = v_stored_failure,
        failed_at = v_failed_at,
        updated_at = v_now
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
      AND reservation.status = 'pending';

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF v_canonical_conversation_id IS NOT NULL THEN
        DELETE FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_canonical_conversation_id
          AND lease.user_id = p_user_id
          AND lease.request_id = p_request_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    RETURN QUERY SELECT
        v_outcome,
        v_reservation.attempt_count,
        v_stored_failure,
        v_failed_at,
        NULL::uuid,
        NULL::uuid,
        NULL::uuid,
        NULL::text,
        NULL::timestamptz;
END
$function$;

DO $fail_refactor_security$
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
        'ALTER FUNCTION private.fail_chat_request(uuid,uuid,uuid,text) OWNER TO %I',
        owner_name
    );

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.fail_chat_request(uuid,uuid,uuid,text) FROM PUBLIC, anon, authenticated, service_role, %I',
        cleanup_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.fail_chat_request(uuid,uuid,uuid,text) TO %I',
        writer_name
    );

    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE private.chat_request_reservations, private.conversation_generation_leases, private.user_lifecycle_guards FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
END
$fail_refactor_security$;
