\set ON_ERROR_STOP on

DO $$
DECLARE
    probe text := format('dbgate_access_probe_%s', pg_backend_pid());
BEGIN
    IF current_user <> 'dbgate_user' OR current_database() <> 'aso_datastore' THEN
        RAISE EXCEPTION 'Run this check as dbgate_user in aso_datastore';
    END IF;

    IF EXISTS (SELECT FROM pg_roles WHERE rolname = current_user AND
        (rolsuper OR rolcreatedb OR rolcreaterole OR rolinherit OR rolreplication OR rolbypassrls OR NOT rolcanlogin))
        OR EXISTS (SELECT FROM pg_auth_members WHERE member = current_user::regrole)
        OR has_database_privilege(current_database(), 'CREATE,TEMPORARY')
        OR NOT EXISTS (SELECT FROM pg_namespace WHERE nspname = 'staging' AND nspowner = current_user::regrole)
        OR EXISTS (SELECT FROM pg_namespace WHERE nspname <> 'staging' AND has_schema_privilege(oid, 'CREATE'))
    THEN
        RAISE EXCEPTION 'DbGate needs staging ownership with no elevated role, database, or other schema privileges';
    END IF;

    IF EXISTS (
        SELECT FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
        -- PostgreSQL lets users update their own session settings through this system view.
        WHERE n.nspname <> 'staging' AND c.oid <> 'pg_catalog.pg_settings'::regclass AND (
            (c.relkind IN ('r', 'p', 'v', 'm', 'f') AND (
                has_table_privilege(c.oid, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
                OR CASE WHEN current_setting('server_version_num')::int >= 170000
                    THEN has_table_privilege(c.oid, 'MAINTAIN') ELSE false END
                OR has_any_column_privilege(c.oid, 'INSERT,UPDATE,REFERENCES')
            )) OR (c.relkind = 'S' AND has_sequence_privilege(c.oid, 'USAGE,UPDATE'))
        )
    ) OR EXISTS (
        SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'staging') AND p.prosecdef
            AND has_schema_privilege(n.oid, 'USAGE') AND has_function_privilege(p.oid, 'EXECUTE')
    ) THEN
        RAISE EXCEPTION 'DbGate can write production objects or execute a privileged routine';
    END IF;

    IF has_schema_privilege('operator_auth', 'USAGE')
        OR has_any_column_privilege('public.api_tokens', 'SELECT')
        OR has_any_column_privilege('public.project_upload_links', 'SELECT')
        OR has_any_column_privilege('public.admin_audit', 'SELECT')
    THEN
        RAISE EXCEPTION 'DbGate can access authentication, credential, or audit data';
    END IF;

    PERFORM * FROM public.tenants LIMIT 1;
    PERFORM * FROM public.projects LIMIT 1;
    PERFORM * FROM public.project_imports LIMIT 1;
    PERFORM * FROM public.datasets LIMIT 1;
    PERFORM * FROM public.dataset_versions LIMIT 1;

    EXECUTE format('CREATE TABLE staging.%I (value integer)', probe);
    EXECUTE format('INSERT INTO staging.%I VALUES (1)', probe);
    EXECUTE format('UPDATE staging.%I SET value = 2', probe);
    EXECUTE format('DROP TABLE staging.%I', probe);

    BEGIN
        EXECUTE format('CREATE TABLE public.%I (value integer)', probe);
        RAISE EXCEPTION 'DbGate unexpectedly created a table in public';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;

    BEGIN
        UPDATE public.projects SET status = status WHERE false;
        RAISE EXCEPTION 'DbGate unexpectedly updated public.projects';
    EXCEPTION WHEN insufficient_privilege THEN NULL;
    END;
END $$;
