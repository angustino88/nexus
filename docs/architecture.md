# pg-nexus — Architecture

Two-host PostgreSQL high-availability design using Patroni-managed PostgreSQL
members, etcd leader election, automatic failover routing, connection
pooling, pgBackRest backups, and Prometheus/Grafana observability. The
database members run on separate hosts; shared coordination and backup services
must not depend on either database host alone.

## Primary, Standby, and Witness

The production topology uses three separate hosts. For single-machine functional
testing, `docker-compose.two-member-ha.yml` represents those same roles as five
containers on one Docker engine: two PostgreSQL/Patroni members and three
etcd members. The single-machine simulation uses Docker DNS names and separate volumes;
it does not provide host-level failure isolation.

The recommended two-host layout is:

| Host | Services | Purpose |
|------|------------------|---------|
| `Primary` | PostgreSQL + Patroni, HAProxy, PgBouncer, etcd member | Initial database member and traffic endpoint |
| `Standby` | PostgreSQL + Patroni, HAProxy, PgBouncer, etcd member | Initial second database member and traffic endpoint |
| `Witness` or managed service | Third etcd member | Maintains etcd quorum when one host fails |
| Remote backup repository | pgBackRest repository | Keeps backups independent from both hosts |

The Witness must be in a different failure domain from the Primary and
Standby.
It may be a small VM or managed etcd-compatible service, but it must not be
hosted on either database host. Without the Witness, two database hosts can
run PostgreSQL replication, but automatic Patroni failover cannot be considered
safe after a host or network failure because a two-member etcd cluster has no surviving
majority.

Applications should use a stable VIP or external TCP load balancer in front of
PgBouncer port 6432 on both database hosts. Each PgBouncer forwards to its
local HAProxy, and each HAProxy selects the current Patroni leader. Direct
administrative or read-only clients may use separate stable endpoints in front
of the HAProxy write or read ports. Do not point applications directly at a
PostgreSQL member or a single database host.

### Full Stack Placement

The complete stack can be operated with two database hosts plus one small external
location for quorum and backups:

| Location | Services | Notes |
|----------|----------|-------|
| `Primary` | PostgreSQL + Patroni, etcd member 1, HAProxy, PgBouncer | Start this database host first |
| `Standby` | PostgreSQL + Patroni, etcd member 2, HAProxy, PgBouncer | Joins after the initial Primary |
| `Witness` | etcd member 3 | Small VM or managed service in a separate failure domain |
| `backup-node` | Remote pgBackRest repository | Separate persistent storage; may share the witness VM only for a low-risk deployment |
| `monitor-node` | Prometheus and Grafana | Recommended externally; may run on the Standby host if monitoring loss during its failure is acceptable |

This is deployed as separate host stacks. A single Docker Compose bridge
network cannot span the Primary and Standby; use private routed networking between
the hosts, or a host-level orchestration platform with a supported overlay
network. Patroni must reach every etcd member and every PostgreSQL member,
and the two HAProxy instances must be reachable through the client VIP,
load balancer, or DNS failover mechanism.

The minimum external footprint is one small third location running the third
etcd member and storing backups remotely. For stronger isolation, use
separate `witness`, `backup-node`, and `monitor-node` locations.

## System Diagram

```
                         ┌──────────────┐
                         │    Clients   │
                         └──────┬───────┘
                                │
                    Application VIP / TCP LB
                                │
               ┌────────────────┴────────────────┐
               │                                 │
        ┌──────▼──────┐                   ┌──────▼──────┐
        │ PgBouncer A │                   │ PgBouncer B │
        │      │      │                   │      │      │
        │ HAProxy A   │                   │ HAProxy B   │
        └──────┬──────┘                   └──────┬──────┘
               │                                 │
        ┌──────▼──────┐       streaming    ┌─────▼───────┐
        │ PostgreSQL  │───────────────────►│ PostgreSQL  │
        │ + Patroni   │                    │ + Patroni   │
        │   primary   │                    │   replica   │
        └──────┬──────┘                    └─────┬───────┘
               │                                 │
               └────────────────┬────────────────┘
                                │
                         Patroni DCS
                                │
               ┌────────────────┼────────────────┐
               │                │                │
        ┌──────▼──────┐  ┌──────▼──────┐  ┌──────▼──────┐
        │ etcd on     │  │ etcd on     │  │   Witness   │
        │ Primary host│  │ Standby host│  │ etcd member │
        │  member 1   │  │  member 2   │  │ etcd member │
        │             │  │             │  │      3      │
        └─────────────┘  └─────────────┘  └──────┬──────┘
                                                 │
                                        ┌────────▼────────┐
                                        │ Remote Backup   │
                                        │ pgBackRest repo │
                                        └─────────────────┘
```

## Components

| Service | Image | Role |
|---------|-------|------|
| `etcd` | `quay.io/coreos/etcd:v3.5.15` | Distributed configuration store for Patroni leader election |
| `postgres` | Custom (Patroni + PG18 + pgBackRest) | Patroni-managed PostgreSQL member |
| `postgres-replica` | Same image (profile: `replica`) | Second Patroni member — streaming replica or promoted leader |
| `haproxy` | `haproxy:2.9-alpine` | TCP proxy with Patroni REST health checks for write/read routing |
| `pgbouncer` | Custom (Alpine + PgBouncer) | Transaction-mode connection pooler |
| `postgres-exporter` | `prometheuscommunity/postgres-exporter:v0.20.1` | PostgreSQL metrics for Prometheus |
| `postgres-replica-exporter` | Same (profile: `replica`) | Replica instance metrics |
| `pgbouncer-exporter` | `quay.io/prometheuscommunity/pgbouncer-exporter:v0.12.1` | PgBouncer pool metrics |
| `prometheus` | `prom/prometheus:v3.14.0` | Metrics scraping and storage |
| `grafana` | `grafana/grafana:12.3.11` | Dashboards and alerting |

## High Availability

### Patroni + etcd

Patroni runs inside each PostgreSQL container and manages the cluster lifecycle:

1. **Leader election**: Patroni members compete for a leader key in etcd. The winner becomes the primary; all others become streaming replicas.
2. **Health monitoring**: Each member maintains a heartbeat with etcd every `loop_wait` (5s). If the leader misses its heartbeat for `ttl` (20s), the lease expires.
3. **Automatic promotion**: When the leader lease expires, the healthiest replica acquires the key and is promoted to primary.
4. **Fencing**: `pg_rewind` prevents a stale former leader from diverging. When the old primary restarts, Patroni rewinds it and reattaches it as a replica.
5. **Configuration management**: PostgreSQL parameters, HBA rules, and DCS settings are stored in etcd and applied cluster-wide — no per-node configuration drift.

**Key DCS parameters:**

| Parameter | Value | Effect |
|-----------|-------|--------|
| `ttl` | 20s | Leader lease duration |
| `loop_wait` | 5s | Health check interval |
| `retry_timeout` | 10s | DCS operation retry window |
| `maximum_lag_on_failover` | 1 MB | Maximum replica lag allowed for promotion |
| `master_start_timeout` | 300s | Grace period for leader to start before failover |
| `use_pg_rewind` | true | Automatic timeline divergence repair |
| `use_slots` | true | Replication slots for WAL retention |

### HAProxy Routing

HAProxy provides automatic traffic routing without any application-level changes:

**Write backend** (port 5432 internal, exposed as `HAPROXY_WRITE_PORT`):
- Checks `GET /primary` on Patroni REST API (port 8008)
- Routes all writes to whichever node returns HTTP 200
- Routes to the current Patroni Primary; the other host becomes active after promotion

**Read backend** (port 5433 internal, exposed as `HAPROXY_READ_PORT`):
- Checks `GET /health` on Patroni REST API
- Round-robin across all healthy nodes (primary + replicas)
- Ideal for reporting, analytics, and read-heavy workloads

**Operational features:**
- `nbthread 4` — multi-threaded for higher throughput
- TCP keepalive (`clitcpka`, `srvtcpka`) — detect dead connections
- 30-minute client/server timeouts — support long-running queries
- Docker DNS resolver — handles container recreation without restart
- Prometheus `/metrics` endpoint on the stats port
- `init-addr none` — gracefully handles missing replica containers

### PgBouncer

PgBouncer sits in front of HAProxy and provides connection pooling:

- **Transaction mode**: Connections are returned to the pool after each transaction, allowing 1 000 client connections to be served by 25 backend connections.
- **Reserve pool**: 5 extra connections activate when the main pool is exhausted (3s timeout).
- **DNS caching**: `dns_max_ttl: 15s` ensures failover DNS changes propagate quickly.
- **TCP keepalive**: 30s idle detection for dead backends.
- **Application tracking**: `application_name_add_host` appends client IP to `application_name` in `pg_stat_activity`.

The two PgBouncer instances do not replicate pool state, and they do not need
to. They are interchangeable connection-pool processes with the same users and
backend configuration. The application-facing TCP load balancer should health
check both instances and send new connections only to healthy PgBouncer nodes.
If either database host fails, clients reconnect through the surviving
PgBouncer; its HAProxy routes each backend connection to the Patroni leader.

For Django, use the stable PgBouncer endpoint as the default database:

```python
import os

DATABASES = {
       "default": {
              "ENGINE": "django.db.backends.postgresql",
              "NAME": "appdb",
              "USER": "appuser",
              "PASSWORD": os.environ["DATABASE_PASSWORD"],
              "HOST": os.environ["DATABASE_HOST"],  # VIP or TCP load-balancer DNS
              "PORT": "6432",
              "CONN_MAX_AGE": 0,
              "DISABLE_SERVER_SIDE_CURSORS": True,
              "OPTIONS": {"application_name": "django"},
       }
}
```

`CONN_MAX_AGE = 0` lets PgBouncer own connection reuse, and disabling
server-side cursors avoids session-bound cursors with transaction pooling. The
configured PgBouncer path is write-capable and routes to HAProxy port 5432. The
HAProxy read frontend on port 5433 is separate; using it from Django requires a
second database alias and a database router, and callers must tolerate replica
lag and read-after-write inconsistency.

### Failover Timeline

```
T+0s    Leader crashes / network partition
T+5s    Patroni loop detects missed heartbeat
T+20s   etcd lease expires (ttl=20s)
T+20s   Healthiest replica acquires leader key
T+21s   Replica promoted to primary
T+23s   HAProxy health check detects new /primary → 200
T+23s   PgBouncer traffic rerouted to new primary
T+25s   Old primary restarts → pg_rewind → rejoins as replica
```

This sequence is illustrative; actual failover time depends on Patroni,
etcd, PostgreSQL promotion, HAProxy health checks, network conditions, and
application reconnect behavior. It must be measured during failure testing.

## Security Model

### Authentication Chain

```
Client → SCRAM-SHA-256 → PgBouncer → HAProxy → PostgreSQL (SCRAM-SHA-256)
```

### pg_hba.conf Rules (managed by Patroni DCS)

| Type | Database | User | Address | Method |
|------|----------|------|---------|--------|
| local | all | all | — | trust |
| host | replication | replicator | 127.0.0.1/32 | scram-sha-256 |
| host | replication | replicator | ::1/128 | scram-sha-256 |
| host | all | all | 127.0.0.1/32 | scram-sha-256 |
| host | all | all | ::1/128 | scram-sha-256 |
| host | all | all | 172.16.0.0/12 | scram-sha-256 |
| host | replication | replicator | 172.16.0.0/12 | scram-sha-256 |
| host | all | all | 0.0.0.0/0 | **reject** |
| host | all | all | ::/0 | **reject** |

### Role Hierarchy

```
postgres (superuser)
├── app_role (nologin) ─── GRANT SELECT, INSERT, UPDATE, DELETE ON app.*
│   └── appuser (login, CONNECTION LIMIT 100)
├── app_readonly (nologin) ─── GRANT SELECT ON app.*
│   └── appuser (also member)
├── replicator (replication)
└── postgres_exporter (login, pg_monitor)
```

### Credential Management

- All passwords injected via environment variables from `.env`
- `Runtime environment files are git-ignored; deployment templates under `deploy/` contain placeholders only
- PgBouncer generates `userlist.txt` at container start from env vars
- Patroni templates credentials into its YAML at startup (never persisted in images)
- `REVOKE CREATE ON SCHEMA public FROM PUBLIC` applied at bootstrap

## Backup & Disaster Recovery

### pgBackRest Architecture

```
PostgreSQL → archive_command → pgBackRest → Remote SSH Repository
                                              ├── Full backups (retention: 4)
                                              ├── Diff backups (retention: 14)
                                              └── WAL archives (retention: 2 full cycles)
```

### Configuration

| Setting | Value | Purpose |
|---------|-------|---------|
| `compress-type` | zstd | Fast compression |
| `compress-level` | 3 | Balance speed/ratio |
| `archive-async` | yes | Non-blocking WAL archiving |
| `process-max` | 2 | Parallel backup threads |
| `delta` | yes | Only restore changed files |
| `start-fast` | yes | Immediate checkpoint before backup |

### Recovery Procedures

Physical restore and import commands are operational procedures rather than
architecture details. Follow the [restore and volume operations runbook](operations/restore-and-volumes.md)
and the [pgBackRest SSH setup guide](operations/pgbackrest-ssh-setup.md).

## Observability Stack

### Metrics Pipeline

```
PostgreSQL ──→ postgres-exporter ──→ Prometheus ──→ Grafana
PgBouncer  ──→ pgbouncer-exporter ─┘
Patroni    ──→ /metrics (REST API) ─┘
HAProxy    ──→ /metrics (stats)    ─┘
```

### PostgreSQL Diagnostics

| Extension | Configuration | Purpose |
|-----------|--------------|---------|
| `pg_stat_statements` | `track: all` | Query performance statistics |
| `auto_explain` | `log_min_duration: 3000ms` | Automatic EXPLAIN for slow queries |
| `pg_buffercache` | — | Buffer pool inspection |

### Logging

| Parameter | Value | Purpose |
|-----------|-------|---------|
| `log_min_duration_statement` | 500ms | Log slow queries |
| `log_checkpoints` | on | Checkpoint performance tracking |
| `log_lock_waits` | on | Lock contention visibility |
| `log_temp_files` | 0 | Log all temp file usage |
| `log_autovacuum_min_duration` | 250ms | Autovacuum performance tracking |
| `track_io_timing` | on | I/O latency in EXPLAIN ANALYZE |
| `track_functions` | all | Function call statistics |
| `track_activity_query_size` | 4096 | Full query text in pg_stat_activity |

## PostgreSQL Tuning

### Memory

| Parameter | Value | Rationale |
|-----------|-------|-----------|
| `shared_buffers` | 1 GB | ~25% of container memory limit |
| `effective_cache_size` | 3 GB | ~75% of container memory limit |
| `work_mem` | 8 MB | Per-sort/hash operation memory |
| `maintenance_work_mem` | 256 MB | VACUUM, CREATE INDEX, ALTER TABLE |
| `huge_pages` | try | Use transparent huge pages if available |

### WAL & Checkpoints

| Parameter | Value | Rationale |
|-----------|-------|-----------|
| `wal_compression` | zstd | Reduce WAL I/O and network bandwidth |
| `checkpoint_timeout` | 15 min | Less frequent, larger checkpoints |
| `checkpoint_completion_target` | 0.9 | Spread checkpoint I/O evenly |
| `min_wal_size` | 512 MB | Preallocated WAL space |
| `max_wal_size` | 4 GB | Maximum WAL between checkpoints |

### Parallelism & Planner

| Parameter | Value | Rationale |
|-----------|-------|-----------|
| `max_parallel_workers` | 8 | Total parallel worker processes |
| `max_parallel_workers_per_gather` | 4 | Per-query parallel workers |
| `max_parallel_maintenance_workers` | 2 | Parallel CREATE INDEX, VACUUM |
| `effective_io_concurrency` | 200 | SSD-optimized I/O scheduling |
| `random_page_cost` | 1.1 | SSD-optimized cost model |
| `default_statistics_target` | 500 | More accurate planner statistics |
| `jit` | on | JIT compilation for complex queries |

### Autovacuum

| Parameter | Value | Rationale |
|-----------|-------|-----------|
| `autovacuum_max_workers` | 4 | More aggressive dead-tuple cleanup |
| `autovacuum_vacuum_scale_factor` | 0.05 | Vacuum after 5% row changes (default 20%) |
| `autovacuum_analyze_scale_factor` | 0.02 | Analyze after 2% row changes (default 10%) |
| `autovacuum_vacuum_cost_delay` | 2ms | Minimal delay between vacuum I/O pages |

### Safety Timeouts

| Parameter | Value | Purpose |
|-----------|-------|---------|
| `idle_in_transaction_session_timeout` | 5 min | Kill abandoned open transactions |
| `statement_timeout` | 10 min | Prevent runaway queries |
| `lock_timeout` | 30s | Fail fast on lock contention |
| `tcp_keepalives_idle` | 60s | Detect dead TCP connections |
| `tcp_keepalives_interval` | 10s | Keepalive probe interval |
| `tcp_keepalives_count` | 6 | Probes before connection is dropped |

## Resource Governance

| Service | Memory Limit | CPU Limit | Configurable Via |
|---------|-------------|-----------|------------------|
| `postgres` | 4 GB | 2 cores | `POSTGRES_MEM_LIMIT` / `POSTGRES_CPU_LIMIT` |
| `postgres-replica` | 4 GB | 2 cores | Same variables |
| `postgres` (shm) | 256 MB | — | `shm_size` in Compose |

## Network Topology

Each Compose project gets a project-scoped default bridge network and named
volumes. Set `COMPOSE_PROJECT` in the selected environment file when
multiple clusters share a host. A two-host deployment requires routed private
network connectivity between the hosts and explicit firewall rules for
PostgreSQL, Patroni, etcd, HAProxy, and the backup repository.

| Service | Internal Ports | External Ports |
|---------|---------------|----------------|
| etcd | 2379, 2380 | — (internal only) |
| postgres | 5432, 8008 | `POSTGRES_PORT` (5432 in the single-node example) |
| postgres-replica | 5432, 8008 | `POSTGRES_REPLICA_PORT` (5434) |
| haproxy | 5432, 5433, 7000 | `HAPROXY_WRITE_PORT` (5000), `HAPROXY_READ_PORT` (5001), `HAPROXY_STATS_PORT` (7000) |
| pgbouncer | 6432 | `PGBOUNCER_PORT` (6432) |
| postgres-exporter | 9187 | — (internal only) |
| pgbouncer-exporter | 9127 | — (internal only) |
| prometheus | 9090 | `PROMETHEUS_PORT` (9090 monitoring, 9091 two-member HA) |
| grafana | 3000 | `GRAFANA_PORT` (3000) |

## Known Limitations

1. **Third etcd member required**: Two database hosts alone cannot provide a surviving etcd majority after one host fails. Place a third etcd member on an independent Witness or managed service.
2. **Two PostgreSQL members**: The design has only one Standby. After promotion, there is no additional database replica until the failed host returns.
3. **Remote backup required**: Store the pgBackRest repository outside both database hosts. A repository on either database host does not protect against host loss.
4. **Proxy endpoint required**: HAProxy and PgBouncer must run on both database hosts behind a VIP, DNS failover mechanism, or external load balancer.
5. **No TLS**: Internal communication between services uses plaintext TCP. Add TLS for traffic crossing untrusted or shared networks.
6. **Synchronous replication disabled**: `synchronous_mode: false` means the replica may lag behind the primary and recent committed transactions may be lost after a primary failure. Enable synchronous replication only after evaluating write-latency and availability requirements.
7. **Connection recovery required**: Existing database connections can break during failover. Applications must implement connection retry and transaction retry where safe.
