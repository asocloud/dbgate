\set ON_ERROR_STOP on

BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
    IF current_database() <> 'aso_datastore' THEN
        RAISE EXCEPTION 'Connect to aso_datastore before provisioning DbGate';
    END IF;
    IF (SELECT rolsuper FROM pg_roles WHERE rolname = current_user) THEN
        RAISE EXCEPTION 'Provision DbGate with a non-superuser DBA role';
    END IF;
END $$;

CREATE ROLE dbgate_user NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOREPLICATION NOBYPASSRLS;
SET LOCAL password_encryption = 'scram-sha-256';
\password dbgate_user

GRANT dbgate_user TO CURRENT_USER WITH INHERIT FALSE, SET TRUE;
CREATE SCHEMA staging AUTHORIZATION dbgate_user;

GRANT CONNECT ON DATABASE aso_datastore TO dbgate_user;
GRANT USAGE ON SCHEMA public TO dbgate_user;
GRANT SELECT ON public.tenants, public.projects, public.project_imports, public.datasets, public.dataset_versions
    TO dbgate_user;

CREATE POLICY dbgate_reporting_select ON public.projects FOR SELECT TO dbgate_user USING (true);
CREATE POLICY dbgate_reporting_select ON public.project_imports FOR SELECT TO dbgate_user USING (true);
CREATE POLICY dbgate_reporting_select ON public.datasets FOR SELECT TO dbgate_user USING (true);
CREATE POLICY dbgate_reporting_select ON public.dataset_versions FOR SELECT TO dbgate_user USING (true);

ALTER ROLE dbgate_user IN DATABASE aso_datastore SET search_path = staging, public;
ALTER ROLE dbgate_user LOGIN;

SET LOCAL ROLE dbgate_user;
\ir verify.sql
RESET ROLE;
REVOKE dbgate_user FROM CURRENT_USER GRANTED BY CURRENT_USER;

COMMIT;
