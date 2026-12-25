#!/usr/bin/env python3
"""Prometheus metrics about the pgBackRest repository, on port 9854.

Asks the repository itself (pgbackrest info), not the backup job, so a cron job
that stopped running is noticed too.
"""
import json
import os
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PORT = 9854
REFRESH_SECONDS = 300
STANZA = os.environ.get("PGBACKREST_STANZA") or "main"
EXPECTED = int(os.environ.get("PG_ARCHIVE_MODE") == "on")

# Until the first answer there is nothing to report about the repository.
repository = {"up": None, "last": {}}


def read_repository():
    """Newest successful backup per type, as {type: unix time}."""
    out = subprocess.run(
        ["bash", "/scripts/pgbr.sh", f"--stanza={STANZA}", "--log-level-console=off", "info", "--output=json"],
        check=True, capture_output=True, text=True, timeout=120).stdout
    last = {}
    for stanza in json.loads(out):
        # 99 = pgBackRest could not read the repository; it still exits with 0.
        if stanza["status"]["code"] == 99:
            raise RuntimeError("; ".join(r["status"]["message"] for r in stanza.get("repo", [])))
        for backup in stanza.get("backup", []):
            if not backup.get("error"):   # true = page checksum errors
                last[backup["type"]] = max(last.get(backup["type"], 0), backup["timestamp"]["stop"])
    return last


def refresh():
    while True:
        try:
            repository.update(up=1, last=read_repository())
        except Exception as e:   # keep the last known times; "up" tells they are old
            repository["up"] = 0
            print(f"cannot read the repository: {e} {getattr(e, 'stderr', '') or ''}".strip(), flush=True)
        time.sleep(REFRESH_SECONDS)


def metrics():
    lines = [
        "# HELP pgnexus_backup_expected 1 if WAL archiving is configured (PG_ARCHIVE_MODE=on), so backups must exist.",
        "# TYPE pgnexus_backup_expected gauge",
        f"pgnexus_backup_expected {EXPECTED}",
    ]
    if repository["up"] is not None:
        lines += [
            "# HELP pgnexus_backup_repository_up 1 if the pgBackRest repository could be read.",
            "# TYPE pgnexus_backup_repository_up gauge",
            f"pgnexus_backup_repository_up {repository['up']}",
            "# HELP pgnexus_backup_last_success_timestamp_seconds End of the newest backup without errors.",
            "# TYPE pgnexus_backup_last_success_timestamp_seconds gauge",
        ]
        lines += [f'pgnexus_backup_last_success_timestamp_seconds{{type="{t}"}} {ts}'
                  for t, ts in sorted(repository["last"].items())]
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = metrics().encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; version=0.0.4")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    threading.Thread(target=refresh, daemon=True).start()
    try:
        ThreadingHTTPServer(("", PORT), Handler).serve_forever()
    except KeyboardInterrupt:   # the image stops containers with SIGINT
        pass
