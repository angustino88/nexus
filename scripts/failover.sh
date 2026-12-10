#!/usr/bin/env bash
# failover.sh – Patroni-managed switchover or failover.
#
# Usage (run inside any Patroni member container):
#   bash /scripts/failover.sh              # interactive switchover (planned)
#   bash /scripts/failover.sh switchover   # same
#   bash /scripts/failover.sh failover     # emergency failover (leader unreachable)
#   bash /scripts/failover.sh status       # show current cluster state
#
set -euo pipefail

CONFIG=/tmp/patroni.yml
ACTION="${1:-switchover}"

# Containers created from older compose files carry PATRONI_ETCD_HOSTS and
# PATRONI_DCS; patronictl would turn them into an extra plain-HTTP etcd v2
# section and hang against the TLS-only etcd. Always run it without them.
pctl() { env -u PATRONI_ETCD_HOSTS -u PATRONI_DCS patronictl -c "$CONFIG" "$@"; }

if [ ! -f "$CONFIG" ]; then
  PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  ENV_FILE="${ENV_FILE:-$PROJECT_DIR/.env.two-member-ha}"
  COMPOSE_FILE="${COMPOSE_FILE:-docker-compose.two-member-ha.yml}"
  COMPOSE_PROJECT="${COMPOSE_PROJECT:-}"
  COMPOSE=(docker compose)
  if [ -n "$COMPOSE_PROJECT" ]; then
    COMPOSE+=(-p "$COMPOSE_PROJECT")
  fi
  COMPOSE+=(--env-file "$ENV_FILE" -f "$PROJECT_DIR/$COMPOSE_FILE")

  exec "${COMPOSE[@]}" exec -T postgres-standby \
    bash /scripts/failover.sh "$ACTION"
fi

case "$ACTION" in
  status)
    pctl list
    ;;
  switchover)
    echo "[failover] Planned switchover (Patroni will demote current leader safely)"
    pctl switchover --force
    echo "[failover] Switchover complete. New cluster state:"
    pctl list
    ;;
  failover)
    echo "[failover] Emergency failover (use only when leader is unreachable)"
    pctl failover --force
    echo "[failover] Failover complete. New cluster state:"
    pctl list
    ;;
  *)
    echo "Usage: $0 [switchover|failover|status]"
    exit 1
    ;;
esac
