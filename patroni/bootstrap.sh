#!/usr/bin/env bash
set -euo pipefail

psql=(psql --username=postgres --dbname=postgres --set=ON_ERROR_STOP=1)

# Application database name (POSTGRES_DB in the .env file). Restricted to a
# plain lower-case identifier so it never needs quoting in clients or URLs.
APP_DB="${POSTGRES_DB:-appdb}"
if ! [[ "$APP_DB" =~ ^[a-z_][a-z0-9_]{0,62}$ ]] || [ "$APP_DB" = postgres ]; then
  echo "POSTGRES_DB must match ^[a-z_][a-z0-9_]*$ and must not be 'postgres' (got '$APP_DB')" >&2
  exit 1
fi

# Passwords travel as psql variables and are quoted with format(%L), so a
# quote or backslash in them cannot break (or inject into) the SQL.
"${psql[@]}" \
  -v app_pw="${APP_USER_PASSWORD}" \
  -v exporter_pw="${PG_EXPORTER_PASSWORD}" \
  -v app_db="${APP_DB}" <<'SQL'
-- Extensions
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_buffercache;

-- Application role hierarchy
SELECT 'CREATE ROLE app_role NOLOGIN'
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_role')
\gexec
SELECT 'CREATE ROLE app_readonly NOLOGIN'
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'app_readonly')
\gexec
SELECT format('CREATE ROLE appuser LOGIN PASSWORD %L CONNECTION LIMIT 100', :'app_pw')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'appuser')
\gexec
SELECT format('ALTER ROLE appuser PASSWORD %L', :'app_pw')
\gexec
SELECT format('CREATE ROLE postgres_exporter LOGIN PASSWORD %L', :'exporter_pw')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'postgres_exporter')
\gexec
SELECT format('ALTER ROLE postgres_exporter PASSWORD %L', :'exporter_pw')
\gexec

-- Grant role memberships
GRANT app_role TO appuser;
GRANT app_readonly TO appuser;

-- Application database (idempotent)
SELECT format('CREATE DATABASE %I OWNER app_role', :'app_db')
  WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'app_db')
\gexec

-- Connect to the application database for schema setup
\connect :"app_db"

CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

CREATE SCHEMA IF NOT EXISTS app AUTHORIZATION app_role;

-- Read-write privileges for app_role members
GRANT USAGE ON SCHEMA app TO app_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA app TO app_role;
GRANT USAGE, SELECT, UPDATE ON ALL SEQUENCES IN SCHEMA app TO app_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO app_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app
  GRANT USAGE, SELECT, UPDATE ON SEQUENCES TO app_role;

-- Read-only role for replicas / analytics
GRANT USAGE ON SCHEMA app TO app_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA app TO app_readonly;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA app
  GRANT SELECT ON TABLES TO app_readonly;

-- Default privileges apply per creating role. The application (appuser) creates
-- its own tables, in app or public, so cover it as well as app_role; otherwise
-- app_readonly cannot read anything the application created.
ALTER DEFAULT PRIVILEGES FOR ROLE appuser, app_role
  GRANT SELECT ON TABLES TO app_readonly;

-- Monitoring
GRANT pg_monitor TO postgres_exporter;

-- Revoke public schema usage from PUBLIC (PG18 best practice)
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SQL

# PgBouncer auth_query support: PgBouncer logs in as pgbouncer_auth and calls
# pgbouncer.get_auth() to fetch a user's SCRAM secret, so new roles work
# through PgBouncer without editing userlist.txt. Enabled when
# PGBOUNCER_AUTH_PASSWORD is set.
if [ -n "${PGBOUNCER_AUTH_PASSWORD:-}" ]; then
  "${psql[@]}" -v auth_pw="${PGBOUNCER_AUTH_PASSWORD}" <<'SQL'
SELECT format('CREATE ROLE pgbouncer_auth LOGIN PASSWORD %L', :'auth_pw')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pgbouncer_auth')
\gexec
SELECT format('ALTER ROLE pgbouncer_auth LOGIN PASSWORD %L', :'auth_pw')
\gexec

CREATE SCHEMA IF NOT EXISTS pgbouncer AUTHORIZATION postgres;
CREATE OR REPLACE FUNCTION pgbouncer.get_auth(p_usename text)
RETURNS TABLE (usename name, passwd text)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT rolname, rolpassword
  FROM pg_authid
  WHERE rolname = p_usename
    AND rolcanlogin
    AND (rolvaliduntil IS NULL OR rolvaliduntil > now());
$$;
REVOKE ALL ON SCHEMA pgbouncer FROM PUBLIC;
REVOKE ALL ON FUNCTION pgbouncer.get_auth(text) FROM PUBLIC;
GRANT USAGE ON SCHEMA pgbouncer TO pgbouncer_auth;
GRANT EXECUTE ON FUNCTION pgbouncer.get_auth(text) TO pgbouncer_auth;
SQL
fi
