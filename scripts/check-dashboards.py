#!/usr/bin/env python3
"""Check the dashboards and alert rules against a running Prometheus.

Usage: scripts/check-dashboards.py [http://127.0.0.1:9091]

Run it against a healthy two-member-ha stack that has served a query through
PgBouncer. A wrong metric or label name does not cause an error anywhere: the
panel is empty and the alert never fires. So every metric selector used by a
panel or an alert must match data, and every panel must return data.
"""
import json
import pathlib
import re
import sys
import time
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
URL = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:9091"
WAIT_SECONDS = 90   # rate() needs two scrapes
GRAFANA_VARIABLES = {"$__rate_interval": "1m", "$__range": "1h"}

# Correctly empty on a healthy stack without backups.
EMPTY_PANELS = {"Alert details"}
EMPTY_METRICS = {"ALERTS", "ALERTS_FOR_STATE", "pgnexus_backup_last_success_timestamp_seconds"}

KEYWORDS = {"and", "or", "unless", "bool", "offset", "inf", "nan"}
open_url = urllib.request.build_opener(urllib.request.ProxyHandler({})).open


def api(path, **params):
    try:
        with open_url(f"{URL}/api/v1/{path}?{urllib.parse.urlencode(params)}", timeout=10) as r:
            return json.load(r)["data"]
    except urllib.error.HTTPError as e:   # 400: the body holds the PromQL error
        raise ValueError(json.load(e).get("error", e)) from None


def selectors(expr):
    """Metric selectors of an expression: name{labels}, without functions and label lists."""
    strings = []

    def keep(m):   # quoted text can hold anything, also braces
        strings.append(m.group(0))
        return f"\x00{len(strings) - 1}\x00"

    text = re.sub(r'"(?:\\.|[^"\\])*"', keep, expr)
    text = re.sub(r"\b(by|without|on|ignoring|group_left|group_right)\s*\([^)]*\)", " ", text)
    text = re.sub(r"\[[^\]]*\]", " ", text)
    for name, labels in re.findall(r"(?<![\w.\x00])([a-zA-Z_:][\w:]*)\s*(\{[^}]*\})?(?!\s*\(|[\w:])", text):
        if name.lower() not in KEYWORDS:
            yield name + re.sub(r"\x00(\d+)\x00", lambda m: strings[int(m.group(1))], labels)


def expressions():
    """(where, may be empty, expression) for every panel, annotation and alert."""
    databases = api("label/datname/values")
    variables = {**GRAFANA_VARIABLES, "$database": "|".join(d for d in databases if not d.startswith("template"))}
    for path in sorted((ROOT / "grafana/dashboards").glob("*.json")):
        board = json.loads(path.read_text())
        queries = [(p["title"], p["title"] in EMPTY_PANELS, t["expr"]) for p in board["panels"] for t in p.get("targets", [])]
        queries += [(a["name"], True, a["expr"]) for a in board["annotations"]["list"] if "expr" in a]
        for title, may_be_empty, expr in queries:
            for name, value in variables.items():
                expr = expr.replace(name, value)
            yield f"{path.name}: {title}", may_be_empty, expr
    for group in api("rules")["groups"]:
        for rule in group["rules"]:
            yield f"alert {rule['name']}", True, rule["query"]


def problems():
    found = []
    for where, may_be_empty, expr in expressions():
        try:
            if not api("query", query=expr)["result"] and not may_be_empty:
                found.append(f"{where}: no data for: {expr}")
            for s in selectors(expr):
                if s.split("{")[0] not in EMPTY_METRICS and not api("query", query=s)["result"]:
                    found.append(f"{where}: nothing matches {s}")
        except ValueError as e:
            found.append(f"{where}: {e}: {expr}")
    return found


deadline = time.time() + WAIT_SECONDS
while True:
    try:
        found = problems()
    except OSError as e:
        found = [f"{URL}: {e}"]
    if not found or time.time() > deadline:
        break
    time.sleep(5)
for line in found:
    print(f"[FAIL] {line}")
if not found:
    print(f"[PASS] {sum(1 for _ in expressions())} dashboard and alert queries match data")
sys.exit(bool(found))
