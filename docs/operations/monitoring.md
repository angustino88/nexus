# Monitoring and Exporter Diagnostics

## Local Two-Member HA Monitoring

```bash
curl --noproxy '*' http://localhost:9091/-/ready
curl --noproxy '*' http://localhost:3000/api/health
curl --noproxy '*' \
  'http://localhost:9091/api/v1/query?query=pg_up'
```

Healthy PostgreSQL exporters return `pg_up` with value `1`. Grafana's internal
Prometheus URL is `http://prometheus:9090`. When a host proxy is configured,
Grafana must have `NO_PROXY` and `no_proxy` containing `prometheus`.

## Central Monitoring

Compose file: `docker-compose.monitoring.yml`. Environment file:
`deploy/monitoring.env.example` copied to `.env.monitoring`.

```bash
scripts/check-env.sh .env.monitoring docker-compose.monitoring.yml
docker compose --env-file .env.monitoring \
  -f docker-compose.monitoring.yml up -d
./scripts/diagnose-deployments.sh monitoring
```

The monitoring host must reach Patroni (8008), HAProxy (7000), the exporters
(9187, 9127, 9854) and etcd metrics (2381) on both database hosts, etcd metrics
(2381) on the Witness, and host metrics (9100) on all three. `PRIMARY_HOST`, `STANDBY_HOST` and `WITNESS_HOST` must be IP
addresses. Patroni serves `/metrics` without a password, so no credentials are
needed here.

The etcd scrape uses a client certificate. Copy `tls/etcd/prometheus/` and
`tls/etcd/ca/ca.crt` to the same paths on the monitoring host; never copy
`tls/etcd/ca/ca.key`. Prometheus connects to the names `etcd-primary`,
`etcd-standby` and `etcd-witness`, which every certificate from
`scripts/gen-etcd-certs.sh` contains.

## Logs and Targets

```bash
docker compose --env-file .env.monitoring \
  -f docker-compose.monitoring.yml logs --tail 100 prometheus grafana
docker compose --env-file .env.monitoring \
  -f docker-compose.monitoring.yml exec prometheus \
  wget -qO- http://localhost:9090/api/v1/targets
```

Production containers rotate local Docker JSON logs at 10 MB and retain five
files per container. This prevents host disk exhaustion but is not centralized
logging. Use `docker compose logs` for immediate diagnosis and forward logs to
the organization's long-term logging platform for production operations.

If Prometheus has data but Grafana is empty, test the datasource from the
Grafana container with proxy bypass:

```bash
docker compose --env-file .env.monitoring \
  -f docker-compose.monitoring.yml exec grafana \
  curl --noproxy '*' -fsS \
  http://prometheus:9090/api/v1/query?query=pg_up
```

## Alerts

Prometheus loads `prometheus/alert-rules.yml`. Inspect rule health and current
alerts from the monitoring host:

```bash
curl --noproxy '*' --fail \
  http://localhost:9090/api/v1/rules
curl --noproxy '*' --fail \
  http://localhost:9090/api/v1/alerts
```

The rules cover PostgreSQL availability, Patroni leadership, etcd leadership,
HAProxy backends, replication lag, connection pressure, PgBouncer availability
and waiters, cache hit ratio, WAL archiving failures, idle replication slots,
multiple leaders, pending restarts, disk space and memory of the hosts, and the
age of the newest backup. Prometheus currently records alert state only;
Alertmanager must be deployed before notifications reach an on-call receiver.

An alert expression that returns no series cannot fire. After deployment,
confirm each rule uses metrics exported by the installed versions. Prometheus
shows rule evaluation errors in `/api/v1/rules` and its container logs.

## Host and Backup Metrics

`node-exporter` runs on every host, including the monitoring host. It mounts the
root file system read-only and reports CPU, memory and disks. A disk that is
mounted later appears after `node-exporter` restarts.

`backup-exporter` runs next to PostgreSQL and asks the pgBackRest repository every
5 minutes for its newest backup. It does not depend on the backup job, so a cron
entry that stopped running raises `BackupTooOld` after 26 hours. If you back up
less often than daily, raise that limit in `prometheus/alert-rules.yml`. When it
cannot read the repository, its log says why:

```bash
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  logs --tail 20 backup-exporter
```

To add both to a running deployment, open the ports, then on each host pull the
new files and start only the new services; PostgreSQL is not restarted:

```bash
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  up -d --build --no-deps node-exporter backup-exporter   # Witness: node-exporter
```

Do the monitoring host last, with a full `up -d`.
`MonitoringTargetDown` fires for every host that is still missing.

## Dashboards

Grafana automatically provisions:

- `pg-nexus Overview`: start here. Primary, firing alerts, replication lag,
  connection use, queued clients, backups and disk space, then workload, connection
  pools, storage and hosts. The `Database` filter applies to the charts below the
  health section.
- `pg-nexus Patroni & Replication`: member roles over time, failovers, etcd
  quorum, replication lag, WAL retained by slots, HAProxy routing and etcd disk
  latency.

Purple vertical lines mark failovers, within about a minute. Hover the `i` icon
of a panel for what it means and which alert uses the same limit. No manual
import is needed. When a panel has no data, run its PromQL expression in
Prometheus and inspect the matching scrape target.

Some values are normal for a deployment without that component:
`WAL archiving` and `Last backup: Not in use` with `PG_ARCHIVE_MODE=off`, `Write route: Not in use`
without HAProxy, and `Replication lag: No replica` for a single node without the replica profile.

After changing a dashboard file, wait up to 30 seconds for provisioning or
restart Grafana:

```bash
docker compose --env-file .env.monitoring -f docker-compose.monitoring.yml restart grafana
```
