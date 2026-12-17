#!/usr/bin/env bash
# dev-setup.sh - prepare and start the single-node LAB stack for development
# and testing (not production). Safe to re-run: existing files are kept.
#
#   scripts/dev-setup.sh              prepare, check, then start the stack
#   scripts/dev-setup.sh --prepare    prepare and check only (no docker up)
#   scripts/dev-setup.sh --reset      stop the stack and DELETE its volumes
#                                     (all lab data), then exit
#
# Environment: ENV_FILE (default .env.single-node),
#              COMPOSE_FILE (default docker-compose.single-node.yml)
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
ENV_FILE=${ENV_FILE:-.env.single-node}
COMPOSE_FILE=${COMPOSE_FILE:-docker-compose.single-node.yml}
compose=(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE")
mode=${1:-up}

say() { printf '[dev-setup] %s\n' "$*"; }

case "$mode" in
  up|--prepare) ;;
  --reset)
    [ -f "$ENV_FILE" ] || { say "$ENV_FILE not found; nothing to reset"; exit 0; }
    say "Stopping the lab and deleting its volumes (all lab data)"
    "${compose[@]}" --profile replica down -v --remove-orphans
    exit 0 ;;
  -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
  *) echo "Unknown option: $mode (use --help)" >&2; exit 2 ;;
esac

command -v docker  >/dev/null || { echo "docker is required" >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl is required" >&2; exit 1; }

# 1. Environment file with a random value for every CHANGE_ME.
if [ -f "$ENV_FILE" ]; then
  say "Keeping existing $ENV_FILE"
else
  say "Creating $ENV_FILE with random passwords"
  umask 077
  while IFS= read -r line || [ -n "$line" ]; do
    while [[ "$line" == *CHANGE_ME* ]]; do
      line=${line/CHANGE_ME/$(openssl rand -hex 24)}
    done
    printf '%s\n' "$line"
  done < deploy/single-node.env.example > "$ENV_FILE"
  umask 022
fi
chmod 600 "$ENV_FILE"

# 2. etcd mTLS identities. A folder Docker created on an earlier failed start
#    is empty (and often root-owned): report it instead of failing later.
need_certs=0
for f in etcd/ca.crt etcd/server.crt etcd/server.key \
         patroni/ca.crt patroni/client.crt patroni/client.key \
         prometheus/client.crt prometheus/client.key ca/ca.crt; do
  [ -s "tls/etcd/$f" ] || need_certs=1
done
if [ "$need_certs" -eq 1 ]; then
  for d in tls/etcd/etcd tls/etcd/patroni tls/etcd/prometheus; do
    if [ -d "$d" ] && [ ! -w "$d" ]; then
      echo "$d exists but is not writable (Docker created it on a failed start)." >&2
      echo "Remove it and re-run: sudo rm -rf $d" >&2
      exit 1
    fi
  done
  say "Generating etcd TLS certificates in tls/etcd"
  bash scripts/gen-etcd-certs.sh >/dev/null 2>&1 \
    || { echo "scripts/gen-etcd-certs.sh failed; run it directly to see why" >&2; exit 1; }
else
  say "Keeping existing etcd TLS certificates"
fi

# 3. Bind-mount sources. If they are missing Docker creates DIRECTORIES in
#    their place, which breaks pgBackRest (known_hosts must be a file).
mkdir -p backup pgbackrest/ssh
if [ -d pgbackrest/known_hosts ]; then
  echo "pgbackrest/known_hosts is a directory (Docker created it); remove it and re-run:" >&2
  echo "  sudo rm -rf pgbackrest/known_hosts" >&2
  exit 1
fi
[ -e pgbackrest/known_hosts ] || touch pgbackrest/known_hosts

# 4. Validate the env file against the Compose file.
scripts/check-env.sh "$ENV_FILE" "$COMPOSE_FILE"

if [ "$mode" = --prepare ]; then
  say "Prepared. Start with: ${compose[*]} up -d --build"
  exit 0
fi

# 5. Start and wait for PostgreSQL.
say "Starting the lab (first build can take a few minutes)"
"${compose[@]}" up -d --build --remove-orphans

say "Waiting for postgres to become healthy"
for _ in $(seq 1 90); do
  status=$("${compose[@]}" ps --format '{{.Health}}' postgres 2>/dev/null || true)
  [ "$status" = healthy ] && break
  sleep 2
done
"${compose[@]}" ps
if [ "${status:-}" != healthy ]; then
  echo "postgres is not healthy yet; check: ${compose[*]} logs postgres etcd" >&2
  exit 1
fi

# Read connection values back from the env file (it is not sourced: values
# are not shell-quoted).
get() { grep -E "^$1=" "$ENV_FILE" | tail -n 1 | cut -d= -f2-; }
db=$(get POSTGRES_DB); db=${db:-appdb}
cat <<EOF

Lab is up. Connection details (passwords are in $ENV_FILE):
  App (via PgBouncer):  postgresql://appuser:<APP_USER_PASSWORD>@127.0.0.1:$(get PGBOUNCER_PORT)/$db
  Superuser (direct):   postgresql://postgres:<POSTGRES_PASSWORD>@127.0.0.1:$(get POSTGRES_PORT)/$db
  Grafana:              http://127.0.0.1:$(get GRAFANA_PORT)  (admin / GRAFANA_ADMIN_PASSWORD)
  Prometheus:           http://127.0.0.1:$(get PROMETHEUS_PORT)

  psql shell:  ${compose[*]} exec postgres psql -U postgres -d $db
  Cluster:     ${compose[*]} exec postgres patronictl -c /tmp/patroni.yml list
  Stop:        ${compose[*]} down          (keeps data)
  Wipe:        scripts/dev-setup.sh --reset (deletes lab data)
EOF
