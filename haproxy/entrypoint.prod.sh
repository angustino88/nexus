#!/bin/sh
# Renders the mounted HAProxy template with envsubst, then runs HAProxy.
# Used by two templates with different needs:
#   haproxy.prod.cfg.template     Patroni health checks + authenticated stats
#   haproxy.ingress.cfg.template  PgBouncer routing only (no credentials)
# Only the credentials the mounted template references are required.
set -eu

TEMPLATE=/usr/local/etc/haproxy/haproxy.cfg.template
CONFIG=/tmp/haproxy.cfg

[ -r "$TEMPLATE" ] || { echo "Missing HAProxy template: $TEMPLATE" >&2; exit 1; }

if grep -q 'PATRONI_RESTAPI_AUTH' "$TEMPLATE"; then
	: "${PATRONI_RESTAPI_USERNAME:?PATRONI_RESTAPI_USERNAME is required}"
	: "${PATRONI_RESTAPI_PASSWORD:?PATRONI_RESTAPI_PASSWORD is required}"
	PATRONI_RESTAPI_AUTH=$(printf '%s' "$PATRONI_RESTAPI_USERNAME:$PATRONI_RESTAPI_PASSWORD" | base64 | tr -d '\n')
	export PATRONI_RESTAPI_AUTH
fi
if grep -q 'HAPROXY_STATS_PASSWORD' "$TEMPLATE"; then
	: "${HAPROXY_STATS_USERNAME:=ops}"
	: "${HAPROXY_STATS_PASSWORD:?HAPROXY_STATS_PASSWORD is required}"
	export HAPROXY_STATS_USERNAME
fi

envsubst '${PG_PRIMARY_ADDR} ${PG_PRIMARY_DB_PORT} ${PG_PRIMARY_PATRONI_PORT} ${PG_STANDBY_ADDR} ${PG_STANDBY_DB_PORT} ${PG_STANDBY_PATRONI_PORT} ${PATRONI_RESTAPI_AUTH} ${HAPROXY_STATS_USERNAME} ${HAPROXY_STATS_PASSWORD} ${PRIMARY_PGBOUNCER_ADDR} ${PRIMARY_PGBOUNCER_PORT} ${STANDBY_PGBOUNCER_ADDR} ${STANDBY_PGBOUNCER_PORT}' \
	< "$TEMPLATE" > "$CONFIG"
printf '\n' >> "$CONFIG"
chmod 600 "$CONFIG"
exec haproxy -f "$CONFIG" -db
