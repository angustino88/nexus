#!/usr/bin/env bash
# lint.sh - static checks for the whole repository; CI runs exactly this.
# Needs Docker (Compose v2). Go is needed for pg-cli and python3 for doc links.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

SHELLCHECK_IMAGE=koalaman/shellcheck:v0.11.0
PROMETHEUS_IMAGE=$(sed -n 's/^ *image: \(prom\/prometheus:.*\)$/\1/p' docker-compose.monitoring.yml)
failed=0
check() {   # check <label> <command...>
  local label=$1 out
  shift
  if out=$("$@" 2>&1); then
    echo "ok    $label"
  else
    echo "FAIL  $label"
    printf '%s\n' "$out" | sed 's/^/      /'
    failed=1
  fi
}

shell_scripts() {
  docker run --rm -v "$PWD:/mnt:ro" -w /mnt "$SHELLCHECK_IMAGE" -S warning \
    scripts/*.sh patroni/*.sh pgbouncer/*.sh haproxy/*.sh pg-cli/*.sh
}

# Each template must satisfy its Compose file, and set no key it ignores.
compose_pair() {
  local env_file="deploy/$1.env.example" compose_file="docker-compose.$2.yml" key
  docker compose --env-file "$env_file" -f "$compose_file" config --quiet || return 1
  [ "${3:-}" = shared ] && return 0   # template also serves another Compose file
  while IFS= read -r key; do
    case "$key" in COMPOSE_PROFILES) continue ;; esac
    grep -q "\${${key}[:}]" "$compose_file" || { echo "$env_file: $key is not used by $compose_file"; return 1; }
  done < <(sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' "$env_file")
}

# etcd 3.5 serves only the v3 API here; Patroni must use it.
dcs_api() { ! grep -n 'DCS_TYPE: etcd$' docker-compose.*.yml; }

prometheus() {
  docker run --rm --entrypoint sh -v "$PWD/prometheus:/p:ro" "$PROMETHEUS_IMAGE" -ec '
    mkdir -p /tmp/p; cd /tmp/p; cp /p/*.yml .
    for f in prometheus.*.yml; do
      sed -i -e "s/__[A-Z_]*__/9187/" -e "s#/etc/prometheus/alert-rules.yml#/tmp/p/alert-rules.yml#" "$f"
      promtool check config --syntax-only "$f"
    done
    promtool check rules alert-rules.yml'
}

dashboards() { for f in grafana/dashboards/*.json; do python3 -m json.tool "$f" >/dev/null || return 1; done; }

doc_links() {
  python3 - <<'PY'
import pathlib, re, subprocess, sys

files = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard", "*.md"], text=True).split()
files = [f for f in files if pathlib.Path(f).exists()]


def anchors(path):
    heads, fenced = [], False
    for line in path.read_text().splitlines():
        if line.lstrip().startswith("```"):
            fenced = not fenced
        elif not fenced and re.match(r"#+ ", line):
            heads.append(line.lstrip("# "))
    return {re.sub(r"[^\w\- ]", "", h.lower()).strip().replace(" ", "-") for h in heads}


bad = 0
for name in files:
    path = pathlib.Path(name)
    for link in re.findall(r"\]\(([^)\s]+)\)", path.read_text()):
        if re.match(r"[a-z]+:", link):
            continue
        target, _, anchor = link.partition("#")
        dest = (path.parent / target) if target else path
        if not dest.exists() or (anchor and dest.suffix == ".md" and anchor not in anchors(dest)):
            print(f"{name}: broken link {link}")
            bad = 1
sys.exit(bad)
PY
}

go_cli() {
  cd pg-cli || return 1
  local unformatted
  unformatted=$(gofmt -l .)
  [ -z "$unformatted" ] || { echo "gofmt needed: $unformatted"; return 1; }
  go vet ./... && go test ./...
}
run_go_cli() { (go_cli); }

check "shell scripts"                      shell_scripts
check "compose: single-node"               compose_pair single-node single-node
check "compose: single-node-no-haproxy"    compose_pair single-node single-node-no-haproxy shared
check "compose: two-member-ha"             compose_pair two-member-ha two-member-ha
check "compose: database-host (primary)"   compose_pair primary database-host
check "compose: database-host (standby)"   compose_pair standby database-host
check "compose: witness"                   compose_pair witness witness
check "compose: monitoring"                compose_pair monitoring monitoring
check "compose: load-balancer"             compose_pair load-balancer load-balancer
check "Patroni uses the etcd v3 API"       dcs_api
check "Prometheus configs and alert rules" prometheus
check "Grafana dashboards"                 dashboards
check "documentation links"                doc_links
check "pg-cli: format, vet, test"          run_go_cli

[ "$failed" -eq 0 ] && echo "All checks passed."
exit "$failed"
