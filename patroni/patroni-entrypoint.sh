#!/usr/bin/env bash
set -euo pipefail

: "${PATRONI_NAME:?PATRONI_NAME is required}"
: "${PATRONI_CONNECT_ADDRESS:?PATRONI_CONNECT_ADDRESS is required}"
: "${DCS_HOSTS:=${PATRONI_ETCD_HOSTS:-}}"   # PATRONI_ETCD_HOSTS: legacy name
: "${DCS_HOSTS:?DCS_HOSTS is required (etcd host:port list)}"
: "${DCS_TYPE:=${PATRONI_DCS:-etcd3}}"       # PATRONI_DCS: legacy name
: "${PATRONI_NOFAILOVER:?PATRONI_NOFAILOVER is required}"
: "${PATRONI_RESTAPI_USERNAME:=}"
: "${PATRONI_RESTAPI_PASSWORD:=}"
: "${PATRONI_REPLICATION_PASSWORD:?PATRONI_REPLICATION_PASSWORD is required}"
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required}"
: "${POSTGRES_SHARED_BUFFERS:=1GB}"
: "${POSTGRES_EFFECTIVE_CACHE_SIZE:=3GB}"
: "${POSTGRES_MAX_CONNECTIONS:=150}"
: "${POSTGRES_WORK_MEM:=8MB}"
: "${POSTGRES_MAINTENANCE_WORK_MEM:=256MB}"
: "${POSTGRES_MAX_WAL_SIZE:=4GB}"
: "${POSTGRES_CLIENT_CIDR:=172.16.0.0/12}"
: "${POSTGRES_DOCKER_CIDR:=172.16.0.0/12}"
: "${PGBACKREST_STANZA:?PGBACKREST_STANZA is required}"
: "${PG_ARCHIVE_MODE:=on}"
case "$PG_ARCHIVE_MODE" in on|off) ;; *) echo "PG_ARCHIVE_MODE must be on or off" >&2; exit 1 ;; esac

# An empty repo host means "use the local repository from pgbackrest.conf".
# pgBackRest treats an empty PGBACKREST_* variable as an invalid value.
for v in PGBACKREST_REPO1_HOST PGBACKREST_REPO1_HOST_USER PGBACKREST_REPO1_HOST_PORT PGBACKREST_REPO1_PATH; do
  if [ -z "${!v:-}" ] || [ "${!v}" = "<host>" ]; then unset "$v"; fi
done
if [ -z "${PGBACKREST_REPO1_HOST:-}" ]; then
  unset PGBACKREST_REPO1_HOST_USER PGBACKREST_REPO1_HOST_PORT PGBACKREST_REPO1_PATH
fi

rm -f /tmp/patroni.yml

sed \
  -e "s|__PATRONI_NAME__|${PATRONI_NAME}|g" \
  -e "s|__PATRONI_CONNECT_ADDRESS__|${PATRONI_CONNECT_ADDRESS}|g" \
  -e "s|__PATRONI_DCS__|${DCS_TYPE}|g" \
  -e "s|__PATRONI_ETCD_HOSTS__|${DCS_HOSTS}|g" \
  -e "s|__PATRONI_NOFAILOVER__|${PATRONI_NOFAILOVER}|g" \
  -e "s|__POSTGRES_SHARED_BUFFERS__|${POSTGRES_SHARED_BUFFERS}|g" \
  -e "s|__POSTGRES_EFFECTIVE_CACHE_SIZE__|${POSTGRES_EFFECTIVE_CACHE_SIZE}|g" \
  -e "s|__POSTGRES_MAX_CONNECTIONS__|${POSTGRES_MAX_CONNECTIONS}|g" \
  -e "s|__POSTGRES_WORK_MEM__|${POSTGRES_WORK_MEM}|g" \
  -e "s|__POSTGRES_MAINTENANCE_WORK_MEM__|${POSTGRES_MAINTENANCE_WORK_MEM}|g" \
  -e "s|__POSTGRES_MAX_WAL_SIZE__|${POSTGRES_MAX_WAL_SIZE}|g" \
  -e "s|__POSTGRES_CLIENT_CIDR__|${POSTGRES_CLIENT_CIDR}|g" \
  -e "s|__POSTGRES_DOCKER_CIDR__|${POSTGRES_DOCKER_CIDR}|g" \
  -e "s|__PGBACKREST_STANZA__|${PGBACKREST_STANZA}|g" \
  -e "s|__PG_ARCHIVE_MODE__|${PG_ARCHIVE_MODE}|g" \
  /etc/patroni/patroni.yml.template > /tmp/patroni.yml

chmod 600 /tmp/patroni.yml

# Secrets are handed to Patroni through its own environment variables instead
# of being templated into YAML with sed: a password containing |, &, \, #, :
# or quotes would otherwise corrupt patroni.yml.
export PATRONI_SUPERUSER_PASSWORD="$POSTGRES_PASSWORD"
export PATRONI_REPLICATION_PASSWORD
if [ -n "$PATRONI_RESTAPI_USERNAME" ] && [ -n "$PATRONI_RESTAPI_PASSWORD" ]; then
  export PATRONI_RESTAPI_USERNAME PATRONI_RESTAPI_PASSWORD
elif [ -z "$PATRONI_RESTAPI_USERNAME" ] && [ -z "$PATRONI_RESTAPI_PASSWORD" ]; then
  unset PATRONI_RESTAPI_USERNAME PATRONI_RESTAPI_PASSWORD
else
  echo "Set both PATRONI_RESTAPI_USERNAME and PATRONI_RESTAPI_PASSWORD, or neither." >&2
  exit 1
fi

# Stage the read-only host-mounted etcd client key with postgres ownership and
# mode 0600. Never relax permissions on the bind-mounted private key.
TLS_SOURCE=/run/etcd-tls-source
TLS_DIR=/run/etcd-tls
for cert_file in ca.crt client.crt client.key; do
  [ -r "$TLS_SOURCE/$cert_file" ] || { echo "Missing etcd TLS file: $TLS_SOURCE/$cert_file" >&2; exit 1; }
done
install -d -o postgres -g postgres -m 700 "$TLS_DIR"
install -o postgres -g postgres -m 644 "$TLS_SOURCE/ca.crt" "$TLS_DIR/ca.crt"
install -o postgres -g postgres -m 644 "$TLS_SOURCE/client.crt" "$TLS_DIR/client.crt"
install -o postgres -g postgres -m 600 "$TLS_SOURCE/client.key" "$TLS_DIR/client.key"

# Fix ownership only if needed (avoid slow recursive chown on large data dirs)
DATA_DIR=/var/lib/postgresql/18/docker
if [ -d "$DATA_DIR" ]; then
  OWNER=$(stat -c '%U' "$DATA_DIR" 2>/dev/null || true)
  if [ "$OWNER" != "postgres" ]; then
    chown -R postgres:postgres "$DATA_DIR"
  fi
else
  mkdir -p "$DATA_DIR"
  chown postgres:postgres "$DATA_DIR"
fi

chown postgres:postgres /tmp/patroni.yml
chmod 700 "$DATA_DIR"

# pgBackRest local repository (bind-mounted ./backup). On a Linux host the
# directory belongs to the host user, not to postgres (uid 999 here), so
# archive-push would fail and WAL would pile up in pg_wal. Fix it once.
PGBR_REPO=/var/lib/pgbackrest
if [ -d "$PGBR_REPO" ] && [ "$(stat -c '%u' "$PGBR_REPO")" != "$(id -u postgres)" ]; then
  chown -R postgres:postgres "$PGBR_REPO" \
    || echo "WARNING: cannot chown $PGBR_REPO; run: sudo chown -R $(id -u postgres):$(id -g postgres) ./backup" >&2
fi

# pgBackRest SSH identity for a remote repository. Mounted read-only at
# /run/pgbackrest-ssh-source, then copied with the ownership and modes ssh
# insists on (a host-owned 0600 key is unreadable to postgres on Linux).
SSH_SOURCE=/run/pgbackrest-ssh-source
SSH_DIR=/var/lib/postgresql/.ssh
if [ -d "$SSH_SOURCE" ]; then
  install -d -o postgres -g postgres -m 700 "$SSH_DIR"
  for f in "$SSH_SOURCE"/*; do
    [ -f "$f" ] || continue
    case "$f" in
      *.pub|*/known_hosts|*/config) mode=644 ;;
      *) mode=600 ;;
    esac
    install -o postgres -g postgres -m "$mode" "$f" "$SSH_DIR/$(basename "$f")"
  done
fi

# Create Patroni log directory
mkdir -p /var/log/patroni
chown postgres:postgres /var/log/patroni

if [ -f "$DATA_DIR/pg_hba.conf" ] && ! grep -q '^# Patroni local replication rules$' "$DATA_DIR/pg_hba.conf"; then
  sed -i '/^host[[:space:]]\+all[[:space:]]\+all[[:space:]]\+127\.0\.0\.1\/32/i\
# Patroni local replication rules\
host replication replicator 127.0.0.1/32 scram-sha-256\
host replication replicator ::1/128 scram-sha-256' \
    /var/lib/postgresql/18/docker/pg_hba.conf
fi

# Patroni also reads PATRONI_* environment variables, which is why the compose
# files pass DCS_TYPE/DCS_HOSTS instead. If a legacy PATRONI_ETCD_HOSTS is set,
# drop it here. PATRONI_ETCD_HOSTS would
# create an extra "etcd" (v2, plain http) DCS section next to etcd3/https from
# the YAML, so Patroni would talk HTTP to the TLS-only etcd. It was only needed
# for templating above.
unset PATRONI_ETCD_HOSTS PATRONI_DCS

exec gosu postgres patroni /tmp/patroni.yml "$@"
