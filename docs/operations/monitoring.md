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

The monitoring host must reach database-host endpoints for Patroni, HAProxy,
PostgreSQL exporters, PgBouncer exporters, and Witness etcd metrics. The
Patroni metrics endpoint now requires the `PATRONI_RESTAPI_USERNAME` and
`PATRONI_RESTAPI_PASSWORD` set on the database hosts and monitoring host.
The etcd scrape uses a dedicated mTLS client certificate. Distribute the
`tls/etcd/prometheus` bundle to the monitoring deployment and mount the CA
certificate at the configured path. Set `WITNESS_HOST` to a name/IP present in
the witness member certificate SAN. The CA private key must remain offline.
Check configured `PRIMARY_HOST`, `STANDBY_HOST`, and `WITNESS_HOST` before
starting.

## Logs and Targets

```bash
docker compose -f docker-compose.monitoring.yml logs --tail 100 prometheus grafana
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
and waiters, and cache hit ratio. Prometheus currently records alert state only;
Alertmanager must be deployed before notifications reach an on-call receiver.

An alert expression that returns no series cannot fire. After deployment,
confirm each rule uses metrics exported by the installed versions. Prometheus
shows rule evaluation errors in `/api/v1/rules` and its container logs.

## Dashboards

Grafana automatically provisions:

- `pg-nexus Overview`
- `pg-nexus Patroni & Replication`

The second dashboard shows Patroni leader and replica counts, etcd leader
status, replication lag, WAL throughput, HAProxy backend state, and backend
connections. No manual dashboard import is needed. When a panel has no data,
run its PromQL expression in Prometheus and inspect the matching scrape target.

After changing a dashboard file, wait up to 30 seconds for provisioning or
restart Grafana:

```bash
docker compose --env-file .env.monitoring -f docker-compose.monitoring.yml restart grafana
```
