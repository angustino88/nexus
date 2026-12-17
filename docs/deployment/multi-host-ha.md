# Production Multi-Host Primary, Standby, and Witness HA

Compose file on each database host: `docker-compose.database-host.yml`. This is the
production-style deployment with separate failure domains.

Environment files:

- Initial database host: `deploy/primary.env.example` copied to `.env.primary`
- Second database host: `deploy/standby.env.example` copied to `.env.standby`
- Third quorum host: `deploy/witness.env.example` copied to `.env.witness`,
  with `docker-compose.witness.yml`

The commands below use `.env.primary`. On the Standby host use `.env.standby` instead of `.env.primary`.

Set `HOST_BIND_ADDRESS` in every host environment file to that server's private
address. Compose publishes management and data-plane ports only on this
interface and refuses to render the production configuration when it is unset.
Do not use `0.0.0.0` on an Internet-connected host.

Set `POSTGRES_CLIENT_CIDR` to the narrow private subnet containing both
database hosts. Patroni uses it for application and physical-replication rules
in `pg_hba.conf`; it must include both `PATRONI_CONNECT_ADDRESS` values.

The names Primary and Standby describe initial placement. Patroni may promote
the Standby. Applications should use a stable VIP or external TCP load balancer
targeting PgBouncer port 6432 on both database hosts. Each PgBouncer forwards
through its local HAProxy to the current Patroni leader. Use separate stable
endpoints targeting HAProxy only for direct administration or read-only
traffic. Do not point applications at one database host permanently; DNS-only
failover is less predictable for long-lived database connections.

Before starting PostgreSQL on either database host, complete the
[pgBackRest remote SSH setup](../operations/pgbackrest-ssh-setup.md).

Deploy the application-facing endpoint by following the
[application database ingress guide](application-ingress.md). The included
ingress stack is suitable for a dedicated TCP router; production deployments
still require a redundant VIP or managed layer-4 load balancer as described in
that guide.

## Validate and Start

On the Witness:

```bash
scripts/check-env.sh .env.witness docker-compose.witness.yml
docker compose --env-file .env.witness -f docker-compose.witness.yml up -d
./scripts/diagnose-deployments.sh witness
```

On each database host (`.env.standby` on the Standby):

```bash
scripts/check-env.sh .env.primary docker-compose.database-host.yml
docker compose --env-file .env.primary -f docker-compose.database-host.yml up -d --build
./scripts/diagnose-deployments.sh ha
```

## Host-Level Checks

```bash
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec postgres pg_isready -U postgres -d postgres
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec postgres \
  /usr/local/bin/patronictl -c /tmp/patroni.yml list
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec etcd \
  env ETCDCTL_API=3 ETCDCTL_CACERT=/etc/etcd/tls/ca.crt \
    ETCDCTL_CERT=/etc/etcd/tls/server.crt \
    ETCDCTL_KEY=/etc/etcd/tls/server.key \
    etcdctl endpoint health --endpoints=https://127.0.0.1:2379
```

Apply a default-deny host firewall and allow only these flows:

| Destination | Ports | Allowed sources | Purpose |
| --- | --- | --- | --- |
| Primary and Standby | TCP 2379, 2380 | Primary, Standby, Witness private addresses | etcd client and peer traffic |
| Primary and Standby | TCP 5432, 8008 | Primary and Standby private addresses | PostgreSQL replication and Patroni health checks |
| Primary and Standby | TCP 5000, 5001, 6432 | Application subnets or the client load balancer | HAProxy writes, HAProxy reads, PgBouncer |
| Primary and Standby | TCP 7000, 9187, 9127 | Monitoring host only | HAProxy and exporter metrics |
| Witness | TCP 2379, 2380 | Primary, Standby, Witness private addresses | etcd client and peer traffic |
| Witness | TCP 2381 | Monitoring host only | etcd metrics |
| Monitoring | TCP 9090, 3000 | Administrative subnet only | Prometheus and Grafana |
| Backup host | TCP 22 | Primary and Standby private addresses | pgBackRest repository SSH |

Port publication uses `HOST_BIND_ADDRESS`, which must be the stable private
address on each host. Never use `0.0.0.0` for etcd, Patroni, HAProxy stats, or
exporter management endpoints. The host/cloud firewall must additionally
allowlist 2379/2380 only from the three etcd member addresses. The etcd v2 API
is disabled by the supplied profiles; check for legacy v2 consumers before
recreating an existing cluster with this setting. Configure etcd cluster peer
URLs as HTTPS, use SANs matching the advertised private IP/DNS names, and
install per-member certificates before starting or recreating any member.

If environment files use non-default ports, adjust the firewall rules to match.
Port binding reduces accidental exposure but does not replace firewall policy or
TLS for traffic crossing an untrusted network.

## Failover Validation

1. Confirm one Patroni Leader and a streaming Replica.
2. Stop or isolate the current Leader host using the planned failure method.
3. Wait for the etcd lease to expire and confirm the Standby is promoted.
4. Test the stable client endpoint through HAProxy.
5. Restore the failed host and confirm it rejoins as a Replica.
6. Run the diagnostics on both database hosts and the Witness.

Never run `pg_ctl promote` directly and never erase both database hosts during a
normal failover test.
