-- C2.5C forward migration: canonical lifecycle RPC lock and revalidation protocol.
--
-- This migration replaces reserve, claim, renew, complete, and status.
-- It does not add backend integration or archive API mapping.

DO $lifecycle_refactor_preflight$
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
BEGIN
    IF to_regclass('private.user_lifecycle_guards') IS NULL
       OR to_regprocedure('private._assert_chat_lifecycle_active(uuid)')
          IS NULL
    THEN
        RAISE EXCEPTION
            'Lifecycle refactor preflight failed: Phase 1 guard foundation is missing.';
    END IF;

    IF to_regclass('private.chat_request_reservations') IS NULL
       OR to_regclass('private.conversation_generation_leases') IS NULL
       OR to_regclass('public.conversations') IS NULL
    THEN
        RAISE EXCEPTION
            'Lifecycle refactor preflight failed: lifecycle relations are missing.';
    END IF;

    IF owner_name IS NULL
       OR owner_name = ''
       OR writer_name IS NULL
       OR writer_name = ''
       OR cleanup_name IS NULL
       OR cleanup_name = ''
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles
           WHERE rolname = owner_name
       )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles
           WHERE rolname = writer_name
       )
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_roles
           WHERE rolname = cleanup_name
       )
    THEN
        RAISE EXCEPTION
            'Lifecycle refactor requires validated owner, writer, and cleanup role settings.';
    END IF;
END
$lifecycle_refactor_preflight$;

DO $lifecycle_advisory_helper$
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
        RAISE EXCEPTION
            'Lifecycle refactor requires pgcrypto.';
    END IF;

    EXECUTE format($ddl$
        CREATE OR REPLACE FUNCTION private._lifecycle_advisory_lock_pair(
            p_domain text,
            p_user_id uuid,
            p_identity_id uuid
        )
        RETURNS TABLE (
            first_signed integer,
            second_signed integer
        )
        LANGUAGE plpgsql
        SECURITY DEFINER
        SET search_path = pg_catalog, private, public, pg_temp
        AS $body$
        DECLARE
            v_prefix text;
            v_digest bytea;
            v_first_unsigned bigint;
            v_second_unsigned bigint;
            v_first_signed integer;
            v_second_signed integer;
        BEGIN
            IF p_user_id IS NULL OR p_identity_id IS NULL THEN
                RAISE EXCEPTION 'Invalid lifecycle advisory identity.';
            END IF;

            IF p_domain = 'REQUEST' THEN
                v_prefix := 'PRANEXA:C2.5C:LOCK:V1:REQUEST';
            ELSIF p_domain = 'CONVERSATION' THEN
                v_prefix := 'PRANEXA:C2.5C:LOCK:V1:CONVERSATION';
            ELSE
                RAISE EXCEPTION 'Invalid lifecycle advisory domain.';
            END IF;

            v_digest := %I.digest(
                pg_catalog.convert_to(v_prefix, 'UTF8')
                || pg_catalog.uuid_send(p_user_id)
                || pg_catalog.uuid_send(p_identity_id),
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

            RETURN QUERY SELECT v_first_signed, v_second_signed;
        END
        $body$
    $ddl$, crypto_schema);

    EXECUTE format($ddl$
        CREATE OR REPLACE FUNCTION private._lifecycle_advisory_lock(
            p_domain text,
            p_user_id uuid,
            p_identity_id uuid
        )
        RETURNS void
        LANGUAGE plpgsql
        SECURITY DEFINER
        SET search_path = pg_catalog, private, public, pg_temp
        AS $body$
        DECLARE
            v_first_signed integer;
            v_second_signed integer;
        BEGIN
            SELECT pair.first_signed, pair.second_signed
              INTO v_first_signed, v_second_signed
            FROM private._lifecycle_advisory_lock_pair(
                p_domain,
                p_user_id,
                p_identity_id
            ) AS pair;

            PERFORM pg_catalog.pg_advisory_xact_lock(
                v_first_signed,
                v_second_signed
            );
        END
        $body$
    $ddl$);
END
$lifecycle_advisory_helper$;

CREATE OR REPLACE FUNCTION private.reserve_chat_request(
    p_user_id uuid,
    p_request_id uuid,
    p_message text,
    p_mode text,
    p_conversation_id uuid
)
RETURNS TABLE (
    outcome text,
    attempt_count smallint,
    claim_token uuid,
    lease_expires_at timestamptz,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz,
    failure_code text,
    failed_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
DECLARE
    v_hash bytea;
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_conversation public.conversations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_canonical_conversation_id uuid;
    v_reservation_exists boolean := false;
    v_inserted boolean;
    v_rows integer;
    v_now timestamptz;
    v_token uuid;
    v_expiry timestamptz;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    PERFORM private._assert_chat_lifecycle_active(p_user_id);
    v_hash := private._chat_request_payload_hash(
        p_message,
        p_mode,
        p_conversation_id
    );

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
    v_reservation_exists := FOUND;

    IF v_reservation_exists THEN
        IF v_reservation.payload_hash IS DISTINCT FROM v_hash THEN
            RETURN QUERY SELECT
                'PAYLOAD_MISMATCH'::text,
                NULL::smallint,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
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

            RETURN QUERY SELECT
                'ALREADY_COMPLETED'::text,
                v_reservation.attempt_count,
                NULL::uuid,
                NULL::timestamptz,
                v_reservation.completed_conversation_id,
                v_reservation.user_message_id,
                v_reservation.assistant_message_id,
                v_reservation.response_text,
                v_reservation.completed_at,
                NULL::text,
                NULL::timestamptz;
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
                'CONVERSATION_ARCHIVED'::text,
                v_reservation.attempt_count,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                'conversation_archived'::text,
                v_reservation.failed_at;
            RETURN;
        END IF;

        IF v_reservation.status = 'failed'
           AND v_reservation.failure_code = 'generation_failed'
        THEN
            IF v_reservation.failed_at IS NULL THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            RETURN QUERY SELECT
                'FAILED_TERMINAL'::text,
                v_reservation.attempt_count,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                'generation_failed'::text,
                v_reservation.failed_at;
            RETURN;
        END IF;

        IF v_reservation.status = 'failed'
           AND v_reservation.failure_code = 'attempts_exhausted'
        THEN
            IF v_reservation.attempt_count <> 5
               OR v_reservation.failed_at IS NULL
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            RETURN QUERY SELECT
                'ATTEMPTS_EXHAUSTED'::text,
                5::smallint,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                'attempts_exhausted'::text,
                v_reservation.failed_at;
            RETURN;
        END IF;

        IF v_reservation.status = 'failed'
           AND v_reservation.failure_code = 'ai_unavailable'
        THEN
            IF v_reservation.attempt_count NOT BETWEEN 1 AND 4
               OR v_reservation.failed_at IS NOT NULL
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;

            RETURN QUERY SELECT
                'RETRY_REQUIRED'::text,
                v_reservation.attempt_count,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                'ai_unavailable'::text,
                NULL::timestamptz;
            RETURN;
        END IF;

        v_canonical_conversation_id :=
            v_reservation.requested_conversation_id;
    ELSE
        v_canonical_conversation_id := p_conversation_id;
    END IF;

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

        IF NOT FOUND THEN
            RETURN QUERY SELECT
                'NOT_FOUND'::text,
                NULL::smallint,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;

        IF v_conversation.archived_at IS NOT NULL THEN
            RETURN QUERY SELECT
                'ARCHIVED_TARGET'::text,
                NULL::smallint,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    IF v_reservation_exists THEN
        SELECT reservation.*
          INTO v_reservation
        FROM private.chat_request_reservations AS reservation
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = p_request_id;

        IF NOT FOUND
           OR v_reservation.payload_hash IS DISTINCT FROM v_hash
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    IF NOT v_reservation_exists THEN
        v_now := pg_catalog.clock_timestamp();
        v_token := pg_catalog.gen_random_uuid();
        v_expiry := v_now + interval '60 seconds';

        INSERT INTO private.chat_request_reservations (
            user_id,
            request_id,
            payload_hash,
            requested_conversation_id,
            user_message,
            mode,
            status,
            claim_token,
            lease_expires_at,
            attempt_count
        )
        VALUES (
            p_user_id,
            p_request_id,
            v_hash,
            p_conversation_id,
            p_message,
            p_mode,
            'pending',
            v_token,
            v_expiry,
            1
        )
        ON CONFLICT (user_id, request_id) DO NOTHING;

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_inserted := v_rows = 1;

        IF NOT v_inserted THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        IF p_conversation_id IS NOT NULL THEN
            INSERT INTO private.conversation_generation_leases (
                conversation_id,
                user_id,
                request_id,
                claim_token,
                lease_expires_at
            )
            VALUES (
                p_conversation_id,
                p_user_id,
                p_request_id,
                v_token,
                v_expiry
            )
            ON CONFLICT (conversation_id) DO NOTHING;

            IF NOT FOUND THEN
                DELETE FROM private.chat_request_reservations
                WHERE user_id = p_user_id
                  AND request_id = p_request_id;
                RETURN QUERY SELECT
                    'CONVERSATION_BUSY'::text,
                    NULL::smallint,
                    NULL::uuid,
                    NULL::timestamptz,
                    NULL::uuid,
                    NULL::uuid,
                    NULL::uuid,
                    NULL::text,
                    NULL::timestamptz,
                    NULL::text,
                    NULL::timestamptz;
                RETURN;
            END IF;
        END IF;

        RETURN QUERY SELECT
            'CLAIMED'::text,
            1::smallint,
            v_token,
            v_expiry,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF v_reservation.status <> 'pending' THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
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
           OR v_lease.claim_token IS DISTINCT FROM v_reservation.claim_token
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
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    v_now := pg_catalog.clock_timestamp();
    IF v_reservation.lease_expires_at > v_now THEN
        RETURN QUERY SELECT
            'IN_PROGRESS'::text,
            v_reservation.attempt_count,
            NULL::uuid,
            v_reservation.lease_expires_at,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.attempt_count = 5 THEN
        UPDATE private.chat_request_reservations AS reservation
        SET status = 'failed',
            user_message = NULL,
            claim_token = NULL,
            lease_expires_at = NULL,
            failure_code = 'attempts_exhausted',
            failed_at = v_now,
            updated_at = v_now
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = p_request_id;

        IF v_canonical_conversation_id IS NOT NULL THEN
            DELETE FROM private.conversation_generation_leases AS lease
            WHERE lease.conversation_id = v_canonical_conversation_id
              AND lease.user_id = p_user_id
              AND lease.request_id = p_request_id;
        END IF;

        RETURN QUERY SELECT
            'ATTEMPTS_EXHAUSTED'::text,
            5::smallint,
            NULL::uuid,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            'attempts_exhausted'::text,
            v_now;
        RETURN;
    END IF;

    RETURN QUERY SELECT
        'RETRY_REQUIRED'::text,
        v_reservation.attempt_count,
        NULL::uuid,
        NULL::timestamptz,
        NULL::uuid,
        NULL::uuid,
        NULL::uuid,
        NULL::text,
        NULL::timestamptz,
        NULL::text,
        NULL::timestamptz;
END
$function$;

CREATE OR REPLACE FUNCTION private.complete_chat_request(
    p_user_id uuid,
    p_request_id uuid,
    p_claim_token uuid,
    p_response_text text
)
RETURNS TABLE (
    outcome text,
    attempt_count smallint,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz,
    failure_code text,
    failed_at timestamptz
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
    v_candidate_id uuid;
    v_candidate_ids uuid[] := ARRAY[]::uuid[];
    v_selected_candidate_id uuid;
    v_requested_was_null boolean := false;
    v_pair_first integer[] := ARRAY[]::integer[];
    v_pair_second integer[] := ARRAY[]::integer[];
    v_pair_first_signed integer;
    v_pair_second_signed integer;
    v_pair_seen boolean;
    v_pair_index integer;
    v_swap_first integer;
    v_swap_second integer;
    v_i integer;
    v_j integer;
    v_attempt integer;
    v_user_message_id uuid;
    v_assistant_message_id uuid;
    v_now timestamptz;
    v_rows integer;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    PERFORM private._assert_chat_lifecycle_active(p_user_id);

    IF p_response_text IS NULL
       OR char_length(p_response_text) NOT BETWEEN 1 AND 100000
       OR pg_catalog.octet_length(
           pg_catalog.convert_to(p_response_text, 'UTF8')
       ) > 400000
    THEN
        RAISE EXCEPTION 'Invalid assistant response size.'
            USING ERRCODE = '22023';
    END IF;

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
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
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

        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text,
            v_reservation.attempt_count,
            v_reservation.completed_conversation_id,
            v_reservation.user_message_id,
            v_reservation.assistant_message_id,
            v_reservation.response_text,
            v_reservation.completed_at,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'conversation_archived'
    THEN
        IF v_reservation.failed_at IS NULL
           OR v_reservation.requested_conversation_id IS NULL
           OR v_reservation.claim_token IS NOT NULL
           OR v_reservation.lease_expires_at IS NOT NULL
           OR v_reservation.completed_conversation_id IS NOT NULL
           OR v_reservation.user_message_id IS NOT NULL
           OR v_reservation.assistant_message_id IS NOT NULL
           OR v_reservation.response_text IS NOT NULL
           OR v_reservation.completed_at IS NOT NULL
           OR v_reservation.user_message IS NOT NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        RETURN QUERY SELECT
            'ALREADY_FAILED'::text,
            v_reservation.attempt_count,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            'conversation_archived'::text,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF v_reservation.failure_code IS NULL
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
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            v_reservation.failure_code,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS NULL
       OR p_claim_token IS NULL
       OR p_claim_token IS DISTINCT FROM v_reservation.claim_token
       OR v_reservation.lease_expires_at IS NULL
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    v_canonical_conversation_id :=
        v_reservation.requested_conversation_id;
    v_requested_was_null :=
        v_reservation.requested_conversation_id IS NULL;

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
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;
    ELSE
        FOR v_attempt IN 1..3
        LOOP
            LOOP
                v_candidate_id := pg_catalog.gen_random_uuid();
                EXIT WHEN v_candidate_id <> ALL(v_candidate_ids);
            END LOOP;

            v_candidate_ids := array_append(
                v_candidate_ids,
                v_candidate_id
            );

            SELECT pair.first_signed, pair.second_signed
              INTO v_pair_first_signed, v_pair_second_signed
            FROM private._lifecycle_advisory_lock_pair(
                'CONVERSATION',
                p_user_id,
                v_candidate_id
            ) AS pair;

            v_pair_seen := false;
            FOR v_pair_index IN 1..cardinality(v_pair_first)
            LOOP
                IF v_pair_first[v_pair_index] = v_pair_first_signed
                   AND v_pair_second[v_pair_index] = v_pair_second_signed
                THEN
                    v_pair_seen := true;
                    EXIT;
                END IF;
            END LOOP;

            IF NOT v_pair_seen THEN
                v_pair_first := array_append(
                    v_pair_first,
                    v_pair_first_signed
                );
                v_pair_second := array_append(
                    v_pair_second,
                    v_pair_second_signed
                );
            END IF;
        END LOOP;

        FOR v_i IN 1..cardinality(v_pair_first)
        LOOP
            FOR v_j IN (v_i + 1)..cardinality(v_pair_first)
            LOOP
                IF v_pair_first[v_i] > v_pair_first[v_j]
                   OR (
                       v_pair_first[v_i] = v_pair_first[v_j]
                       AND v_pair_second[v_i] > v_pair_second[v_j]
                   )
                THEN
                    v_swap_first := v_pair_first[v_i];
                    v_swap_second := v_pair_second[v_i];
                    v_pair_first[v_i] := v_pair_first[v_j];
                    v_pair_second[v_i] := v_pair_second[v_j];
                    v_pair_first[v_j] := v_swap_first;
                    v_pair_second[v_j] := v_swap_second;
                END IF;
            END LOOP;
        END LOOP;

        FOR v_pair_index IN 1..cardinality(v_pair_first)
        LOOP
            PERFORM pg_catalog.pg_advisory_xact_lock(
                v_pair_first[v_pair_index],
                v_pair_second[v_pair_index]
            );
        END LOOP;

        FOREACH v_candidate_id IN ARRAY v_candidate_ids
        LOOP
            IF NOT EXISTS (
                SELECT 1
                FROM public.conversations AS conversation
                WHERE conversation.id = v_candidate_id
            ) THEN
                v_selected_candidate_id := v_candidate_id;
                EXIT;
            END IF;
        END LOOP;

        IF v_selected_candidate_id IS NULL THEN
            RAISE EXCEPTION 'Chat conversation candidate invariant violation.'
                USING ERRCODE = '55000';
        END IF;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND
       OR v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS DISTINCT FROM p_claim_token
       OR (
           NOT v_requested_was_null
           AND v_reservation.requested_conversation_id
               IS DISTINCT FROM v_canonical_conversation_id
       )
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    v_now := pg_catalog.clock_timestamp();
    IF v_reservation.lease_expires_at <= v_now THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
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

        IF EXISTS (
            SELECT 1
            FROM public.conversations AS conversation
            WHERE conversation.id = v_selected_candidate_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        FOREACH v_candidate_id IN ARRAY v_candidate_ids
        LOOP
            IF EXISTS (
                SELECT 1
                FROM public.conversations AS conversation
                WHERE conversation.id = v_candidate_id
            ) THEN
                CONTINUE;
            END IF;

            INSERT INTO public.conversations (
                id,
                title,
                user_id
            )
            VALUES (
                v_candidate_id,
                pg_catalog.left(v_reservation.user_message, 120),
                p_user_id
            )
            ON CONFLICT (id) DO NOTHING;

            GET DIAGNOSTICS v_rows = ROW_COUNT;
            IF v_rows = 1 THEN
                v_canonical_conversation_id := v_candidate_id;
                EXIT;
            END IF;
        END LOOP;

        IF v_canonical_conversation_id IS NULL THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    INSERT INTO public.messages (
        conversation_id,
        role,
        content
    )
    VALUES (
        v_canonical_conversation_id,
        'user',
        v_reservation.user_message
    )
    RETURNING id INTO v_user_message_id;

    INSERT INTO public.messages (
        conversation_id,
        role,
        content
    )
    VALUES (
        v_canonical_conversation_id,
        'assistant',
        p_response_text
    )
    RETURNING id INTO v_assistant_message_id;

    UPDATE private.chat_request_reservations AS reservation
    SET status = 'completed',
        requested_conversation_id =
            CASE
                WHEN reservation.requested_conversation_id IS NULL
                THEN v_canonical_conversation_id
                ELSE reservation.requested_conversation_id
            END,
        user_message = NULL,
        claim_token = NULL,
        lease_expires_at = NULL,
        completed_conversation_id = v_canonical_conversation_id,
        user_message_id = v_user_message_id,
        assistant_message_id = v_assistant_message_id,
        response_text = p_response_text,
        completed_at = v_now,
        failure_code = NULL,
        failed_at = NULL,
        updated_at = v_now
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    IF v_reservation.requested_conversation_id IS NOT NULL THEN
        DELETE FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_canonical_conversation_id
          AND lease.user_id = p_user_id
          AND lease.request_id = p_request_id;
    END IF;

    RETURN QUERY SELECT
        'COMPLETED'::text,
        v_reservation.attempt_count,
        v_canonical_conversation_id,
        v_user_message_id,
        v_assistant_message_id,
        p_response_text,
        v_now,
        NULL::text,
        NULL::timestamptz;
END
$function$;

CREATE OR REPLACE FUNCTION private.get_chat_request_status(
    p_user_id uuid,
    p_request_id uuid
)
RETURNS TABLE (
    outcome text,
    attempt_count smallint,
    lease_expires_at timestamptz,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz,
    failure_code text,
    failed_at timestamptz
)
LANGUAGE sql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
    WITH authz AS MATERIALIZED (
        SELECT private._assert_chat_writer(p_user_id, p_request_id) AS valid
    ),
    reservation_state AS MATERIALIZED (
        SELECT
            reservation.*,
            lease.conversation_id AS lease_conversation_id,
            lease.user_id AS lease_user_id,
            lease.request_id AS lease_request_id,
            lease.claim_token AS lease_claim_token,
            lease.lease_expires_at AS lease_expiry
        FROM private.chat_request_reservations AS reservation
        LEFT JOIN private.conversation_generation_leases AS lease
          ON lease.user_id = reservation.user_id
         AND lease.request_id = reservation.request_id
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = p_request_id
    ),
    one_state AS MATERIALIZED (
        SELECT
            authz.valid AS authorized,
            state.request_id IS NOT NULL AS present,
            state.*
        FROM authz
        CROSS JOIN (VALUES (1)) AS seed(dummy)
        LEFT JOIN reservation_state AS state ON true
    ),
    checked AS MATERIALIZED (
        SELECT
            state.*,
            CASE
                WHEN NOT state.present THEN true
                WHEN state.status = 'failed'
                     AND state.failure_code = 'conversation_archived'
                     AND (
                         state.failed_at IS NULL
                         OR state.requested_conversation_id IS NULL
                         OR state.user_message IS NOT NULL
                         OR state.claim_token IS NOT NULL
                         OR state.lease_expires_at IS NOT NULL
                         OR state.completed_conversation_id IS NOT NULL
                         OR state.user_message_id IS NOT NULL
                         OR state.assistant_message_id IS NOT NULL
                         OR state.response_text IS NOT NULL
                         OR state.completed_at IS NOT NULL
                         OR state.lease_conversation_id IS NOT NULL
                     )
                    THEN private._raise_chat_invariant()
                WHEN state.status = 'failed'
                     AND (
                         state.failure_code IS NULL
                         OR state.failure_code NOT IN (
                             'ai_unavailable',
                             'generation_failed',
                             'attempts_exhausted',
                             'conversation_archived'
                         )
                     )
                    THEN private._raise_chat_invariant()
                WHEN state.status = 'failed'
                     AND state.failure_code = 'ai_unavailable'
                     AND (
                         state.attempt_count NOT BETWEEN 1 AND 4
                         OR state.failed_at IS NOT NULL
                     )
                    THEN private._raise_chat_invariant()
                WHEN state.status = 'failed'
                     AND state.failure_code = 'generation_failed'
                     AND state.failed_at IS NULL
                    THEN private._raise_chat_invariant()
                WHEN state.status = 'failed'
                     AND state.failure_code = 'attempts_exhausted'
                     AND (
                         state.attempt_count <> 5
                         OR state.failed_at IS NULL
                     )
                    THEN private._raise_chat_invariant()
                WHEN state.status = 'pending'
                     AND (
                         (
                             state.requested_conversation_id IS NULL
                             AND state.lease_conversation_id IS NOT NULL
                         )
                         OR
                         (
                             state.requested_conversation_id IS NOT NULL
                             AND (
                                 state.lease_conversation_id
                                     IS DISTINCT FROM state.requested_conversation_id
                                 OR state.lease_user_id IS DISTINCT FROM state.user_id
                                 OR state.lease_request_id IS DISTINCT FROM state.request_id
                                 OR state.lease_claim_token
                                     IS DISTINCT FROM state.claim_token
                                 OR state.lease_expiry
                                     IS DISTINCT FROM state.lease_expires_at
                             )
                         )
                     )
                    THEN private._raise_chat_invariant()
                WHEN state.status <> 'pending'
                     AND state.lease_conversation_id IS NOT NULL
                    THEN private._raise_chat_invariant()
                ELSE true
            END AS valid
        FROM one_state AS state
    )
    SELECT
        CASE
            WHEN NOT state.present THEN 'NOT_FOUND'
            WHEN state.status = 'completed' THEN 'COMPLETED'
            WHEN state.status = 'failed'
                 AND state.failure_code = 'conversation_archived'
                THEN 'CONVERSATION_ARCHIVED'
            WHEN state.status = 'failed'
                 AND state.failure_code = 'ai_unavailable' THEN 'FAILED_RETRYABLE'
            WHEN state.status = 'failed'
                 AND state.failure_code = 'generation_failed' THEN 'FAILED_TERMINAL'
            WHEN state.status = 'failed'
                 AND state.failure_code = 'attempts_exhausted' THEN 'ATTEMPTS_EXHAUSTED'
            WHEN state.status = 'pending'
                 AND state.attempt_count = 5
                 AND state.lease_expires_at <= statement_timestamp()
                THEN 'ATTEMPTS_EXHAUSTED'
            WHEN state.status = 'pending'
                 AND state.lease_expires_at <= statement_timestamp()
                THEN 'RECOVERY_AVAILABLE'
            ELSE 'IN_PROGRESS'
        END::text AS outcome,
        CASE
            WHEN state.present THEN state.attempt_count
            ELSE NULL::smallint
        END AS attempt_count,
        CASE
            WHEN state.status = 'pending'
                 AND state.lease_expires_at > statement_timestamp()
                THEN state.lease_expires_at
            WHEN state.status = 'pending'
                 AND state.attempt_count < 5
                 AND state.lease_expires_at <= statement_timestamp()
                THEN state.lease_expires_at
            ELSE NULL::timestamptz
        END AS lease_expires_at,
        CASE WHEN state.status = 'completed'
            THEN state.completed_conversation_id ELSE NULL::uuid END
            AS completed_conversation_id,
        CASE WHEN state.status = 'completed'
            THEN state.user_message_id ELSE NULL::uuid END AS user_message_id,
        CASE WHEN state.status = 'completed'
            THEN state.assistant_message_id ELSE NULL::uuid END
            AS assistant_message_id,
        CASE WHEN state.status = 'completed'
            THEN state.response_text ELSE NULL::text END AS response_text,
        CASE WHEN state.status = 'completed'
            THEN state.completed_at ELSE NULL::timestamptz END AS completed_at,
        CASE
            WHEN state.status = 'failed' THEN state.failure_code
            WHEN state.status = 'pending'
                 AND state.attempt_count = 5
                 AND state.lease_expires_at <= statement_timestamp()
                THEN 'attempts_exhausted'
            ELSE NULL::text
        END AS failure_code,
        CASE WHEN state.status = 'failed'
            THEN state.failed_at ELSE NULL::timestamptz END AS failed_at
    FROM checked AS state
    WHERE state.authorized AND state.valid
$function$;

DO $lifecycle_refactor_security$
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
    function_signature text;
BEGIN
    FOR function_signature IN
        SELECT unnest(ARRAY[
            'private._lifecycle_advisory_lock_pair(text,uuid,uuid)',
            'private._lifecycle_advisory_lock(text,uuid,uuid)',
            'private.reserve_chat_request(uuid,uuid,text,text,uuid)',
            'private.claim_chat_request(uuid,uuid,text,text,uuid)',
            'private.renew_chat_request_lease(uuid,uuid,uuid)',
            'private.complete_chat_request(uuid,uuid,uuid,text)',
            'private.get_chat_request_status(uuid,uuid)'
        ])
    LOOP
        EXECUTE format(
            'ALTER FUNCTION %s OWNER TO %I',
            function_signature,
            owner_name
        );
    END LOOP;

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._lifecycle_advisory_lock_pair(text,uuid,uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private._lifecycle_advisory_lock(text,uuid,uuid) FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.reserve_chat_request(uuid,uuid,text,text,uuid), private.claim_chat_request(uuid,uuid,text,text,uuid), private.renew_chat_request_lease(uuid,uuid,uuid), private.complete_chat_request(uuid,uuid,uuid,text), private.get_chat_request_status(uuid,uuid) FROM PUBLIC, anon, authenticated, service_role, %I',
        cleanup_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.reserve_chat_request(uuid,uuid,text,text,uuid), private.claim_chat_request(uuid,uuid,text,text,uuid), private.renew_chat_request_lease(uuid,uuid,uuid), private.complete_chat_request(uuid,uuid,uuid,text), private.get_chat_request_status(uuid,uuid) TO %I',
        writer_name
    );

    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE private.chat_request_reservations, private.conversation_generation_leases, private.user_lifecycle_guards FROM PUBLIC, anon, authenticated, service_role, %I, %I',
        writer_name,
        cleanup_name
    );
END
$lifecycle_refactor_security$;

CREATE OR REPLACE FUNCTION private.renew_chat_request_lease(
    p_user_id uuid,
    p_request_id uuid,
    p_claim_token uuid
)
RETURNS TABLE (
    outcome text,
    attempt_count smallint,
    lease_expires_at timestamptz,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz,
    failure_code text,
    failed_at timestamptz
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
    v_expiry timestamptz;
BEGIN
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
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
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
            NULL::timestamptz,
            v_reservation.completed_conversation_id,
            v_reservation.user_message_id,
            v_reservation.assistant_message_id,
            v_reservation.response_text,
            v_reservation.completed_at,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'conversation_archived'
    THEN
        IF v_reservation.failed_at IS NULL
           OR v_reservation.requested_conversation_id IS NULL
           OR v_reservation.claim_token IS NOT NULL
           OR v_reservation.lease_expires_at IS NOT NULL
           OR v_reservation.completed_conversation_id IS NOT NULL
           OR v_reservation.user_message_id IS NOT NULL
           OR v_reservation.assistant_message_id IS NOT NULL
           OR v_reservation.response_text IS NOT NULL
           OR v_reservation.completed_at IS NOT NULL
           OR v_reservation.user_message IS NOT NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        RETURN QUERY SELECT
            'ALREADY_FAILED'::text,
            v_reservation.attempt_count,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            'conversation_archived'::text,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF v_reservation.failure_code IS NULL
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
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            v_reservation.failure_code,
            v_reservation.failed_at;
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
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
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
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    IF v_reservation.status IS NOT NULL THEN
        SELECT reservation.*
          INTO v_reservation
        FROM private.chat_request_reservations AS reservation
        WHERE reservation.user_id = p_user_id
          AND reservation.request_id = p_request_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND
       OR v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS DISTINCT FROM p_claim_token
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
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
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    v_now := pg_catalog.clock_timestamp();
    IF v_reservation.lease_expires_at <= v_now THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text,
            NULL::smallint,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    v_expiry := v_now + interval '60 seconds';

    IF v_canonical_conversation_id IS NOT NULL THEN
        UPDATE private.conversation_generation_leases AS lease
        SET lease_expires_at = v_expiry,
            updated_at = v_now
        WHERE lease.conversation_id = v_canonical_conversation_id
          AND lease.user_id = p_user_id
          AND lease.request_id = p_request_id
          AND lease.claim_token = p_claim_token;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    UPDATE private.chat_request_reservations AS reservation
    SET lease_expires_at = v_expiry,
        updated_at = v_now
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    RETURN QUERY SELECT
        'RENEWED'::text,
        v_reservation.attempt_count,
        v_expiry,
        NULL::uuid,
        NULL::uuid,
        NULL::uuid,
        NULL::text,
        NULL::timestamptz,
        NULL::text,
        NULL::timestamptz;
END
$function$;


CREATE OR REPLACE FUNCTION private.claim_chat_request(
    p_user_id uuid,
    p_request_id uuid,
    p_message text,
    p_mode text,
    p_conversation_id uuid
)
RETURNS TABLE (
    outcome text,
    attempt_count smallint,
    claim_token uuid,
    lease_expires_at timestamptz,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz,
    failure_code text,
    failed_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public, pg_temp
AS $function$
DECLARE
    v_hash bytea;
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_conversation public.conversations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_canonical_conversation_id uuid;
    v_now timestamptz;
    v_token uuid;
    v_expiry timestamptz;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    PERFORM private._assert_chat_lifecycle_active(p_user_id);
    v_hash := private._chat_request_payload_hash(
        p_message,
        p_mode,
        p_conversation_id
    );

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
            NULL::uuid,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.payload_hash IS DISTINCT FROM v_hash THEN
        RETURN QUERY SELECT
            'PAYLOAD_MISMATCH'::text,
            NULL::smallint,
            NULL::uuid,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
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

        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text,
            v_reservation.attempt_count,
            NULL::uuid,
            NULL::timestamptz,
            v_reservation.completed_conversation_id,
            v_reservation.user_message_id,
            v_reservation.assistant_message_id,
            v_reservation.response_text,
            v_reservation.completed_at,
            NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'conversation_archived'
    THEN
        IF v_reservation.failed_at IS NULL
           OR v_reservation.requested_conversation_id IS NULL
           OR v_reservation.claim_token IS NOT NULL
           OR v_reservation.lease_expires_at IS NOT NULL
           OR v_reservation.user_message IS NOT NULL
           OR v_reservation.completed_conversation_id IS NOT NULL
           OR v_reservation.user_message_id IS NOT NULL
           OR v_reservation.assistant_message_id IS NOT NULL
           OR v_reservation.response_text IS NOT NULL
           OR v_reservation.completed_at IS NOT NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        RETURN QUERY SELECT
            'CONVERSATION_ARCHIVED'::text,
            v_reservation.attempt_count,
            NULL::uuid,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            'conversation_archived'::text,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'generation_failed'
    THEN
        IF v_reservation.failed_at IS NULL THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
        RETURN QUERY SELECT
            'FAILED_TERMINAL'::text,
            v_reservation.attempt_count,
            NULL::uuid,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            'generation_failed'::text,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'attempts_exhausted'
    THEN
        IF v_reservation.attempt_count <> 5
           OR v_reservation.failed_at IS NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
        RETURN QUERY SELECT
            'ATTEMPTS_EXHAUSTED'::text,
            5::smallint,
            NULL::uuid,
            NULL::timestamptz,
            NULL::uuid,
            NULL::uuid,
            NULL::uuid,
            NULL::text,
            NULL::timestamptz,
            'attempts_exhausted'::text,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'ai_unavailable'
    THEN
        IF v_reservation.attempt_count NOT BETWEEN 1 AND 4
           OR v_reservation.failed_at IS NOT NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    ELSE
        IF v_reservation.status <> 'pending'
           OR v_reservation.claim_token IS NULL
           OR v_reservation.lease_expires_at IS NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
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
            IF NOT FOUND THEN
                RETURN QUERY SELECT
                    'NOT_FOUND'::text,
                    NULL::smallint,
                    NULL::uuid,
                    NULL::timestamptz,
                    NULL::uuid,
                    NULL::uuid,
                    NULL::uuid,
                    NULL::text,
                    NULL::timestamptz,
                    NULL::text,
                    NULL::timestamptz;
            ELSE
                RETURN QUERY SELECT
                    'CONVERSATION_ARCHIVED'::text,
                    v_reservation.attempt_count,
                    NULL::uuid,
                    NULL::timestamptz,
                    NULL::uuid,
                    NULL::uuid,
                    NULL::uuid,
                    NULL::text,
                    NULL::timestamptz,
                    NULL::text,
                    NULL::timestamptz;
            END IF;
            RETURN;
        END IF;
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    SELECT reservation.*
      INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF v_reservation.status = 'pending' THEN
        IF v_canonical_conversation_id IS NOT NULL THEN
            SELECT lease.*
              INTO v_lease
            FROM private.conversation_generation_leases AS lease
            WHERE lease.conversation_id = v_canonical_conversation_id
            FOR UPDATE;

            IF NOT FOUND
               OR v_lease.user_id IS DISTINCT FROM p_user_id
               OR v_lease.request_id IS DISTINCT FROM p_request_id
               OR v_lease.claim_token IS DISTINCT FROM v_reservation.claim_token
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
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
        END IF;

        v_now := pg_catalog.clock_timestamp();
        IF v_reservation.lease_expires_at > v_now THEN
            RETURN QUERY SELECT
                'IN_PROGRESS'::text,
                v_reservation.attempt_count,
                NULL::uuid,
                v_reservation.lease_expires_at,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;

        IF v_reservation.attempt_count = 5 THEN
            UPDATE private.chat_request_reservations AS reservation
            SET status = 'failed',
                user_message = NULL,
                claim_token = NULL,
                lease_expires_at = NULL,
                failure_code = 'attempts_exhausted',
                failed_at = v_now,
                updated_at = v_now
            WHERE reservation.user_id = p_user_id
              AND reservation.request_id = p_request_id;

            IF v_canonical_conversation_id IS NOT NULL THEN
                DELETE FROM private.conversation_generation_leases AS lease
                WHERE lease.conversation_id =
                      v_canonical_conversation_id
                  AND lease.user_id = p_user_id
                  AND lease.request_id = p_request_id;
            END IF;

            RETURN QUERY SELECT
                'ATTEMPTS_EXHAUSTED'::text,
                5::smallint,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                'attempts_exhausted'::text,
                v_now;
            RETURN;
        END IF;
    ELSIF v_reservation.status = 'failed'
       AND v_reservation.failure_code = 'ai_unavailable'
    THEN
        IF EXISTS (
            SELECT 1
            FROM private.conversation_generation_leases AS lease
            WHERE lease.user_id = p_user_id
              AND lease.request_id = p_request_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    ELSE
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    v_now := pg_catalog.clock_timestamp();
    v_token := pg_catalog.gen_random_uuid();
    v_expiry := v_now + interval '60 seconds';

    IF v_canonical_conversation_id IS NOT NULL
       AND v_reservation.status = 'failed'
    THEN
        INSERT INTO private.conversation_generation_leases (
            conversation_id,
            user_id,
            request_id,
            claim_token,
            lease_expires_at
        )
        VALUES (
            v_canonical_conversation_id,
            p_user_id,
            p_request_id,
            v_token,
            v_expiry
        )
        ON CONFLICT (conversation_id) DO NOTHING;

        IF NOT FOUND THEN
            RETURN QUERY SELECT
                'CONVERSATION_BUSY'::text,
                NULL::smallint,
                NULL::uuid,
                NULL::timestamptz,
                NULL::uuid,
                NULL::uuid,
                NULL::uuid,
                NULL::text,
                NULL::timestamptz,
                NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    IF v_canonical_conversation_id IS NOT NULL THEN
        UPDATE private.conversation_generation_leases AS lease
        SET claim_token = v_token,
            lease_expires_at = v_expiry,
            updated_at = v_now
        WHERE lease.conversation_id = v_canonical_conversation_id
          AND lease.user_id = p_user_id
          AND lease.request_id = p_request_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    UPDATE private.chat_request_reservations AS reservation
    SET status = 'pending',
        user_message = p_message,
        mode = p_mode,
        claim_token = v_token,
        lease_expires_at = v_expiry,
        attempt_count = reservation.attempt_count + 1,
        failure_code = NULL,
        failed_at = NULL,
        updated_at = v_now
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id;

    RETURN QUERY SELECT
        'CLAIMED'::text,
        (v_reservation.attempt_count + 1)::smallint,
        v_token,
        v_expiry,
        NULL::uuid,
        NULL::uuid,
        NULL::uuid,
        NULL::text,
        NULL::timestamptz,
        NULL::text,
        NULL::timestamptz;
END
$function$;

