#!/usr/bin/env bash
# Run a pgBackRest backup against the current database leader.
# Usage: ./scripts/scheduled-backup.sh [full|diff|incr]
# Set COMPOSE_PROJECT when the stack was created with `docker compose -p`.
set -euo pipefail

BACKUP_TYPE="${1:-incr}"
PROJECT_DIR="${PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.two-member-ha.yml}"
ENV_FILE="${ENV_FILE:-}"
COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"
SERVICE_LIST="${PG_BACKUP_SERVICES:-postgres-primary postgres-standby}"
if [ -z "$ENV_FILE" ] && [ -f "$PROJECT_DIR/.env.two-member-ha" ]; then
  ENV_FILE="$PROJECT_DIR/.env.two-member-ha"
fi
if [ -n "$ENV_FILE" ]; then
  COMPOSE=(docker compose)
  if [ -n "$COMPOSE_PROJECT" ]; then
    COMPOSE+=(-p "$COMPOSE_PROJECT")
  fi
  COMPOSE+=(--env-file "$ENV_FILE" -f "$PROJECT_DIR/$COMPOSE_FILE")
else
  COMPOSE=(docker compose)
  if [ -n "$COMPOSE_PROJECT" ]; then
    COMPOSE+=(-p "$COMPOSE_PROJECT")
  fi
  COMPOSE+=(-f "$PROJECT_DIR/$COMPOSE_FILE")
fi
read -r -a SERVICES <<< "$SERVICE_LIST"
if [ "${#SERVICES[@]}" -eq 0 ]; then
  echo "ERROR: PG_BACKUP_SERVICES must list at least one PostgreSQL service." >&2
  exit 1
fi

case "$BACKUP_TYPE" in
  full|diff|incr) ;;
  *)
    echo "ERROR: Unknown backup type '$BACKUP_TYPE'. Use full, diff, or incr." >&2
    exit 2
    ;;
esac

if ! command -v flock >/dev/null 2>&1; then
  echo "ERROR: flock is required to prevent overlapping backups." >&2
  exit 1
fi

exec 9>/tmp/pg-nexus-pgbackrest-backup.lock
if ! flock -n 9; then
  echo "Another pgBackRest backup is already running; exiting."
  exit 0
fi

leader=""
for service in "${SERVICES[@]}"; do
  if [ -z "$("${COMPOSE[@]}" ps -q "$service" 2>/dev/null || true)" ]; then
    continue
  fi

  recovery=$("${COMPOSE[@]}" exec -T --user postgres "$service" \
    /usr/lib/postgresql/18/bin/psql -X -At -d postgres \
    -c 'select pg_is_in_recovery();' 2>/dev/null || true)
  if [ "$recovery" = "f" ]; then
    leader="$service"
    break
  fi
done

if [ -z "$leader" ]; then
  echo "ERROR: No running Patroni leader was found." >&2
  exit 1
fi

cd "$PROJECT_DIR"
echo "[scheduled-backup] Running $BACKUP_TYPE backup on $leader"
"${COMPOSE[@]}" exec -T --user postgres "$leader" bash /scripts/backup.sh "$BACKUP_TYPE"
echo "[scheduled-backup] $BACKUP_TYPE backup completed on $leader"
