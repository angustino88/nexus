# Standard Setup and Parameters

Reference for the standard single-node production deployment
(`docker-compose.single-node-no-haproxy.yml`). The step-by-step procedure is in
[deployment/single-node-no-haproxy.md](deployment/single-node-no-haproxy.md).
The values below are the committed defaults. The files they come from are the
source of truth: `patroni/patroni.yml`, `pgbouncer/pgbouncer.ini`,
`deploy/single-node.env.example`.

## Layout

```text
Application (per process: client-side connection pool)
        │  TCP 6432, transaction pooling
        ▼
PgBouncer ──► PostgreSQL 18 (Patroni, one member) ──► etcd (mTLS)
        └── postgres-exporter, pgbouncer-exporter ──► Prometheus ──► Grafana
```

| Item | Standard |
| --- | --- |
| Compose file | `docker-compose.single-node-no-haproxy.yml` |
| Environment file | `.env.single-node`, copied from `deploy/single-node.env.example`, mode 600 |
| Published on the LAN | PgBouncer 6432 only (`HOST_BIND_ADDRESS`) |
| Loopback only | PostgreSQL 5432, Prometheus, Grafana (SSH tunnel) |
| Docker daemon | `"userland-proxy": false` in `/etc/docker/daemon.json` (recommended) |
| Backups | pgBackRest to an off-host repository, then `PG_ARCHIVE_MODE=on` |

## Host Sizing (`.env.single-node`)

| Host RAM | `POSTGRES_MEM_LIMIT` | `POSTGRES_SHARED_BUFFERS` | `POSTGRES_EFFECTIVE_CACHE_SIZE` | `POSTGRES_WORK_MEM` | `POSTGRES_MAINTENANCE_WORK_MEM` | `POSTGRES_MAX_WAL_SIZE` |
| --- | --- | --- | --- | --- | --- | --- |
| 8 GB | `4g` | `1GB` | `3GB` | `8MB` | `256MB` | `4GB` |
| 16 GB | `10g` | `2560MB` | `7680MB` | `16MB` | `512MB` | `8GB` |
| 32 GB | `22g` | `5632MB` | `16GB` | `32MB` | `1GB` | `16GB` |

Rule: memory limit about 60-70% of host RAM, `shared_buffers` about 25% of
the limit, `effective_cache_size` about 75% of the limit.
`work_mem` applies per sort or hash, several times per query: raise it in small
steps and watch `log_temp_files`. The last three columns are starting points, not
measured optima. `POSTGRES_CPU_LIMIT` is the number of cores given to
PostgreSQL. `max_wal_size` needs that much free disk on top of the data.

These values take effect when the cluster is created. Later, change the env file
and run `scripts/apply-dcs-config.sh`
([how](operations/cluster-operations.md#change-postgresql-settings)).

PgBouncer and HAProxy get 1 CPU each. PgBouncer is single-threaded and cannot use
more. At 0.5 CPU, `pgbench -S` through both reached 10k transactions/s; at 1 CPU,
14k (32 clients, two-member stack, 4-core machine).

## PostgreSQL 18 (`patroni/patroni.yml`)

| Area | Parameter | Value |
| --- | --- | --- |
| Connections | `max_connections` | from the env file (150). PgBouncer multiplexes clients onto these |
| Memory | `shared_buffers`, `effective_cache_size` | from `.env.single-node` |
| | `work_mem` / `maintenance_work_mem` | from the env file (8MB / 256MB) |
| | `huge_pages` | try |
| WAL | `wal_compression` | zstd |
| | `checkpoint_timeout` / `checkpoint_completion_target` | 15min / 0.9 |
| | `min_wal_size` / `max_wal_size` / `wal_keep_size` | 512MB / from the env file (4GB) / 1GB |
| | `max_slot_wal_keep_size` | 16GB (an abandoned slot cannot fill the disk) |
| I/O (SSD/NVMe) | `random_page_cost` | 1.1 |
| | `effective_io_concurrency` / `maintenance_io_concurrency` | 200 / 200 |
| | `io_method` | worker (PostgreSQL 18 default) |
| Planner | `default_statistics_target` | 100 (PostgreSQL default). Raise it per column where estimates are wrong. A global 500 cut throughput of an unprepared two-table join by 25% (9.7k to 7.2k tps) |
| | `jit` | off (OLTP) |
| Parallelism | `max_worker_processes` / `max_parallel_workers` / `max_parallel_workers_per_gather` | 6 / 4 / 2 |
| Time | `timezone` / `log_timezone` | UTC (exactly `UTC`: drivers send `SET TIME ZONE` per connection otherwise) |
| Autovacuum | `autovacuum_max_workers` | 4 |
| | `autovacuum_vacuum_scale_factor` / `autovacuum_analyze_scale_factor` | 0.05 / 0.02 |
| | `autovacuum_vacuum_cost_delay` / `autovacuum_vacuum_cost_limit` | 2ms / 2000 |
| Safety | `statement_timeout` / `lock_timeout` / `idle_in_transaction_session_timeout` | 10 min / 30 s / 5 min |
| | `tcp_keepalives_idle` / `interval` / `count` | 60 s / 10 s / 6 |
| Observability | `shared_preload_libraries` | `pg_stat_statements,auto_explain` |
| | `auto_explain.log_min_duration` | 3 s |
| | `log_min_duration_statement` | 500 ms |
| | `track_io_timing`, `log_lock_waits`, `log_checkpoints` | on |
| | `log_autovacuum_min_duration` | 250 ms |
| HA | `failsafe_mode`, `use_pg_rewind`, `use_slots` | on |
| | `ttl` / `loop_wait` / `retry_timeout` | 20 s / 4 s / 8 s |

Patroni writes these to etcd only when it creates the cluster. Apply a later
change with `scripts/apply-dcs-config.sh`
([how](operations/cluster-operations.md#change-postgresql-settings)).
A change to `timezone` also needs a PgBouncer restart, because PgBouncer
reports the server parameters it saw first.

## PgBouncer (`pgbouncer/pgbouncer.ini`)

| Parameter | Value |
| --- | --- |
| `pool_mode` | transaction |
| `max_client_conn` | 1000 (`PGBOUNCER_MAX_CLIENT_CONN`) |
| `default_pool_size` | 25 per database/user pair (`PGBOUNCER_DEFAULT_POOL_SIZE`) |
| `reserve_pool_size` / `reserve_pool_timeout` | 5 (`PGBOUNCER_RESERVE_POOL_SIZE`) / 3 s |
| `min_pool_size` | 5 |
| `max_prepared_statements` | 100 |
| `query_wait_timeout` | 30 s |
| `server_idle_timeout` / `server_lifetime` | 300 s / 3600 s |
| `server_connect_timeout` / `server_check_delay` | 5 s / 10 s |
| `auth_type` | scram-sha-256, plus `auth_query` for roles not in `userlist.txt` |
| `tcp_keepalive` | idle 30 s, interval 10 s, count 6 |

Budget: `default_pool_size + reserve_pool_size`, summed over every
database/user pair, stays below `max_connections` (150) minus superuser,
replication and exporter connections.

## Application Clients

Every application keeps a client-side pool of connections to PgBouncer.
Opening a connection per request costs 5-10 ms of TCP, SCRAM and session setup
before the first query
([measurements](deployment/single-node-no-haproxy.md#application-connection-settings)).

| Setting | Standard |
| --- | --- |
| Address | PgBouncer `<host IP>:6432`, never PostgreSQL 5432; an IP, not `localhost` |
| Pooling | Client-side pool per process (Django: `OPTIONS["pool"]` with `CONN_MAX_AGE = 0`; SQLAlchemy: `QueuePool`) |
| Server-side cursors | Off (Django `DISABLE_SERVER_SIDE_CURSORS = True`) |
| Session state | None across transactions: no session `SET`, session advisory locks, `LISTEN`, temporary tables |
| `connect_timeout` | 5 s |
| TCP keepalives | on |
| `application_name` | set per application |
| Budget | `processes x pool max_size`, summed over applications, below `max_client_conn` (1000) |

Lab Mango's settings for this setup are in its `.envs/.production/.postgres.example`
and `docs/architecture/database-connections.md`.

## Health Checks

| Check | Expected |
| --- | --- |
| `patronictl -c /tmp/patroni.yml list` | one member, `Leader`, `running` |
| `pgbouncer_pools_client_waiting_connections` | 0; if clients wait regularly, raise `PGBOUNCER_DEFAULT_POOL_SIZE` |
| `SHOW TimeZone` through PgBouncer | `UTC` |
| `pg_stat_statements` ordered by `total_exec_time` | review the top statements regularly |
| `pg_stat_archiver.failed_count` (archiving on) | 0 |
| `pgrep -c docker-proxy` (userland proxy off) | 0 |
