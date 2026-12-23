# pg-nexus

PostgreSQL 18 with connection pooling, automatic failover, backups and
monitoring, run with Docker Compose. The same components serve a laptop lab, a
single production host, and a three-host high-availability cluster.

```text
application ──► PgBouncer ──► HAProxy ──► PostgreSQL + Patroni ──► etcd (mTLS)
                (pooling)     (routing)   (leader / replica)       (leader election)

pgBackRest: WAL archive and backups    Prometheus + Grafana: metrics and alerts
```

## Choose a Mode

Pick one mode per machine. Do not combine Compose files or env files from
different modes.

| Goal | Compose file | Env file | Guide |
| --- | --- | --- | --- |
| Local development | `docker-compose.single-node.yml` | `.env.single-node` | [Single-node lab](docs/testing/single-host-lab.md) |
| Test failover on one machine | `docker-compose.two-member-ha.yml` | `.env.two-member-ha` | [Two-member HA test](docs/testing/two-member-ha.md) |
| Production, one host, no failover | `docker-compose.single-node-no-haproxy.yml` | `.env.single-node` | [Single-node production](docs/deployment/single-node-no-haproxy.md) |
| Production, automatic failover: database hosts | `docker-compose.database-host.yml` | `.env.primary` / `.env.standby` | [Multi-host HA](deploy/README.md) |
| ... third etcd quorum member | `docker-compose.witness.yml` | `.env.witness` | [Multi-host HA](deploy/README.md) |
| ... one endpoint for applications | `docker-compose.load-balancer.yml` | `.env.load-balancer` | [Application ingress](docs/deployment/application-ingress.md) |
| ... central Prometheus and Grafana | `docker-compose.monitoring.yml` | `.env.monitoring` | [Monitoring](docs/operations/monitoring.md) |

**Env file rule:** copy `deploy/<name>.env.example` to `.env.<name>` and pass it
with `--env-file`. Never use a bare `.env`: Compose loads it silently whenever
`--env-file` is missing, which can apply the wrong stack's settings.

## Quick Start (Lab)

Needs Docker Engine 25+ with Compose v2, `openssl`, and 4 GB of memory for Docker.

```bash
scripts/dev-setup.sh                         # single-node lab
scripts/dev-setup.sh single-node-no-haproxy  # same layout as single-node production
scripts/dev-setup.sh two-member-ha           # Primary + Standby + Witness on one machine
```

The script generates passwords and TLS certificates, validates the
configuration, starts the stack and prints the connection strings. It is safe
to re-run. Add `--prepare` to stop before starting anything.

`scripts/dev-setup.sh <stack> --reset` **deletes the stack's data**. It asks for
confirmation and refuses stacks that do not look like a local lab. To keep a
copy of the database first:

```bash
C="docker compose --env-file .env.single-node -f docker-compose.single-node.yml"
$C exec -T postgres pg_dump -U postgres -Fc appdb > appdb.dump
# after the reset and a new start:
$C exec -T postgres pg_restore -U postgres -d appdb --no-owner < appdb.dump
```

## Connect

| Port (default) | Use |
| --- | --- |
| `6432` PgBouncer | **Applications.** Transaction pooling, always reaches the current leader |
| `5000` HAProxy write | Administration that needs a session on the leader |
| `5001` HAProxy read | Reporting. Replicas, or the leader when no replica is up; replicas can lag |
| `5432` PostgreSQL | Direct access to one member, administration only |
| `3000` / `9090` | Grafana / Prometheus |

The two-member lab uses `6543`, `5500`, `5501` and Prometheus `9091`. Lab ports
bind to `127.0.0.1`.

```bash
psql "host=127.0.0.1 port=6432 user=appuser dbname=appdb"
```

Applications should keep a client-side pool and hold no session state across
transactions: see [application clients](docs/standard-setup.md#application-clients).

## Documentation

Start at the [documentation index](docs/README.md). The most used pages:

- [Cluster operations](docs/operations/cluster-operations.md): status,
  switchover, backups, restarts, logs
- [Upgrading an existing cluster](docs/operations/upgrading.md): **read before
  `git pull` on a running deployment**
- [Parameters and sizing](docs/standard-setup.md)
- [Architecture](docs/architecture.md)
- [Production hardening and checklist](docs/production-hardening.md)

## Repository Layout

```text
docker-compose.*.yml   one file per deployment mode (kept at the root: bind mounts
                       and existing cron jobs resolve paths from here)
deploy/                env templates and the multi-host procedure
patroni/               PostgreSQL + Patroni image, cluster parameters, bootstrap SQL
pgbouncer/ haproxy/    pooling and routing
pgbackrest/            backup configuration and SSH identity
prometheus/ grafana/   scrape configs, alert rules, dashboards
scripts/               setup, checks, diagnostics, backup and failover helpers
pg-cli/                Go CLI for backups and development restores
docs/                  guides, runbooks and reference
```

Changing something? See [CONTRIBUTING.md](CONTRIBUTING.md); run
`scripts/lint.sh` before you push.
