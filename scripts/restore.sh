#!/usr/bin/env bash
# restore.sh - restore one STOPPED PostgreSQL member from pgBackRest.
#
# Overwrites that member's data directory, replays WAL to the target, promotes
# to a new timeline and stops cleanly, so that Patroni can take over. Patroni
# itself must not run meanwhile. Run it in a one-off container; the full
# procedure is in docs/operations/restore-and-volumes.md:
#
#   docker compose ... run --rm --no-deps --entrypoint bash <service> \
#     /scripts/restore.sh latest | "2026-01-31 14:05:00+00"
set -euo pipefail

TARGET="${1:-}"
STANZA="${PGBACKREST_STANZA:-main}"
PGDATA=/var/lib/postgresql/18/docker
PGBIN=/usr/lib/postgresql/18/bin

die() { echo "ERROR: $*" >&2; exit 1; }

# Without an offset the server would guess the time zone.
if [ "$TARGET" != latest ] \
  && ! [[ "$TARGET" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?[+-][0-9]{2}(:?[0-9]{2})?$ ]]; then
  die 'usage: restore.sh latest | "YYYY-MM-DD HH:MM:SS+00" (UTC offset required)'
fi

if [ "$(id -u)" = 0 ]; then
  # This runs instead of the image entrypoint, so stage the SSH identity here.
  if [ -d /run/pgbackrest-ssh-source ]; then
    install -d -o postgres -g postgres -m 700 /var/lib/postgresql/.ssh
    for f in /run/pgbackrest-ssh-source/*; do
      [ -f "$f" ] || continue
      install -o postgres -g postgres -m 600 "$f" "/var/lib/postgresql/.ssh/${f##*/}"
    done
  fi
  # On a new host the volume is empty.
  install -d -o postgres -g postgres -m 700 "${PGDATA%/*}" "$PGDATA"
  exec gosu postgres bash "$0" "$@"
fi

# An empty repository host means "use the local repository". archive-get and
# archive-push inherit this environment from the server started below.
if [ -z "${PGBACKREST_REPO1_HOST:-}" ] || [ "${PGBACKREST_REPO1_HOST}" = "<host>" ]; then
  unset PGBACKREST_REPO1_HOST PGBACKREST_REPO1_HOST_USER PGBACKREST_REPO1_HOST_PORT PGBACKREST_REPO1_PATH
fi

[ ! -e "$PGDATA/postmaster.pid" ] || die "$PGDATA/postmaster.pid exists: PostgreSQL is running or was killed.
Stop the member. If it is stopped already, start it once and stop it cleanly."

echo "[restore] Target: ${TARGET}. Overwriting ${PGDATA}"
if [ "$TARGET" = latest ]; then
  pgbackrest --stanza="$STANZA" --delta restore
else
  pgbackrest --stanza="$STANZA" --delta --type=time --target="$TARGET" --target-action=promote restore
fi

echo "[restore] Replaying WAL"
LOG=$(mktemp)
# The log goes to $LOG, not to the collector, so that a failure is shown here.
if ! "$PGBIN/pg_ctl" -D "$PGDATA" -l "$LOG" -w -t 86400 \
    -o "-c logging_collector=off -c log_destination=stderr -c listen_addresses=''" start; then
  tail -n 30 "$LOG" >&2
  die "PostgreSQL did not start; the member is not usable yet"
fi
while [ "$("$PGBIN/psql" -XAtqc 'select pg_is_in_recovery()' 2>/dev/null)" != f ]; do
  if ! "$PGBIN/pg_ctl" -D "$PGDATA" status >/dev/null; then
    tail -n 30 "$LOG" >&2
    die "recovery stopped before the target; the member is not usable yet"
  fi
  sleep 1
done
grep -E 'recovery stopping|last completed transaction|selected new timeline' "$LOG" || true

"$PGBIN/psql" -XAtqc checkpoint
"$PGBIN/pg_ctl" -D "$PGDATA" -w -m fast stop
echo "[restore] Done. Next: clear the cluster state in etcd, then start this member first."
