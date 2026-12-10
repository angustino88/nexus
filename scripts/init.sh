#!/usr/bin/env bash
# init.sh – one-time pgBackRest stanza initialisation.
# Run inside the PostgreSQL service after the very first start:
#   docker compose exec postgres bash /scripts/init.sh
set -euo pipefail

STANZA="${PGBACKREST_STANZA:-main}"

echo "[init] Creating pgBackRest stanza: ${STANZA}"
bash /scripts/pgbr.sh --stanza="${STANZA}" stanza-create

echo "[init] Running initial full backup"
bash /scripts/pgbr.sh --stanza="${STANZA}" --type=full backup

echo "[init] Stanza '${STANZA}' initialised successfully."
