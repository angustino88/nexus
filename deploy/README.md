# PostgreSQL Primary-Standby deployments

This directory contains two deployment patterns:

- `docker-compose.two-member-ha.yml` runs Primary, Standby, and Witness as separate
   containers on one machine for functional testing.
- `docker-compose.database-host.yml` runs one database host stack and is used separately
   on the real Primary and Standby hosts. `docker-compose.witness.yml` runs on
   the real Witness host.

The single-machine simulation is not a replacement for separate failure domains. A
machine failure takes down all of its containers.

The Compose files no longer hard-code `container_name`, so you can launch more
than one cluster on the same Docker host by using a different Compose project
name and a different env file for each cluster (for example
`.env.primary-a` and `.env.primary-b`, each with its own `COMPOSE_PROJECT`).

Env files follow one rule: `deploy/<name>.env.example` is copied to
`.env.<name>` (`.env.primary`, `.env.standby`, `.env.witness`,
`.env.monitoring`, `.env.load-balancer`, `.env.single-node`,
`.env.two-member-ha`). A bare `.env` is not used.

This deployment uses two PostgreSQL/Patroni members and a third etcd-only
quorum member:

- `primary`: initial PostgreSQL/Patroni member
- `standby`: initial PostgreSQL/Patroni member
- `etcd-witness`: etcd quorum member only

At runtime, Patroni assigns one PostgreSQL member the `Primary` (Patroni
`leader`) role and the other the `Standby` (Patroni `replica`) role. These roles
are dynamic and can change during failover. The witness never runs PostgreSQL
and does not contain database data.

Replace the example addresses in the environment files with stable private
addresses. The same repository directory must be available on both database
hosts.

For multiple clusters on one Docker host, create one environment file per
cluster, set a different `COMPOSE_PROJECT` in each file, and publish
different host ports for each stack. The environment file keeps the Docker
objects separated:

```bash
docker compose --env-file .env.primary-a -f docker-compose.database-host.yml up -d --build
docker compose --env-file .env.primary-b -f docker-compose.database-host.yml up -d --build
```

Stop one cluster without deleting its database volumes:

```bash
docker compose --env-file .env.primary-a -f docker-compose.database-host.yml down
docker compose --env-file .env.primary-b -f docker-compose.database-host.yml down
```

Configure the remote pgBackRest SSH repository by following
[the standalone SSH setup guide](../docs/operations/pgbackrest-ssh-setup.md) before
starting either database host.

## Services

The Primary and Standby hosts each run:

- PostgreSQL 18 + Patroni
- one etcd member
- HAProxy
- PgBouncer
- PostgreSQL and PgBouncer exporters

The witness runs only etcd. The central monitoring host runs Prometheus and
Grafana separately and scrapes the database hosts and Witness over private
network addresses.

## Component review

Required for the two-node HA path:

- PostgreSQL + Patroni on each node
- One etcd member on each node plus the independent witness member
- HAProxy on each node
- PgBouncer on each node if the application uses pooled connections
- Remote pgBackRest storage

Useful but optional:

- Prometheus and Grafana for monitoring
- PostgreSQL and PgBouncer exporters
- A read-only HAProxy listener on port 5001

## Central Grafana and Prometheus

Use `docker-compose.monitoring.yml` on a fourth host, or on a management host
that can reach the three HA hosts. It does not run PostgreSQL or etcd.
Set real private IP addresses in `.env.monitoring`, and copy the etcd client
certificate to this host ([monitoring guide](../docs/operations/monitoring.md)):

```bash
cp deploy/monitoring.env.example .env.monitoring
# Edit .env.monitoring: HOST_BIND_ADDRESS, PRIMARY_HOST, STANDBY_HOST,
# WITNESS_HOST and GRAFANA_ADMIN_PASSWORD
scripts/check-env.sh .env.monitoring docker-compose.monitoring.yml
docker compose --env-file .env.monitoring \
   -f docker-compose.monitoring.yml up -d
```

Open Grafana at `http://<monitoring-host>:3000`. Prometheus is available at
`http://<monitoring-host>:9090`; its targets must show `UP` before dashboards
can display data.

Allow only the monitoring host to reach these private endpoints:

- Database hosts: TCP `8008` (Patroni), `7000` (HAProxy metrics), `9187`
   (PostgreSQL exporter), `9127` (PgBouncer exporter), and `2381` (etcd metrics)
- Witness host: TCP `2381` (etcd metrics)

Verify from the monitoring host:

```bash
curl http://localhost:9090/-/ready
curl http://localhost:3000/api/health
curl http://localhost:9090/api/v1/targets
```

The central Prometheus configuration is
`prometheus/prometheus.database-host.yml`. The provisioned Grafana datasource and
`pg-nexus Overview` and `pg-nexus Patroni & Replication` dashboards are shared
with the single-machine simulation. Prometheus loads
`prometheus/alert-rules.yml`; these rules are visible in Prometheus but require
Alertmanager before they notify an on-call receiver.

## Application ingress

`docker-compose.load-balancer.yml` provides a dedicated TCP router in front of
both PgBouncer instances. Follow the
[application database ingress guide](../docs/deployment/application-ingress.md)
for its DNS, firewall, Django, and redundancy requirements.

Not needed in this multi-host path:

- A second `postgres-replica` container on either node; the other node is the
   replica.
- A local pgBackRest repository as the only backup copy.

The root Compose file keeps the local `postgres-replica` profile for lab
testing.

## Local two-member HA simulation

Use this when all three logical roles must run on one machine:

```bash
cp deploy/two-member-ha.env.example .env.two-member-ha
# Replace CHANGE_ME values
scripts/check-env.sh .env.two-member-ha docker-compose.two-member-ha.yml
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml up -d --build
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml ps
```

The simulation uses `etcd-primary`, `etcd-standby`, and `etcd-witness`, plus
`postgres-primary` and `postgres-standby`. It exposes HAProxy write/read on
ports `5500`/`5501` and PgBouncer on `6543`.

## Initial deployment

1. Install Docker Engine and Compose v2 on all three Linux hosts.
2. Copy the project to all three hosts. The repository path may differ, but
   each host needs its Compose file, configuration directories, and scripts.
3. Copy `primary.env.example` to `.env.primary` on the initial Primary host
   and `standby.env.example` to `.env.standby` on the initial Standby host,
   then replace
   addresses (the "THIS HOST" section, plus matching `ETCD_INITIAL_CLUSTER`,
   `PATRONI_ETCD_HOSTS` and `PG_*_ADDR` values on every host) and all
   passwords. Check each file with
   `scripts/check-env.sh .env.primary docker-compose.database-host.yml`
   (or `.env.standby`). The member certificate
   SANs must match those advertised names/IPs.
4. Copy `witness.env.example` to `.env.witness` on the witness.
5. Generate the etcd certificates **once**, on one machine, with the real
   addresses. Without them nothing starts:

   ```bash
   bash scripts/gen-etcd-certs.sh \
     etcd-primary=10.0.0.11 etcd-standby=10.0.0.12 etcd-witness=10.0.0.13
   ```

   Copy to the same paths on each host, over SSH, only what it needs:

   | Host | Directories |
   | --- | --- |
   | Primary | `tls/etcd/etcd-primary/`, `tls/etcd/patroni/` |
   | Standby | `tls/etcd/etcd-standby/`, `tls/etcd/patroni/` |
   | Witness | `tls/etcd/etcd-witness/` |
   | Monitoring | `tls/etcd/prometheus/`, `tls/etcd/ca/ca.crt` |

   Keep `tls/etcd/ca/ca.key` off all of them. On both database hosts, also create
   the bind-mounted files: `mkdir -p backup && touch pgbackrest/known_hosts`.
6. Allow TCP 2379 and 2380 only between the three etcd hosts on private
   interfaces; allow TCP 5432 and 8008 between database hosts only. Never set
   `HOST_BIND_ADDRESS=0.0.0.0` for this deployment. Check for legacy etcd v2
   clients before applying the supplied `--enable-v2=false` setting to an
   existing cluster.
7. Start the witness:

   ```bash
   docker compose --env-file .env.witness -f docker-compose.witness.yml up -d
   ```

8. Start the HA overlay on both PostgreSQL members. Start the host using
   `primary.env.example` first so it initializes the initial Primary; then start
   the host using `standby.env.example` so it joins as the Standby:

   ```bash
   # Primary host
   docker compose --env-file .env.primary -f docker-compose.database-host.yml up -d --build
   # Standby host
   docker compose --env-file .env.standby -f docker-compose.database-host.yml up -d --build
   ```

9. Check the cluster from either database host (on the Standby host use `.env.standby` instead of `.env.primary`.):

   ```bash
    docker compose --env-file .env.primary -f docker-compose.database-host.yml \
       exec postgres patronictl -c /tmp/patroni.yml list
    docker compose --env-file .env.primary -f docker-compose.database-host.yml \
      exec etcd etcdctl --cacert=/etc/etcd/tls/ca.crt --cert=/etc/etcd/tls/server.crt --key=/etc/etcd/tls/server.key --endpoints=https://10.0.0.11:2379,https://10.0.0.12:2379,https://10.0.0.13:2379 endpoint health
   ```

Do not reuse an existing single-member etcd data directory when creating this
cluster. Back up the database first, then initialize the three-member etcd
cluster with empty etcd data directories. Existing PostgreSQL data should be
joined or restored deliberately, not overwritten by an initial bootstrap.

## Client endpoint

PgBouncer is exposed on port 6432 on each node. Put a VIP, load balancer, or
DNS failover name in front of both addresses, then configure Django to connect
to that name on port 6432. Existing TCP connections can still fail during a
promotion; Django must retry failed connections and safe transactions.

## Manual alternative

The witness has no automatic/manual switch setting. The choice is whether
Patroni is allowed to promote the standby:

- Automatic: keep `nofailover: false` in `patroni.yml`.
- Manual: set `PATRONI_NOFAILOVER=true` in `.env.standby`, or pause
   Patroni before a planned operation, and use `patronictl failover` after
   confirming the old leader is fenced.

Manual promotion is safer when the network between nodes is unreliable, but it
requires an operator and an application endpoint change or working VIP.
