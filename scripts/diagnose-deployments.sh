#!/usr/bin/env bash
# diagnose-deployments.sh - diagnostics for the non-local Compose modes.
# Usage:
#   ./scripts/diagnose-deployments.sh root
#   ./scripts/diagnose-deployments.sh direct   # single node without HAProxy
#   ./scripts/diagnose-deployments.sh ha
#   ./scripts/diagnose-deployments.sh witness
#   ./scripts/diagnose-deployments.sh monitoring
# For a stack created with `docker compose -p <project>`, set:
#   COMPOSE_PROJECT=<project> ./scripts/diagnose-deployments.sh <mode>
set -uo pipefail

MODE="${1:-root}"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-}"

COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"

case "$MODE" in
  root)       COMPOSE_FILE=docker-compose.single-node.yml;;
  direct)     COMPOSE_FILE=docker-compose.single-node-no-haproxy.yml;;
  ha)         COMPOSE_FILE=docker-compose.database-host.yml;;
  witness)    COMPOSE_FILE=docker-compose.witness.yml;;
  monitoring) COMPOSE_FILE=docker-compose.monitoring.yml;;
  *) printf 'Usage: %s {root|direct|ha|witness|monitoring}\n' "$0"; exit 2;;
esac

if [ -z "$ENV_FILE" ]; then
  case "$MODE" in
    root|direct) [ -f "$ROOT_DIR/.env.single-node" ] && ENV_FILE="$ROOT_DIR/.env.single-node" || true;;
    monitoring) [ -f "$ROOT_DIR/.env.monitoring" ] && ENV_FILE="$ROOT_DIR/.env.monitoring" || true;;
    witness)    [ -f "$ROOT_DIR/.env.witness" ] && ENV_FILE="$ROOT_DIR/.env.witness" || true;;
    ha)
      # One database host holds either .env.primary or .env.standby.
      for f in .env.primary .env.standby; do
        if [ -f "$ROOT_DIR/$f" ]; then ENV_FILE="$ROOT_DIR/$f"; break; fi
      done
      if [ -f "$ROOT_DIR/.env.primary" ] && [ -f "$ROOT_DIR/.env.standby" ]; then
        echo "Both .env.primary and .env.standby exist; using .env.primary (set ENV_FILE to choose)" >&2
      fi;;
  esac
fi
if [ -z "$ENV_FILE" ] && [ -f "$ROOT_DIR/.env" ]; then
  # Older layout: a bare .env on each host. Rename it to .env.<template-name>.
  echo "Using legacy $ROOT_DIR/.env; rename it to .env.<template-name> (see deploy/README.md)" >&2
  ENV_FILE="$ROOT_DIR/.env"
fi

COMPOSE=(docker compose)
if [ -n "$COMPOSE_PROJECT" ]; then
  COMPOSE+=(-p "$COMPOSE_PROJECT")
fi
COMPOSE+=(-f "$ROOT_DIR/$COMPOSE_FILE")
if [ -n "$ENV_FILE" ]; then
  COMPOSE+=(--env-file "$ENV_FILE")
fi

PASS=0
WARN=0
FAIL=0

pass() { printf '[PASS] %s\n' "$1"; PASS=$((PASS + 1)); }
warn() { printf '[WARN] %s\n' "$1"; WARN=$((WARN + 1)); }
fail() { printf '[FAIL] %s\n' "$1"; FAIL=$((FAIL + 1)); }

check_service() {
  local service="$1"
  local container
  container=$("${COMPOSE[@]}" ps -q "$service" 2>/dev/null || true)
  if [ -z "$container" ]; then
    fail "$service is not running"
  elif [ "$(docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null)" = running ]; then
    pass "$service is running"
  else
    fail "$service is not running"
  fi
}

exec_service() {
  local service="$1"
  shift
  "${COMPOSE[@]}" exec -T "$service" "$@"
}

# The etcd image is distroless (no env, no shell): pass etcdctl flags directly.
check_etcd() {
  local label="$1" endpoint="$2"
  # MSYS2_ARG_CONV_EXCL: stop Git Bash on Windows from rewriting these
  # container paths into C:/... (no effect on Linux).
  if MSYS2_ARG_CONV_EXCL='/usr/local/bin/;--cacert=;--cert=;--key=' \
      exec_service etcd /usr/local/bin/etcdctl --endpoints="$endpoint" \
      --cacert=/etc/etcd/tls/ca.crt --cert=/etc/etcd/tls/server.crt \
      --key=/etc/etcd/tls/server.key --command-timeout=5s endpoint health >/dev/null 2>&1; then
    pass "$label is healthy"
  else
    fail "$label is unhealthy"
  fi
}

# check_ready <label> <service to exec in> <target host> <target port>
# pg_isready only exists in the postgres image, so PgBouncer and HAProxy are
# probed from the postgres container over the Compose network.
check_ready() {
  local label="$1" service="$2" host="$3" port="$4"
  local result
  result=$(exec_service "$service" pg_isready -h "$host" -p "$port" -U postgres -d postgres 2>&1 || true)
  if [[ "$result" == *'accepting connections'* ]]; then pass "$label accepts connections"; else fail "$label unavailable: $result"; fi
}

# Published host:port of a service. Production ports are bound to
# HOST_BIND_ADDRESS, not to loopback, so use the address Compose reports.
published_address() {
  local address
  address=$("${COMPOSE[@]}" port "$1" "$2" 2>/dev/null | head -n 1)
  printf '%s' "${address/#0.0.0.0:/127.0.0.1:}"
}

check_published_port() {
  local label="$1" service="$2" container_port="$3"
  local address
  address=$(published_address "$service" "$container_port")
  if [ -n "$address" ] && (exec 3<>"/dev/tcp/${address%:*}/${address##*:}") 2>/dev/null; then
    pass "$label is listening on $address"
  else
    fail "$label is unavailable on the published port"
  fi
}

check_published_http() {
  local label="$1" service="$2" container_port="$3" path="$4"
  local address
  address=$(published_address "$service" "$container_port")
  if [ -n "$address" ] && curl --noproxy '*' -fsS --max-time 5 "http://$address$path" >/dev/null 2>&1; then
    pass "$label is available on $address"
  else
    fail "$label is unavailable on the published port"
  fi
}

printf 'Compose mode: %s (%s)\n' "$MODE" "$COMPOSE_FILE"
printf '\n== Compose status ==\n'
"${COMPOSE[@]}" ps || fail 'Could not read Compose status'

printf '\n== Services ==\n'
case "$MODE" in
  root)
    services=(etcd postgres haproxy pgbouncer)
    ;;
  direct)
    services=(etcd postgres pgbouncer)
    ;;
  ha)
    services=(etcd postgres haproxy pgbouncer)
    ;;
  witness)
    services=(etcd)
    ;;
  monitoring)
    services=(prometheus grafana)
    ;;
esac
for service in "${services[@]}"; do check_service "$service"; done

printf '\n== Service checks ==\n'
case "$MODE" in
  root)
    check_etcd 'etcd' https://127.0.0.1:2379
    check_ready 'PostgreSQL' postgres postgres 5432
    check_ready 'HAProxy write path' postgres haproxy 5432
    check_ready 'HAProxy read path' postgres haproxy 5433
    check_ready 'PgBouncer' postgres pgbouncer 6432
    ;;
  direct)
    check_etcd 'etcd' https://127.0.0.1:2379
    check_ready 'PostgreSQL' postgres postgres 5432
    check_ready 'PgBouncer' postgres pgbouncer 6432
    ;;
  ha)
    check_etcd 'etcd' https://127.0.0.1:2379
    check_ready 'PostgreSQL' postgres postgres 5432
    check_published_port 'HAProxy write path' haproxy 5432
    check_published_port 'HAProxy read path' haproxy 5433
    check_published_port 'PgBouncer' pgbouncer 6432
    ;;
  witness)
    check_etcd 'Witness etcd' https://127.0.0.1:2379
    ;;
  monitoring)
    check_published_http 'Prometheus' prometheus 9090 /-/ready
    check_published_http 'Grafana' grafana 3000 /api/health
    ;;
esac

printf '\n== Summary ==\nPASS=%s WARN=%s FAIL=%s\n' "$PASS" "$WARN" "$FAIL"
if [ "$FAIL" -gt 0 ]; then exit 1; fi
if [ "$WARN" -gt 0 ]; then exit 2; fi
