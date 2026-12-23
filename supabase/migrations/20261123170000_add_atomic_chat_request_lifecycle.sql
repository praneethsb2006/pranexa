-- C2.5: trusted, atomic chat-request lifecycle.
--
-- This migration must be applied only after the backend cutover is deployed.
-- It revokes authenticated direct INSERT on public.messages, which the legacy
-- chat service still uses. The session-local acknowledgement below is a
-- deployment ordering guard, not proof that the application cutover occurred.
--
-- Account deletion ordering and in-flight Gemini cancellation remain explicit
-- deployment blockers. This migration does not install an auth.users trigger
-- or claim that an expired lease can stop an already-running provider call.
--
-- Role identifiers are supplied at apply time through the three app.* role
-- settings below. This migration neither invents nor provisions login roles.
-- Hosted role mapping and pooler behavior require separate verification.

BEGIN;
SET LOCAL search_path = pg_catalog, public;

DO $preflight$
DECLARE
    object_name text;
    object_oid oid;
    column_spec record;
    expected_constraint text;
    constraint_spec record;
    actual_definition text;
    expected_index text;
    policy_spec record;
    api_role text;
    role_record record;
BEGIN
    IF current_setting('app.pranexa_chat_cutover_confirmed', true)
       IS DISTINCT FROM 'on'
    THEN
        RAISE EXCEPTION
            'Chat lifecycle migration requires an explicit backend-cutover acknowledgement.';
    END IF;

    IF current_setting('server_encoding') <> 'UTF8' THEN
        RAISE EXCEPTION
            'Chat lifecycle requires PostgreSQL server_encoding=UTF8.';
    END IF;

    FOREACH object_name IN ARRAY ARRAY[
        'auth.users',
        'public.conversations',
        'public.messages',
        'private.chat_request_reservations'
    ]
    LOOP
        object_oid := to_regclass(object_name);
        IF object_oid IS NULL THEN
            RAISE EXCEPTION
                'Required relation % is missing; refusing lifecycle migration.',
                object_name;
        END IF;
    END LOOP;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'public.conversations'::regclass
          AND attname = 'user_id'
          AND attnotnull
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'public.conversations.user_id is missing or nullable.';
    END IF;

    FOR column_spec IN
        SELECT * FROM (VALUES
            ('private.chat_request_reservations'::regclass, 'user_id', 'uuid', true),
            ('private.chat_request_reservations'::regclass, 'request_id', 'uuid', true),
            ('private.chat_request_reservations'::regclass, 'payload_hash', 'bytea', true),
            ('private.chat_request_reservations'::regclass, 'requested_conversation_id', 'uuid', false),
            ('private.chat_request_reservations'::regclass, 'user_message', 'text', false),
            ('private.chat_request_reservations'::regclass, 'mode', 'text', true),
            ('private.chat_request_reservations'::regclass, 'status', 'text', true),
            ('private.chat_request_reservations'::regclass, 'claim_token', 'uuid', false),
            ('private.chat_request_reservations'::regclass, 'lease_expires_at', 'timestamptz', false),
            ('private.chat_request_reservations'::regclass, 'attempt_count', 'smallint', true),
            ('private.chat_request_reservations'::regclass, 'completed_conversation_id', 'uuid', false),
            ('private.chat_request_reservations'::regclass, 'user_message_id', 'uuid', false),
            ('private.chat_request_reservations'::regclass, 'assistant_message_id', 'uuid', false),
            ('private.chat_request_reservations'::regclass, 'response_text', 'text', false),
            ('private.chat_request_reservations'::regclass, 'completed_at', 'timestamptz', false),
            ('private.chat_request_reservations'::regclass, 'failure_code', 'text', false),
            ('private.chat_request_reservations'::regclass, 'created_at', 'timestamptz', true),
            ('private.chat_request_reservations'::regclass, 'updated_at', 'timestamptz', true),
            ('public.conversations'::regclass, 'id', 'uuid', true),
            ('public.conversations'::regclass, 'title', 'text', true),
            ('public.conversations'::regclass, 'created_at', 'timestamptz', true),
            ('public.conversations'::regclass, 'user_id', 'uuid', true),
            ('public.messages'::regclass, 'id', 'uuid', true),
            ('public.messages'::regclass, 'conversation_id', 'uuid', true),
            ('public.messages'::regclass, 'role', 'text', true),
            ('public.messages'::regclass, 'content', 'text', true),
            ('public.messages'::regclass, 'created_at', 'timestamptz', true)
        ) AS expected(relation_oid, column_name, type_name, must_be_not_null)
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_attribute AS attribute
            WHERE attribute.attrelid = column_spec.relation_oid
              AND attribute.attname = column_spec.column_name
              AND NOT attribute.attisdropped
              AND attribute.atttypid = to_regtype(column_spec.type_name)
              AND attribute.attnotnull = column_spec.must_be_not_null
        ) THEN
            RAISE EXCEPTION
                'Unexpected or missing column %.%; refusing lifecycle migration.',
                column_spec.relation_oid::regclass,
                column_spec.column_name;
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM pg_attribute
        WHERE attrelid = 'private.chat_request_reservations'::regclass
          AND attname = 'failed_at'
          AND NOT attisdropped
    ) THEN
        RAISE EXCEPTION
            'C2 failed_at already exists; refusing a duplicate forward migration.';
    END IF;

    FOREACH expected_constraint IN ARRAY ARRAY[
        'chat_request_reservations_pkey',
        'chat_request_reservations_user_id_fkey',
        'chat_request_reservations_payload_hash_length',
        'chat_request_reservations_user_message_length',
        'chat_request_reservations_mode',
        'chat_request_reservations_status',
        'chat_request_reservations_attempt_count',
        'chat_request_reservations_response_length',
        'chat_request_reservations_failure_code',
        'chat_request_reservations_state_shape',
        'chat_request_reservations_timestamp_consistency',
        'chat_request_reservations_requested_conversation_fkey',
        'chat_request_reservations_completed_conversation_fkey',
        'chat_request_reservations_user_message_fkey',
        'chat_request_reservations_assistant_message_fkey'
    ]
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_constraint AS constraint_row
            WHERE constraint_row.conrelid =
                    'private.chat_request_reservations'::regclass
              AND constraint_row.conname = expected_constraint
              AND constraint_row.convalidated
        ) THEN
            RAISE EXCEPTION
                'Expected validated C1 constraint % is missing.',
                expected_constraint;
        END IF;
    END LOOP;

    FOR constraint_spec IN
        SELECT * FROM (VALUES
            (
                'chat_request_reservations_pkey',
                '%primary key (user_id, request_id)%'
            ),
            (
                'chat_request_reservations_user_id_fkey',
                '%foreign key (user_id)%references auth.users(id)%on delete cascade%'
            ),
            (
                'chat_request_reservations_requested_conversation_fkey',
                '%foreign key (requested_conversation_id)%references public.conversations(id)%on delete restrict%'
            ),
            (
                'chat_request_reservations_completed_conversation_fkey',
                '%foreign key (completed_conversation_id)%references public.conversations(id)%on delete restrict%'
            ),
            (
                'chat_request_reservations_user_message_fkey',
                '%foreign key (user_message_id)%references public.messages(id)%on delete restrict%'
            ),
            (
                'chat_request_reservations_assistant_message_fkey',
                '%foreign key (assistant_message_id)%references public.messages(id)%on delete restrict%'
            )
        ) AS expected(constraint_name, definition_pattern)
    LOOP
        SELECT lower(pg_get_constraintdef(constraint_row.oid))
        INTO actual_definition
        FROM pg_constraint AS constraint_row
        WHERE constraint_row.conrelid =
                'private.chat_request_reservations'::regclass
          AND constraint_row.conname = constraint_spec.constraint_name;

        IF actual_definition IS NULL
           OR actual_definition NOT LIKE constraint_spec.definition_pattern
        THEN
            RAISE EXCEPTION
                'C1 key/foreign key definition % is incompatible.',
                constraint_spec.constraint_name;
        END IF;
    END LOOP;

    FOREACH expected_index IN ARRAY ARRAY[
        'chat_request_reservations_pending_lease_idx',
        'chat_request_reservations_retention_idx'
    ]
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_class AS index_relation
            JOIN pg_index AS index_state
              ON index_state.indexrelid = index_relation.oid
            WHERE index_relation.relname = expected_index
              AND index_state.indrelid =
                    'private.chat_request_reservations'::regclass
              AND index_state.indisvalid
        ) THEN
            RAISE EXCEPTION
                'Expected valid C1 index % is missing.',
                expected_index;
        END IF;
    END LOOP;

    FOR policy_spec IN
        SELECT * FROM (VALUES
            ('conversations_select_own', 'conversations', 'SELECT', false),
            ('conversations_insert_own', 'conversations', 'INSERT', false),
            ('messages_select_own_conversations', 'messages', 'SELECT', true),
            ('messages_insert_own_conversations', 'messages', 'INSERT', true)
        ) AS expected(policy_name, table_name, command, checks_conversation)
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_policies
            WHERE schemaname = 'public'
              AND tablename = policy_spec.table_name
              AND policyname = policy_spec.policy_name
              AND cmd = policy_spec.command
              AND 'authenticated' = ANY (roles)
              AND lower(coalesce(qual, '') || coalesce(with_check, ''))
                    LIKE '%auth.uid()%'
              AND (
                  NOT policy_spec.checks_conversation
                  OR (
                      lower(coalesce(qual, '') || coalesce(with_check, ''))
                          LIKE '%conversations%'
                      AND lower(coalesce(qual, '') || coalesce(with_check, ''))
                          LIKE '%user_id%'
                  )
              )
        ) THEN
            RAISE EXCEPTION
                'Expected existing ownership policy % is missing.',
                policy_spec.policy_name;
        END IF;
    END LOOP;

    FOREACH api_role IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
    LOOP
        IF has_schema_privilege(api_role, 'private', 'USAGE')
           OR has_schema_privilege(api_role, 'private', 'CREATE')
           OR has_table_privilege(
               api_role,
               'private.chat_request_reservations',
               'SELECT'
           )
           OR has_table_privilege(
               api_role,
               'private.chat_request_reservations',
               'INSERT'
           )
           OR has_table_privilege(
               api_role,
               'private.chat_request_reservations',
               'UPDATE'
           )
           OR has_table_privilege(
               api_role,
               'private.chat_request_reservations',
               'DELETE'
           )
        THEN
            RAISE EXCEPTION
                'C1 private reservation grants are broader than expected for role %.',
                api_role;
        END IF;
    END LOOP;

    IF NOT has_table_privilege(
           'authenticated', 'public.conversations', 'SELECT'
       )
       OR NOT has_table_privilege('authenticated', 'public.messages', 'SELECT')
    THEN
        RAISE EXCEPTION
            'Existing authenticated chat read permissions are missing.';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_class
        WHERE oid = 'public.conversations'::regclass
          AND relrowsecurity
    ) OR NOT EXISTS (
        SELECT 1 FROM pg_class
        WHERE oid = 'public.messages'::regclass
          AND relrowsecurity
    ) OR NOT EXISTS (
        SELECT 1 FROM pg_class
        WHERE oid = 'private.chat_request_reservations'::regclass
          AND relrowsecurity
          AND relforcerowsecurity
    ) THEN
        RAISE EXCEPTION
            'Expected RLS posture is not present on conversations, messages, or C1 reservations.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_extension
        WHERE extname = 'pgcrypto'
    ) THEN
        RAISE EXCEPTION
            'pgcrypto must already be installed in a reviewed schema.';
    END IF;

    IF current_user IN ('anon', 'authenticated', 'service_role') THEN
        RAISE EXCEPTION
            'Migration executor must not be a browser/API role.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM private.chat_request_reservations
        WHERE status = 'failed'
          AND (
              (failure_code = 'ai_unavailable' AND attempt_count = 5)
              OR failure_code IN ('generation_failed', 'attempts_exhausted')
          )
    ) THEN
        RAISE EXCEPTION
            'Existing C1 terminal/attempt-five failure rows require reviewed reconciliation before C2.';
    END IF;
END
$preflight$;

DO $roles$
DECLARE
    writer_oid oid;
    owner_oid oid;
    cleanup_oid oid;
    writer_name text := current_setting('app.pranexa_chat_writer_role', true);
    owner_name text := current_setting('app.pranexa_chat_function_owner_role', true);
    cleanup_name text := current_setting('app.pranexa_chat_cleanup_role', true);
    writer_record record;
    owner_record record;
    cleanup_record record;
BEGIN
    IF writer_name IS NULL OR owner_name IS NULL OR cleanup_name IS NULL THEN
        RAISE EXCEPTION
            'Writer, function-owner, and cleanup role names must be supplied at migration apply time.';
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_roles
        WHERE rolname = current_user
          AND rolsuper
    ) THEN
        RAISE EXCEPTION
            'Migration executor must be a superuser to validate and transfer lifecycle ownership.';
    END IF;

    SELECT oid INTO writer_oid FROM pg_authid WHERE rolname = writer_name;
    SELECT oid INTO owner_oid FROM pg_authid WHERE rolname = owner_name;
    SELECT oid INTO cleanup_oid FROM pg_authid WHERE rolname = cleanup_name;
    IF writer_oid IS NULL OR owner_oid IS NULL OR cleanup_oid IS NULL THEN
        RAISE EXCEPTION
            'A configured lifecycle role does not exist.';
    END IF;
    IF writer_oid = owner_oid
       OR writer_oid = cleanup_oid
       OR owner_oid = cleanup_oid
    THEN
        RAISE EXCEPTION
            'Writer, owner, and cleanup role names must identify three distinct roles.';
    END IF;

    SELECT
        rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
        rolbypassrls, rolinherit
    INTO writer_record
    FROM pg_roles
    WHERE rolname = writer_name;
    SELECT
        rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
        rolbypassrls, rolinherit
    INTO owner_record
    FROM pg_roles
    WHERE rolname = owner_name;
    SELECT
        rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication,
        rolbypassrls, rolinherit
    INTO cleanup_record
    FROM pg_roles
    WHERE rolname = cleanup_name;

    IF NOT writer_record.rolcanlogin
       OR NOT cleanup_record.rolcanlogin
       OR owner_record.rolcanlogin
       OR writer_record.rolsuper OR owner_record.rolsuper OR cleanup_record.rolsuper
       OR writer_record.rolcreatedb OR owner_record.rolcreatedb OR cleanup_record.rolcreatedb
       OR writer_record.rolcreaterole OR owner_record.rolcreaterole OR cleanup_record.rolcreaterole
       OR writer_record.rolreplication OR owner_record.rolreplication OR cleanup_record.rolreplication
       OR writer_record.rolbypassrls OR owner_record.rolbypassrls OR cleanup_record.rolbypassrls
       OR writer_record.rolinherit OR owner_record.rolinherit OR cleanup_record.rolinherit
    THEN
        RAISE EXCEPTION
            'Lifecycle role attributes do not match LOGIN writer/cleanup and restricted NOLOGIN owner.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_auth_members membership
        WHERE membership.member IN (writer_oid, owner_oid, cleanup_oid)
           OR membership.roleid IN (writer_oid, owner_oid, cleanup_oid)
    ) OR EXISTS (
        SELECT 1
        FROM pg_authid api_role
        WHERE api_role.rolname IN ('anon', 'authenticated', 'service_role')
          AND (
              pg_has_role(api_role.oid, writer_oid, 'MEMBER')
              OR pg_has_role(api_role.oid, owner_oid, 'MEMBER')
              OR pg_has_role(api_role.oid, cleanup_oid, 'MEMBER')
              OR pg_has_role(writer_oid, api_role.oid, 'MEMBER')
              OR pg_has_role(owner_oid, api_role.oid, 'MEMBER')
              OR pg_has_role(cleanup_oid, api_role.oid, 'MEMBER')
          )
    ) THEN
        RAISE EXCEPTION
            'Lifecycle roles must have no memberships and no membership relation to API roles.';
    END IF;
END
$roles$;

DO $owner_transition_preflight$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = current_user AND rolsuper) THEN
        RAISE EXCEPTION
            'Migration executor must be able to transfer functions to the restricted NOLOGIN owner.';
    END IF;
END
$owner_transition_preflight$;

ALTER TABLE private.chat_request_reservations
    ADD COLUMN failed_at timestamptz;

ALTER TABLE private.chat_request_reservations
    DROP CONSTRAINT chat_request_reservations_state_shape;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_request_reservations_state_shape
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
            AND failed_at IS NULL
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
            AND failed_at IS NULL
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
            AND (
                (
                    failure_code = 'ai_unavailable'
                    AND attempt_count BETWEEN 1 AND 4
                    AND failed_at IS NULL
                )
                OR
                (
                    failure_code = 'generation_failed'
                    AND failed_at IS NOT NULL
                )
                OR
                (
                    failure_code = 'attempts_exhausted'
                    AND attempt_count = 5
                    AND failed_at IS NOT NULL
                )
            )
        )
    );

ALTER TABLE private.chat_request_reservations
    DROP CONSTRAINT chat_request_reservations_timestamp_consistency;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_request_reservations_timestamp_consistency
    CHECK (
        updated_at >= created_at
        AND (completed_at IS NULL OR completed_at >= created_at)
        AND (failed_at IS NULL OR failed_at >= created_at)
    );

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_request_reservations_response_bytes
    CHECK (
        response_text IS NULL
        OR octet_length(convert_to(response_text, 'UTF8')) <= 400000
    );

CREATE UNIQUE INDEX chat_conversations_id_user_id_uq
    ON public.conversations (id, user_id);

CREATE UNIQUE INDEX chat_reservations_user_request_conversation_uq
    ON private.chat_request_reservations (
        user_id,
        request_id,
        requested_conversation_id
    );

CREATE UNIQUE INDEX chat_messages_id_conversation_id_uq
    ON public.messages (id, conversation_id);

CREATE INDEX chat_reservations_completed_retention_idx
    ON private.chat_request_reservations (completed_at)
    WHERE status = 'completed';

CREATE INDEX chat_reservations_failed_retention_idx
    ON private.chat_request_reservations (failed_at)
    WHERE status = 'failed' AND failed_at IS NOT NULL;

CREATE INDEX chat_reservations_requested_conversation_owner_idx
    ON private.chat_request_reservations
       (requested_conversation_id, user_id)
    WHERE requested_conversation_id IS NOT NULL;

CREATE INDEX chat_reservations_completed_conversation_owner_idx
    ON private.chat_request_reservations
       (completed_conversation_id, user_id)
    WHERE completed_conversation_id IS NOT NULL;

CREATE INDEX chat_reservations_user_message_conversation_idx
    ON private.chat_request_reservations
       (user_message_id, completed_conversation_id)
    WHERE user_message_id IS NOT NULL;

CREATE INDEX chat_reservations_assistant_message_conversation_idx
    ON private.chat_request_reservations
       (assistant_message_id, completed_conversation_id)
    WHERE assistant_message_id IS NOT NULL;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_reservations_requested_conversation_owner_fkey
    FOREIGN KEY (requested_conversation_id, user_id)
    REFERENCES public.conversations (id, user_id)
    ON DELETE RESTRICT;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_reservations_completed_conversation_owner_fkey
    FOREIGN KEY (completed_conversation_id, user_id)
    REFERENCES public.conversations (id, user_id)
    ON DELETE RESTRICT;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_reservations_user_message_conversation_fkey
    FOREIGN KEY (user_message_id, completed_conversation_id)
    REFERENCES public.messages (id, conversation_id)
    ON DELETE RESTRICT;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_reservations_assistant_message_conversation_fkey
    FOREIGN KEY (assistant_message_id, completed_conversation_id)
    REFERENCES public.messages (id, conversation_id)
    ON DELETE RESTRICT;

CREATE TABLE private.conversation_generation_leases (
    conversation_id uuid PRIMARY KEY,
    user_id uuid NOT NULL,
    request_id uuid NOT NULL,
    claim_token uuid NOT NULL,
    lease_expires_at timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CONSTRAINT conversation_generation_leases_reservation_fkey
        FOREIGN KEY (user_id, request_id, conversation_id)
        REFERENCES private.chat_request_reservations (
            user_id,
            request_id,
            requested_conversation_id
        )
        ON DELETE CASCADE,
    CONSTRAINT conversation_generation_leases_conversation_owner_fkey
        FOREIGN KEY (conversation_id, user_id)
        REFERENCES public.conversations (id, user_id)
        ON DELETE RESTRICT,
    CONSTRAINT conversation_generation_leases_user_request_uq
        UNIQUE (user_id, request_id),
    CONSTRAINT conversation_generation_leases_timestamp_consistency
        CHECK (updated_at >= created_at)
);

CREATE INDEX conversation_generation_leases_expiry_idx
    ON private.conversation_generation_leases (lease_expires_at);

CREATE TABLE private.chat_lifecycle_execution_config (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    writer_role name NOT NULL,
    cleanup_role name NOT NULL
);

INSERT INTO private.chat_lifecycle_execution_config (
    singleton,
    writer_role,
    cleanup_role
)
SELECT
    true,
    writer_role.rolname,
    cleanup_role.rolname
FROM pg_roles AS writer_role
CROSS JOIN pg_roles AS cleanup_role
WHERE writer_role.rolname =
          current_setting('app.pranexa_chat_writer_role')
  AND cleanup_role.rolname =
          current_setting('app.pranexa_chat_cleanup_role');

DO $execution_config_check$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM private.chat_lifecycle_execution_config
        WHERE singleton
    ) THEN
        RAISE EXCEPTION
            'Lifecycle role configuration could not be established.';
    END IF;
END
$execution_config_check$;

ALTER TABLE private.conversation_generation_leases
    ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.conversation_generation_leases
    FORCE ROW LEVEL SECURITY;
ALTER TABLE private.chat_lifecycle_execution_config
    ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.chat_lifecycle_execution_config
    FORCE ROW LEVEL SECURITY;

REVOKE ALL PRIVILEGES ON SCHEMA private
    FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL PRIVILEGES ON TABLE
    private.chat_request_reservations,
    private.conversation_generation_leases,
    private.chat_lifecycle_execution_config
    FROM PUBLIC, anon, authenticated, service_role;

DO $lifecycle_role_grants$
DECLARE
    writer_name text := current_setting('app.pranexa_chat_writer_role');
    owner_name text := current_setting('app.pranexa_chat_function_owner_role');
    cleanup_name text := current_setting('app.pranexa_chat_cleanup_role');
BEGIN
    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON SCHEMA private FROM %I, %I',
        writer_name, cleanup_name
    );
    EXECUTE format(
        'GRANT USAGE ON SCHEMA private TO %I, %I, %I',
        owner_name, writer_name, cleanup_name
    );
    EXECUTE format(
        'GRANT USAGE ON SCHEMA public, auth TO %I',
        owner_name
    );
    EXECUTE format(
        'REVOKE ALL PRIVILEGES ON TABLE private.chat_request_reservations, private.conversation_generation_leases, private.chat_lifecycle_execution_config FROM %I, %I',
        writer_name, cleanup_name
    );
    EXECUTE format(
        'GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE private.chat_request_reservations, private.conversation_generation_leases TO %I',
        owner_name
    );
    EXECUTE format(
        'GRANT SELECT ON TABLE private.chat_lifecycle_execution_config TO %I',
        owner_name
    );
    EXECUTE format(
        'GRANT SELECT (id) ON TABLE auth.users TO %I',
        owner_name
    );
    EXECUTE format(
        'GRANT SELECT, INSERT ON TABLE public.conversations, public.messages TO %I',
        owner_name
    );
    EXECUTE format(
        'CREATE POLICY chat_reservations_function_owner_access ON private.chat_request_reservations FOR ALL TO %I USING (true) WITH CHECK (true)',
        owner_name
    );
    EXECUTE format(
        'CREATE POLICY chat_leases_function_owner_access ON private.conversation_generation_leases FOR ALL TO %I USING (true) WITH CHECK (true)',
        owner_name
    );
    EXECUTE format(
        'CREATE POLICY chat_execution_config_function_owner_access ON private.chat_lifecycle_execution_config FOR SELECT TO %I USING (true)',
        owner_name
    );
    EXECUTE format(
        'CREATE POLICY chat_conversations_function_owner_access ON public.conversations FOR ALL TO %I USING (true) WITH CHECK (true)',
        owner_name
    );
    EXECUTE format(
        'CREATE POLICY chat_messages_function_owner_access ON public.messages FOR ALL TO %I USING (true) WITH CHECK (true)',
        owner_name
    );
END
$lifecycle_role_grants$;

REVOKE INSERT ON TABLE public.messages
    FROM PUBLIC, anon, authenticated, service_role;

DO $message_column_acl$
DECLARE
    column_name text;
BEGIN
    FOR column_name IN
        SELECT attribute.attname
        FROM pg_attribute AS attribute
        WHERE attribute.attrelid = 'public.messages'::regclass
          AND attribute.attnum > 0
          AND NOT attribute.attisdropped
    LOOP
        EXECUTE format(
            'REVOKE INSERT (%I) ON TABLE public.messages FROM PUBLIC, anon, authenticated, service_role',
            column_name
        );
    END LOOP;
END
$message_column_acl$;

DO $message_insert_acl_check$
DECLARE
    role_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['anon', 'authenticated', 'service_role']
    LOOP
        IF has_table_privilege(role_name, 'public.messages', 'INSERT')
           OR EXISTS (
               SELECT 1
               FROM pg_attribute AS attribute
               WHERE attribute.attrelid = 'public.messages'::regclass
                 AND attribute.attnum > 0
                 AND NOT attribute.attisdropped
                 AND has_column_privilege(
                     role_name,
                     'public.messages'::regclass,
                     attribute.attname,
                     'INSERT'
                 )
           )
        THEN
            RAISE EXCEPTION
                'A browser/API role retains effective INSERT on public.messages.';
        END IF;
    END LOOP;
END
$message_insert_acl_check$;

CREATE FUNCTION private._assert_chat_writer(p_user_id uuid, p_request_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN
    IF p_user_id IS NULL
       OR p_request_id IS NULL
       OR NOT EXISTS (
           SELECT 1
           FROM private.chat_lifecycle_execution_config AS config
           WHERE config.singleton
             AND config.writer_role = session_user::name
       )
    THEN
        RAISE EXCEPTION 'Invalid chat lifecycle identity or request.'
            USING ERRCODE = '42501';
    END IF;
    RETURN true;
END
$function$;

CREATE FUNCTION private._assert_cleanup_executor()
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM private.chat_lifecycle_execution_config AS config
        WHERE config.singleton
          AND config.cleanup_role = session_user::name
    ) THEN
        RAISE EXCEPTION 'Invalid cleanup identity.'
            USING ERRCODE = '42501';
    END IF;
    RETURN true;
END
$function$;

CREATE FUNCTION private._raise_chat_invariant()
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $function$
BEGIN
    RAISE EXCEPTION 'Chat lifecycle invariant violation.';
    RETURN false;
END
$function$;

CREATE FUNCTION private._assert_no_chat_lease(
    p_user_id uuid,
    p_request_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
SET search_path = pg_catalog, private
AS $function$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM private.conversation_generation_leases AS lease
        WHERE lease.user_id = p_user_id
          AND lease.request_id = p_request_id
    ) THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;
    RETURN true;
END
$function$;

DO $payload_hash_function$
DECLARE
    crypto_schema name;
BEGIN
    SELECT namespace.nspname
    INTO crypto_schema
    FROM pg_extension extension
    JOIN pg_namespace namespace ON namespace.oid = extension.extnamespace
    WHERE extension.extname = 'pgcrypto';

    IF crypto_schema IS NULL
       OR to_regprocedure(format('%I.digest(bytea,text)', crypto_schema)) IS NULL
    THEN
        RAISE EXCEPTION
            'pgcrypto.digest(bytea,text) is not available in the installed extension schema.';
    END IF;

    EXECUTE format($ddl$
        CREATE FUNCTION private._chat_request_payload_hash(
            p_message text,
            p_mode text,
            p_conversation_id uuid
        )
        RETURNS bytea
        LANGUAGE plpgsql
        IMMUTABLE
        SET search_path = pg_catalog
        AS $body$
        DECLARE
            message_bytes bytea;
            canonical_payload bytea;
        BEGIN
            IF p_message IS NULL
               OR p_mode IS NULL
               OR p_mode NOT IN ('explain', 'learn', 'solve')
               OR char_length(p_message) NOT BETWEEN 1 AND 10000
               OR p_message ~ U&'^[\0009-\000D\001C-\001F\0020\0085\00A0\1680\2000-\200A\2028\2029\202F\205F\3000]*$'
            THEN
                RAISE EXCEPTION 'Invalid chat payload.'
                    USING ERRCODE = '22023';
            END IF;

            message_bytes := convert_to(p_message, 'UTF8');
            canonical_payload :=
                convert_to('PRANEXA-CHAT-V1', 'UTF8')
                || int4send(octet_length(message_bytes))
                || message_bytes
                || CASE p_mode
                    WHEN 'explain' THEN decode('01', 'hex')
                    WHEN 'learn' THEN decode('02', 'hex')
                    WHEN 'solve' THEN decode('03', 'hex')
                   END
                || CASE
                    WHEN p_conversation_id IS NULL THEN decode('00', 'hex')
                    ELSE decode('01', 'hex')
                         || uuid_send(p_conversation_id)
                   END;
            RETURN %I.digest(canonical_payload, 'sha256');
        END
        $body$
    $ddl$, crypto_schema);
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION %I.digest(bytea, text) TO %I',
        crypto_schema,
        current_setting('app.pranexa_chat_function_owner_role')
    );
    EXECUTE format(
        'GRANT USAGE ON SCHEMA %I TO %I',
        crypto_schema,
        current_setting('app.pranexa_chat_function_owner_role')
    );
END
$payload_hash_function$;

REVOKE ALL ON FUNCTION private._assert_chat_writer(uuid, uuid)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private._assert_cleanup_executor()
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private._raise_chat_invariant()
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private._assert_no_chat_lease(uuid, uuid)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private._chat_request_payload_hash(text, text, uuid)
    FROM PUBLIC, anon, authenticated, service_role;

DO $helper_function_security$
DECLARE
    owner_name text := current_setting('app.pranexa_chat_function_owner_role');
    writer_name text := current_setting('app.pranexa_chat_writer_role');
    cleanup_name text := current_setting('app.pranexa_chat_cleanup_role');
    function_signature text;
BEGIN
    FOR function_signature IN
        SELECT unnest(ARRAY[
            'private._assert_chat_writer(uuid,uuid)',
            'private._assert_cleanup_executor()',
            'private._raise_chat_invariant()',
            'private._assert_no_chat_lease(uuid,uuid)',
            'private._chat_request_payload_hash(text,text,uuid)'
        ])
    LOOP
        EXECUTE format('ALTER FUNCTION %s OWNER TO %I', function_signature, owner_name);
        EXECUTE format(
            'REVOKE ALL ON FUNCTION %s FROM %I, %I',
            function_signature, writer_name, cleanup_name
        );
        EXECUTE format(
            'GRANT EXECUTE ON FUNCTION %s TO %I',
            function_signature, owner_name
        );
    END LOOP;
END
$helper_function_security$;

CREATE FUNCTION private.reserve_chat_request(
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
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_hash bytea;
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_now timestamptz := clock_timestamp();
    v_token uuid;
    v_expiry timestamptz;
    v_inserted boolean := false;
    v_lease_inserted boolean := false;
    v_rows integer;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    v_hash := private._chat_request_payload_hash(
        p_message, p_mode, p_conversation_id
    );

    IF NOT EXISTS (
        SELECT 1 FROM auth.users AS user_row WHERE user_row.id = p_user_id
    ) THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::uuid, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF p_conversation_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
        FROM public.conversations AS conversation
        WHERE conversation.id = p_conversation_id
          AND conversation.user_id = p_user_id
    ) THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::uuid, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    SELECT reservation.*
    INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        v_now := clock_timestamp();
        v_token := gen_random_uuid();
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
            NULL,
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
        IF v_inserted THEN
            IF p_conversation_id IS NOT NULL THEN
                UPDATE private.chat_request_reservations AS reservation
                SET requested_conversation_id = p_conversation_id,
                    updated_at = clock_timestamp()
                WHERE reservation.user_id = p_user_id
                  AND reservation.request_id = p_request_id;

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

                GET DIAGNOSTICS v_rows = ROW_COUNT;
                v_lease_inserted := v_rows = 1;
                IF NOT v_lease_inserted THEN
                    SELECT lease.*
                    INTO v_lease
                    FROM private.conversation_generation_leases AS lease
                    WHERE lease.conversation_id = p_conversation_id
                    FOR UPDATE;

                    DELETE FROM private.chat_request_reservations AS reservation
                    WHERE reservation.user_id = p_user_id
                      AND reservation.request_id = p_request_id;

                    RETURN QUERY SELECT
                        'CONVERSATION_BUSY'::text, NULL::smallint, NULL::uuid,
                        NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
                        NULL::text, NULL::timestamptz,                         NULL::text, NULL::timestamptz;
                    RETURN;
                END IF;
            END IF;

            RETURN QUERY SELECT
                'CLAIMED'::text, 1::smallint, v_token, v_expiry,
                NULL::uuid, NULL::uuid, NULL::uuid, NULL::text,
                NULL::timestamptz, NULL::text, NULL::timestamptz;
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
    END IF;

    IF v_reservation.payload_hash <> v_hash THEN
        RETURN QUERY SELECT
            'PAYLOAD_MISMATCH'::text, NULL::smallint, NULL::uuid,
            NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid, NULL::text,
            NULL::timestamptz, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.requested_conversation_id IS NULL
    THEN
        PERFORM private._assert_no_chat_lease(p_user_id, p_request_id);
    END IF;

    IF v_reservation.status = 'completed' THEN
        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text, v_reservation.attempt_count, NULL::uuid,
            NULL::timestamptz, v_reservation.completed_conversation_id,
            v_reservation.user_message_id, v_reservation.assistant_message_id,
            v_reservation.response_text, v_reservation.completed_at,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF v_reservation.failure_code = 'ai_unavailable' THEN
            IF v_reservation.attempt_count NOT BETWEEN 1 AND 4
               OR v_reservation.failed_at IS NOT NULL
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            IF v_reservation.requested_conversation_id IS NOT NULL THEN
                SELECT lease.*
                INTO v_lease
                FROM private.conversation_generation_leases AS lease
                WHERE lease.conversation_id =
                    v_reservation.requested_conversation_id
                FOR UPDATE;

                IF FOUND THEN
                    IF v_lease.user_id = p_user_id
                       AND v_lease.request_id = p_request_id
                    THEN
                        RAISE EXCEPTION 'Chat reservation invariant violation.';
                    END IF;
                    RETURN QUERY SELECT
                        'CONVERSATION_BUSY'::text, NULL::smallint, NULL::uuid,
                        NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
                        NULL::text, NULL::timestamptz, NULL::text,
                        NULL::timestamptz;
                    RETURN;
                END IF;
            END IF;
            RETURN QUERY SELECT
                'RETRY_REQUIRED'::text, v_reservation.attempt_count,
                NULL::uuid, NULL::timestamptz, NULL::uuid, NULL::uuid,
                NULL::uuid, NULL::text, NULL::timestamptz,
                'ai_unavailable'::text, NULL::timestamptz;
            RETURN;
        ELSIF v_reservation.failure_code = 'generation_failed' THEN
            IF v_reservation.failed_at IS NULL THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            RETURN QUERY SELECT
                'FAILED_TERMINAL'::text, v_reservation.attempt_count,
                NULL::uuid, NULL::timestamptz, NULL::uuid, NULL::uuid,
                NULL::uuid, NULL::text, NULL::timestamptz,
                'generation_failed'::text, v_reservation.failed_at;
            RETURN;
        ELSIF v_reservation.failure_code = 'attempts_exhausted' THEN
            IF v_reservation.attempt_count <> 5
               OR v_reservation.failed_at IS NULL
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            RETURN QUERY SELECT
                'ATTEMPTS_EXHAUSTED'::text, 5::smallint, NULL::uuid,
                NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
                NULL::text, NULL::timestamptz, 'attempts_exhausted'::text,
                v_reservation.failed_at;
            RETURN;
        END IF;
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS NULL
       OR v_reservation.lease_expires_at IS NULL
    THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF v_reservation.requested_conversation_id IS DISTINCT FROM p_conversation_id THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF p_conversation_id IS NOT NULL THEN
        SELECT lease.*
        INTO v_lease
        FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = p_conversation_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_lease.user_id <> p_user_id
           OR v_lease.request_id <> p_request_id
           OR v_lease.claim_token <> v_reservation.claim_token
           OR v_lease.lease_expires_at <> v_reservation.lease_expires_at
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    v_now := clock_timestamp();

    IF v_reservation.lease_expires_at > v_now THEN
        RETURN QUERY SELECT
            'IN_PROGRESS'::text, v_reservation.attempt_count, NULL::uuid,
            v_reservation.lease_expires_at, NULL::uuid, NULL::uuid, NULL::uuid,
            NULL::text, NULL::timestamptz, NULL::text, NULL::timestamptz;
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

        IF p_conversation_id IS NOT NULL THEN
            DELETE FROM private.conversation_generation_leases AS lease
            WHERE lease.conversation_id = p_conversation_id
              AND lease.user_id = p_user_id
              AND lease.request_id = p_request_id;
        END IF;

        RETURN QUERY SELECT
            'ATTEMPTS_EXHAUSTED'::text, 5::smallint, NULL::uuid,
            NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
            NULL::text, NULL::timestamptz, 'attempts_exhausted'::text, v_now;
        RETURN;
    END IF;

    RETURN QUERY SELECT
        'RETRY_REQUIRED'::text, v_reservation.attempt_count, NULL::uuid,
        NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid, NULL::text,
        NULL::timestamptz, NULL::text, NULL::timestamptz;
END
$function$;

CREATE FUNCTION private.claim_chat_request(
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
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_hash bytea;
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_now timestamptz;
    v_token uuid;
    v_expiry timestamptz;
    v_lease_inserted boolean := false;
    v_rows integer;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    v_hash := private._chat_request_payload_hash(
        p_message, p_mode, p_conversation_id
    );

    SELECT reservation.*
    INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::uuid, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.payload_hash <> v_hash THEN
        RETURN QUERY SELECT
            'PAYLOAD_MISMATCH'::text, NULL::smallint, NULL::uuid,
            NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid, NULL::text,
            NULL::timestamptz, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.requested_conversation_id IS NULL
    THEN
        PERFORM private._assert_no_chat_lease(p_user_id, p_request_id);
    END IF;

    IF v_reservation.status = 'completed' THEN
        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text, v_reservation.attempt_count, NULL::uuid,
            NULL::timestamptz, v_reservation.completed_conversation_id,
            v_reservation.user_message_id, v_reservation.assistant_message_id,
            v_reservation.response_text, v_reservation.completed_at,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF v_reservation.failure_code = 'generation_failed' THEN
            IF v_reservation.failed_at IS NULL THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            RETURN QUERY SELECT
                'FAILED_TERMINAL'::text, v_reservation.attempt_count,
                NULL::uuid, NULL::timestamptz, NULL::uuid, NULL::uuid,
                NULL::uuid, NULL::text, NULL::timestamptz,
                'generation_failed'::text, v_reservation.failed_at;
            RETURN;
        ELSIF v_reservation.failure_code = 'attempts_exhausted' THEN
            IF v_reservation.attempt_count <> 5
               OR v_reservation.failed_at IS NULL
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
            RETURN QUERY SELECT
                'ATTEMPTS_EXHAUSTED'::text, 5::smallint, NULL::uuid,
                NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
                NULL::text, NULL::timestamptz, 'attempts_exhausted'::text,
                v_reservation.failed_at;
            RETURN;
        ELSIF v_reservation.failure_code IS NULL
           OR v_reservation.failure_code <> 'ai_unavailable'
           OR v_reservation.attempt_count NOT BETWEEN 1 AND 4
           OR v_reservation.failed_at IS NOT NULL
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    ELSIF v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS NULL
       OR v_reservation.lease_expires_at IS NULL
    THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF v_reservation.status = 'pending'
       AND v_reservation.requested_conversation_id IS DISTINCT FROM p_conversation_id
    THEN
        RAISE EXCEPTION 'Chat reservation invariant violation.';
    END IF;

    IF p_conversation_id IS NOT NULL AND NOT EXISTS (
        SELECT 1
        FROM public.conversations AS conversation
        WHERE conversation.id = p_conversation_id
          AND conversation.user_id = p_user_id
    ) THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::uuid, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'pending' THEN
        IF p_conversation_id IS NOT NULL THEN
            SELECT lease.*
            INTO v_lease
            FROM private.conversation_generation_leases AS lease
            WHERE lease.conversation_id = p_conversation_id
            FOR UPDATE;

            IF NOT FOUND
               OR v_lease.user_id <> p_user_id
               OR v_lease.request_id <> p_request_id
               OR v_lease.claim_token <> v_reservation.claim_token
               OR v_lease.lease_expires_at <> v_reservation.lease_expires_at
            THEN
                RAISE EXCEPTION 'Chat reservation invariant violation.';
            END IF;
        ELSIF EXISTS (
            SELECT 1
            FROM private.conversation_generation_leases AS lease
            WHERE lease.user_id = p_user_id
              AND lease.request_id = p_request_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;

        v_now := clock_timestamp();
        IF v_reservation.lease_expires_at > v_now THEN
            RETURN QUERY SELECT
                'IN_PROGRESS'::text, v_reservation.attempt_count, NULL::uuid,
                v_reservation.lease_expires_at, NULL::uuid, NULL::uuid,
                NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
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

            IF p_conversation_id IS NOT NULL THEN
                DELETE FROM private.conversation_generation_leases AS lease
                WHERE lease.conversation_id = p_conversation_id
                  AND lease.user_id = p_user_id
                  AND lease.request_id = p_request_id;
            END IF;

            RETURN QUERY SELECT
                'ATTEMPTS_EXHAUSTED'::text, 5::smallint, NULL::uuid,
                NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
                NULL::text, NULL::timestamptz, 'attempts_exhausted'::text,
                v_now;
            RETURN;
        END IF;
    ELSIF v_reservation.status = 'failed' THEN
        IF EXISTS (
            SELECT 1
            FROM private.conversation_generation_leases AS lease
            WHERE lease.user_id = p_user_id
              AND lease.request_id = p_request_id
        ) THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    v_now := clock_timestamp();
    v_token := gen_random_uuid();
    v_expiry := v_now + interval '60 seconds';

    IF p_conversation_id IS NOT NULL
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
            p_conversation_id,
            p_user_id,
            p_request_id,
            v_token,
            v_expiry
        )
        ON CONFLICT (conversation_id) DO NOTHING;

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_lease_inserted := v_rows = 1;
        IF NOT v_lease_inserted THEN
            SELECT lease.*
            INTO v_lease
            FROM private.conversation_generation_leases AS lease
            WHERE lease.conversation_id = p_conversation_id
            FOR UPDATE;

            RETURN QUERY SELECT
                'CONVERSATION_BUSY'::text, NULL::smallint, NULL::uuid,
                NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid,
                NULL::text, NULL::timestamptz, NULL::text, NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    v_now := clock_timestamp();
    v_expiry := v_now + interval '60 seconds';

    IF p_conversation_id IS NOT NULL THEN
        UPDATE private.conversation_generation_leases AS lease
        SET claim_token = v_token,
            lease_expires_at = v_expiry,
            updated_at = v_now
        WHERE lease.conversation_id = p_conversation_id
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
        'CLAIMED'::text, (v_reservation.attempt_count + 1)::smallint,
        v_token, v_expiry, NULL::uuid, NULL::uuid, NULL::uuid, NULL::text,
        NULL::timestamptz, NULL::text, NULL::timestamptz;
END
$function$;

CREATE FUNCTION private.renew_chat_request_lease(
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
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_now timestamptz;
    v_expiry timestamptz;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);

    SELECT reservation.*
    INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::timestamptz, NULL::uuid,
            NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.requested_conversation_id IS NULL
    THEN
        PERFORM private._assert_no_chat_lease(p_user_id, p_request_id);
    END IF;

    IF v_reservation.status = 'completed' THEN
        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text, v_reservation.attempt_count,
            NULL::timestamptz, v_reservation.completed_conversation_id,
            v_reservation.user_message_id, v_reservation.assistant_message_id,
            v_reservation.response_text, v_reservation.completed_at,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF (v_reservation.failure_code = 'ai_unavailable'
            AND (v_reservation.attempt_count NOT BETWEEN 1 AND 4
                 OR v_reservation.failed_at IS NOT NULL))
           OR (v_reservation.failure_code = 'generation_failed'
               AND v_reservation.failed_at IS NULL)
           OR (v_reservation.failure_code = 'attempts_exhausted'
               AND (v_reservation.attempt_count <> 5
                    OR v_reservation.failed_at IS NULL))
           OR v_reservation.failure_code IS NULL
           OR v_reservation.failure_code NOT IN (
               'ai_unavailable', 'generation_failed', 'attempts_exhausted'
           )
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
        RETURN QUERY SELECT
            'ALREADY_FAILED'::text, v_reservation.attempt_count,
            NULL::timestamptz, NULL::uuid, NULL::uuid, NULL::uuid, NULL::text,
            NULL::timestamptz, v_reservation.failure_code,
            v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS NULL
       OR v_reservation.lease_expires_at IS NULL
       OR p_claim_token IS NULL
       OR p_claim_token <> v_reservation.claim_token
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text, NULL::smallint, NULL::timestamptz, NULL::uuid,
            NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.requested_conversation_id IS NOT NULL THEN
        SELECT lease.*
        INTO v_lease
        FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_reservation.requested_conversation_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_lease.user_id <> p_user_id
           OR v_lease.request_id <> p_request_id
           OR v_lease.claim_token <> v_reservation.claim_token
           OR v_lease.lease_expires_at <> v_reservation.lease_expires_at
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

    v_now := clock_timestamp();
    IF v_reservation.lease_expires_at <= v_now THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text, NULL::smallint, NULL::timestamptz, NULL::uuid,
            NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    v_expiry := v_now + interval '60 seconds';
    IF v_reservation.requested_conversation_id IS NOT NULL THEN
        UPDATE private.conversation_generation_leases AS lease
        SET lease_expires_at = v_expiry,
            updated_at = v_now
        WHERE lease.conversation_id = v_reservation.requested_conversation_id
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
        'RENEWED'::text, v_reservation.attempt_count, v_expiry, NULL::uuid,
        NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
        NULL::timestamptz;
END
$function$;

CREATE FUNCTION private.get_chat_request_status(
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
SET search_path = pg_catalog, private, public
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
                     AND (
                         state.failure_code IS NULL
                         OR state.failure_code NOT IN (
                             'ai_unavailable',
                             'generation_failed',
                             'attempts_exhausted'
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
                         (state.requested_conversation_id IS NULL
                          AND state.lease_conversation_id IS NOT NULL)
                         OR
                         (state.requested_conversation_id IS NOT NULL
                          AND (
                              state.lease_conversation_id
                                  IS DISTINCT FROM state.requested_conversation_id
                              OR state.lease_user_id IS DISTINCT FROM state.user_id
                              OR state.lease_request_id IS DISTINCT FROM state.request_id
                              OR state.lease_claim_token
                                  IS DISTINCT FROM state.claim_token
                              OR state.lease_expiry
                                  IS DISTINCT FROM state.lease_expires_at
                          ))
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

CREATE FUNCTION private.fail_chat_request(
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
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_now timestamptz;
    v_outcome text;
    v_stored_failure text;
    v_failed_at timestamptz;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    IF p_failure_code IS NULL
       OR p_failure_code NOT IN ('ai_unavailable', 'generation_failed')
    THEN
        RAISE EXCEPTION 'Invalid chat failure code.'
            USING ERRCODE = '22023';
    END IF;

    SELECT reservation.*
    INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::text, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.requested_conversation_id IS NULL
    THEN
        PERFORM private._assert_no_chat_lease(p_user_id, p_request_id);
    END IF;

    IF v_reservation.status = 'completed' THEN
        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text, v_reservation.attempt_count,
            NULL::text, NULL::timestamptz,
            v_reservation.completed_conversation_id,
            v_reservation.user_message_id, v_reservation.assistant_message_id,
            v_reservation.response_text, v_reservation.completed_at;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF (v_reservation.failure_code = 'ai_unavailable'
            AND (v_reservation.attempt_count NOT BETWEEN 1 AND 4
                 OR v_reservation.failed_at IS NOT NULL))
           OR (v_reservation.failure_code = 'generation_failed'
               AND v_reservation.failed_at IS NULL)
           OR (v_reservation.failure_code = 'attempts_exhausted'
               AND (v_reservation.attempt_count <> 5
                    OR v_reservation.failed_at IS NULL))
           OR v_reservation.failure_code IS NULL
           OR v_reservation.failure_code NOT IN (
               'ai_unavailable', 'generation_failed', 'attempts_exhausted'
           )
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
        RETURN QUERY SELECT
            'ALREADY_FAILED'::text, v_reservation.attempt_count,
            v_reservation.failure_code, v_reservation.failed_at,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR p_claim_token IS NULL
       OR p_claim_token <> v_reservation.claim_token
       OR v_reservation.claim_token IS NULL
       OR v_reservation.lease_expires_at IS NULL
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text, NULL::smallint, NULL::text, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.requested_conversation_id IS NOT NULL THEN
        SELECT lease.*
        INTO v_lease
        FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_reservation.requested_conversation_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_lease.user_id <> p_user_id
           OR v_lease.request_id <> p_request_id
           OR v_lease.claim_token <> p_claim_token
           OR v_lease.lease_expires_at <> v_reservation.lease_expires_at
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

    v_now := clock_timestamp();
    IF v_reservation.lease_expires_at <= v_now THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text, NULL::smallint, NULL::text, NULL::timestamptz,
            NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz;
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
      AND reservation.request_id = p_request_id;

    IF v_reservation.requested_conversation_id IS NOT NULL THEN
        DELETE FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_reservation.requested_conversation_id
          AND lease.user_id = p_user_id
          AND lease.request_id = p_request_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    RETURN QUERY SELECT
        v_outcome, v_reservation.attempt_count, v_stored_failure, v_failed_at,
        NULL::uuid, NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz;
END
$function$;

CREATE FUNCTION private.complete_chat_request(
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
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_reservation private.chat_request_reservations%ROWTYPE;
    v_lease private.conversation_generation_leases%ROWTYPE;
    v_conversation_id uuid;
    v_user_message_id uuid;
    v_assistant_message_id uuid;
    v_now timestamptz;
BEGIN
    PERFORM private._assert_chat_writer(p_user_id, p_request_id);
    IF p_response_text IS NULL
       OR char_length(p_response_text) NOT BETWEEN 1 AND 100000
       OR octet_length(convert_to(p_response_text, 'UTF8')) > 400000
    THEN
        RAISE EXCEPTION 'Invalid assistant response size.'
            USING ERRCODE = '22023';
    END IF;

    SELECT reservation.*
    INTO v_reservation
    FROM private.chat_request_reservations AS reservation
    WHERE reservation.user_id = p_user_id
      AND reservation.request_id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN QUERY SELECT
            'NOT_FOUND'::text, NULL::smallint, NULL::uuid, NULL::uuid,
            NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.requested_conversation_id IS NULL
    THEN
        PERFORM private._assert_no_chat_lease(p_user_id, p_request_id);
    END IF;

    IF v_reservation.status = 'completed' THEN
        RETURN QUERY SELECT
            'ALREADY_COMPLETED'::text, v_reservation.attempt_count,
            v_reservation.completed_conversation_id,
            v_reservation.user_message_id, v_reservation.assistant_message_id,
            v_reservation.response_text, v_reservation.completed_at,
            NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.status = 'failed' THEN
        IF (v_reservation.failure_code = 'ai_unavailable'
            AND (v_reservation.attempt_count NOT BETWEEN 1 AND 4
                 OR v_reservation.failed_at IS NOT NULL))
           OR (v_reservation.failure_code = 'generation_failed'
               AND v_reservation.failed_at IS NULL)
           OR (v_reservation.failure_code = 'attempts_exhausted'
               AND (v_reservation.attempt_count <> 5
                    OR v_reservation.failed_at IS NULL))
           OR v_reservation.failure_code IS NULL
           OR v_reservation.failure_code NOT IN (
               'ai_unavailable', 'generation_failed', 'attempts_exhausted'
           )
        THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
        RETURN QUERY SELECT
            'ALREADY_FAILED'::text, v_reservation.attempt_count, NULL::uuid,
            NULL::uuid, NULL::uuid, NULL::text, NULL::timestamptz,
            v_reservation.failure_code, v_reservation.failed_at;
        RETURN;
    END IF;

    IF v_reservation.status <> 'pending'
       OR v_reservation.claim_token IS NULL
       OR p_claim_token IS NULL
       OR p_claim_token <> v_reservation.claim_token
       OR v_reservation.lease_expires_at IS NULL
    THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text, NULL::smallint, NULL::uuid, NULL::uuid,
            NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.requested_conversation_id IS NOT NULL THEN
        SELECT lease.*
        INTO v_lease
        FROM private.conversation_generation_leases AS lease
        WHERE lease.conversation_id = v_reservation.requested_conversation_id
        FOR UPDATE;

        IF NOT FOUND
           OR v_lease.user_id <> p_user_id
           OR v_lease.request_id <> p_request_id
           OR v_lease.claim_token <> p_claim_token
           OR v_lease.lease_expires_at <> v_reservation.lease_expires_at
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

    v_now := clock_timestamp();
    IF v_reservation.lease_expires_at <= v_now THEN
        RETURN QUERY SELECT
            'LOST_CLAIM'::text, NULL::smallint, NULL::uuid, NULL::uuid,
            NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
            NULL::timestamptz;
        RETURN;
    END IF;

    IF v_reservation.requested_conversation_id IS NULL THEN
        INSERT INTO public.conversations (user_id, title)
        VALUES (p_user_id, left(v_reservation.user_message, 120))
        RETURNING id INTO v_conversation_id;
    ELSE
        v_conversation_id := v_reservation.requested_conversation_id;
        PERFORM 1
        FROM public.conversations AS conversation
        WHERE conversation.id = v_conversation_id
          AND conversation.user_id = p_user_id
        FOR KEY SHARE;
        IF NOT FOUND THEN
            RETURN QUERY SELECT
                'LOST_CLAIM'::text, NULL::smallint, NULL::uuid, NULL::uuid,
                NULL::uuid, NULL::text, NULL::timestamptz, NULL::text,
                NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    INSERT INTO public.messages (conversation_id, role, content)
    VALUES (v_conversation_id, 'user', v_reservation.user_message)
    RETURNING id INTO v_user_message_id;

    INSERT INTO public.messages (conversation_id, role, content)
    VALUES (v_conversation_id, 'assistant', p_response_text)
    RETURNING id INTO v_assistant_message_id;

    UPDATE private.chat_request_reservations AS reservation
    SET status = 'completed',
        user_message = NULL,
        claim_token = NULL,
        lease_expires_at = NULL,
        completed_conversation_id = v_conversation_id,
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
        WHERE lease.conversation_id = v_reservation.requested_conversation_id
          AND lease.user_id = p_user_id
          AND lease.request_id = p_request_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Chat reservation invariant violation.';
        END IF;
    END IF;

    RETURN QUERY SELECT
        'COMPLETED'::text, v_reservation.attempt_count, v_conversation_id,
        v_user_message_id, v_assistant_message_id, p_response_text, v_now,
        NULL::text, NULL::timestamptz;
END
$function$;

CREATE FUNCTION private.cleanup_chat_request_reservations(p_batch_size integer)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, private, public
AS $function$
DECLARE
    v_deleted integer;
    v_rows integer;
    v_reservation private.chat_request_reservations%ROWTYPE;
BEGIN
    PERFORM private._assert_cleanup_executor();
    IF p_batch_size IS NULL OR p_batch_size NOT BETWEEN 1 AND 500 THEN
        RAISE EXCEPTION 'Invalid cleanup batch size.'
            USING ERRCODE = '22023';
    END IF;

    v_deleted := 0;
    FOR v_reservation IN
        SELECT reservation.*
        FROM private.chat_request_reservations AS reservation
        WHERE (
            reservation.status = 'completed'
            AND reservation.completed_at < clock_timestamp() - interval '30 days'
        ) OR (
            reservation.status = 'failed'
            AND reservation.failure_code IN (
                'generation_failed', 'attempts_exhausted'
            )
            AND reservation.failed_at < clock_timestamp() - interval '7 days'
        )
        ORDER BY reservation.created_at, reservation.user_id, reservation.request_id
        LIMIT p_batch_size
        FOR UPDATE SKIP LOCKED
    LOOP
        DELETE FROM private.conversation_generation_leases AS lease
        WHERE lease.user_id = v_reservation.user_id
          AND lease.request_id = v_reservation.request_id;

        DELETE FROM private.chat_request_reservations AS reservation
        WHERE reservation.user_id = v_reservation.user_id
          AND reservation.request_id = v_reservation.request_id
          AND (
              (
                  reservation.status = 'completed'
                  AND reservation.completed_at
                      < clock_timestamp() - interval '30 days'
              )
              OR (
                  reservation.status = 'failed'
                  AND reservation.failure_code IN (
                      'generation_failed', 'attempts_exhausted'
                  )
                  AND reservation.failed_at
                      < clock_timestamp() - interval '7 days'
              )
          );
        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_deleted := v_deleted + v_rows;
    END LOOP;

    RETURN v_deleted;
END
$function$;

REVOKE ALL ON FUNCTION private.reserve_chat_request(uuid, uuid, text, text, uuid)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.claim_chat_request(uuid, uuid, text, text, uuid)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.renew_chat_request_lease(uuid, uuid, uuid)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.get_chat_request_status(uuid, uuid)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.fail_chat_request(uuid, uuid, uuid, text)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.complete_chat_request(uuid, uuid, uuid, text)
    FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION private.cleanup_chat_request_reservations(integer)
    FROM PUBLIC, anon, authenticated, service_role;

DO $lifecycle_function_security$
DECLARE
    owner_name text := current_setting('app.pranexa_chat_function_owner_role');
    writer_name text := current_setting('app.pranexa_chat_writer_role');
    cleanup_name text := current_setting('app.pranexa_chat_cleanup_role');
    function_signature text;
BEGIN
    FOR function_signature IN
        SELECT unnest(ARRAY[
            'private.reserve_chat_request(uuid,uuid,text,text,uuid)',
            'private.claim_chat_request(uuid,uuid,text,text,uuid)',
            'private.renew_chat_request_lease(uuid,uuid,uuid)',
            'private.get_chat_request_status(uuid,uuid)',
            'private.fail_chat_request(uuid,uuid,uuid,text)',
            'private.complete_chat_request(uuid,uuid,uuid,text)',
            'private.cleanup_chat_request_reservations(integer)'
        ])
    LOOP
        EXECUTE format(
            'ALTER FUNCTION %s OWNER TO %I',
            function_signature, owner_name
        );
    END LOOP;

    EXECUTE format(
        'REVOKE ALL ON FUNCTION private.cleanup_chat_request_reservations(integer) FROM %I',
        writer_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.reserve_chat_request(uuid,uuid,text,text,uuid), private.claim_chat_request(uuid,uuid,text,text,uuid), private.renew_chat_request_lease(uuid,uuid,uuid), private.get_chat_request_status(uuid,uuid), private.fail_chat_request(uuid,uuid,uuid,text), private.complete_chat_request(uuid,uuid,uuid,text) TO %I',
        writer_name
    );
    EXECUTE format(
        'GRANT EXECUTE ON FUNCTION private.cleanup_chat_request_reservations(integer) TO %I',
        cleanup_name
    );
END
$lifecycle_function_security$;

DO $final_permission_check$
DECLARE
    writer_name text := current_setting('app.pranexa_chat_writer_role');
    owner_name text := current_setting('app.pranexa_chat_function_owner_role');
    cleanup_name text := current_setting('app.pranexa_chat_cleanup_role');
    role_name text;
    relation_name text;
    privilege_name text;
    function_signature text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY[writer_name, cleanup_name]
    LOOP
        FOREACH relation_name IN ARRAY ARRAY[
            'private.chat_request_reservations',
            'private.conversation_generation_leases',
            'private.chat_lifecycle_execution_config',
            'public.conversations',
            'public.messages'
        ]
        LOOP
            FOREACH privilege_name IN ARRAY ARRAY[
                'SELECT', 'INSERT', 'UPDATE', 'DELETE'
            ]
            LOOP
                IF has_table_privilege(role_name, relation_name, privilege_name) THEN
                    RAISE EXCEPTION
                        'Lifecycle login role retains direct table privilege.';
                END IF;
            END LOOP;
        END LOOP;
    END LOOP;

    IF NOT has_table_privilege(
           'authenticated', 'public.conversations', 'SELECT'
       )
       OR NOT has_table_privilege(
           'authenticated', 'public.messages', 'SELECT'
       )
       OR has_schema_privilege('anon', 'private', 'USAGE')
       OR has_schema_privilege('authenticated', 'private', 'USAGE')
       OR has_schema_privilege('service_role', 'private', 'USAGE')
    THEN
        RAISE EXCEPTION
            'Lifecycle migration changed required read access or exposed private schema.';
    END IF;

    IF has_function_privilege(
           writer_name,
           'private.cleanup_chat_request_reservations(integer)',
           'EXECUTE'
       )
       OR NOT has_function_privilege(
           cleanup_name,
           'private.cleanup_chat_request_reservations(integer)',
           'EXECUTE'
       )
       OR has_function_privilege(
           cleanup_name,
           'private.reserve_chat_request(uuid,uuid,text,text,uuid)',
           'EXECUTE'
       )
    THEN
        RAISE EXCEPTION
            'Writer and cleanup execution privileges are not isolated.';
    END IF;

    FOR function_signature IN
        SELECT unnest(ARRAY[
            'private.reserve_chat_request(uuid,uuid,text,text,uuid)',
            'private.claim_chat_request(uuid,uuid,text,text,uuid)',
            'private.renew_chat_request_lease(uuid,uuid,uuid)',
            'private.get_chat_request_status(uuid,uuid)',
            'private.fail_chat_request(uuid,uuid,uuid,text)',
            'private.complete_chat_request(uuid,uuid,uuid,text)'
        ])
    LOOP
        IF NOT has_function_privilege(writer_name, function_signature, 'EXECUTE')
           OR has_function_privilege(cleanup_name, function_signature, 'EXECUTE')
        THEN
            RAISE EXCEPTION
                'Lifecycle operation grants do not match the writer-only contract.';
        END IF;
    END LOOP;

    IF has_function_privilege(writer_name,
           'private._assert_chat_writer(uuid,uuid)', 'EXECUTE')
       OR has_function_privilege(writer_name,
           'private._assert_cleanup_executor()', 'EXECUTE')
       OR has_function_privilege(writer_name,
           'private._raise_chat_invariant()', 'EXECUTE')
       OR has_function_privilege(writer_name,
           'private._assert_no_chat_lease(uuid,uuid)', 'EXECUTE')
       OR has_function_privilege(writer_name,
           'private._chat_request_payload_hash(text,text,uuid)', 'EXECUTE')
       OR has_function_privilege(cleanup_name,
           'private._assert_chat_writer(uuid,uuid)', 'EXECUTE')
       OR has_function_privilege(cleanup_name,
           'private._assert_cleanup_executor()', 'EXECUTE')
       OR has_function_privilege(cleanup_name,
           'private._raise_chat_invariant()', 'EXECUTE')
       OR has_function_privilege(cleanup_name,
           'private._assert_no_chat_lease(uuid,uuid)', 'EXECUTE')
       OR has_function_privilege(cleanup_name,
           'private._chat_request_payload_hash(text,text,uuid)', 'EXECUTE')
       OR EXISTS (
           SELECT 1
           FROM pg_proc AS function
           JOIN pg_namespace AS namespace
             ON namespace.oid = function.pronamespace
           WHERE namespace.nspname = 'private'
             AND function.oid NOT IN (
                 'private.reserve_chat_request(uuid,uuid,text,text,uuid)'::regprocedure,
                 'private.claim_chat_request(uuid,uuid,text,text,uuid)'::regprocedure,
                 'private.renew_chat_request_lease(uuid,uuid,uuid)'::regprocedure,
                 'private.get_chat_request_status(uuid,uuid)'::regprocedure,
                 'private.fail_chat_request(uuid,uuid,uuid,text)'::regprocedure,
                 'private.complete_chat_request(uuid,uuid,uuid,text)'::regprocedure
             )
             AND has_function_privilege(writer_name, function.oid, 'EXECUTE')
       )
    THEN
        RAISE EXCEPTION
            'Lifecycle role privileges do not match the restricted execution model.';
    END IF;

    IF owner_name = writer_name OR owner_name = cleanup_name THEN
        RAISE EXCEPTION 'Lifecycle role identifiers must be distinct.';
    END IF;
END
$final_permission_check$;

COMMENT ON TABLE private.conversation_generation_leases IS
    'Private authoritative lease/fencing state; mirrors are stored on reservations.';
COMMENT ON FUNCTION private.cleanup_chat_request_reservations(integer) IS
    'Bounded metadata-only cleanup: completed >30d and terminal failed >7d; never deletes public chat rows.';

COMMIT;
