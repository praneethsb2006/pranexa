-- C2.5C forward migration: permit the canonical archived-terminal reservation state.
--
-- This migration only extends the reservation failure-code and state-shape CHECK
-- constraints. It does not implement archive coordination, lifecycle RPC changes,
-- lifecycle guards, cleanup replacement, or data repair.

BEGIN;

CREATE TEMP TABLE _pranexa_archive_migration_relation (
    target oid PRIMARY KEY
) ON COMMIT DROP;

DO $relation_preflight$
DECLARE
    v_target oid;
BEGIN
    SELECT c.oid
      INTO v_target
    FROM pg_catalog.pg_class AS c
    JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
    WHERE n.nspname = 'private'
      AND c.relname = 'chat_request_reservations'
      AND c.relkind = 'r'
      AND c.relpersistence = 'p';

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: target relation is missing.';
    END IF;

    INSERT INTO pg_temp._pranexa_archive_migration_relation(target)
    VALUES (v_target);
END
$relation_preflight$;

LOCK TABLE private.chat_request_reservations IN ACCESS EXCLUSIVE MODE;

DO $locked_relation_preflight$
DECLARE
    v_target oid;
BEGIN
    SELECT target
      INTO v_target
    FROM pg_temp._pranexa_archive_migration_relation;

    IF v_target IS DISTINCT FROM
       'private.chat_request_reservations'::pg_catalog.regclass
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_class AS c
           JOIN pg_catalog.pg_namespace AS n ON n.oid = c.relnamespace
           WHERE c.oid = v_target
             AND n.nspname = 'private'
             AND c.relname = 'chat_request_reservations'
             AND c.relkind = 'r'
             AND c.relpersistence = 'p'
       )
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: locked relation identity differs.';
    END IF;
END
$locked_relation_preflight$;

CREATE TEMP TABLE _expected_chat_request_reservations_c2 (
    user_id uuid NOT NULL,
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
    failed_at timestamptz,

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
        ),
    CONSTRAINT chat_request_reservations_timestamp_consistency
        CHECK (
            updated_at >= created_at
            AND (completed_at IS NULL OR completed_at >= created_at)
            AND (failed_at IS NULL OR failed_at >= created_at)
        ),
    CONSTRAINT chat_request_reservations_response_bytes
        CHECK (
            response_text IS NULL
            OR octet_length(convert_to(response_text, 'UTF8')) <= 400000
        )
) ON COMMIT DROP;

DO $column_preflight$
DECLARE
    v_target oid;
    v_expected oid;
    v_actual_name name;
    v_actual_num smallint;
    v_actual_type oid;
    v_actual_typmod integer;
    v_actual_notnull boolean;
    v_actual_identity "char";
    v_actual_generated "char";
    v_actual_default text;
    v_expected_num smallint;
    v_expected_type oid;
    v_expected_typmod integer;
    v_expected_notnull boolean;
    v_expected_identity "char";
    v_expected_generated "char";
    v_expected_default text;
BEGIN
    SELECT target
      INTO v_target
    FROM pg_temp._pranexa_archive_migration_relation;

    SELECT c.oid
      INTO v_expected
    FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = pg_my_temp_schema()
      AND c.relname = '_expected_chat_request_reservations_c2';

    IF v_target IS NULL OR v_expected IS NULL THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: target or expected relation is missing.';
    END IF;

    IF (
        SELECT array_agg(a.attname::text ORDER BY a.attnum)
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = v_target
          AND a.attnum > 0
          AND NOT a.attisdropped
    ) IS DISTINCT FROM ARRAY[
        'user_id','request_id','payload_hash','requested_conversation_id',
        'user_message','mode','status','claim_token','lease_expires_at',
        'attempt_count','completed_conversation_id','user_message_id',
        'assistant_message_id','response_text','completed_at','failure_code',
        'created_at','updated_at','failed_at'
    ]::text[]
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: actual column set differs.';
    END IF;

    FOR v_actual_name,
        v_actual_num,
        v_actual_type,
        v_actual_typmod,
        v_actual_notnull,
        v_actual_identity,
        v_actual_generated
    IN
        SELECT a.attname, a.attnum, a.atttypid, a.atttypmod,
               a.attnotnull, a.attidentity, a.attgenerated
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = v_target
          AND a.attnum > 0
          AND NOT a.attisdropped
        ORDER BY a.attnum
    LOOP
        SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid, true)
          INTO v_actual_default
        FROM pg_catalog.pg_attrdef AS d
        WHERE d.adrelid = v_target
          AND d.adnum = v_actual_num;

        IF NOT FOUND THEN
            v_actual_default := NULL;
        END IF;

        SELECT a.attnum, a.atttypid, a.atttypmod,
               a.attnotnull, a.attidentity, a.attgenerated
          INTO v_expected_num,
               v_expected_type,
               v_expected_typmod,
               v_expected_notnull,
               v_expected_identity,
               v_expected_generated
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = v_expected
          AND a.attname = v_actual_name
          AND a.attnum > 0
          AND NOT a.attisdropped;

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: unexpected column %.',
                v_actual_name;
        END IF;

        SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid, true)
          INTO v_expected_default
        FROM pg_catalog.pg_attrdef AS d
        WHERE d.adrelid = v_expected
          AND d.adnum = v_expected_num;

        IF NOT FOUND THEN
            v_expected_default := NULL;
        END IF;

        IF v_actual_num IS DISTINCT FROM v_expected_num
           OR v_actual_type IS DISTINCT FROM v_expected_type
           OR v_actual_typmod IS DISTINCT FROM v_expected_typmod
           OR v_actual_notnull IS DISTINCT FROM v_expected_notnull
           OR v_actual_identity IS DISTINCT FROM v_expected_identity
           OR v_actual_generated IS DISTINCT FROM v_expected_generated
           OR v_actual_default IS DISTINCT FROM v_expected_default
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: column % differs.',
                v_actual_name;
        END IF;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_attribute AS a
        WHERE a.attrelid = v_target
          AND a.attnum > 0
          AND NOT a.attisdropped
          AND (a.attidentity <> '' OR a.attgenerated <> '')
    ) THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: unexpected identity or generated column.';
    END IF;
END
$column_preflight$;

DO $check_preflight$
DECLARE
    v_target oid;
    v_expected oid;
    v_name name;
    v_expected_def text;
    v_actual_def text;
    v_actual_type "char";
    v_actual_validated boolean;
BEGIN
    SELECT target
      INTO v_target
    FROM pg_temp._pranexa_archive_migration_relation;

    SELECT c.oid
      INTO v_expected
    FROM pg_catalog.pg_class AS c
    WHERE c.relnamespace = pg_my_temp_schema()
      AND c.relname = '_expected_chat_request_reservations_c2';

    IF (
        SELECT array_agg(c.conname::text ORDER BY c.conname)
        FROM pg_catalog.pg_constraint AS c
        WHERE c.conrelid = v_target
          AND c.contype = 'c'
    ) IS DISTINCT FROM ARRAY[
        'chat_request_reservations_attempt_count',
        'chat_request_reservations_failure_code',
        'chat_request_reservations_mode',
        'chat_request_reservations_payload_hash_length',
        'chat_request_reservations_response_bytes',
        'chat_request_reservations_response_length',
        'chat_request_reservations_state_shape',
        'chat_request_reservations_status',
        'chat_request_reservations_timestamp_consistency',
        'chat_request_reservations_user_message_length'
    ]::text[]
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: unexpected or missing CHECK constraint.';
    END IF;

    FOR v_name, v_expected_def IN
        SELECT c.conname,
               pg_catalog.pg_get_constraintdef(c.oid, false)
        FROM pg_catalog.pg_constraint AS c
        WHERE c.conrelid = v_expected
          AND c.contype = 'c'
    LOOP
        SELECT c.contype,
               c.convalidated,
               pg_catalog.pg_get_constraintdef(c.oid, false)
          INTO v_actual_type,
               v_actual_validated,
               v_actual_def
        FROM pg_catalog.pg_constraint AS c
        WHERE c.conrelid = v_target
          AND c.conname = v_name;

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: CHECK % is missing.',
                v_name;
        END IF;

        IF v_actual_type IS DISTINCT FROM 'c'
           OR NOT v_actual_validated
           OR v_actual_def IS DISTINCT FROM v_expected_def
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: CHECK % differs or is unvalidated.',
                v_name;
        END IF;
    END LOOP;
END
$check_preflight$;

DO $pkey_preflight$
DECLARE
    v_target oid;
    v_columns text[];
BEGIN
    SELECT target
      INTO v_target
    FROM pg_temp._pranexa_archive_migration_relation;

    SELECT array_agg(a.attname::text ORDER BY k.ord)
      INTO v_columns
    FROM pg_catalog.pg_constraint AS c
    JOIN unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
      ON true
    JOIN pg_catalog.pg_attribute AS a
      ON a.attrelid = c.conrelid
     AND a.attnum = k.attnum
    WHERE c.conrelid = v_target
      AND c.conname = 'chat_request_reservations_pkey'
      AND c.contype = 'p';

    IF v_columns IS DISTINCT FROM ARRAY['user_id','request_id']::text[]
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_constraint AS c
           WHERE c.conrelid = v_target
             AND c.conname = 'chat_request_reservations_pkey'
             AND c.contype = 'p'
             AND c.convalidated
             AND NOT c.condeferrable
             AND NOT c.condeferred
       )
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: canonical primary key differs.';
    END IF;
END
$pkey_preflight$;

CREATE TEMP TABLE _expected_fk_definitions (
    name text PRIMARY KEY,
    definition text NOT NULL
) ON COMMIT DROP;

INSERT INTO pg_temp._expected_fk_definitions(name, definition)
VALUES
    (
        'chat_request_reservations_user_id_fkey',
        'FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE'
    ),
    (
        'chat_request_reservations_requested_conversation_fkey',
        'FOREIGN KEY (requested_conversation_id) REFERENCES public.conversations(id) ON DELETE RESTRICT'
    ),
    (
        'chat_request_reservations_completed_conversation_fkey',
        'FOREIGN KEY (completed_conversation_id) REFERENCES public.conversations(id) ON DELETE RESTRICT'
    ),
    (
        'chat_request_reservations_user_message_fkey',
        'FOREIGN KEY (user_message_id) REFERENCES public.messages(id) ON DELETE RESTRICT'
    ),
    (
        'chat_request_reservations_assistant_message_fkey',
        'FOREIGN KEY (assistant_message_id) REFERENCES public.messages(id) ON DELETE RESTRICT'
    ),
    (
        'chat_reservations_requested_conversation_owner_fkey',
        'FOREIGN KEY (requested_conversation_id, user_id) REFERENCES public.conversations(id, user_id) ON DELETE RESTRICT'
    ),
    (
        'chat_reservations_completed_conversation_owner_fkey',
        'FOREIGN KEY (completed_conversation_id, user_id) REFERENCES public.conversations(id, user_id) ON DELETE RESTRICT'
    ),
    (
        'chat_reservations_user_message_conversation_fkey',
        'FOREIGN KEY (user_message_id, completed_conversation_id) REFERENCES public.messages(id, conversation_id) ON DELETE RESTRICT'
    ),
    (
        'chat_reservations_assistant_message_conversation_fkey',
        'FOREIGN KEY (assistant_message_id, completed_conversation_id) REFERENCES public.messages(id, conversation_id) ON DELETE RESTRICT'
    );

DO $fk_preflight$
DECLARE
    v_target oid;
    v_actual pg_catalog.pg_constraint%ROWTYPE;
    v_local_columns text[];
    v_ref_columns text[];
    v_actual_names text[];
    v_expected_def text;
BEGIN
    SELECT target
      INTO v_target
    FROM pg_temp._pranexa_archive_migration_relation;

    SELECT array_agg(c.conname::text ORDER BY c.conname)
      INTO v_actual_names
    FROM pg_catalog.pg_constraint AS c
    WHERE c.conrelid = v_target
      AND c.contype = 'f';

    IF v_actual_names IS DISTINCT FROM ARRAY[
        'chat_request_reservations_assistant_message_fkey',
        'chat_request_reservations_completed_conversation_fkey',
        'chat_request_reservations_requested_conversation_fkey',
        'chat_request_reservations_user_id_fkey',
        'chat_request_reservations_user_message_fkey',
        'chat_reservations_assistant_message_conversation_fkey',
        'chat_reservations_completed_conversation_owner_fkey',
        'chat_reservations_requested_conversation_owner_fkey',
        'chat_reservations_user_message_conversation_fkey'
    ]::text[]
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: unexpected or missing FK constraint.';
    END IF;

    FOR v_actual IN
        SELECT c.*
        FROM pg_catalog.pg_constraint AS c
        WHERE c.conrelid = v_target
          AND c.contype = 'f'
    LOOP
        SELECT definition
          INTO v_expected_def
        FROM pg_temp._expected_fk_definitions
        WHERE name = v_actual.conname;

        IF NOT FOUND
           OR pg_catalog.pg_get_constraintdef(v_actual.oid, false)
              IS DISTINCT FROM v_expected_def
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: FK % definition differs.',
                v_actual.conname;
        END IF;

        SELECT array_agg(a.attname::text ORDER BY k.ord)
          INTO v_local_columns
        FROM unnest(v_actual.conkey)
             WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = v_actual.conrelid
         AND a.attnum = k.attnum;

        SELECT array_agg(a.attname::text ORDER BY k.ord)
          INTO v_ref_columns
        FROM unnest(v_actual.confkey)
             WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = v_actual.confrelid
         AND a.attnum = k.attnum;

        IF v_actual.contype IS DISTINCT FROM 'f'
           OR NOT v_actual.convalidated
           OR v_actual.condeferrable
           OR v_actual.condeferred
           OR v_actual.conparentid IS DISTINCT FROM 0
           OR v_actual.coninhcount IS DISTINCT FROM 0
           OR NOT v_actual.conislocal
           OR v_actual.connoinherit
           OR v_actual.confmatchtype IS DISTINCT FROM 's'
           OR v_actual.confupdtype IS DISTINCT FROM 'a'
           OR cardinality(v_actual.conpfeqop) IS DISTINCT
              FROM cardinality(v_actual.conkey)
           OR cardinality(v_actual.conppeqop) IS DISTINCT
              FROM cardinality(v_actual.conkey)
           OR cardinality(v_actual.conffeqop) IS DISTINCT
              FROM cardinality(v_actual.confkey)
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: FK % differs.',
                v_actual.conname;
        END IF;

        CASE v_actual.conname
            WHEN 'chat_request_reservations_user_id_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'auth.users'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['user_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'c'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_request_reservations_requested_conversation_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.conversations'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['requested_conversation_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_request_reservations_completed_conversation_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.conversations'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['completed_conversation_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_request_reservations_user_message_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.messages'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['user_message_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_request_reservations_assistant_message_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.messages'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['assistant_message_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_reservations_requested_conversation_owner_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.conversations'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['requested_conversation_id','user_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id','user_id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_reservations_completed_conversation_owner_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.conversations'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['completed_conversation_id','user_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id','user_id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_reservations_user_message_conversation_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.messages'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['user_message_id','completed_conversation_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id','conversation_id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            WHEN 'chat_reservations_assistant_message_conversation_fkey' THEN
                IF v_actual.confrelid IS DISTINCT FROM 'public.messages'::pg_catalog.regclass
                   OR v_local_columns IS DISTINCT FROM ARRAY['assistant_message_id','completed_conversation_id']::text[]
                   OR v_ref_columns IS DISTINCT FROM ARRAY['id','conversation_id']::text[]
                   OR v_actual.confdeltype IS DISTINCT FROM 'r'
                THEN RAISE EXCEPTION 'Archive migration preflight failed: FK % differs.', v_actual.conname; END IF;
            ELSE
                RAISE EXCEPTION 'Archive migration preflight failed: unexpected FK %.', v_actual.conname;
        END CASE;
    END LOOP;
END
$fk_preflight$;

DO $supporting_unique_index_preflight$
DECLARE
    v_expected record;
    v_target oid;
    v_index pg_catalog.pg_index%ROWTYPE;
    v_index_oid oid;
    v_columns text[];
    v_index_schema name;
    v_index_kind "char";
    v_index_persistence "char";
    v_index_partitioned boolean;
    v_access_method name;
    v_position integer;
    v_attname name;
    v_opclass_name name;
    v_opclass_schema name;
    v_opclass_method name;
BEGIN
    FOR v_expected IN
        SELECT *
        FROM (VALUES
            (
                'public.conversations',
                'chat_conversations_id_user_id_uq',
                ARRAY['id','user_id']::text[]
            ),
            (
                'public.messages',
                'chat_messages_id_conversation_id_uq',
                ARRAY['id','conversation_id']::text[]
            )
        ) AS expected(target_relation, index_name, columns)
    LOOP
        v_target := v_expected.target_relation::pg_catalog.regclass;

        SELECT i.*
          INTO v_index
        FROM pg_catalog.pg_index AS i
        JOIN pg_catalog.pg_class AS ix ON ix.oid = i.indexrelid
        JOIN pg_catalog.pg_namespace AS n ON n.oid = ix.relnamespace
        WHERE i.indrelid = v_target
          AND ix.relname = v_expected.index_name
          AND n.nspname = split_part(v_expected.target_relation, '.', 1);

        IF NOT FOUND THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: supporting unique index % is missing.',
                v_expected.index_name;
        END IF;

        v_index_oid := v_index.indexrelid;

        SELECT n.nspname,
               ix.relkind,
               ix.relpersistence,
               ix.relispartition,
               am.amname
          INTO v_index_schema,
               v_index_kind,
               v_index_persistence,
               v_index_partitioned,
               v_access_method
        FROM pg_catalog.pg_class AS ix
        JOIN pg_catalog.pg_namespace AS n ON n.oid = ix.relnamespace
        JOIN pg_catalog.pg_am AS am ON am.oid = ix.relam
        WHERE ix.oid = v_index_oid;

        v_index_kind := COALESCE(v_index_kind, ''::"char");
        v_index_persistence := COALESCE(v_index_persistence, ''::"char");

        SELECT array_agg(a.attname::text ORDER BY k.ord)
          INTO v_columns
        FROM unnest(v_index.indkey::smallint[])
             WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = v_target
         AND a.attnum = k.attnum
        WHERE k.attnum > 0;

        IF v_index_schema IS DISTINCT FROM split_part(v_expected.target_relation, '.', 1)::name
           OR v_index_kind IS DISTINCT FROM 'i'
           OR v_index_persistence IS DISTINCT FROM 'p'
           OR v_index_partitioned
           OR v_access_method IS DISTINCT FROM 'btree'
           OR NOT v_index.indisunique
           OR NOT v_index.indisvalid
           OR NOT v_index.indisready
           OR NOT v_index.indimmediate
           OR v_index.indisprimary
           OR v_index.indisexclusion
           OR v_index.indnkeyatts IS DISTINCT FROM 2
           OR v_index.indnatts IS DISTINCT FROM 2
           OR v_index.indnullsnotdistinct IS NOT FALSE
           OR v_index.indpred IS NOT NULL
           OR v_index.indexprs IS NOT NULL
           OR v_columns IS DISTINCT FROM v_expected.columns
           OR cardinality(v_index.indcollation::oid[]) IS DISTINCT FROM 2
           OR cardinality(v_index.indoption::smallint[]) IS DISTINCT FROM 2
           OR cardinality(v_index.indclass) IS DISTINCT FROM 2
           OR EXISTS (
               SELECT 1
               FROM unnest(v_index.indkey::smallint[]) AS k(attnum)
               WHERE k.attnum <= 0
           )
           OR EXISTS (
               SELECT 1
               FROM pg_catalog.pg_constraint AS c
               WHERE c.conindid = v_index_oid
           )
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: supporting unique index % differs.',
                v_expected.index_name;
        END IF;

        FOR v_position IN 1..2
        LOOP
            SELECT a.attname
              INTO v_attname
            FROM unnest(v_index.indkey::smallint[])
                 WITH ORDINALITY AS k(attnum, ord)
            JOIN pg_catalog.pg_attribute AS a
              ON a.attrelid = v_target
             AND a.attnum = k.attnum
            WHERE k.ord = v_position;

            IF NOT FOUND
               OR v_attname IS DISTINCT FROM v_expected.columns[v_position]
            THEN
                RAISE EXCEPTION
                    'Archive migration preflight failed: supporting unique-index key order differs.';
            END IF;

            v_opclass_name := NULL;
            v_opclass_schema := NULL;
            v_opclass_method := NULL;

            SELECT op.opcname,
                   op_namespace.nspname,
                   am.amname
              INTO v_opclass_name,
                   v_opclass_schema,
                   v_opclass_method
            FROM unnest(v_index.indclass) WITH ORDINALITY AS k(opoid, ord)
            JOIN pg_catalog.pg_opclass AS op ON op.oid = k.opoid
            JOIN pg_catalog.pg_namespace AS op_namespace
              ON op_namespace.oid = op.opcnamespace
            JOIN pg_catalog.pg_am AS am ON am.oid = op.opcmethod
            WHERE k.ord = v_position;

            IF NOT FOUND
               OR v_opclass_name IS DISTINCT FROM 'uuid_ops'
               OR v_opclass_schema IS DISTINCT FROM 'pg_catalog'
               OR v_opclass_method IS DISTINCT FROM 'btree'
            THEN
                RAISE EXCEPTION
                    'Archive migration preflight failed: supporting unique-index operator class differs.';
            END IF;

            IF (
                SELECT collid
                FROM unnest(v_index.indcollation) WITH ORDINALITY AS k(collid, ord)
                WHERE k.ord = v_position
            ) IS DISTINCT FROM 0
               OR (
                   SELECT option_value
                   FROM unnest(v_index.indoption::smallint[]) WITH ORDINALITY AS k(option_value, ord)
                   WHERE k.ord = v_position
               ) IS DISTINCT FROM 0
            THEN
                RAISE EXCEPTION
                    'Archive migration preflight failed: supporting unique-index collation or ordering differs.';
            END IF;
        END LOOP;
    END LOOP;
END
$supporting_unique_index_preflight$;

DO $index_preflight$
DECLARE
    v_target oid;
    v_index pg_catalog.pg_index%ROWTYPE;
    v_index_oid oid;
    v_index_schema name;
    v_index_name name;
    v_index_kind "char";
    v_index_persistence "char";
    v_index_partitioned boolean;
    v_access_method name;
    v_position integer;
    v_attname name;
    v_opclass_name name;
    v_opclass_schema name;
    v_opclass_method name;
BEGIN
    SELECT target
      INTO v_target
    FROM pg_temp._pranexa_archive_migration_relation;

    SELECT i.*
      INTO v_index
    FROM pg_catalog.pg_index AS i
    JOIN pg_catalog.pg_class AS ix ON ix.oid = i.indexrelid
    JOIN pg_catalog.pg_namespace AS n ON n.oid = ix.relnamespace
    WHERE i.indrelid = v_target
      AND ix.relname = 'chat_reservations_user_request_conversation_uq'
      AND n.nspname = 'private';

    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: canonical unique index is missing.';
    END IF;

    v_index_oid := v_index.indexrelid;

    SELECT n.nspname,
           ix.relname,
           ix.relkind,
           ix.relpersistence,
           ix.relispartition,
           am.amname
      INTO v_index_schema,
           v_index_name,
           v_index_kind,
           v_index_persistence,
           v_index_partitioned,
           v_access_method
    FROM pg_catalog.pg_class AS ix
    JOIN pg_catalog.pg_namespace AS n ON n.oid = ix.relnamespace
    JOIN pg_catalog.pg_am AS am ON am.oid = ix.relam
    WHERE ix.oid = v_index_oid;

    IF v_index_schema IS DISTINCT FROM 'private'
       OR v_index_name IS DISTINCT FROM 'chat_reservations_user_request_conversation_uq'
       OR v_index_kind IS DISTINCT FROM 'i'
       OR v_index_persistence IS DISTINCT FROM 'p'
       OR v_index_partitioned
       OR v_access_method IS DISTINCT FROM 'btree'
       OR NOT v_index.indisunique
       OR NOT v_index.indisvalid
       OR NOT v_index.indisready
       OR NOT v_index.indimmediate
       OR v_index.indisprimary
       OR v_index.indisexclusion
       OR v_index.indnkeyatts IS DISTINCT FROM 3
       OR v_index.indnatts IS DISTINCT FROM 3
       OR v_index.indnullsnotdistinct IS NOT FALSE
       OR v_index.indpred IS NOT NULL
       OR v_index.indexprs IS NOT NULL
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: canonical unique index differs.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM unnest(v_index.indkey::smallint[]) AS k(attnum)
        WHERE k.attnum <= 0
    ) THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: unique index contains an expression.';
    END IF;

    FOR v_position IN 1..3
    LOOP
        SELECT a.attname
          INTO v_attname
        FROM unnest(v_index.indkey::smallint[])
             WITH ORDINALITY AS k(attnum, ord)
        JOIN pg_catalog.pg_attribute AS a
          ON a.attrelid = v_target
         AND a.attnum = k.attnum
        WHERE k.ord = v_position;

        IF NOT FOUND
           OR (v_position = 1 AND v_attname IS DISTINCT FROM 'user_id')
           OR (v_position = 2 AND v_attname IS DISTINCT FROM 'request_id')
           OR (v_position = 3 AND v_attname IS DISTINCT FROM 'requested_conversation_id')
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: unique-index key order differs.';
        END IF;

        v_opclass_name := NULL;
        v_opclass_schema := NULL;
        v_opclass_method := NULL;

        SELECT op.opcname,
               op_namespace.nspname,
               am.amname
          INTO v_opclass_name,
               v_opclass_schema,
               v_opclass_method
        FROM unnest(v_index.indclass) WITH ORDINALITY AS k(opoid, ord)
        JOIN pg_catalog.pg_opclass AS op ON op.oid = k.opoid
        JOIN pg_catalog.pg_namespace AS op_namespace
          ON op_namespace.oid = op.opcnamespace
        JOIN pg_catalog.pg_am AS am ON am.oid = op.opcmethod
        WHERE k.ord = v_position;

        IF NOT FOUND
           OR v_opclass_name IS DISTINCT FROM 'uuid_ops'
           OR v_opclass_schema IS DISTINCT FROM 'pg_catalog'
           OR v_opclass_method IS DISTINCT FROM 'btree'
        THEN
            RAISE EXCEPTION
                'Archive migration preflight failed: unique-index operator class differs.';
        END IF;
    END LOOP;

    IF cardinality(v_index.indcollation::oid[]) IS DISTINCT FROM 3
       OR cardinality(v_index.indclass) IS DISTINCT FROM 3
       OR EXISTS (
           SELECT 1
           FROM unnest(v_index.indcollation::oid[]) AS collid
           WHERE collid IS DISTINCT FROM 0
       )
       OR cardinality(v_index.indoption::smallint[]) IS DISTINCT FROM 3
       OR EXISTS (
           SELECT 1
           FROM unnest(v_index.indoption::smallint[]) AS option_value
           WHERE option_value IS DISTINCT FROM 0
       )
    THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: unique-index collation or ordering differs.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_constraint AS c
        WHERE c.conindid = v_index_oid
    ) THEN
        RAISE EXCEPTION
            'Archive migration preflight failed: unique index is unexpectedly constraint-backed.';
    END IF;
END
$index_preflight$;

ALTER TABLE private.chat_request_reservations
    DROP CONSTRAINT chat_request_reservations_failure_code;

ALTER TABLE private.chat_request_reservations
    ADD CONSTRAINT chat_request_reservations_failure_code
    CHECK (
        failure_code IS NULL
        OR failure_code IN (
            'ai_unavailable',
            'generation_failed',
            'attempts_exhausted',
            'conversation_archived'
        )
    ) NOT VALID;

ALTER TABLE private.chat_request_reservations
    VALIDATE CONSTRAINT chat_request_reservations_failure_code;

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
                OR
                (
                    failure_code = 'conversation_archived'
                    AND requested_conversation_id IS NOT NULL
                    AND failed_at IS NOT NULL
                )
            )
        )
    ) NOT VALID;

ALTER TABLE private.chat_request_reservations
    VALIDATE CONSTRAINT chat_request_reservations_state_shape;

COMMIT;
