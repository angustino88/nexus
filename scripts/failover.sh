#!/usr/bin/env bash
# failover.sh – Patroni-managed switchover or failover.
#
# Usage (run inside any Patroni member container):
#   bash /scripts/failover.sh              # planned switchover, without a prompt
#   bash /scripts/failover.sh switchover   # same
#   bash /scripts/failover.sh failover [member]
#                                          # emergency failover (leader unreachable);
#                                          # member is optional with one replica
#   bash /scripts/failover.sh status       # show current cluster state
#
set -euo pipefail

CONFIG=/tmp/patroni.yml
ACTION="${1:-switchover}"

pctl() { patronictl -c "$CONFIG" "$@"; }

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
    bash /scripts/failover.sh "$ACTION" "${@:2}"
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
    # Patroni requires a named candidate for a failover.
    candidate="${2:-}"
    if [ -z "$candidate" ]; then
      candidate=$(pctl list -f json | python3 -c '
import json, sys
print(" ".join(m["Member"] for m in json.load(sys.stdin) if "Leader" not in m["Role"]))')
      case "$candidate" in
        '') echo "ERROR: no replica is available to promote." >&2; exit 1 ;;
        *' '*) echo "ERROR: several replicas ($candidate); name one: $0 failover <member>" >&2; exit 1 ;;
      esac
    fi
    pctl failover --candidate "$candidate" --force
    echo "[failover] Failover complete. New cluster state:"
    pctl list
    ;;
  *)
    echo "Usage: $0 [switchover | failover [member] | status]"
    exit 1
    ;;
esac
