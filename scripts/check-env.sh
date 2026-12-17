#!/usr/bin/env bash
# check-env.sh - validate an env file against the Compose file it is used with,
# before `docker compose up`. Run from the repository root:
#   scripts/check-env.sh .env.single-node docker-compose.single-node.yml
#
# Errors (exit 1): missing file, CRLF line endings, duplicate keys, placeholder
#   values (CHANGE_ME), malformed lines, `docker compose config` failure
#   (which also reports every required variable that is unset).
# Warnings: file readable by group/others, keys the Compose file never uses.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "Usage: $0 <env-file> <compose-file>" >&2
  exit 2
fi
env_file=$1 compose_file=$2
errors=0 warnings=0
err()  { echo "ERROR: $*" >&2; errors=$((errors + 1)); }
warn() { echo "WARN:  $*" >&2; warnings=$((warnings + 1)); }

[ -f "$env_file" ]     || { echo "ERROR: env file not found: $env_file" >&2; exit 1; }
[ -f "$compose_file" ] || { echo "ERROR: compose file not found: $compose_file" >&2; exit 1; }

if grep -q $'\r' "$env_file"; then
  err "$env_file has CRLF line endings; values would end in \\r (run: sed -i 's/\\r\$//' $env_file)"
fi

mode=$(stat -c '%a' "$env_file" 2>/dev/null || stat -f '%Lp' "$env_file")
case "$mode" in
  *00) ;;
  *) warn "$env_file is readable by group/others (mode $mode); run: chmod 600 $env_file" ;;
esac

declare -A seen=()
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line=${line%$'\r'}
  case "$line" in ''|'#'*) continue ;; esac
  if ! [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
    err "$env_file:$lineno: not a KEY=value line: $line"
    continue
  fi
  key=${line%%=*} value=${line#*=}
  if [ -n "${seen[$key]:-}" ]; then
    err "$env_file:$lineno: $key is already set on line ${seen[$key]}"
  fi
  seen[$key]=$lineno
  if [[ "$value" == *CHANGE_ME* ]]; then
    err "$env_file:$lineno: $key still has a placeholder value"
  fi
  # Keys Compose itself reads, or that are used only through the image build.
  case "$key" in COMPOSE_PROFILES|COMPOSE_PROJECT_NAME) continue ;; esac
  if ! grep -Eq "\\\$\\{$key([:}?-]|\$)" "$compose_file"; then
    warn "$env_file:$lineno: $key is not used by $compose_file"
  fi
done < "$env_file"

if command -v docker >/dev/null 2>&1; then
  if ! out=$(docker compose --env-file "$env_file" -f "$compose_file" config --quiet 2>&1); then
    err "docker compose config failed:"
    printf '%s\n' "$out" >&2
  fi
else
  warn "docker not found; skipped 'docker compose config'"
fi

if [ "$errors" -gt 0 ]; then
  echo "$env_file: $errors error(s), $warnings warning(s)" >&2
  exit 1
fi
echo "$env_file: OK ($warnings warning(s))"
