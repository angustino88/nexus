# Common Docker Compose Checks

These checks work on any host running Docker Engine and Docker Compose v2.
Run them from the repository root.

## Validate a Compose File

```bash
docker compose -f docker-compose.single-node.yml config --quiet
docker compose -f docker-compose.two-member-ha.yml --env-file .env.two-member-ha config --quiet
docker compose -f docker-compose.database-host.yml --env-file .env config --quiet
docker compose -f docker-compose.witness.yml --env-file .env config --quiet
docker compose -f docker-compose.monitoring.yml --env-file .env config --quiet
docker compose -f docker-compose.load-balancer.yml \
  --env-file .env.load-balancer config --quiet
```

Use the environment file required by the selected deployment. Do not combine
Compose files or environment files from different modes.

Production environment files must define `HOST_BIND_ADDRESS`. Database hosts
must also define `POSTGRES_CLIENT_CIDR`. Compose fails during interpolation when
either required value is absent, preventing accidental all-interface exposure
or a deployment whose replication subnet is undefined.

## Project Names, Inspect, and Start

Compose uses a project name to namespace containers, networks, and volumes.
Set `COMPOSE_PROJECT` in the selected environment file. Use a unique value
for each cluster sharing a Docker host. The project name is not the Patroni
cluster name and does not change Compose service names.

```bash
docker compose --env-file <env-file> \
  -f <compose-file> up -d
docker compose --env-file <env-file> \
  -f <compose-file> ps
```

The Compose files map `COMPOSE_PROJECT` to their top-level project `name`
before Compose creates or selects the containers, network, and volumes. Use the
same environment file for every command against that cluster. An explicit `-p`
remains available as a one-command override when needed.

```bash
docker compose --env-file <env-file> \
  -f <compose-file> logs --tail 100 <service>
docker compose --env-file <env-file> \
  -f <compose-file> restart <service>
```

Production services use bounded Docker JSON logs. Verify that recreated
containers received the logging policy:

```bash
docker inspect <container> --format '{{json .HostConfig.LogConfig}}'
```

The expected options are `max-size=10m` and `max-file=5`. Existing containers
must be recreated for a changed logging driver to take effect.

The service name is the YAML key, such as `postgres`, `postgres-primary`, or
`grafana`. Do not substitute a generated container name such as
`<project-name>-postgres-primary-1` in `docker compose exec` commands.

## Run Deployment Diagnostics

`diagnose-deployments.sh` must use the same Compose project and environment
file as the stack being checked. Run it from the repository root:

```bash
COMPOSE_PROJECT=<project-name> \
ENV_FILE=<env-file> \
./scripts/diagnose-deployments.sh <mode>
```

Supported modes are:

| Mode | Compose file | Services checked |
| --- | --- | --- |
| `root` | `docker-compose.single-node.yml` | Single-node lab |
| `ha` | `docker-compose.database-host.yml` | Database host, HAProxy, and PgBouncer |
| `witness` | `docker-compose.witness.yml` | Witness etcd |
| `monitoring` | `docker-compose.monitoring.yml` | Prometheus and Grafana |

For example, diagnose the active Primary database host:

```bash
COMPOSE_PROJECT=pg-nexus-ha \
ENV_FILE=.env.primary \
./scripts/diagnose-deployments.sh ha
```

Diagnose the separate monitoring stack with:

```bash
COMPOSE_PROJECT=pg-nexus-monitoring \
ENV_FILE=.env.monitoring \
./scripts/diagnose-deployments.sh monitoring
```

Do not run `./scripts/diagnose-deployments.sh` without a mode and environment
file when checking a named deployment. Without arguments it defaults to the
single-node Compose file and may report that `COMPOSE_PROJECT` is empty or
that the expected services are not running.

## Container and PostgreSQL Checks

```bash
docker compose --env-file <env-file> \
  -f <compose-file> exec <postgres-service> \
  pg_isready -U postgres -d postgres
docker compose --env-file <env-file> \
  -f <compose-file> exec --user postgres <postgres-service> \
  /usr/lib/postgresql/18/bin/psql -At -d postgres \
  -c "select current_database(), pg_is_in_recovery();"
```

`pg_is_in_recovery()` returns `f` on a writable Leader and `t` on a Replica.

## Database Existence

```bash
docker compose --env-file <env-file> \
  -f <compose-file> exec --user postgres <postgres-service> \
  /usr/lib/postgresql/18/bin/psql -d postgres -tAc \
  "select exists (select 1 from pg_database where datname = 'test2');"
```

Output `t` means the database exists; `f` means it does not. An empty result
from `to_regclass('app.some_table')` means the table is absent, not that the
server is unavailable.

## Safe Shutdown

```bash
docker compose --env-file <env-file> \
  -f <compose-file> stop <service>
docker compose --env-file <env-file> \
  -f <compose-file> down
```

`stop` preserves containers and volumes. `down` removes containers and the
network but normally preserves named volumes. Use `down -v` only when erasing
the selected environment is intentional.
