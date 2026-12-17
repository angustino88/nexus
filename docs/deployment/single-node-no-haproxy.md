# Single-Node Production Without HAProxy

Compose file: `docker-compose.single-node-no-haproxy.yml`. Environment example:
`deploy/single-node.env.example`. Runtime environment file: `.env.single-node` (any
`.env.*` name is git-ignored).

```text
application ──► PgBouncer :6432 ──► PostgreSQL/Patroni :5432 ──► etcd (mTLS)
                (LAN address)        (loopback only)
                                     postgres-exporter, pgbouncer-exporter
                                     ──► Prometheus ──► Grafana (loopback only)
```

One host runs one PostgreSQL member managed by Patroni, a one-member etcd,
PgBouncer and the monitoring stack. PgBouncer connects straight to PostgreSQL,
so there is no HAProxy hop and no ports 5000/5001/7000.

This is a single failure domain: if the host or its disk fails, the database
is down until it is restored. There is no automatic failover. Off-host
backups (step 8) are what protects the data. For failover across hosts, use
[multi-host-ha.md](multi-host-ha.md).

## Prerequisites

- Linux host with Docker Engine 25 or newer (health checks use
  `start_interval`) and Docker Compose v2: `docker version`,
  `docker compose version`.
- `git`, `openssl`, `flock` (scheduled backups) on the host.
- RAM for `POSTGRES_MEM_LIMIT` plus about 1.5 GB for etcd, PgBouncer and
  monitoring. Disk for the data volume, WAL (up to `max_wal_size` 4 GB plus
  `wal_keep_size` 1 GB) and logs.
- A firewall rule that allows the application subnet to reach TCP 6432 on the
  host's private address. No other port needs to be reachable from the LAN.
- Recommended: Docker's userland proxy off, so published ports are forwarded
  by the kernel instead of a `docker-proxy` process that relays every packet.
  Measured on PostgreSQL 18 with `SELECT 1` on an open connection: round trip
  p50 109 µs and p99 406 µs through `docker-proxy`, 66 µs and 163 µs without
  it (62 µs and 116 µs straight to the container). Every query of an
  application on the same host pays this. Set it before step 5, because it
  restarts all containers:

  ```bash
  # merge into an existing /etc/docker/daemon.json instead of overwriting it
  echo '{ "userland-proxy": false }' | sudo tee /etc/docker/daemon.json
  sudo systemctl restart docker
  pgrep -c docker-proxy     # expect 0 once containers are up
  ```

## 1. Get the Code on the Host

Clone the repository on the host instead of copying files from a Windows
machine. A clone keeps the executable bit on the `*.sh` scripts and LF line
endings (`.gitattributes`). A copy from Windows loses both.

```bash
git clone <repository-url> pg-nexus
cd pg-nexus
git ls-files -s '*.sh' | cut -c1-6 | sort -u     # expect: 100755
```

## 2. Generate etcd TLS (Before the First Start)

etcd only accepts mutual TLS. Patroni and Prometheus need client
certificates. Without them etcd does not start, and the whole stack waits on
it. If you run `up` before this step, Docker creates empty root-owned
directories at the mount paths. Remove them, then generate.

Generate on the host itself, so ownership and modes are Linux ones:

```bash
bash scripts/gen-etcd-certs.sh etcd

# etcd runs as root with cap_drop: [ALL], so it cannot read a 0600 key owned
# by another user. Give the server key to root.
sudo chown 0:0 tls/etcd/etcd/server.key

ls -ln tls/etcd/*/
openssl x509 -enddate -noout -in tls/etcd/etcd/server.crt   # valid 825 days
```

The certificates name `etcd`, the Compose service name. They do not need the
host's DNS name, because only containers on the Compose network talk to etcd.

After generation, move `tls/etcd/ca/ca.key` off the host to safe storage. It is
needed only to issue new certificates. Put a renewal reminder in the calendar
before the expiry date.

## 3. Create the Environment File

```bash
cp deploy/single-node.env.example .env.single-node
chmod 600 .env.single-node
openssl rand -hex 24      # run once per password below
```

Edit `.env.single-node`:

| Variable | Production value |
| --- | --- |
| `COMPOSE_PROJECT` | A fixed name, for example `pg-nexus-prd`. Volumes are named after it |
| `POSTGRES_PASSWORD`, `REPLICATOR_PASSWORD`, `APP_USER_PASSWORD`, `PGBOUNCER_AUTH_PASSWORD`, `PGBOUNCER_ADMIN_PASSWORD`, `PG_EXPORTER_PASSWORD`, `PGBOUNCER_EXPORTER_PASSWORD`, `GRAFANA_ADMIN_PASSWORD` | A different random value each |
| `PATRONI_RESTAPI_USERNAME`, `PATRONI_RESTAPI_PASSWORD` | Set both. They protect the switchover, restart and reload endpoints |
| `HOST_BIND_ADDRESS` | The host's private IP. Only PgBouncer is published on it |
| `POSTGRES_BIND_ADDRESS` | `127.0.0.1` (direct PostgreSQL bypasses PgBouncer) |
| `PROMETHEUS_BIND_ADDRESS` | `127.0.0.1` (Prometheus has no authentication) |
| `GRAFANA_BIND_ADDRESS` | `127.0.0.1` and an SSH tunnel, or empty to follow `HOST_BIND_ADDRESS` |
| `POSTGRES_MEM_LIMIT` | About 60-70% of host RAM |
| `POSTGRES_SHARED_BUFFERS` | About 25% of `POSTGRES_MEM_LIMIT` |
| `POSTGRES_EFFECTIVE_CACHE_SIZE` | About 75% of `POSTGRES_MEM_LIMIT` |
| `POSTGRES_CPU_LIMIT` | CPUs available to PostgreSQL |
| `PG_ARCHIVE_MODE` | `off` until an off-host backup repository works (step 8) |
| `COMPOSE_PROFILES` | Empty (no replica) |

`POSTGRES_DB` (default `appdb`) is the application database that
`patroni/bootstrap.sh` creates on the first start; the exporter and the health
check connect to it. Use a lower-case identifier, and do not change it after
the first start: bootstrap does not run again. This file ignores
`PGBOUNCER_BACKEND_HOST` and `HAPROXY_*`. PgBouncer sizing comes from
`PGBOUNCER_MAX_CLIENT_CONN`, `PGBOUNCER_DEFAULT_POOL_SIZE` and
`PGBOUNCER_RESERVE_POOL_SIZE` (defaults 1000/25/5). Run
`scripts/check-env.sh .env.single-node docker-compose.single-node-no-haproxy.yml`
before the first start. Keep
`DEFAULT_POOL_SIZE + RESERVE_POOL_SIZE` per database/user pair, summed over
all pairs, below PostgreSQL `max_connections` (150) minus superuser,
replication and exporter connections.

Sizing examples:

| Host RAM | `POSTGRES_MEM_LIMIT` | `POSTGRES_SHARED_BUFFERS` | `POSTGRES_EFFECTIVE_CACHE_SIZE` |
| --- | --- | --- | --- |
| 8 GB | `4g` | `1GB` | `3GB` |
| 16 GB | `10g` | `2560MB` | `7680MB` |
| 32 GB | `22g` | `5632MB` | `16GB` |

Passwords may contain any character except `$`, which Compose treats as
variable syntax. Hex passwords avoid the question.

**PostgreSQL stores these passwords in roles at the first start only.**
Changing them in `.env.single-node` later does not change them in the database. Save
the file in a password manager before step 5. To rotate a password later, run
`ALTER ROLE` in PostgreSQL first, then update `.env.single-node` and recreate the
containers that use it.

## 4. Check the Bind Address

```bash
ip -4 addr | grep "<HOST_BIND_ADDRESS>"
```

If the address is not on a local interface (the host is behind NAT), Docker
fails with `cannot assign requested address`. In that case set
`HOST_BIND_ADDRESS=0.0.0.0` and restrict TCP 6432 to the application subnet
with the host firewall. Keep the other `*_BIND_ADDRESS` values on `127.0.0.1`.

## 5. Validate and Start

```bash
C="docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml"

$C config --quiet
$C up -d --build --remove-orphans
$C ps
```

The first start runs `initdb` and `patroni/bootstrap.sh`. Allow up to two
minutes for `postgres` to become healthy. `--remove-orphans` removes an
`haproxy` container left over from `docker-compose.single-node.yml` in the
same project.

The entrypoints handle the host-ownership problems of bind mounts on Linux.
PgBouncer's entrypoint is baked into the image, not bind-mounted. Patroni's
entrypoint gives `./backup` to the `postgres` user and stages
`./pgbackrest/ssh` into `~postgres/.ssh` with modes 700/600.

## 6. Verify

```bash
ENV_FILE="$PWD/.env.single-node" ./scripts/diagnose-deployments.sh direct
$C exec postgres patronictl -c /tmp/patroni.yml list
$C exec postgres patronictl -c /tmp/patroni.yml show-config | grep failsafe_mode
```

Expected: `PASS=6 FAIL=0`, one member `postgres` with role `Leader` and state
`running`, and `failsafe_mode: true`.

Application path through PgBouncer, run from another machine in the
application subnet:

```bash
psql "host=<host> port=6432 dbname=appdb user=appuser" -c 'select 1'
```

Published ports, where only 6432 should be on the private address:

```bash
$C ps --format '{{.Service}}\t{{.Ports}}'
```

Prometheus targets: `postgres`, `pgbouncer`, `patroni`, `etcd` and
`prometheus` should be `up`. `postgres-replica` is always down in this mode
and can be ignored.

```bash
$C exec prometheus wget -qO- 'http://localhost:9090/api/v1/query?query=up'
```

## 7. Access

| Purpose | How |
| --- | --- |
| Applications | `host=<host> port=6432 dbname=appdb user=appuser`, transaction pooling |
| Administration | `$C exec postgres psql -U postgres -d appdb` |
| Grafana / Prometheus | `ssh -L 3000:127.0.0.1:3000 -L 9090:127.0.0.1:9090 <user>@<host>`, then `http://localhost:3000` |

Transaction pooling does not keep session state between transactions:
session `SET`, advisory locks, `LISTEN` and temporary tables do not survive.
Applications that need session state must connect another way.

### Application Connection Settings

PgBouncer removes the cost of a PostgreSQL backend per client connection, but
an application that opens a new connection for every request still pays TCP,
SCRAM authentication and session setup on each one. Measured against this
PgBouncer configuration (PostgreSQL 18.7 with the `patroni.yml` parameters,
PgBouncer 1.22, same host, Django 5.2, four queries per request):

| Client behaviour | Database time per request (p50) | Throughput, 16 threads |
| --- | --- | --- |
| New connection per request, direct to PostgreSQL | 9.5 ms | 191 req/s |
| New connection per request, through PgBouncer | 5.7 ms | 247 req/s |
| Application-side pool, through PgBouncer | 1.3 ms | 809 req/s |

PgBouncer itself is not the limit on one node: `pgbench -S` reached 28k
transactions/s through it against 35k direct (16 clients, 4 CPUs).

Applications must therefore keep a client-side pool of connections to
PgBouncer: for Django 5.1+, `OPTIONS["pool"]` (psycopg_pool) with
`CONN_MAX_AGE = 0`; for SQLAlchemy, its default `QueuePool`. Also:

- Use `127.0.0.1` or the host IP, not `localhost`, so the client never tries
  IPv6 `::1` first.
- Disable server-side cursors (Django `DISABLE_SERVER_SIDE_CURSORS = True`):
  a `WITH HOLD` cursor opened in one transaction may be fetched on another
  server connection.
- Prepared statements are supported (`max_prepared_statements = 100`), so
  psycopg 3 automatic preparation can stay on.
- Set a `connect_timeout` (5 s) and TCP keepalives on the client so an
  unreachable PgBouncer fails fast.
- Size the client pools so that `processes x pool max_size`, summed over all
  applications, stays below `PGBOUNCER_MAX_CLIENT_CONN`. Only active
  transactions use a PostgreSQL connection (`PGBOUNCER_DEFAULT_POOL_SIZE`).
- A client that waits more than `query_wait_timeout` (30 s) for a server
  connection gets an error instead of hanging: watch
  `pgbouncer_pools_client_waiting_connections` and raise
  `PGBOUNCER_DEFAULT_POOL_SIZE` if clients wait regularly.
- The server time zone is `UTC`. Django and most drivers compare it with
  `UTC` and send `SET TIME ZONE` on every new connection when it differs.

## 8. Enable Backups

`PG_ARCHIVE_MODE=on` with a repository that does not work makes every WAL
segment fail to archive. `pg_wal` then grows until the disk is full. Enable
archiving only after the repository works:

1. Prepare a repository on **another** machine. Fill `PGBACKREST_REPO1_HOST`,
   `PGBACKREST_REPO1_HOST_USER`, `PGBACKREST_REPO1_PATH` and
   `PGBACKREST_REPO1_HOST_PORT`, and put the SSH key and `known_hosts` in
   `pgbackrest/`. See
   [pgbackrest-ssh-setup.md](../operations/pgbackrest-ssh-setup.md).
2. Set `PG_ARCHIVE_MODE=on` in `.env.single-node` and recreate: `$C up -d`.
3. For a cluster that already exists, also change the stored setting. A
   change to `archive_mode` needs a PostgreSQL restart:

   ```bash
   $C exec postgres patronictl -c /tmp/patroni.yml edit-config --force \
     -s postgresql.parameters.archive_mode=on
   $C exec postgres patronictl -c /tmp/patroni.yml restart pg-nexus --force
   ```

4. Create the stanza and take the first full backup:
   `$C exec postgres bash /scripts/init.sh`.
5. Check archiving: `$C exec postgres psql -U postgres -c 'select * from pg_stat_archiver'`.
   `failed_count` must stay at 0.
6. Schedule backups from the host's crontab:

   ```cron
   0 1 * * 0   cd /opt/pg-nexus && COMPOSE_FILE=docker-compose.single-node-no-haproxy.yml ENV_FILE=/opt/pg-nexus/.env.single-node PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh full
   0 1 * * 1-6 cd /opt/pg-nexus && COMPOSE_FILE=docker-compose.single-node-no-haproxy.yml ENV_FILE=/opt/pg-nexus/.env.single-node PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh incr
   ```

Restore procedures: [restore-and-volumes.md](../operations/restore-and-volumes.md).

## Updating

```bash
git pull
$C up -d --build --remove-orphans
```

Patroni copies the `bootstrap.dcs` section of `patroni/patroni.yml` into etcd
only when it creates the cluster. Later changes to that section do not reach
a running cluster. Apply them with `patronictl edit-config`. For example, a
cluster created before `failsafe_mode` and weekday log rotation were added:

```bash
$C exec postgres patronictl -c /tmp/patroni.yml edit-config --force \
  -s failsafe_mode=true \
  -s postgresql.parameters.log_filename=postgresql-%a.log \
  -s postgresql.parameters.log_truncate_on_rotation=on
```

A cluster created before the PostgreSQL 18 tuning (UTC time zone, I/O
prefetch, autovacuum throughput, replication-slot disk guard). None needs a
restart. PgBouncer keeps the server parameters it saw first, so restart it
afterwards so that clients see `TimeZone=UTC`:

```bash
$C exec postgres patronictl -c /tmp/patroni.yml edit-config --force \
  -s postgresql.parameters.timezone=UTC \
  -s postgresql.parameters.log_timezone=UTC \
  -s postgresql.parameters.maintenance_io_concurrency=200 \
  -s postgresql.parameters.autovacuum_vacuum_cost_limit=2000 \
  -s postgresql.parameters.max_slot_wal_keep_size=16GB
$C restart pgbouncer
$C exec postgres psql -U postgres -Atc "select name, setting, pending_restart from pg_settings where name in ('TimeZone','max_slot_wal_keep_size')"
```

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| etcd restarts, `open /etc/etcd/tls/server.key: permission denied` | Key not owned by root. Run `sudo chown 0:0 tls/etcd/etcd/server.key` |
| `postgres` exits with `Missing etcd TLS file` | Step 2 not done, or empty directories created by an earlier `up`. Remove them and regenerate |
| PgBouncer exits with `permission denied` on the entrypoint | An old compose file bind-mounts `docker-entrypoint.sh` with mode 0644. Use the current file and rebuild |
| `cannot assign requested address` | `HOST_BIND_ADDRESS` is not on a local interface (step 4) |
| PostgreSQL turns read-only when etcd is briefly down | Cluster created without `failsafe_mode`. Apply it (see Updating) |
| `pg_wal` keeps growing | `archive_mode=on` with a broken repository. Check `pg_stat_archiver`, fix the repository, or set `archive_mode=off` |
| Login works directly but fails through PgBouncer | Password changed in `.env.single-node` after bootstrap. Align it with `ALTER ROLE` and recreate `pgbouncer` |

Logs: `$C logs --tail 200 <service>`. Docker keeps at most 5 × 50 MB per
service. PostgreSQL's own log is in `log/postgresql-<weekday>.log` inside the
data directory, and each file is overwritten a week later.

Never run `docker compose down -v` or remove the `postgres_data` volume unless
data loss is intended and a restore from backup has been tested.
