# pg-nexus

PostgreSQL 18 with separate single-node, local two-member, and multi-host deployment modes. Choose one mode before
starting Docker; do not combine their Compose files or environment files.

## Deployment Modes

| Mode | Hosts | Compose file | Environment file | Use case |
|------|-------|--------------|------------------|----------|
| Single-node lab | One host | `docker-compose.single-node.yml` | `deploy/single-node.env.example` copied to `.env.single-node` | Local development and testing |
| Single-node production (no HAProxy) | One host | `docker-compose.single-node-no-haproxy.yml` | `deploy/single-node.env.example` copied to `.env.single-node` | One production host without failover. See [docs/deployment/single-node-no-haproxy.md](docs/deployment/single-node-no-haproxy.md) |
| Local two-member HA test | One host | `docker-compose.two-member-ha.yml` | `deploy/two-member-ha.env.example` copied to `.env.two-member-ha` | Test two database members and a third etcd Witness locally |
| HA Primary | Primary host | `docker-compose.database-host.yml` | `deploy/primary.env.example` copied to `.env.primary` | First database member |
| HA Standby | Standby host | `docker-compose.database-host.yml` | `deploy/standby.env.example` copied to `.env.standby` | Second database member |
| HA Witness | Witness host | `docker-compose.witness.yml` | `deploy/witness.env.example` copied to `.env.witness` | Third etcd quorum member |
| Central monitoring | Monitoring host | `docker-compose.monitoring.yml` | `deploy/monitoring.env.example` copied to `.env.monitoring` | Prometheus and Grafana for the HA hosts |
| Application ingress | Ingress host | `docker-compose.load-balancer.yml` | `deploy/load-balancer.env.example` copied to `.env.load-balancer` | One stable endpoint in front of both PgBouncers |

**Env file naming:** the template `deploy/<name>.env.example` is always copied
to `.env.<name>` in the repository root, and every command passes it with
`--env-file .env.<name>`. Don't use a bare `.env`: Compose reads it
automatically whenever `--env-file` is left out, which can silently apply the
wrong stack's settings. Validate any pair with
`scripts/check-env.sh .env.<name> <compose-file>`.

The HA deployment requires three separate Linux hosts or VMs: one Primary,
one Standby, and one Witness. The Primary and Standby each run PostgreSQL,
Patroni, etcd, HAProxy, and PgBouncer. The Witness runs etcd only.

The names `Primary` and `Standby` describe the initial placement only.
Patroni can promote the Standby, so either database host may become the
active Primary after failover.

The local two-member HA test uses Docker service names instead of host IP
addresses and maps its client ports to `5500` (write), `5501` (read), and
`6543` (PgBouncer). It is useful for failover testing but does not provide
separate physical failure domains. Its Compose filename is historical and does
not require a specific host platform.

## Stack Overview

| Layer | Component | Purpose |
|-------|-----------|---------|
| **Database** | PostgreSQL 18 × 2 | Primary + streaming replica managed by Patroni |
| **HA Orchestration** | Patroni 4.1.5 + etcd 3.5.15 | Automatic leader election, promotion, and fencing |
| **Routing** | HAProxy 2.9 | Automatic write/read routing via Patroni REST health checks |
| **Pooling** | PgBouncer | Transaction-mode connection pooling (up to 1 000 clients) |
| **Backup** | pgBackRest | WAL archiving, full/diff/incr backups, PITR |
| **Monitoring** | Prometheus + Grafana | Metrics from PostgreSQL, PgBouncer, Patroni, and HAProxy |

Architecture details: [docs/architecture.md](docs/architecture.md)

Standard setup and parameters: [docs/standard-setup.md](docs/standard-setup.md)

Testing and diagnostics: [docs/testing/README.md](docs/testing/README.md)

The complete multi-host procedure is in [deploy/README.md](deploy/README.md).

The complete remote pgBackRest SSH setup is in
[docs/operations/pgbackrest-ssh-setup.md](docs/operations/pgbackrest-ssh-setup.md).

## Prerequisites

- Docker Engine ≥ 24 with Docker Compose v2
- At least 4 GB memory available to Docker
- A host with bind-mount-compatible Docker storage
- A configured pgBackRest SSH repository for production backups

## Single-Node Lab Quick Start

Use this only for a single-host lab. It creates a local PostgreSQL member and
an optional local replica named `postgres-replica`.

**Fastest path (development / testing):** one script creates
`.env.single-node` with random passwords, generates the etcd TLS certificates,
creates the bind-mount files, validates everything and starts the stack:

```bash
scripts/dev-setup.sh                         # single-node lab: prepare + start; safe to re-run
scripts/dev-setup.sh single-node-no-haproxy  # same layout as single-node production
scripts/dev-setup.sh two-member-ha           # Primary + Standby + Witness on one machine
scripts/dev-setup.sh <stack> --prepare       # prepare + check only
scripts/dev-setup.sh <stack> --reset         # stop and DELETE that stack's data (asks to confirm)
```

The multi-host stacks (Primary, Standby, Witness, monitoring, ingress) need
real host addresses, so they have no automatic setup: see
[deploy/README.md](deploy/README.md).

`--reset` deletes the stack's volumes, including the database, and there is
no backup. It lists the volumes and asks you to type the project name
(`CONFIRM_RESET=<project>` when there is no terminal). It refuses any stack
whose env file does not look like a loopback-only lab, because a production
host can use the same env file name and volume names. `docker compose ... down`
without `-v` stops a stack and keeps its data. To keep a copy of the lab
database before a reset, dump it and restore it afterwards:

```bash
C="docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml"
$C exec -T postgres pg_dump -U postgres -Fc appdb > appdb.dump
scripts/dev-setup.sh single-node-no-haproxy --reset
scripts/dev-setup.sh single-node-no-haproxy
$C exec -T postgres pg_restore -U postgres -d appdb --no-owner < appdb.dump
```

The manual steps it performs:

```bash
# 1. Create and configure the environment file
cp deploy/single-node.env.example .env.single-node
# Edit .env.single-node — replace every CHANGE_ME value, then check it:
chmod 600 .env.single-node
scripts/check-env.sh .env.single-node docker-compose.single-node.yml

# 1b. Generate etcd mTLS identities (etcd server + patroni/prometheus clients)
bash scripts/gen-etcd-certs.sh etcd
mkdir -p backup && touch pgbackrest/known_hosts

# 2. Start the single-host lab stack (PostgreSQL replica is opt-in)
docker compose --env-file .env.single-node -f docker-compose.single-node.yml up -d --build

# 3. Verify
docker compose --env-file .env.single-node -f docker-compose.single-node.yml ps
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml list
```

## Multi-Host HA Quick Start

Copy the repository to all three hosts. On each host, copy the matching
template to `.env.<template-name>` (`.env.witness`, `.env.primary`,
`.env.standby`), replace every address and password, and validate before
starting:

```bash
# On the Witness host
cp deploy/witness.env.example .env.witness
scripts/check-env.sh .env.witness docker-compose.witness.yml
docker compose --env-file .env.witness -f docker-compose.witness.yml up -d

# On the initial Primary host
cp deploy/primary.env.example .env.primary
docker compose --env-file .env.primary -f docker-compose.database-host.yml config --quiet
docker compose --env-file .env.primary -f docker-compose.database-host.yml up -d --build

# On the Standby host
cp deploy/standby.env.example .env.standby
docker compose --env-file .env.primary -f docker-compose.database-host.yml config --quiet
docker compose --env-file .env.primary -f docker-compose.database-host.yml up -d --build
```

Never use a lab env file (`.env.single-node`, `.env.two-member-ha`) with
`docker-compose.database-host.yml`, and never run the
single-host lab and HA deployment together on the same machine. The HA
Compose files intentionally use the same service names on their respective
hosts. Generated container names and host ports depend on the Compose project
and environment configuration.

## Local Two-Member HA Test Quick Start

This mode runs an initial Primary, an initial Standby, and an etcd Witness as
separate containers on one Docker engine. It is separate from both the
single-node lab and the production multi-host deployment:

```bash
cp deploy/two-member-ha.env.example .env.two-member-ha
# Replace all CHANGE_ME values in .env.two-member-ha
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml up -d --build
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml ps
docker compose --env-file .env.two-member-ha \
    -f docker-compose.two-member-ha.yml exec postgres-primary \
    patronictl -c /tmp/patroni.yml list
```

Monitoring is included in this simulation. Open Grafana at
`http://localhost:3000` and sign in with `GRAFANA_ADMIN_USER` and
`GRAFANA_ADMIN_PASSWORD` from `.env.two-member-ha`. Prometheus is available at
`http://localhost:9091`.

Verify the monitoring path from the Docker host:

```bash
curl http://localhost:3000/api/health
curl http://localhost:9091/-/ready
docker compose --env-file .env.two-member-ha \
    -f docker-compose.two-member-ha.yml exec prometheus \
    wget -qO- http://localhost:9090/api/v1/targets
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml ps
```

In Grafana, the provisioned `Prometheus` datasource and `postgres-overview`
dashboard are available after startup. The dashboard reads PostgreSQL,
Patroni, HAProxy, and PgBouncer metrics from the Compose service names.

Test the Local two-member HA endpoints with `localhost:5500` for writes, `localhost:5501`
for reads, and `localhost:6543` for PgBouncer. Stop one database member to
exercise Patroni failover:

```bash
docker compose --env-file .env.two-member-ha \
    -f docker-compose.two-member-ha.yml stop postgres-primary
docker compose --env-file .env.two-member-ha \
    -f docker-compose.two-member-ha.yml exec postgres-standby \
    patronictl -c /tmp/patroni.yml list
```

## Endpoints

| Service | Default Port | Description |
|---------|-------------|-------------|
| PgBouncer | `6432` | **Application entry point** — pooled connections through HAProxy |
| HAProxy write | `5000` | Direct write path (bypasses PgBouncer) — routes to current Patroni leader |
| HAProxy read | `5001` | Round-robin across all healthy nodes (leader + replicas) |
| HAProxy stats | `7000` | Stats dashboard + Prometheus `/metrics` endpoint |
| PostgreSQL primary | `5433` | Direct access (admin/replication only — not for applications) |
| PostgreSQL replica | `5434` | Direct read-only access (when replica profile is enabled) |
| Patroni REST | `8008` | Health/role endpoints (`/primary`, `/replica`, `/health`) — internal |
| Prometheus | `9091` | Metrics UI |
| Grafana | `3000` | Dashboards (default: admin / `GRAFANA_ADMIN_PASSWORD`) |

All ports are configurable via `.env`. Lab deployments bind them to
`127.0.0.1` by default: on the single-node files `HOST_BIND_ADDRESS` covers
PgBouncer and Grafana, `POSTGRES_BIND_ADDRESS` covers direct PostgreSQL and
HAProxy, and `PROMETHEUS_BIND_ADDRESS` covers Prometheus. Production
deployments require an explicit private `HOST_BIND_ADDRESS` and host firewall
policy.

## Connection Guide

### Application Writes (recommended path)

```
App → PgBouncer (:6432) → HAProxy (:5432 internal) → Patroni Leader
```

```bash
psql "host=localhost port=6432 user=appuser dbname=appdb"
```

### Read-Only / Analytics

```
App → HAProxy read (:5001) → round-robin(Leader, Replica)
```

### Administration

```bash
# Direct superuser access
psql "host=localhost port=5433 user=postgres dbname=postgres"

# Patroni cluster management
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml list
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml show-config
```

## Replica Management

The replica runs under the `replica` Compose profile — disabled by default.

```bash
# Enable replica
COMPOSE_PROFILES=replica docker compose --env-file .env.single-node \
    -f docker-compose.single-node.yml up -d

# Or set it permanently in .env
echo 'COMPOSE_PROFILES=replica' >> .env.single-node
docker compose --env-file .env.single-node -f docker-compose.single-node.yml up -d

# Check replication status
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml list
```

Patroni automatically bootstraps the replica through streaming replication. Do not use `pg_basebackup` manually.

```bash
# Stop replica (preserves data volume)
docker compose stop postgres-replica postgres-replica-exporter

# Remove replica containers (preserves data volume)
docker compose rm -f postgres-replica postgres-replica-exporter
```

## Failover & Switchover

Patroni manages all promotions automatically. **Never run `pg_ctl promote` directly** — it bypasses Patroni and causes split-brain.

### Planned Switchover (both nodes healthy)

```bash
# Interactive — Patroni picks the best candidate
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres bash /scripts/failover.sh switchover

# Or directly via patronictl
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml switchover --force
```

### Emergency Failover (leader unreachable)

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    --profile replica exec postgres-replica bash /scripts/failover.sh failover
```

### Automatic Failover

In the multi-host deployment, when the Patroni leader becomes unreachable,
etcd's lease expires after `ttl` seconds (default: 20s). Patroni then promotes
the healthiest replica automatically when `PATRONI_NOFAILOVER=false`. The
single-host lab stack is not an independent failure-domain design.

### What Happens After Failover

1. Patroni promotes the replica to leader
2. HAProxy detects `/primary` returning `200` on the new leader within seconds
3. PgBouncer traffic is rerouted transparently
4. The old primary, when restarted, uses `pg_rewind` to rejoin as a replica
5. No configuration changes needed anywhere

### Cluster Status

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml list
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres bash /scripts/failover.sh status
```

## Backups

pgBackRest is the production backup authority.

```bash
# One-time stanza initialization (after first primary start)
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec --user postgres postgres bash /scripts/init.sh

# Backups
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec --user postgres postgres bash /scripts/backup.sh full
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec --user postgres postgres bash /scripts/backup.sh diff
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec --user postgres postgres bash /scripts/backup.sh incr

# Verify repository
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec --user postgres postgres pgbackrest --stanza=main info
```

### Backup Configuration

| Setting | Value | Description |
|---------|-------|-------------|
| Retention (full) | 4 | Keep last 4 full backups |
| Retention (diff) | 14 | Keep last 14 differential backups |
| Retention (archive) | 2 | Keep WAL for last 2 full backups |
| Compression | zstd level 3 | Fast compression with good ratio |
| Parallel processes | 2 | Concurrent backup/restore threads |
| Delta restore | enabled | Only restore changed files |

### Restore

Use the canonical [restore and volume operations runbook](docs/operations/restore-and-volumes.md).
It covers logical imports, physical pgBackRest restores, and destructive volume
cleanup with Compose service commands.

## Monitoring

Production hardening, rollout requirements, and remaining managed-cloud parity
gaps are tracked in the
[production hardening guide](docs/production-hardening.md). Application ingress
deployment is covered by the
[application database ingress guide](docs/deployment/application-ingress.md).

### Scrape Targets

| Job | Target | Metrics |
|-----|--------|---------|
| `postgres` | `postgres-exporter:9187` | PostgreSQL instance metrics, replication lag, pg_stat_statements |
| `postgres-replica` | `postgres-replica-exporter:9187` | Replica instance metrics |
| `pgbouncer` | `pgbouncer-exporter:9127` | Pool saturation, wait times, client/server counts |
| `patroni` | `postgres:8008`, `postgres-replica:8008` | Patroni role, state, DCS health |
| `haproxy` | `haproxy:7000/metrics` | Backend health, connection rates, queue depth |

### Provisioned Alerts

Prometheus loads `prometheus/alert-rules.yml` for PostgreSQL, Patroni, etcd,
HAProxy, replication, connection, cache, and PgBouncer conditions. Alertmanager
is not yet deployed, so alerts are visible in Prometheus but do not notify an
on-call receiver.

### Grafana

Access at `http://localhost:3000`. The datasource, `pg-nexus Overview`, and
`pg-nexus Patroni & Replication` dashboards are auto-provisioned.

## PostgreSQL Tuning

Key parameters managed via Patroni DCS (applied cluster-wide):

| Parameter | Value | Purpose |
|-----------|-------|---------|
| `shared_buffers` | 1 GB | Database buffer cache (~25% of container memory) |
| `effective_cache_size` | 3 GB | Planner hint for OS page cache |
| `work_mem` | 8 MB | Per-sort/hash memory |
| `maintenance_work_mem` | 256 MB | VACUUM, CREATE INDEX |
| `wal_compression` | zstd | Reduce WAL volume and network bandwidth |
| `checkpoint_timeout` | 15 min | Less frequent checkpoints |
| `max_wal_size` | 4 GB | Allow WAL to grow between checkpoints |
| `default_statistics_target` | 500 | Better planner statistics |
| `shared_preload_libraries` | pg_stat_statements, auto_explain | Query diagnostics |
| `idle_in_transaction_session_timeout` | 5 min | Kill abandoned transactions |
| `statement_timeout` | 10 min | Prevent runaway queries |
| `lock_timeout` | 30 s | Fail fast on lock contention |
| `autovacuum_max_workers` | 4 | More aggressive dead-tuple cleanup |
| `jit` | on | JIT compilation for complex queries |

View or modify the live configuration:

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml show-config
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml edit-config
```

## Security

### Authentication

- **SCRAM-SHA-256** for all network connections (Docker bridge and loopback)
- **Trust** only for local Unix socket (container-internal admin)
- Explicit **reject-all** fallback rules for any address outside Docker networks
- All passwords sourced from environment variables — never committed to version control

### Role Hierarchy

| Role | Type | Scope | Purpose |
|------|------|-------|---------|
| `postgres` | Superuser | All | Administration only |
| `app_role` | Group (nologin) | `app` schema | Read-write on all tables/sequences |
| `app_readonly` | Group (nologin) | `app` schema | Read-only access |
| `appuser` | Login | `app` schema via `app_role` | Application connections |
| `replicator` | Replication | Streaming replication | Dedicated replication role |
| `postgres_exporter` | Login + `pg_monitor` | Monitoring views | Prometheus metrics collection |

### Network Security

- `pg_hba.conf` restricts network access to `172.16.0.0/12` (Docker bridge CIDR)
- Replication connections restricted to the `replicator` role only
- `REVOKE CREATE ON SCHEMA public FROM PUBLIC` (PG18 best practice)
- `NO_PROXY` set on all containers to prevent corporate proxy interception of internal traffic

## Maintenance

### Validate Configuration

```bash
scripts/check-env.sh .env.single-node docker-compose.single-node.yml
```

It rejects placeholder values, duplicate keys and CRLF line endings, warns
about keys the Compose file does not use, and runs `docker compose config`.
See [compose-and-diagnostics.md](docs/operations/compose-and-diagnostics.md).

### Rolling Restart (parameter changes requiring restart)

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres patronictl -c /tmp/patroni.yml restart pg-nexus --role any
```

### Reinitialize a Member

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    --profile replica exec postgres patronictl -c /tmp/patroni.yml reinit pg-nexus postgres-replica
```

### Clean Up Orphan Containers

```bash
docker compose --profile replica up -d --remove-orphans
```

### View PostgreSQL Logs

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres ls /var/lib/postgresql/18/docker/log/
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
    exec postgres cat /var/lib/postgresql/18/docker/log/postgresql-$(date +%Y-%m-%d).log
```

## File Structure

```
├── docker-compose.single-node.yml          # Service definitions
├── deploy/                         # Deployment files and environment templates
├── patroni/
│   ├── Dockerfile              # PostgreSQL 18 + Patroni + pgBackRest
│   ├── patroni.yml             # Patroni configuration template
│   ├── patroni-entrypoint.sh   # Container entrypoint (templating + privilege drop)
│   └── bootstrap.sh            # Post-init: roles, database, schema, extensions
├── haproxy/
│   └── haproxy.cfg             # Write/read routing + Prometheus metrics
├── pgbouncer/
│   ├── Dockerfile              # Alpine + PgBouncer
│   ├── pgbouncer.ini           # Connection pooler configuration
│   └── docker-entrypoint.sh    # Userlist generation from env vars
├── pgbackrest/
│   └── pgbackrest.conf         # Backup retention, compression, parallelism
├── prometheus/
│   └── prometheus.yml          # Scrape targets
├── grafana/
│   ├── dashboards/             # Pre-provisioned dashboard JSON
│   └── provisioning/           # Datasource and dashboard provisioning
├── scripts/
│   ├── init.sh                 # One-time pgBackRest stanza creation
│   ├── backup.sh               # Ad-hoc/scheduled backups
│   ├── failover.sh             # Patroni switchover/failover helper
│   └── healthcheck.sh          # PostgreSQL readiness check
└── docs/
    └── architecture.md         # Detailed system design
```

## Production Checklist

- [ ] Change all passwords in `.env` from placeholder values
- [ ] Configure pgBackRest SSH repository (`PGBACKREST_REPO1_*`)
- [ ] Install the pgBackRest SSH private key at `pgbackrest/ssh/id_ed25519`
- [ ] Create and verify `pgbackrest/known_hosts` for the remote repository host
- [ ] Run `scripts/init.sh` to create the backup stanza
- [ ] Schedule regular backups (cron calling `scripts/backup.sh`)
- [ ] Test restore and PITR on separate infrastructure
- [ ] Configure Grafana alerting rules for replication lag, backup age, pool saturation
- [ ] Deploy the three-member etcd topology from [deploy/README.md](deploy/README.md)
- [ ] Review `statement_timeout` and `idle_in_transaction_session_timeout` for your workload
- [ ] Set up log rotation or external log shipping
- [ ] Restrict exposed ports (bind to `127.0.0.1` in `.env` for non-public deployments)

## Configuration

| File | Purpose |
| --- | --- |
| [docker-compose.single-node.yml](docker-compose.single-node.yml) | Services, volumes, health checks, and replica profile |
| [deploy/single-node.env.example](deploy/single-node.env.example) | Single-node environment template |
| [pgbouncer/pgbouncer.ini](pgbouncer/pgbouncer.ini) | Connection pooling settings |
| [haproxy/haproxy.cfg](haproxy/haproxy.cfg) | Automatic write/read routing and health-check rules |
| [pgbackrest/pgbackrest.conf](pgbackrest/pgbackrest.conf) | Backup repository and retention settings |
| [docs/architecture.md](docs/architecture.md) | Architecture, security, scalability, and failover design |
| [docs/standard-setup.md](docs/standard-setup.md) | Standard single-node setup: parameters, sizing, application client settings |

## Important Notes

- Initialization scripts run only when a PostgreSQL data volume is empty. Changing `.env` passwords does not automatically rotate roles in an existing volume.
- Rotate existing credentials explicitly with `ALTER ROLE` during a controlled maintenance operation.
- Keep PostgreSQL, PgBouncer, Prometheus, and Grafana ports private or protected by a firewall in production.
- The replica provides read scaling and a failover target, but it is not a substitute for independent backups.