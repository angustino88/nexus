#!/usr/bin/env bash
# diagnose-two-member-ha.sh - diagnostic checks for the local PostgreSQL HA stack.
# Run from the repository root:
#   ./scripts/diagnose-two-member-ha.sh
# If the stack was created with `docker compose -p <project>`, use:
#   COMPOSE_PROJECT=<project> ./scripts/diagnose-two-member-ha.sh
set -uo pipefail

COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.two-member-ha.yml}"
PROJECT_DIR="${PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ENV_FILE="${ENV_FILE:-}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"
if [ -z "$ENV_FILE" ] && [ -f "$PROJECT_DIR/.env.two-member-ha" ]; then
  ENV_FILE="$PROJECT_DIR/.env.two-member-ha"
fi
COMPOSE=(docker compose)
if [ -n "$COMPOSE_PROJECT" ]; then
  COMPOSE+=(-p "$COMPOSE_PROJECT")
fi
COMPOSE+=(-f "${PROJECT_DIR}/${COMPOSE_FILE}")
if [ -n "$ENV_FILE" ]; then
  COMPOSE+=(--env-file "$ENV_FILE")
fi

PASS=0
WARN=0
FAIL=0

section() {
  printf '\n== %s ==\n' "$1"
}

pass() {
  printf '[PASS] %s\n' "$1"
  PASS=$((PASS + 1))
}

warn() {
  printf '[WARN] %s\n' "$1"
  WARN=$((WARN + 1))
}

fail() {
  printf '[FAIL] %s\n' "$1"
  FAIL=$((FAIL + 1))
}

service_running() {
  local service="$1"
  local container status health
  container=$("${COMPOSE[@]}" ps -q "$service" 2>/dev/null || true)
  if [ -z "$container" ]; then
    fail "$service has no container"
    return
  fi
  status=$(docker inspect -f '{{.State.Status}}' "$container" 2>/dev/null || true)
  health=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}no-healthcheck{{end}}' "$container" 2>/dev/null || true)
  if [ "$status" = running ] && [ "$health" != unhealthy ]; then
    pass "$service is $status ($health)"
  else
    fail "$service is $status ($health)"
  fi
}

psql_node() {
  local service="$1"
  shift
  "${COMPOSE[@]}" exec -T --user postgres "$service" \
    /usr/lib/postgresql/18/bin/psql -X -v ON_ERROR_STOP=1 -At -d postgres "$@"
}

exec_service() {
  local service="$1"
  shift
  "${COMPOSE[@]}" exec -T "$service" "$@"
}

section "Docker services"
for service in \
  etcd-primary etcd-standby etcd-witness \
  postgres-primary postgres-standby haproxy pgbouncer prometheus grafana; do
  service_running "$service"
done

section "Compose status"
"${COMPOSE[@]}" ps || warn "Could not read Compose status"

section "etcd quorum"
for service in etcd-primary etcd-standby etcd-witness; do
  result=$(exec_service "$service" \
    env ETCDCTL_API=3 ETCDCTL_ENDPOINTS="https://${service}:2379" \
      ETCDCTL_CACERT=/etc/etcd/tls/ca.crt \
      ETCDCTL_CERT=/etc/etcd/tls/server.crt \
      ETCDCTL_KEY=/etc/etcd/tls/server.key \
      /usr/local/bin/etcdctl endpoint health 2>&1 || true)
  if printf '%s' "$result" | grep -q 'is healthy'; then
    pass "$service endpoint is healthy"
  else
    fail "$service endpoint is unhealthy: $result"
  fi
done

section "Patroni cluster"
patroni=$(exec_service postgres-standby \
  /usr/local/bin/patronictl -c /tmp/patroni.yml list 2>&1 || true)
printf '%s\n' "$patroni"
if printf '%s' "$patroni" | grep -Eq 'Leader.*running|Leader.*primary'; then
  pass "Patroni has a running Leader"
else
  fail "Patroni has no running Leader"
fi
if printf '%s' "$patroni" | grep -q 'Replica.*streaming'; then
  pass "Patroni has a streaming Replica"
elif printf '%s' "$patroni" | grep -q 'Replica'; then
  warn "Patroni has a Replica, but it is not streaming"
else
  warn "Patroni Replica is not currently present"
fi

section "PostgreSQL members"
for service in postgres-standby postgres-primary; do
  ready=$(exec_service "$service" /usr/bin/pg_isready -U postgres -d postgres 2>&1 || true)
  if printf '%s' "$ready" | grep -q 'accepting connections'; then
    pass "$service accepts PostgreSQL connections"
  else
    fail "$service is not ready: $ready"
  fi

  state=$(psql_node "$service" -c \
    "select current_database() || '|recovery=' || pg_is_in_recovery();" 2>&1 || true)
  if printf '%s' "$state" | grep -q '^postgres|recovery='; then
    printf '  %s state: %s\n' "$service" "$state"
  else
    fail "$service SQL role check failed: $state"
  fi

done

section "Database catalogs"
for service in postgres-standby postgres-primary; do
  printf '%s databases:\n' "$service"
  psql_node "$service" -c \
    "select datname || ' (' || pg_size_pretty(pg_database_size(datname)) || ')' from pg_database order by datname;" \
    || fail "$service database catalog query failed"
done

section "Replication"
replication=""
for service in postgres-primary postgres-standby; do
  result=$(psql_node "$service" -c \
    "select coalesce((select client_addr::text || '|state=' || state || '|sync=' || sync_state from pg_stat_replication limit 1), 'no_active_replica');" 2>&1 || true)
  printf '%s: %s\n' "$service" "$result"
  replication="${replication}${result}\n"
done
if printf '%b' "$replication" | grep -q 'state=streaming'; then
  pass "Leader reports a streaming Replica"
else
  warn "Leader does not report an active streaming Replica"
fi

section "HAProxy and PgBouncer paths"
for port in 5432 5433; do
  result=$(exec_service postgres-standby \
    /usr/bin/pg_isready -h haproxy -p "$port" -U postgres -d postgres 2>&1 || true)
  if printf '%s' "$result" | grep -q 'accepting connections'; then
    pass "HAProxy Docker port $port accepts connections"
  else
    fail "HAProxy Docker port $port is unavailable: $result"
  fi
done

result=$(exec_service postgres-standby \
  /usr/bin/pg_isready -h pgbouncer -p 6432 -U postgres -d postgres 2>&1 || true)
if printf '%s' "$result" | grep -q 'accepting connections'; then
  pass "PgBouncer Docker port 6432 accepts connections"
else
  fail "PgBouncer Docker port 6432 is unavailable: $result"
fi

section "Monitoring endpoints"
prometheus_port=$("${COMPOSE[@]}" port prometheus 9090 2>/dev/null | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p')
grafana_port=$("${COMPOSE[@]}" port grafana 3000 2>/dev/null | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p')
prometheus_port="${prometheus_port:-9090}"
grafana_port="${grafana_port:-3000}"
for url in \
  "http://127.0.0.1:${prometheus_port}/-/ready" \
  "http://127.0.0.1:${grafana_port}/api/health"; do
  if curl --noproxy '*' -fsS --max-time 5 "$url" >/dev/null; then
    pass "$url is reachable"
  else
    fail "$url is unavailable"
  fi
done

if curl --noproxy '*' -fsS --max-time 5 \
  "http://127.0.0.1:${prometheus_port}/api/v1/query?query=pg_up" | grep -q '"1"'; then
  pass "Prometheus has healthy PostgreSQL exporter metrics"
else
  fail "Prometheus has no healthy pg_up metric"
fi

section "Summary"
printf 'PASS=%s WARN=%s FAIL=%s\n' "$PASS" "$WARN" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  exit 1
fi
if [ "$WARN" -gt 0 ]; then
  exit 2
fi
