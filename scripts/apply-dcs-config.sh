#!/usr/bin/env bash
# apply-dcs-config.sh - bring a RUNNING cluster in line with patroni/patroni.yml.
#
# Patroni copies bootstrap.dcs into etcd only when it creates the cluster, so
# later changes to patroni.yml or to the POSTGRES_* sizing variables do not
# reach an existing database. This script compares the two and applies the
# difference. Run it inside any Patroni member, after `up -d --build`:
#
#   docker compose --env-file <env> -f <compose> exec postgres \
#     bash /scripts/apply-dcs-config.sh            # show the differences only
#   ... bash /scripts/apply-dcs-config.sh --apply  # apply them
#
#   --with-hba   also compare/replace pg_hba (skipped by default: clusters often
#                have hand-added rules, and a wrong rule locks clients out)
#
# Settings that exist only in the cluster are kept. Nothing is restarted:
# parameters that need a restart are listed, and you choose when to do it.
set -euo pipefail

CONFIG=${PATRONI_CONFIG:-/tmp/patroni.yml}
apply=0 with_hba=0
for arg in "$@"; do
  case "$arg" in
    --apply) apply=1 ;;
    --with-hba) with_hba=1 ;;
    -h|--help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "Unknown argument: $arg (use --help)" >&2; exit 2 ;;
  esac
done
[ -r "$CONFIG" ] || { echo "$CONFIG not found: run this inside a Patroni container" >&2; exit 1; }

pctl() { patronictl -c "$CONFIG" "$@"; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

pctl show-config > "$work/live.yml"
# Print each difference; write only the differing settings to patch.yml.
python3 - "$CONFIG" "$work/live.yml" "$work/patch.yml" "$with_hba" <<'PY'
import sys
import yaml

config, live_path, patch_path, with_hba = sys.argv[1:5]
want = yaml.safe_load(open(config))["bootstrap"]["dcs"]
live = yaml.safe_load(open(live_path)) or {}
if with_hba != "1":
    want.get("postgresql", {}).pop("pg_hba", None)


def norm(value):
    # YAML reads on/off as booleans in some places and strings in others.
    text = str(value).strip().lower()
    return {"true": "on", "false": "off"}.get(text, text)


def diff(want, live, path=""):
    patch = {}
    for key, value in want.items():
        name = f"{path}{key}"
        current = live.get(key)
        if isinstance(value, dict):
            nested = diff(value, current or {}, f"{name}.")
            if nested:
                patch[key] = nested
        elif current is None or norm(current) != norm(value):
            print(f"  {name}: {'(unset)' if current is None else current} -> {value}")
            patch[key] = value
    return patch


patch = diff(want, live)
with open(patch_path, "w") as f:
    if patch:
        yaml.safe_dump(patch, f)
PY

if [ ! -s "$work/patch.yml" ]; then
  echo "The cluster already matches $CONFIG."
  exit 0
fi
if [ "$apply" -eq 0 ]; then
  echo "Not applied. Review the list (running value -> repository value), then add --apply."
  exit 0
fi

pctl edit-config --quiet --force --apply "$work/patch.yml" >/dev/null
echo "Applied. Waiting for the members to reload ..."
sleep 12
pending=$(psql -U postgres -d postgres -XAtc "select string_agg(name, ', ' order by name) from pg_settings where pending_restart")
if [ -n "$pending" ]; then
  echo "Needs a PostgreSQL restart to take effect: $pending"
  echo "In a maintenance window: patronictl -c $CONFIG restart $(python3 -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["scope"])' "$CONFIG")"
else
  echo "All changes are active; no restart needed."
fi
