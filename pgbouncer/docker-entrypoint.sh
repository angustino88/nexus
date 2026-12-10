#!/bin/sh
# ---------------------------------------------------------------------------
# Generates /etc/pgbouncer/userlist.txt from environment variables at
# container start, then execs pgbouncer. Keeping this out of the image
# avoids baking credentials into a layer.
# ---------------------------------------------------------------------------
set -eu

: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"
: "${APP_USER_PASSWORD:?APP_USER_PASSWORD is required}"
: "${PGBOUNCER_BACKEND_HOST:?PGBOUNCER_BACKEND_HOST is required}"
: "${PGBOUNCER_ADMIN_PASSWORD:?PGBOUNCER_ADMIN_PASSWORD is required}"
: "${PGBOUNCER_MAX_CLIENT_CONN:=1000}"
: "${PGBOUNCER_DEFAULT_POOL_SIZE:=25}"
: "${PGBOUNCER_RESERVE_POOL_SIZE:=5}"

USERLIST=/etc/pgbouncer/userlist.txt

# userlist.txt line: "user" "password", with a literal " written as "".
entry() {
  printf '"%s" "%s"\n' "$1" "$(printf '%s' "$2" | sed 's/"/""/g')"
}

{
  entry postgres "${POSTGRES_PASSWORD}"
  entry appuser "${APP_USER_PASSWORD}"
  entry pgbouncer_admin "${PGBOUNCER_ADMIN_PASSWORD}"

  if [ -n "${PGBOUNCER_AUTH_PASSWORD:-}" ]; then
    entry pgbouncer_auth "${PGBOUNCER_AUTH_PASSWORD}"
  fi

  if [ -n "${PGBOUNCER_EXPORTER_PASSWORD:-}" ]; then
    entry pgbouncer_exporter "${PGBOUNCER_EXPORTER_PASSWORD}"
  fi
} > "${USERLIST}"

chmod 600 "${USERLIST}"

CONFIG_FILE=/tmp/pgbouncer.ini
sed \
  -e "s|\${PGBOUNCER_BACKEND_HOST}|${PGBOUNCER_BACKEND_HOST}|g" \
  -e "s|\${PGBOUNCER_MAX_CLIENT_CONN}|${PGBOUNCER_MAX_CLIENT_CONN}|g" \
  -e "s|\${PGBOUNCER_DEFAULT_POOL_SIZE}|${PGBOUNCER_DEFAULT_POOL_SIZE}|g" \
  -e "s|\${PGBOUNCER_RESERVE_POOL_SIZE}|${PGBOUNCER_RESERVE_POOL_SIZE}|g" \
  /etc/pgbouncer/pgbouncer.ini > "${CONFIG_FILE}"

# auth_query: any Postgres login role works through PgBouncer without being
# listed in userlist.txt. Users that are in userlist.txt are still checked
# there first.
if [ -n "${PGBOUNCER_AUTH_PASSWORD:-}" ]; then
  {
    printf '\n'
    printf 'auth_user = pgbouncer_auth\n'
    printf 'auth_dbname = postgres\n'
    printf 'auth_query = SELECT usename, passwd FROM pgbouncer.get_auth($1)\n'
  } >> "${CONFIG_FILE}"
fi
chmod 600 "${CONFIG_FILE}"

exec pgbouncer "${CONFIG_FILE}"
