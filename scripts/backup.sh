#!/usr/bin/env bash
# backup.sh – trigger a pgBackRest backup.
# Usage: ./backup.sh [full|diff|incr]   (default: incr)
# Run inside a PostgreSQL service, for example:
#   docker compose exec postgres-primary bash /scripts/backup.sh full
set -euo pipefail

STANZA="${PGBACKREST_STANZA:-main}"
TYPE="${1:-incr}"

case "$TYPE" in
  full|diff|incr) ;;
  *)
    echo "ERROR: Unknown backup type '${TYPE}'. Use full, diff, or incr."
    exit 1
    ;;
esac

# The pgBackRest config is mounted inside the PostgreSQL container. When this
# helper is called from the host, delegate to the leader-aware wrapper instead.
if [ ! -f /.dockerenv ]; then
  PROJECT_DIR="${PROJECT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
  COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.database-host.yml}"
  ENV_FILE="${ENV_FILE:-.env.primary}"
  PG_BACKUP_SERVICES="${PG_BACKUP_SERVICES:-postgres}"
  export COMPOSE_FILE ENV_FILE PG_BACKUP_SERVICES
  exec "${PROJECT_DIR}/scripts/scheduled-backup.sh" "$TYPE"
fi

echo "[backup] Starting ${TYPE} backup for stanza '${STANZA}'"
bash /scripts/pgbr.sh --stanza="${STANZA}" --type="${TYPE}" backup

INFO_JSON="$(bash /scripts/pgbr.sh --stanza="${STANZA}" info --output=json)"
BACKUP_LABEL="$(printf '%s' "${INFO_JSON}" | python3 -c 'import json, sys; data = json.load(sys.stdin); backups = data[0].get("backup", []) if data else []; print(backups[-1].get("label", "") if backups else "")')"
REPO_PATH="${PGBACKREST_REPO1_PATH:-<configured repository>}"
echo "[backup] ${TYPE} backup completed."
echo "[backup] Stanza: ${STANZA}"
echo "[backup] Backup set: ${BACKUP_LABEL}"
echo "[backup] Repository: ${PGBACKREST_REPO1_HOST:-<configured host>}:${REPO_PATH}"
echo "[backup] Backup location: ${REPO_PATH%/}/${STANZA}/backup/${BACKUP_LABEL}"
