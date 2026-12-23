-- Least-privilege permissions for the conversation API.
--
-- DEPLOYMENT GATE: before applying, confirm that no external job, Edge
-- Function, or other consumer relies on direct service_role access to these
-- tables. The repository's ordinary chat flow uses the authenticated,
-- request-scoped client and needs only SELECT and INSERT.
--
-- RLS policies are deliberately preserved. The preflight checks their
-- catalog definitions and rejects unexpected permissive SELECT/INSERT rules.
-- ACLs determine which operations a role may attempt; the existing
-- owner-scoped policies restrict authenticated rows. RLS does not protect
-- TRUNCATE.
--
-- Future public tables receive no API-role privileges from the two
-- schema-scoped defaults below. Add explicit grants and appropriate RLS
-- policies for each future table in its own migration.

DO $preflight$
DECLARE
    required_role text;
    table_oid oid;
    table_owner oid;
    table_name text;
    client_role_oid oid;
    acl_grantor oid;
    acl_grantee oid;
    is_superuser boolean;
    has_user_id boolean;
    rls_enabled boolean;
    policy_name text;
    expected_command text;
    expected_expression text;
    policy_oid oid;
    policy_command text;
    policy_permissive boolean;
    policy_roles oid[];
    policy_using text;
    policy_check text;
    unexpected_policies text;
BEGIN
    FOREACH required_role IN ARRAY ARRAY[
        'anon',
        'authenticated',
        'service_role',
        'postgres',
        'supabase_admin'
    ]
    LOOP
        IF to_regrole(required_role) IS NULL THEN
            RAISE EXCEPTION 'Required role % does not exist; refusing permission migration.',
                required_role;
        END IF;
    END LOOP;

    SELECT rolsuper
    INTO is_superuser
    FROM pg_roles
    WHERE rolname = current_user;

    FOREACH table_name IN ARRAY ARRAY['conversations', 'messages']
    LOOP
        table_oid := to_regclass(format('public.%I', table_name));
        IF table_oid IS NULL THEN
            RAISE EXCEPTION 'Required table public.% does not exist; refusing permission migration.',
                table_name;
        END IF;

        SELECT relowner, relrowsecurity
        INTO table_owner, rls_enabled
        FROM pg_class
        WHERE oid = table_oid;

        IF NOT is_superuser
           AND NOT pg_has_role(current_user, table_owner, 'USAGE')
        THEN
            RAISE EXCEPTION
                'Executor % is not the owner or an effective member of the owner role for public.%; refusing permission migration.',
                current_user, table_name;
        END IF;

        IF NOT rls_enabled THEN
            RAISE EXCEPTION 'RLS is not enabled on public.%; refusing permission migration.',
                table_name;
        END IF;

        IF table_name = 'conversations' THEN
            SELECT attnotnull
            INTO has_user_id
            FROM pg_attribute
            WHERE attrelid = table_oid
              AND attname = 'user_id'
              AND NOT attisdropped;

            IF has_user_id IS DISTINCT FROM true THEN
                RAISE EXCEPTION
                    'public.conversations.user_id is missing or nullable; refusing permission migration.';
            END IF;
        END IF;

        -- A table owner or superuser can revoke table grants. If any
        -- client-role grant came from another grantor, require a superuser
        -- executor so this migration cannot leave that grant in place.
        IF NOT is_superuser THEN
            FOREACH required_role IN ARRAY ARRAY[
                'anon',
                'authenticated',
                'service_role'
            ]
            LOOP
                client_role_oid := to_regrole(required_role);
                FOR acl_grantor, acl_grantee IN
                    SELECT acl.grantor, acl.grantee
                    FROM pg_class AS relation
                    CROSS JOIN LATERAL aclexplode(
                        COALESCE(
                            relation.relacl,
                            acldefault('r', relation.relowner)
                        )
                    ) AS acl
                    WHERE relation.oid = table_oid
                      AND acl.grantee IN (0, client_role_oid)
                      AND acl.grantor <> current_user::regrole::oid
                LOOP
                    RAISE EXCEPTION
                        'A grant to PUBLIC or role % on public.% was issued by another grantor; run as an authorized superuser or reconcile grantors first.',
                        required_role, table_name;
                END LOOP;
            END LOOP;
        END IF;
    END LOOP;

    -- Compare the catalog-deparsed expressions, not only policy names. The
    -- comparison is intentionally fail-closed: a semantically equivalent
    -- expression with different deparse output requires review before rollout.
    FOR policy_name, table_name, expected_command, expected_expression IN
        SELECT expected.name, expected.table_name, expected.command, expected.expression
        FROM (VALUES
            (
                'conversations_select_own',
                'conversations',
                'r',
                '(user_id = ( SELECT auth.uid() AS uid))'
            ),
            (
                'conversations_insert_own',
                'conversations',
                'a',
                '(user_id = ( SELECT auth.uid() AS uid))'
            ),
            (
                'messages_select_own_conversations',
                'messages',
                'r',
                '(EXISTS ( SELECT 1 FROM conversations WHERE ((conversations.id = messages.conversation_id) AND (conversations.user_id = ( SELECT auth.uid() AS uid)))))'
            ),
            (
                'messages_insert_own_conversations',
                'messages',
                'a',
                '(EXISTS ( SELECT 1 FROM conversations WHERE ((conversations.id = messages.conversation_id) AND (conversations.user_id = ( SELECT auth.uid() AS uid)))))'
            )
        ) AS expected(name, table_name, command, expression)
    LOOP
        table_oid := to_regclass(format('public.%I', table_name));
        policy_oid := NULL;
        policy_command := NULL;
        policy_using := NULL;
        policy_check := NULL;

        SELECT policy.oid,
               policy.polcmd::text,
               policy.polpermissive,
               policy.polroles,
               pg_get_expr(policy.polqual, policy.polrelid, false),
               pg_get_expr(policy.polwithcheck, policy.polrelid, false)
        INTO policy_oid,
             policy_command,
             policy_permissive,
             policy_roles,
             policy_using,
             policy_check
        FROM pg_policy AS policy
        WHERE policy.polrelid = table_oid
          AND policy.polname::text = policy_name;

        IF policy_oid IS NULL THEN
            RAISE EXCEPTION
                'Required RLS policy % on public.% is missing; refusing permission migration.',
                policy_name, table_name;
        END IF;

        IF policy_command <> expected_command OR NOT policy_permissive THEN
            RAISE EXCEPTION
                'RLS policy % on public.% has command % and permissive=%; expected command % and a permissive policy.',
                policy_name, table_name, policy_command, policy_permissive,
                expected_command;
        END IF;

        IF policy_roles IS DISTINCT FROM ARRAY[
            to_regrole('authenticated')::oid
        ] THEN
            RAISE EXCEPTION
                'RLS policy % on public.% must apply only to authenticated; catalog roles were %.',
                policy_name, table_name, policy_roles;
        END IF;

        IF expected_command = 'r' THEN
            IF policy_using IS NULL
               OR policy_check IS NOT NULL
               OR regexp_replace(
                   replace(lower(policy_using), 'public.', ''),
                   '\s+',
                   '',
                   'g'
               ) <> regexp_replace(
                   replace(lower(expected_expression), 'public.', ''),
                   '\s+',
                   '',
                   'g'
               )
            THEN
                RAISE EXCEPTION
                    'RLS policy % on public.% does not have the expected ownership USING condition.',
                    policy_name, table_name;
            END IF;
        ELSE
            IF policy_check IS NULL
               OR policy_using IS NOT NULL
               OR regexp_replace(
                   replace(lower(policy_check), 'public.', ''),
                   '\s+',
                   '',
                   'g'
               ) <> regexp_replace(
                   replace(lower(expected_expression), 'public.', ''),
                   '\s+',
                   '',
                   'g'
               )
            THEN
                RAISE EXCEPTION
                    'RLS policy % on public.% does not have the expected ownership WITH CHECK condition.',
                    policy_name, table_name;
            END IF;
        END IF;
    END LOOP;

    SELECT string_agg(
        format('%I on public.%I (command %s)', policy.polname, relation.relname, policy.polcmd),
        ', '
        ORDER BY relation.relname, policy.polname
    )
    INTO unexpected_policies
    FROM pg_policy AS policy
    JOIN pg_class AS relation ON relation.oid = policy.polrelid
    JOIN pg_namespace AS namespace ON namespace.oid = relation.relnamespace
    WHERE namespace.nspname = 'public'
      AND relation.relname IN ('conversations', 'messages')
      AND policy.polpermissive
      AND policy.polcmd IN ('r', 'a', '*')
      AND NOT (
          (relation.relname = 'conversations' AND policy.polname IN (
              'conversations_select_own',
              'conversations_insert_own'
          ))
          OR
          (relation.relname = 'messages' AND policy.polname IN (
              'messages_select_own_conversations',
              'messages_insert_own_conversations'
          ))
      );

    IF unexpected_policies IS NOT NULL THEN
        RAISE EXCEPTION
            'Unexpected additional permissive SELECT/INSERT policies could broaden access: %.',
            unexpected_policies;
    END IF;

    FOREACH required_role IN ARRAY ARRAY['postgres', 'supabase_admin']
    LOOP
        IF NOT is_superuser THEN
            IF NOT pg_has_role(current_user, required_role, 'MEMBER') THEN
                RAISE EXCEPTION
                    'Executor % is not authorized to alter default privileges for role %.',
                    current_user, required_role;
            END IF;
        END IF;

        -- Schema-specific defaults are additive to global defaults. Do not
        -- proceed if global defaults would continue granting these roles
        -- access to future tables; changing those would affect other schemas.
        IF EXISTS (
            SELECT 1
            FROM pg_default_acl AS defaults
            CROSS JOIN LATERAL aclexplode(defaults.defaclacl) AS acl
            WHERE defaults.defaclrole = to_regrole(required_role)
              AND defaults.defaclnamespace = 0
              AND defaults.defaclobjtype = 'r'
              AND acl.grantee IN (
                  0,
                  to_regrole('anon'),
                  to_regrole('authenticated'),
                  to_regrole('service_role')
              )
        ) THEN
            RAISE EXCEPTION
                'Global table defaults for role % grant privileges to a client-facing role; reconcile them separately before this scoped migration.',
                required_role;
        END IF;
    END LOOP;
END
$preflight$;

REVOKE ALL PRIVILEGES
    ON TABLE public.conversations, public.messages
    FROM PUBLIC, anon, authenticated, service_role;

GRANT SELECT, INSERT
    ON TABLE public.conversations, public.messages
    TO authenticated;

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
    REVOKE ALL PRIVILEGES ON TABLES
    FROM PUBLIC, anon, authenticated, service_role;

ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public
    REVOKE ALL PRIVILEGES ON TABLES
    FROM PUBLIC, anon, authenticated, service_role;
