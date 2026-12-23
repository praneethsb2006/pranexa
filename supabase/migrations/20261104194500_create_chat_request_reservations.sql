-- C1: private, per-user idempotency reservation storage.
--
-- This migration assumes the standard Supabase roles anon, authenticated, and
-- service_role exist, and that the migration executor can create a private
-- schema and reference auth.users. It intentionally grants no access to the
-- reservation table or schema. C2 must add only the verified backend writer's
-- narrowly scoped access after hosted role and PostgREST capability review.
--
-- Auth-user deletion cascades to that user's reservation metadata as a privacy
-- cleanup; conversation/message deletion is restricted while a reservation
-- refers to those records so replay metadata is not silently discarded.
-- Foreign keys establish existence only. C2 must validate conversation
-- ownership by user_id, message-to-conversation ownership, and message roles.
--
-- The original user_message is retained only while needed to resume a pending
-- generation. The future writer must clear it on completion/failure and
-- define retention cleanup. Provider exceptions and raw error details are
-- never stored. Completed response_text is retained for replay.

BEGIN;

DO $preflight$
DECLARE
    api_role text;
BEGIN
    FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
    LOOP
        IF to_regrole(api_role) IS NULL THEN
            RAISE EXCEPTION
                'Required Supabase role % does not exist; refusing to create private reservations.',
                api_role;
        END IF;

        IF current_user = api_role THEN
            RAISE EXCEPTION
                'Migration executor must not be API role %.',
                api_role;
        END IF;
    END LOOP;
END
$preflight$;

CREATE SCHEMA IF NOT EXISTS private AUTHORIZATION CURRENT_USER;

DO $schema_owner_check$
DECLARE
    private_owner oid;
BEGIN
    SELECT nspowner
    INTO private_owner
    FROM pg_namespace
    WHERE nspname = 'private';

    IF private_owner IS NULL THEN
        RAISE EXCEPTION
            'Schema private has no verifiable owner; refusing to create chat reservations.';
    END IF;

    IF NOT pg_has_role(current_user, private_owner, 'USAGE')
       OR NOT has_schema_privilege(current_user, 'private', 'USAGE')
       OR NOT has_schema_privilege(current_user, 'private', 'CREATE')
    THEN
        RAISE EXCEPTION
            'Migration executor % does not have verified effective ownership and schema privileges for private.',
            current_user;
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_roles AS api_role_record
        WHERE api_role_record.rolname IN ('anon', 'authenticated', 'service_role')
          AND (
              api_role_record.oid = private_owner
              OR pg_has_role(api_role_record.oid, private_owner, 'MEMBER')
          )
    ) THEN
        RAISE EXCEPTION
            'An API role owns private or is a member of the private schema owner role; refusing to create private reservations.';
    END IF;
END
$schema_owner_check$;

REVOKE ALL PRIVILEGES ON SCHEMA private
    FROM PUBLIC, anon, authenticated, service_role;

DO $schema_acl_check$
DECLARE
    api_role text;
BEGIN
    FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
    LOOP
        IF has_schema_privilege(api_role, 'private', 'USAGE')
           OR has_schema_privilege(api_role, 'private', 'CREATE')
        THEN
            RAISE EXCEPTION
                'API role % retains effective access to schema private; refusing to create chat reservations.',
                api_role;
        END IF;
    END LOOP;
END
$schema_acl_check$;

CREATE TABLE private.chat_request_reservations (
    user_id uuid NOT NULL
        REFERENCES auth.users (id) ON DELETE CASCADE,
    request_id uuid NOT NULL,
    payload_hash bytea NOT NULL,
    requested_conversation_id uuid,
    user_message text,
    mode text NOT NULL,
    status text NOT NULL,
    claim_token uuid,
    lease_expires_at timestamptz,
    attempt_count smallint NOT NULL DEFAULT 1,
    completed_conversation_id uuid,
    user_message_id uuid,
    assistant_message_id uuid,
    response_text text,
    completed_at timestamptz,
    failure_code text,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT chat_request_reservations_requested_conversation_fkey
        FOREIGN KEY (requested_conversation_id)
        REFERENCES public.conversations (id) ON DELETE RESTRICT,
    CONSTRAINT chat_request_reservations_completed_conversation_fkey
        FOREIGN KEY (completed_conversation_id)
        REFERENCES public.conversations (id) ON DELETE RESTRICT,
    CONSTRAINT chat_request_reservations_user_message_fkey
        FOREIGN KEY (user_message_id)
        REFERENCES public.messages (id) ON DELETE RESTRICT,
    CONSTRAINT chat_request_reservations_assistant_message_fkey
        FOREIGN KEY (assistant_message_id)
        REFERENCES public.messages (id) ON DELETE RESTRICT,
    CONSTRAINT chat_request_reservations_pkey
        PRIMARY KEY (user_id, request_id),
    CONSTRAINT chat_request_reservations_payload_hash_length
        CHECK (octet_length(payload_hash) = 32),
    CONSTRAINT chat_request_reservations_user_message_length
        CHECK (char_length(user_message) BETWEEN 1 AND 10000),
    CONSTRAINT chat_request_reservations_mode
        CHECK (mode IN ('explain', 'learn', 'solve')),
    CONSTRAINT chat_request_reservations_status
        CHECK (status IN ('pending', 'completed', 'failed')),
    CONSTRAINT chat_request_reservations_attempt_count
        CHECK (attempt_count BETWEEN 1 AND 5),
    CONSTRAINT chat_request_reservations_response_length
        CHECK (
            response_text IS NULL
            OR char_length(response_text) BETWEEN 1 AND 100000
        ),
    CONSTRAINT chat_request_reservations_failure_code
        CHECK (
            failure_code IS NULL
            OR failure_code IN (
                'ai_unavailable',
                'generation_failed',
                'attempts_exhausted'
            )
        ),
    CONSTRAINT chat_request_reservations_state_shape
        CHECK (
            (
                status = 'pending'
                AND user_message IS NOT NULL
                AND claim_token IS NOT NULL
                AND lease_expires_at IS NOT NULL
                AND completed_conversation_id IS NULL
                AND user_message_id IS NULL
                AND assistant_message_id IS NULL
                AND response_text IS NULL
                AND completed_at IS NULL
                AND failure_code IS NULL
            )
            OR
            (
                status = 'completed'
                AND user_message IS NULL
                AND claim_token IS NULL
                AND lease_expires_at IS NULL
                AND completed_conversation_id IS NOT NULL
                AND user_message_id IS NOT NULL
                AND assistant_message_id IS NOT NULL
                AND response_text IS NOT NULL
                AND completed_at IS NOT NULL
                AND failure_code IS NULL
            )
            OR
            (
                status = 'failed'
                AND user_message IS NULL
                AND claim_token IS NULL
                AND lease_expires_at IS NULL
                AND completed_conversation_id IS NULL
                AND user_message_id IS NULL
                AND assistant_message_id IS NULL
                AND response_text IS NULL
                AND completed_at IS NULL
                AND failure_code IS NOT NULL
            )
        ),
    CONSTRAINT chat_request_reservations_timestamp_consistency
        CHECK (
            updated_at >= created_at
            AND (completed_at IS NULL OR completed_at >= created_at)
        )
);

CREATE INDEX chat_request_reservations_pending_lease_idx
    ON private.chat_request_reservations (lease_expires_at)
    WHERE status = 'pending';

CREATE INDEX chat_request_reservations_retention_idx
    ON private.chat_request_reservations (created_at)
    WHERE status IN ('completed', 'failed');

ALTER TABLE private.chat_request_reservations
    ENABLE ROW LEVEL SECURITY;

ALTER TABLE private.chat_request_reservations
    FORCE ROW LEVEL SECURITY;

-- No policies are created in C1. RLS therefore denies row access even if a
-- later migration accidentally adds a table grant without also reviewing
-- the policy design. A future writer must add a narrowly scoped policy for
-- its verified execution role; table ownership alone cannot bypass FORCE RLS.
REVOKE ALL PRIVILEGES ON TABLE private.chat_request_reservations
    FROM PUBLIC, anon, authenticated, service_role;

DO $table_acl_check$
DECLARE
    api_role text;
    table_privilege text;
BEGIN
    FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
    LOOP
        FOREACH table_privilege IN ARRAY ARRAY[
            'SELECT',
            'INSERT',
            'UPDATE',
            'DELETE',
            'TRUNCATE',
            'REFERENCES',
            'TRIGGER'
        ]
        LOOP
            IF has_table_privilege(
                api_role,
                'private.chat_request_reservations',
                table_privilege
            ) THEN
                RAISE EXCEPTION
                    'API role % retains effective % access to chat reservations; refusing to commit.',
                    api_role, table_privilege;
            END IF;
        END LOOP;
    END LOOP;
END
$table_acl_check$;

COMMIT;
