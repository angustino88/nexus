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
| `etcd` | `quay.io/coreos/etcd:v3.5.37` | Distributed configuration store for Patroni leader election |
| `postgres` | Custom (Patroni + PG18 + pgBackRest) | Patroni-managed PostgreSQL member |
| `postgres-replica` | Same image (profile: `replica`) | Second Patroni member — streaming replica or promoted leader |
| `haproxy` | `haproxy:3.2-alpine` | TCP proxy with Patroni REST health checks for write/read routing |
| `pgbouncer` | Custom (Alpine + PgBouncer) | Transaction-mode connection pooler |
| `postgres-exporter` | `prometheuscommunity/postgres-exporter:v0.20.1` | PostgreSQL metrics for Prometheus |
| `postgres-replica-exporter` | Same (profile: `replica`) | Replica instance metrics |
| `pgbouncer-exporter` | `quay.io/prometheuscommunity/pgbouncer-exporter:v0.12.1` | PgBouncer pool metrics |
| `node-exporter` | `quay.io/prometheus/node-exporter:v1.13.1` | CPU, memory and disk of the host |
| `backup-exporter` | Same image as `postgres` | Age of the newest pgBackRest backup |
| `prometheus` | `prom/prometheus:v3.14.0` | Metrics scraping and storage |
| `grafana` | `grafana/grafana:12.3.11` | Dashboards and alerting |

## High Availability

### Patroni + etcd

Patroni runs inside each PostgreSQL container and manages the cluster lifecycle:

1. **Leader election**: Patroni members compete for a leader key in etcd. The winner becomes the primary; all others become streaming replicas.
2. **Health monitoring**: Each member maintains a heartbeat with etcd every `loop_wait` (4s). If the leader misses its heartbeat for `ttl` (20s), the lease expires.
3. **Automatic promotion**: When the leader lease expires, the healthiest replica acquires the key and is promoted to primary.
4. **Fencing**: `pg_rewind` prevents a stale former leader from diverging. When the old primary restarts, Patroni rewinds it and reattaches it as a replica.
5. **Configuration management**: PostgreSQL parameters, HBA rules, and DCS settings are stored in etcd and applied cluster-wide — no per-node configuration drift.

**Key DCS parameters:**

| Parameter | Value | Effect |
|-----------|-------|--------|
| `ttl` | 20s | Leader lease duration |
| `loop_wait` | 4s | Health check interval |
| `retry_timeout` | 8s | DCS operation retry window. `loop_wait + 2 x retry_timeout` must not exceed `ttl` |
| `maximum_lag_on_failover` | 32 MB | Maximum replica lag allowed for promotion |
| `primary_start_timeout` | 300s | Grace period for leader to start before failover |
| `use_pg_rewind` | true | Automatic timeline divergence repair |
| `use_slots` | true | Replication slots for WAL retention |

### HAProxy Routing

HAProxy provides automatic traffic routing without any application-level changes:

**Write backend** (port 5432 internal, exposed as `HAPROXY_WRITE_PORT`):
- Checks `GET /primary` on Patroni REST API (port 8008)
- Routes all writes to whichever node returns HTTP 200
- Routes to the current Patroni Primary; the other host becomes active after promotion

**Read backend** (port 5433 internal, exposed as `HAPROXY_READ_PORT`):
- Checks `GET /replica` on Patroni REST API
- Round-robin across the streaming replicas; falls back to the leader when none is available
- For reporting and analytics that tolerate replica lag

**Operational features:**
- `on-marked-down shutdown-sessions` — closes sessions to a member that stops being leader, so clients reconnect to the new one instead of hanging
- TCP keepalive (`clitcpka`, `srvtcpka`) — detect dead connections
- 30-minute client/server timeouts — support long-running queries
- Docker DNS resolver — handles container recreation without restart
- Prometheus `/metrics` endpoint on the stats port
- `init-addr none` — gracefully handles missing replica containers

### PgBouncer

PgBouncer sits in front of HAProxy and provides connection pooling:

- **Transaction mode**: Connections are returned to the pool after each transaction, allowing 1 000 client connections to be served by 25 backend connections.
- **Reserve pool**: 5 extra connections activate when the main pool is exhausted (3s timeout).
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
T+20s   etcd lease expires (ttl=20s)
T+20s   Healthiest replica acquires leader key
T+21s   Replica promoted to primary
T+23s   HAProxy sees /primary → 200 on the new leader and routes to it
T+25s   PgBouncer has reconnected; writes work again
Later   Old primary restarts → pg_rewind → rejoins as replica
```

In a test on one machine with the two-member stack, writes resumed after 21 to
27 seconds. The sequence is illustrative; actual failover time depends on Patroni,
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

- All passwords injected via environment variables from the `.env.<name>` file
- Runtime environment files are git-ignored; deployment templates under `deploy/` contain placeholders only
- PgBouncer generates `userlist.txt` at container start from env vars
- Patroni receives credentials through environment variables (never in its YAML or in images)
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

## PostgreSQL Tuning

All values, the reasons for them and the host sizing table are in
[standard-setup.md](standard-setup.md). They come from `patroni/patroni.yml`,
are stored in etcd, and apply to every member.

## Resource Governance

| Service | Memory Limit | CPU Limit | Configurable Via |
|---------|-------------|-----------|------------------|
| `postgres` | 4 GB | 2 cores | `POSTGRES_MEM_LIMIT` / `POSTGRES_CPU_LIMIT` |
| `postgres-replica` | 4 GB | 2 cores | Same variables |
| `postgres` (shm) | 1 GB | — | `shm_size` in Compose |

## Network Topology

Each Compose project gets a project-scoped default bridge network and named
volumes. Set `COMPOSE_PROJECT` in the selected environment file when
multiple clusters share a host. A two-host deployment requires routed private
network connectivity between the hosts and explicit firewall rules for
PostgreSQL, Patroni, etcd, HAProxy, and the backup repository.

| Service | Internal Ports | External Ports |
|---------|---------------|----------------|
| etcd | 2379, 2380, 2381 | Internal only on one host; published on `HOST_BIND_ADDRESS` in the multi-host stacks |
| postgres | 5432, 8008 | `POSTGRES_PORT` (5432 in the single-node example) |
| postgres-replica | 5432, 8008 | `POSTGRES_REPLICA_PORT` (5434) |
| haproxy | 5432, 5433, 7000 | `HAPROXY_WRITE_PORT` (5000), `HAPROXY_READ_PORT` (5001), `HAPROXY_STATS_PORT` (7000) |
| pgbouncer | 6432 | `PGBOUNCER_PORT` (6432) |
| postgres-exporter | 9187 | — (internal only) |
| pgbouncer-exporter | 9127 | — (internal only) |
| node-exporter | 9100 | Internal only on one host; `NODE_EXPORTER_PORT` (9100) in the multi-host stacks |
| backup-exporter | 9854 | Internal only on one host; `BACKUP_EXPORTER_PORT` (9854) in the multi-host stacks |
| prometheus | 9090 | `PROMETHEUS_PORT` (9090 monitoring, 9091 two-member HA) |
| grafana | 3000 | `GRAFANA_PORT` (3000) |

## Known Limitations

1. **Third etcd member required**: Two database hosts alone cannot provide a surviving etcd majority after one host fails. Place a third etcd member on an independent Witness or managed service.
2. **Two PostgreSQL members**: The design has only one Standby. After promotion, there is no additional database replica until the failed host returns.
3. **Remote backup required**: Store the pgBackRest repository outside both database hosts. A repository on either database host does not protect against host loss.
4. **Proxy endpoint required**: HAProxy and PgBouncer must run on both database hosts behind a VIP, DNS failover mechanism, or external load balancer.
5. **No TLS for database traffic**: etcd uses mutual TLS, but PostgreSQL, PgBouncer, HAProxy and Patroni REST use plaintext TCP. Add TLS for traffic crossing untrusted or shared networks.
6. **Synchronous replication disabled**: `synchronous_mode: false` means the replica may lag behind the primary and recent committed transactions may be lost after a primary failure. Enable synchronous replication only after evaluating write-latency and availability requirements.
7. **Connection recovery required**: Existing database connections can break during failover. Applications must implement connection retry and transaction retry where safe.
