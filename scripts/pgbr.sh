#!/usr/bin/env bash
# pgbr.sh - run pgbackrest with empty/placeholder PGBACKREST_REPO1_* removed.
# An empty PGBACKREST_REPO1_HOST means "use the local repo from pgbackrest.conf"
# (repo1-path=/var/lib/pgbackrest, bind-mounted to ./backup).
# Usage (inside the container): /scripts/pgbr.sh info
set -euo pipefail
for v in PGBACKREST_REPO1_HOST PGBACKREST_REPO1_HOST_USER PGBACKREST_REPO1_HOST_PORT PGBACKREST_REPO1_PATH; do
  if [ -z "${!v:-}" ] || [ "${!v}" = "<host>" ]; then unset "$v"; fi
done
if [ -z "${PGBACKREST_REPO1_HOST:-}" ]; then
  unset PGBACKREST_REPO1_HOST_USER PGBACKREST_REPO1_HOST_PORT PGBACKREST_REPO1_PATH
fi
exec pgbackrest "$@"
