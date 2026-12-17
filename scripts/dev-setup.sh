#!/usr/bin/env bash
# dev-setup.sh - prepare and start a LOCAL development/test stack (not
# production). Safe to re-run: existing env files and certificates are kept.
#
#   scripts/dev-setup.sh [STACK] [--prepare | --reset]
#
# STACK (default: single-node)
#   single-node             PgBouncer -> HAProxy -> PostgreSQL (+ replica profile)
#   single-node-no-haproxy  PgBouncer -> PostgreSQL (same layout as single-node
#                           production); shares .env.single-node and volumes
#                           with single-node
#   two-member-ha           Primary + Standby + Witness on one machine
#
#   (no option)  prepare, check, then start the stack
#   --prepare    prepare and check only (no docker up)
#   --reset      stop the stack and DELETE its volumes (all its data), then exit
#
# The multi-host stacks (primary, standby, witness, monitoring, load-balancer)
# need real host addresses and are set up by hand: see deploy/README.md.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

stack=single-node mode=up
for arg in "$@"; do
  case "$arg" in
    --prepare|--reset) mode=$arg ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    single-node|single-node-no-haproxy|two-member-ha) stack=$arg ;;
    *) echo "Unknown argument: $arg (use --help)" >&2; exit 2 ;;
  esac
done

case "$stack" in
  single-node|single-node-no-haproxy)
    template=single-node
    wait_for=(postgres) ;;
  two-member-ha)
    template=two-member-ha
    wait_for=(postgres-primary postgres-standby) ;;
esac
# Naming rule: deploy/<name>.env.example -> .env.<name>
ENV_FILE=".env.$template"
COMPOSE_FILE="docker-compose.$stack.yml"
compose=(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE")

say() { printf '[dev-setup:%s] %s\n' "$stack" "$*"; }

if [ "$mode" = --reset ]; then
  [ -f "$ENV_FILE" ] || { say "$ENV_FILE not found; nothing to reset"; exit 0; }
  say "Stopping the stack and deleting its volumes (all its data)"
  "${compose[@]}" --profile replica down -v --remove-orphans
  exit 0
fi

command -v docker  >/dev/null || { echo "docker is required" >&2; exit 1; }
command -v openssl >/dev/null || { echo "openssl is required" >&2; exit 1; }

# 1. Env file with a random value for every CHANGE_ME.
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
  done < "deploy/$template.env.example" > "$ENV_FILE"
  umask 022
fi
chmod 600 "$ENV_FILE"

# 2. etcd mTLS identities (scripts/gen-etcd-certs.sh creates all of them:
#    etcd, etcd-primary, etcd-standby, etcd-witness, patroni, prometheus).
case "$template" in
  single-node)   members=(etcd) ;;
  two-member-ha) members=(etcd-primary etcd-standby etcd-witness) ;;
esac
need_certs=0
for m in "${members[@]}"; do
  for f in ca.crt server.crt server.key; do [ -s "tls/etcd/$m/$f" ] || need_certs=1; done
done
for f in patroni/ca.crt patroni/client.crt patroni/client.key \
         prometheus/client.crt prometheus/client.key ca/ca.crt; do
  [ -s "tls/etcd/$f" ] || need_certs=1
done
if [ "$need_certs" -eq 1 ]; then
  # When Docker starts a stack before the certificates exist, it creates
  # every missing bind-mount source as an empty ROOT-OWNED directory: the
  # parents tls/ and tls/etcd/, the member folders, even tls/etcd/ca/ca.crt.
  # Find any such path and say exactly how to fix it.
  blocked=()
  for d in tls tls/etcd tls/etcd/ca "${members[@]/#/tls/etcd/}" tls/etcd/patroni tls/etcd/prometheus; do
    if [ -e "$d" ] && { [ ! -d "$d" ] || [ ! -w "$d" ]; }; then blocked+=("$d"); fi
  done
  [ -d tls/etcd/ca/ca.crt ] && blocked+=("tls/etcd/ca/ca.crt (a directory, not a file)")
  if [ "${#blocked[@]}" -gt 0 ]; then
    echo "Cannot write the etcd certificates; these paths were probably created by Docker:" >&2
    printf '  %s\n' "${blocked[@]}" >&2
    if [ -z "$(find tls -type f 2>/dev/null | head -n 1)" ]; then
      echo "tls/ holds no files (only empty folders), so it is safe to remove. Run, then re-run this script:" >&2
      echo "  sudo rm -rf tls" >&2
    else
      echo "tls/ contains files. Keep them and take ownership back, then re-run this script:" >&2
      echo "  sudo chown -R $(id -u):$(id -g) tls" >&2
      echo "(If tls/etcd/ca/ca.crt is a directory, remove it: sudo rm -rf tls/etcd/ca/ca.crt)" >&2
    fi
    exit 1
  fi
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
say "Starting (the first build can take a few minutes)"
"${compose[@]}" up -d --build --remove-orphans

for svc in "${wait_for[@]}"; do
  say "Waiting for $svc to become healthy"
  status=
  for _ in $(seq 1 90); do
    status=$("${compose[@]}" ps --format '{{.Health}}' "$svc" 2>/dev/null || true)
    [ "$status" = healthy ] && break
    sleep 2
  done
  if [ "$status" != healthy ]; then
    "${compose[@]}" ps
    echo "$svc is not healthy yet; check: ${compose[*]} logs $svc" >&2
    exit 1
  fi
done
"${compose[@]}" ps

# Read connection values back from the env file (it is not sourced: values
# are not shell-quoted).
get() { grep -E "^$1=" "$ENV_FILE" | tail -n 1 | cut -d= -f2-; }
db=$(get POSTGRES_DB); db=${db:-appdb}
pg_service=${wait_for[0]}

echo
echo "Stack is up. Passwords are in $ENV_FILE."
echo "  App (via PgBouncer):  postgresql://appuser:<APP_USER_PASSWORD>@127.0.0.1:$(get PGBOUNCER_PORT)/$db"
case "$stack" in
  two-member-ha)
    echo "  HAProxy write/read:   127.0.0.1:$(get HAPROXY_WRITE_PORT) / 127.0.0.1:$(get HAPROXY_READ_PORT)"
    echo "  HAProxy stats:        http://127.0.0.1:$(get HAPROXY_STATS_PORT)  ($(get HAPROXY_STATS_USERNAME) / HAPROXY_STATS_PASSWORD)" ;;
  single-node)
    echo "  Superuser (direct):   postgresql://postgres:<POSTGRES_PASSWORD>@127.0.0.1:$(get POSTGRES_PORT)/$db"
    echo "  HAProxy write/read:   127.0.0.1:$(get HAPROXY_WRITE_PORT) / 127.0.0.1:$(get HAPROXY_READ_PORT)" ;;
  single-node-no-haproxy)
    echo "  Superuser (direct):   postgresql://postgres:<POSTGRES_PASSWORD>@127.0.0.1:$(get POSTGRES_PORT)/$db" ;;
esac
echo "  Grafana:              http://127.0.0.1:$(get GRAFANA_PORT)  (admin / GRAFANA_ADMIN_PASSWORD)"
echo "  Prometheus:           http://127.0.0.1:$(get PROMETHEUS_PORT)"
echo
echo "  psql:     ${compose[*]} exec $pg_service psql -U postgres -d $db"
echo "  Cluster:  ${compose[*]} exec $pg_service patronictl -c /tmp/patroni.yml list"
echo "  Stop:     ${compose[*]} down        (keeps data)"
echo "  Wipe:     scripts/dev-setup.sh $stack --reset   (deletes data)"
