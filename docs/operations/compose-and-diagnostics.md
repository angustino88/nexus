# Common Docker Compose Checks

These checks work on any host running Docker Engine and Docker Compose v2.
Run them from the repository root.

## Validate an Environment File and Compose File

`scripts/check-env.sh <env-file> <compose-file>` checks the pair before
`docker compose up`. It fails on placeholder values (`CHANGE_ME`), duplicate
keys, CRLF line endings and malformed lines, then runs
`docker compose config --quiet`, which reports every required variable that is
unset. It warns when the file is readable by group/others or sets a key the
Compose file never uses (usually a typo or a variable for another mode).

```bash
scripts/check-env.sh .env.single-node   docker-compose.single-node.yml
# Development lab: scripts/dev-setup.sh creates and checks .env.single-node for you
scripts/check-env.sh .env.single-node   docker-compose.single-node-no-haproxy.yml
scripts/check-env.sh .env.two-member-ha docker-compose.two-member-ha.yml
scripts/check-env.sh .env.primary       docker-compose.database-host.yml   # .env.standby on the Standby
scripts/check-env.sh .env.witness       docker-compose.witness.yml
scripts/check-env.sh .env.monitoring    docker-compose.monitoring.yml
scripts/check-env.sh .env.load-balancer docker-compose.load-balancer.yml
```

Use the environment file made from the matching `deploy/*.env.example`. Do not
combine Compose files or environment files from different modes. The two
single-node Compose files share one environment file; with the no-HAProxy file
the `HAPROXY_*` and `PGBOUNCER_BACKEND_HOST` warnings are expected.

Every Compose file marks the values it cannot run without as required
(`${VAR:?...}`): `COMPOSE_PROJECT`, every password, and on multi-host files
`HOST_BIND_ADDRESS`, `POSTGRES_CLIENT_CIDR` and the member names/addresses.
Compose fails during interpolation when one is absent, preventing accidental
all-interface exposure or a deployment whose replication subnet is undefined.
Optional values have defaults in the Compose file, and the examples list them
with those defaults.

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
| `direct` | `docker-compose.single-node-no-haproxy.yml` | Single node without HAProxy |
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
