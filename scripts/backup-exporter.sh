#!/usr/bin/env bash
# backup-exporter.sh - entrypoint of the backup-exporter container: prepares the
# SSH identity like patroni-entrypoint.sh, then serves scripts/backup_exporter.py.
set -euo pipefail

SSH_SOURCE=/run/pgbackrest-ssh-source
SSH_DIR=/var/lib/postgresql/.ssh
if [ -d "$SSH_SOURCE" ]; then
  install -d -o postgres -g postgres -m 700 "$SSH_DIR"
  for f in "$SSH_SOURCE"/*; do
    [ -f "$f" ] || continue
    install -o postgres -g postgres -m 600 "$f" "$SSH_DIR/$(basename "$f")"
  done
fi
export HOME=/var/lib/postgresql
exec gosu postgres python3 /scripts/backup_exporter.py
