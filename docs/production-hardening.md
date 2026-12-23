# Production Hardening

This document records the production-readiness changes applied to the
multi-host database deployment. It also identifies controls that remain the
operator's responsibility. The stack is self-managed infrastructure and does
not provide the service-level guarantees or automated lifecycle management of
Amazon RDS/Aurora or Azure Database for PostgreSQL.

## Production Checklist

- [ ] Every `CHANGE_ME` replaced; `scripts/check-env.sh` reports no errors
- [ ] `HOST_BIND_ADDRESS` is a private address, and the host firewall allows only
      the [documented flows](deployment/multi-host-ha.md#host-level-checks)
- [ ] `tls/etcd/ca/ca.key` moved off the hosts; certificate expiry in the calendar
- [ ] Memory and `POSTGRES_*` values match the host
      ([sizing](standard-setup.md#host-sizing-envsingle-node))
- [ ] pgBackRest repository on another machine, stanza created, backups scheduled
- [ ] A restore, including point-in-time recovery, tested on separate machines
- [ ] `pg_stat_archiver.failed_count` stays at 0
- [ ] Alerts reach a person (Alertmanager or Grafana alerting; not included)
- [ ] `statement_timeout` (10 min) and `idle_in_transaction_session_timeout`
      (5 min) suit the workload
- [ ] HA only: failover tested with the real application, which retries connections

## Network Exposure

All production Compose files require `HOST_BIND_ADDRESS`. Docker publishes
ports only on that host address instead of every interface:

- `docker-compose.database-host.yml`: database, Patroni, etcd, HAProxy,
  PgBouncer, and exporter ports
- `docker-compose.witness.yml`: etcd client, peer, and metrics ports
- `docker-compose.monitoring.yml`: Prometheus and Grafana ports
- `docker-compose.load-balancer.yml`: application database and HAProxy metrics
  ports

Set `HOST_BIND_ADDRESS` to the server's stable private address. Do not use a
container address, database peer address, DNS name, or `0.0.0.0`. Local lab
stacks default to `127.0.0.1`; set a trusted LAN address explicitly only when
remote lab access is required.

Address binding limits accidental exposure but is not a firewall. Apply the
allowlist in [multi-host-ha.md](deployment/multi-host-ha.md) on every host.

## PostgreSQL Client and Replication Network

### etcd control-plane exposure

Anyone who can use etcd's API can read and modify Patroni's cluster state.
Keep TCP 2379 (client) and 2380 (peer) on private interfaces and allow them
only between the database and witness hosts. `HOST_BIND_ADDRESS` must be a
stable private address, never `0.0.0.0`; host-firewall allow-lists remain
required. etcd v2 is disabled in the supplied profiles; verify no external
consumer depends on v2 before rolling out that setting to an existing cluster.

The current Compose deployment uses HTTPS and mutual TLS between etcd members
and clients. Certificates are mounted per member; Prometheus and Patroni use
separate client identities. Keep the private CA key offline, and rotate leaf
certificates by staging them on all members before restarting the etcd quorum
one member at a time. For deployments across untrusted networks, retain these
TLS checks and firewall allow-lists. Do not enable TLS on only one member.

The helper `scripts/gen-etcd-certs.sh` creates identities. For multi-host
deployments, include each host's advertised private IP in its certificate SAN.
Distribute each member's `tls/etcd/<member>` directory only to that host, and
provide the Patroni and Prometheus client bundles to their respective services.

The Compose service ports are intentionally bound through `HOST_BIND_ADDRESS`;
do not set it to a public or wildcard address. Restrict 2379/2380 source ranges
to the cluster members at the host/cloud firewall as defense in depth.

Production database hosts require `POSTGRES_CLIENT_CIDR`. Patroni substitutes
this value into `pg_hba.conf` for application and physical-replication access.
The CIDR must contain both database hosts and should be no broader than the
private database subnet. The examples use `10.0.0.0/24`.

For a newly initialized cluster, the value is applied by Patroni bootstrap. On
an existing cluster, `bootstrap.dcs` changes are not reapplied automatically.
Review the current configuration and update the DCS deliberately:

On the Standby host use `.env.standby` instead of `.env.primary`.

```bash
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec postgres patronictl -c /tmp/patroni.yml show-config
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec postgres bash /scripts/apply-dcs-config.sh --with-hba   # differences only
```

Ensure the resulting `pg_hba` rules allow `replicator` from the configured
private CIDR before restarting either member. Validate with `patronictl list`
and confirm the replica reports `streaming`.

## Stable Application Endpoint

`docker-compose.load-balancer.yml` implements a dedicated layer-4 HAProxy
ingress. It accepts application connections on port 6432 and distributes new
connections across the healthy PgBouncer instances on both database hosts.
Each PgBouncer forwards through its local HAProxy, which selects the current
Patroni leader.

```text
Django -> ingress DNS/VIP:6432 -> PgBouncer A or B
       -> database-host HAProxy -> current Patroni leader
```

The ingress uses least-connections balancing, TCP health checks, retries,
redispatch, and shutdown of sessions whose backend is marked down. Deploy and
verify it with [application-ingress.md](deployment/application-ingress.md).

A single ingress host is still a single point of failure. Production requires
either a managed layer-4 load balancer targeting both PgBouncers directly, or
two ingress hosts behind an infrastructure-managed floating VIP/load balancer.
DNS round-robin alone is not health-aware failover.

## Container Log Retention

Production Compose services use Docker's `json-file` logging driver with:

```yaml
max-size: "10m"
max-file: "5"
```

This limits each container to approximately 50 MB of local JSON logs and
prevents unbounded log growth from filling a host filesystem. It does not
provide centralized search, long-term retention, audit immutability, or alert
correlation. Forward logs to the organization's supported platform, such as
Azure Log Analytics, Amazon CloudWatch, Splunk, Datadog, or Loki.

Logging-driver changes apply only when containers are recreated:

```bash
docker compose --env-file <env-file> -f <compose-file> up -d --force-recreate
docker inspect <container> --format '{{json .HostConfig.LogConfig}}'
```

## Prometheus Alerts

`prometheus/alert-rules.yml` is loaded by all Prometheus configurations. The
central monitoring Compose stack mounts it read-only at
`/etc/prometheus/alert-rules.yml`.

Critical alerts:

- `PostgresDown`
- `PatroniNoLeader`
- `EtcdNoLeader`
- `HAProxyBackendDown`
- `PatroniMultipleLeaders`
- `PostgresWalArchivingFailing`

Warning alerts:

- `PostgresReplicationLagSeconds`
- `PostgresConnectionsHigh`
- `PgBouncerClientsWaiting`
- `PgBouncerDown`
- `PostgresCacheHitLow`
- `PostgresReplicationSlotInactive`
- `PatroniPendingRestart`

Prometheus evaluates and displays these alerts, but no Alertmanager is deployed
yet. They do not send email, Teams, Slack, PagerDuty, or other notifications
until Alertmanager and a receiver are configured. Verify metric names against
the running exporter versions; an alert remains inactive when its expression
returns no series.

## Grafana Dashboards

Grafana provisions both dashboards automatically:

- `pg-nexus Overview`: PostgreSQL health, performance, and PgBouncer pools
- `pg-nexus Patroni & Replication`: leader/replica state, etcd leadership,
  replication lag, WAL throughput, and HAProxy backend health

The file provider scans `grafana/dashboards` every 30 seconds. No manual import
is required. Dashboard panels depend on the exact metric names exposed by the
deployed exporter versions; use Prometheus's expression browser when a panel
shows no data.

## Rollout Checklist

1. Copy the updated environment example for each host and preserve the current
   passwords, addresses, project name, and volume names.
2. Set `HOST_BIND_ADDRESS` on database, witness, monitoring, and ingress hosts.
3. Set the same narrow `POSTGRES_CLIENT_CIDR` on both database hosts.
4. Validate every Compose file with `docker compose ... config --quiet`.
5. Apply firewall rules before publishing the new bindings.
6. Recreate services to apply port and logging-driver changes.
7. Confirm Patroni has exactly one leader and one streaming replica.
8. Confirm every expected Prometheus target is `UP`.
9. Open both Grafana dashboards and verify that critical panels have data.
10. Test PgBouncer-host loss, Patroni failover, and ingress-host loss according
    to the chosen redundant-ingress design.

## Remaining Production Gaps

Before claiming managed-cloud parity, implement and test:

- TLS with certificate validation for PostgreSQL, PgBouncer, Patroni REST,
  exporters, and HAProxy traffic (etcd already uses mutual TLS)
- a secrets manager and documented credential rotation
- Alertmanager with a tested on-call receiver and inhibition/routing policy
- centralized logs with retention and access controls
- automated backup restore and point-in-time recovery tests
- encrypted backup repositories and an off-site copy
- image digest pinning, vulnerability scanning, and patch automation
- capacity tests, failover objectives, disaster-recovery exercises, and an
  operational SLA
