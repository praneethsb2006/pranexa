-- C2.5C forward migration B: lifecycle guard backfill and completeness verification.

DO $backfill_preflight$
BEGIN
    IF to_regclass('private.user_lifecycle_guards') IS NULL THEN
        RAISE EXCEPTION
            'Lifecycle guard backfill failed: migration A has not installed the guard table.';
    END IF;

    IF to_regprocedure(
           'private._assert_chat_lifecycle_active(uuid)'
       ) IS NULL
       OR NOT EXISTS (
           SELECT 1
           FROM pg_catalog.pg_trigger AS trigger_row
           WHERE trigger_row.tgrelid = 'auth.users'::pg_catalog.regclass
             AND NOT trigger_row.tgisinternal
             AND trigger_row.tgname =
                 'auth_user_lifecycle_guard_after_insert'
       )
    THEN
        RAISE EXCEPTION
            'Lifecycle guard backfill failed: migration A has not installed the guard infrastructure.';
    END IF;
END
$backfill_preflight$;

SELECT pg_catalog.pg_advisory_xact_lock(721045019834221);

INSERT INTO private.user_lifecycle_guards (
    user_id,
    lifecycle_state,
    deletion_started_at
)
SELECT
    auth_user.id,
    'active',
    NULL
FROM auth.users AS auth_user
LEFT JOIN private.user_lifecycle_guards AS guard
  ON guard.user_id = auth_user.id
WHERE guard.user_id IS NULL
ON CONFLICT (user_id) DO NOTHING;

DO $guard_backfill_verification$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM auth.users AS auth_user
        LEFT JOIN private.user_lifecycle_guards AS guard
          ON guard.user_id = auth_user.id
        WHERE guard.user_id IS NULL
    ) THEN
        RAISE EXCEPTION
            'Lifecycle guard backfill verification failed: missing guard row.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM private.user_lifecycle_guards AS guard
        LEFT JOIN auth.users AS auth_user
          ON auth_user.id = guard.user_id
        WHERE auth_user.id IS NULL
    ) THEN
        RAISE EXCEPTION
            'Lifecycle guard backfill verification failed: orphan guard row.';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM private.user_lifecycle_guards AS guard
        WHERE NOT (
            (
                guard.lifecycle_state = 'active'
                AND guard.deletion_started_at IS NULL
            )
            OR
            (
                guard.lifecycle_state = 'deleting'
                AND guard.deletion_started_at IS NOT NULL
            )
        )
    ) THEN
        RAISE EXCEPTION
            'Lifecycle guard backfill verification failed: invalid guard state.';
    END IF;
END
$guard_backfill_verification$;
