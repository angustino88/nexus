#!/usr/bin/env bash
# healthcheck.sh – verify PostgreSQL is ready to accept connections
# Can be called directly or used as a Docker HEALTHCHECK CMD.
set -euo pipefail

HOST="${PGHOST:-localhost}"
PORT="${PGPORT:-5432}"
USER="${POSTGRES_USER:-postgres}"
DB="${POSTGRES_DB:-postgres}"

if command -v pg_isready >/dev/null 2>&1 && pg_isready --version >/dev/null 2>&1; then
	exec pg_isready -h "$HOST" -p "$PORT" -U "$USER" -d "$DB" -t 5
fi

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ENV_FILE:-$PROJECT_DIR/.env.two-member-ha}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.two-member-ha.yml}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"
SERVICE="${PG_HEALTHCHECK_SERVICE:-postgres-standby}"

if ! command -v docker >/dev/null 2>&1; then
	echo "pg_isready is not installed and Docker is unavailable" >&2
	exit 127
fi

COMPOSE=(docker compose)
if [ -n "$COMPOSE_PROJECT" ]; then
	COMPOSE+=(-p "$COMPOSE_PROJECT")
fi
COMPOSE+=(--env-file "$ENV_FILE" -f "$PROJECT_DIR/$COMPOSE_FILE")

exec "${COMPOSE[@]}" exec -T "$SERVICE" \
	pg_isready -h "$HOST" -p "$PORT" -U "$USER" -d "$DB" -t 5
