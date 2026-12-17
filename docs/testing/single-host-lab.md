# Single-Node Lab

Compose file: `docker-compose.single-node.yml`. Environment example:
`deploy/single-node.env.example`. Runtime environment file: `.env.single-node`.

Published lab ports bind to `127.0.0.1` by default. `HOST_BIND_ADDRESS`
controls PgBouncer and Grafana; `POSTGRES_BIND_ADDRESS` controls direct
PostgreSQL and the HAProxy write/read/stats ports; `PROMETHEUS_BIND_ADDRESS`
controls Prometheus. Set one to a trusted LAN address only when another machine
must reach that service, and restrict that address with the host firewall.

## Start and Diagnose

Quickest: `scripts/dev-setup.sh` does every step below (random passwords,
etcd certificates, bind-mount files, validation, start). Manual steps:

```bash
cp deploy/single-node.env.example .env.single-node
# Edit .env.single-node and replace every CHANGE_ME value.
scripts/check-env.sh .env.single-node docker-compose.single-node.yml
docker compose --env-file .env.single-node -f docker-compose.single-node.yml up -d --build
./scripts/diagnose-deployments.sh root
```

The `postgres-replica` service is optional and uses the `replica` profile:

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml \
  --profile replica up -d --build
./scripts/diagnose-deployments.sh root
```

## Variant Without HAProxy

`docker-compose.single-node-no-haproxy.yml` runs the same stack with PgBouncer
connected straight to PostgreSQL (one hop fewer, no automatic failover routing,
no ports 5000/5001/7000). It uses the same `.env.single-node`, project name and
volumes, so you can switch between the two variants:

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml up -d --build --remove-orphans
./scripts/diagnose-deployments.sh direct
```

Details: [single-node-no-haproxy.md](single-node-no-haproxy.md). Production
deployment on one host:
[deployment/single-node-no-haproxy.md](../deployment/single-node-no-haproxy.md).

## Service Names and Ports

| Service | Compose service | Container | Default host port |
| --- | --- | --- | ---: |
| Database | `postgres` | Compose-generated name | `5432` |
| Optional Replica | `postgres-replica` | Compose-generated name | `5434` |
| HAProxy | `haproxy` | Compose-generated name | `5000` / `5001` |
| PgBouncer | `pgbouncer` | Compose-generated name | `6432` |

Check the effective ports with:

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node.yml ps
```

## Patroni and Replication

```bash
docker compose --env-file .env.single-node \
  -f docker-compose.single-node.yml exec postgres \
  /usr/local/bin/patronictl -c /tmp/patroni.yml list
```

This deployment is a single PostgreSQL node by default. The optional
`postgres-replica` profile adds a second database container, but both members
and the DCS still run on one Docker host. It is therefore a development test,
not a production failure-domain design.
