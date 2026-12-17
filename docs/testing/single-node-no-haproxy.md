# Single-Node Without HAProxy

Compose file: `docker-compose.single-node-no-haproxy.yml`. Environment example:
`deploy/single-node.env.example`. Runtime environment file: `.env.single-node`, for the lab and for
production (see
[deployment/single-node-no-haproxy.md](../deployment/single-node-no-haproxy.md)).

PgBouncer connects straight to PostgreSQL. Only PgBouncer follows
`HOST_BIND_ADDRESS`. PostgreSQL and Prometheus bind to `127.0.0.1` unless
`POSTGRES_BIND_ADDRESS` / `PROMETHEUS_BIND_ADDRESS` say otherwise.

## Start and Diagnose

Quickest: `scripts/dev-setup.sh single-node-no-haproxy` creates the env file with random
passwords, the etcd certificates and the bind-mount files, validates them and
starts the stack. The manual steps follow.

etcd TLS must exist before the first start:

```bash
bash scripts/gen-etcd-certs.sh etcd
sudo chown 0:0 tls/etcd/etcd/server.key        # Linux hosts only
```

```bash
cp deploy/single-node.env.example .env.single-node
# Edit .env.single-node and replace every placeholder password.
docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml config --quiet
docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml up -d --build --remove-orphans
./scripts/diagnose-deployments.sh direct
```

Expected: `PASS=6 WARN=0 FAIL=0`. For another environment file:
`ENV_FILE="$PWD/.env.single-node" ./scripts/diagnose-deployments.sh direct`.

## Service Names and Ports

| Service | Compose service | Bind variable | Default host port |
| --- | --- | --- | ---: |
| PgBouncer | `pgbouncer` | `HOST_BIND_ADDRESS` | `6432` |
| Database | `postgres` | `POSTGRES_BIND_ADDRESS` | `5432` |
| Optional Replica | `postgres-replica` | `POSTGRES_BIND_ADDRESS` | `5434` |
| Prometheus | `prometheus` | `PROMETHEUS_BIND_ADDRESS` | `9090` |
| Grafana | `grafana` | `GRAFANA_BIND_ADDRESS` | `3000` |

```bash
docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml ps
```

## Patroni and PgBouncer

```bash
docker compose --env-file .env.single-node \
  -f docker-compose.single-node-no-haproxy.yml exec postgres \
  patronictl -c /tmp/patroni.yml list

docker compose --env-file .env.single-node \
  -f docker-compose.single-node-no-haproxy.yml exec postgres \
  bash /scripts/failover.sh status

docker compose --env-file .env.single-node \
  -f docker-compose.single-node-no-haproxy.yml exec pgbouncer \
  grep '^\* =' /tmp/pgbouncer.ini              # expect host=postgres
```

The list must show one member `postgres` as `Leader`, `running`. In
Prometheus, the `postgres-replica` target is down unless the `replica`
profile is enabled.

## Switching From the HAProxy Variant

This file shares the project name and volumes with
`docker-compose.single-node.yml`. Always pass `--remove-orphans`, or the old
`haproxy` container keeps running and keeps ports 5000/5001/7000 open. Its
traffic bypasses PgBouncer. Check with `docker ps --filter name=haproxy`.

Like the lab, this runs PostgreSQL and the DCS on one Docker host: no
automatic failover, one failure domain.
