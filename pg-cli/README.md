
# pg-nexus-cli

> **Role clarification**: Production backups use pgBackRest. This CLI operates
> pgBackRest over SSH and restores physical backups into a dedicated Linux
> development PostgreSQL data directory. It is **not** the production backup
> engine for the pg-nexus cluster.
>
> - **Production backups**: pgBackRest (physical, WAL archiving, PITR) —
>   managed via `scripts/backup.sh` inside the Patroni containers
> - **Developer workflow**: `pg-nexus-cli dev-up` — restore a production snapshot
>   into a dedicated development PostgreSQL instance
> - **Repository operations**: `pg-nexus-cli backup`, `list`, `status`, `check`,
>   and `prune` — invoke pgBackRest on the configured remote host

Standalone PostgreSQL and pgBackRest operations CLI. It connects to the
configured Linux PostgreSQL host over SSH and runs pgBackRest remotely.

## Production backup (pgBackRest — inside pg-nexus containers)

On the Standby host use `.env.standby` instead of `.env.primary`.

```bash
# One-time stanza init
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec -T --user postgres postgres bash /scripts/init.sh

# Run backups (full / diff / incr)
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec -T --user postgres postgres bash /scripts/backup.sh full

# Verify repository
docker compose --env-file .env.primary -f docker-compose.database-host.yml \
  exec -T --user postgres postgres pgbackrest --stanza=main info
```

## Developer quick start (`pg-nexus-cli dev-up`)

```bash
# 1. Create a dedicated development PostgreSQL instance when using dev-init.sh
chmod +x dev-init.sh
./dev-init.sh start

# 2. Build the tool
cd pg-cli
go build -o pg-nexus-cli .

# 3. Configure .env (copy from .env.example and adjust DEV_PG_* values)

# 4. Restore a production snapshot to the local dev database
./pg-nexus-cli dev-up --set 20260903-102709F
```

`dev-init.sh` is an optional developer convenience script. It creates a
normal PostgreSQL 18 container named `pg-nexus-dev-postgres` with a separate
Docker volume. It does not use the production Compose services, Patroni, etcd,
or their data volumes. The CLI only connects to this already-created local
instance; it does not create or destroy it.

Stop or inspect the local instance with:

```bash
./dev-init.sh stop
./dev-init.sh status
```

> **Important**: Never point `dev-up` or `restore` at a Patroni production
> member, PgBouncer, or HAProxy endpoint. Physical restores are offline
> operations for a dedicated development PostgreSQL target.
`DEV_PG_CONTAINER_NAME`, when set, must name a dedicated non-Patroni development
PostgreSQL container. It must not refer to a production HA member.

---

## Table of Contents

- [How It Works](#how-it-works)
- [2. Configure the environment](#2-configure-the-environment)
- [Commands](#commands)
  - [backup](#backup)
  - [download](#download)
  - [list](#list)
  - [restore](#restore)
  - [remove](#remove)
  - [prune](#prune)
  - [status](#status)
  - [dev-up](#dev-up)
  - [check](#check)
- [Notes](#notes)

---

## How It Works

```text
Your machine
    │
    │  SSH (password auth)
    ▼
Remote storage server
    │  pgBackRest (native or dedicated container)
    ▼
  PostgreSQL development target and pgBackRest repository
```

1. The CLI SSHes into the configured Linux host.
2. It runs pgBackRest natively or through the configured development container.
3. pgBackRest reads and writes the configured repository and archive.

The CLI machine does not need local PostgreSQL, pgBackRest, or Docker.

## Prerequisites

| Where | Requirement |
| --- | --- |
| **Your machine** | Go 1.20+ (to build) or the pre-built binary |
| **Remote Linux host** | SSH daemon, PostgreSQL tools, and access to the configured repository |
| **pgBackRest repository** | Configured stanza and repository path accessible to the remote host |
| **`dev-up` target** | Separate Linux host with `pgBackRest`, `pg_ctl`, and the development data directory |

---

## Quick Start

### Current pg-nexus backup path

For the Compose cluster, initialize and run pgBackRest inside the primary
PostgreSQL container. In the HAProxy/Patroni design, physical restores are
offline operations and must be performed only on a dedicated development host.

### 1. Build the binary

```bash
# Linux
go build -o pg-nexus-cli .
```

### 2. Configure the environment

```dotenv
DEV_PG_SSH_HOST=192.168.1.100
DEV_PG_SSH_PORT=22
DEV_PG_SSH_USER=pgbackrest
DEV_PG_SSH_PASSWORD=CHANGE_ME
DEV_PG_RUN_AS_USER=postgres
DEV_PG_BIN_DIR=/usr/lib/postgresql/18/bin

# Set DEV_PG_CONTAINER_NAME when pgBackRest runs inside a dedicated container.
# Leave it empty for native execution on the remote host.
DEV_PG_CONTAINER_NAME=
DEV_PG_DATA_DIR=/var/lib/postgresql/18/docker

# Container running the production PostgreSQL primary used by `download`.
PG_PRIMARY_CONTAINER_NAME=pg-nexus-ha-postgres-1
PG_REPLICA_CONTAINER_NAME=pg-nexus-ha-postgres-standby-1
PG_EXPORT_DIR=exports
PG_LOG_DIR=logs

# ── pgBackRest repository ──────────────────────────────────────────────────
PGBACKREST_STANZA=main
PGBACKREST_REPO1_HOST=CHANGE_ME_REPOSITORY_HOST
PGBACKREST_REPO1_HOST_USER=pgbackrest
PGBACKREST_REPO1_PATH=/srv/pgbackrest
PGBACKREST_REPO1_HOST_PORT=22

# ── Safety and output ──────────────────────────────────────────────────────
```

By default, the CLI creates `./exports` for database archives and
`./logs` for operation logs, relative to the directory from which
the command is run. Set `PG_EXPORT_DIR` or `PG_LOG_DIR` to use different
locations.

> **Tip:** Add `.env` to `.gitignore` to keep credentials out of version control.

`DEV_PG_CONTAINER_NAME`, when set, must name a dedicated non-Patroni development
PostgreSQL container on the SSH host. Do not point it at a primary, standby,
witness, or other HA member. The container must include pgBackRest and access
to the configured repository. Native mode requires `DEV_PG_BIN_DIR` and the
SSH account to have the configured non-interactive sudo permissions.

## Environment Variables

The CLI loads `.env` from the current directory. Variables already exported in
the shell take precedence over values in `.env`. Copy `.env.example` to `.env`
and replace the `CHANGE_ME` values. Never commit `.env` because it contains
credentials.

### SSH connection

These variables describe the Linux host where the CLI runs commands. They are
used for every command that connects to the remote development host.

| Variable | Required | Description |
| --- | --- | --- |
| `DEV_PG_SSH_HOST` | Yes | Hostname or IP address of the remote Linux development host. |
| `DEV_PG_SSH_PORT` | No | SSH port. Defaults to `22`. This is not the PostgreSQL port. |
| `DEV_PG_SSH_USER` | Yes | Linux account used to establish the SSH connection. |
| `DEV_PG_SSH_PASSWORD` | Yes | Password for `DEV_PG_SSH_USER`. |

The CLI currently uses password-based SSH authentication. The SSH account must
be able to run the PostgreSQL commands as `DEV_PG_RUN_AS_USER`, normally through
non-interactive sudo.

### Remote PostgreSQL execution

| Variable | Required | Description |
| --- | --- | --- |
| `DEV_PG_RUN_AS_USER` | No | Linux account that runs PostgreSQL and pgBackRest commands. Defaults to `postgres`. |
| `DEV_PG_BIN_DIR` | Native mode | Directory containing `pg_ctl`, `pg_isready`, `pg_dump`, `pg_restore`, `psql`, and `createdb`. Defaults to `/usr/lib/postgresql/18/bin`. |
| `DEV_PG_CONTAINER_NAME` | Container mode | Existing dedicated Docker container in which commands run. Leave empty for native execution on the remote host. |
| `DEV_PG_DATA_DIR` | Yes for `dev-up` | PostgreSQL data directory on the remote host or inside `DEV_PG_CONTAINER_NAME`. It is used by pgBackRest and `pg_ctl`; it is not a database name. |
| `PG_PRIMARY_CONTAINER_NAME` | Container mode for `download` | Existing production primary PostgreSQL container. This is separate from `DEV_PG_CONTAINER_NAME`. |
| `PG_REPLICA_CONTAINER_NAME` | Container mode for `download` | Existing production replica container checked after the primary during Patroni failover. |
| `PG_EXPORT_DIR` | No | Local directory for downloaded tar archives. Defaults to `./exports`. |
| `PG_LOG_DIR` | No | Local directory for CLI logs. Defaults to `./logs`. |

Use either native mode or container mode:

- Native mode leaves `DEV_PG_CONTAINER_NAME` empty and requires
  `DEV_PG_BIN_DIR` plus sudo permission for `DEV_PG_RUN_AS_USER`.
- Container mode sets `DEV_PG_CONTAINER_NAME` to a dedicated development
  container. PostgreSQL tools and pgBackRest must be installed in that
  container, and `DEV_PG_BIN_DIR` is normally not needed.

Never use a Patroni primary, standby, witness, PgBouncer, or HAProxy container
as the development target.

### PostgreSQL role and database

| Variable | Required | Description |
| --- | --- | --- |
| `DEV_PG_ROLE` | No | PostgreSQL role used by the development container and password-setting step. Defaults to `postgres`. |
| `DEV_PG_ROLE_PASSWORD` | Required by `dev-init.sh` | Password for `DEV_PG_ROLE`. It is a PostgreSQL role password, not a database password. |
| `DEV_PG_DATABASE` | No | Destination database for `dev-up --database`. If empty, the destination defaults to the source database supplied by `--database`. |

There is no password belonging to a PostgreSQL database itself. PostgreSQL
passwords belong to roles. For example:

```dotenv
DEV_PG_ROLE=postgres
DEV_PG_ROLE_PASSWORD=devpass
DEV_PG_DATABASE=labmango_local
```

For this configuration, `postgres` is the role, `devpass` is its password, and
`labmango_local` is the database name. In this command:

```bash
pg-nexus-cli dev-up --set 20260827-180638F --database appdb
```

`appdb` is the source database inside the physical backup. The restored copy is
written to `DEV_PG_DATABASE`, or to `appdb` when `DEV_PG_DATABASE` is not set.

### pgBackRest repository

These variables tell the remote host how to reach the pgBackRest repository.

| Variable | Required | Description |
| --- | --- | --- |
| `PGBACKREST_STANZA` | No | pgBackRest stanza name. Defaults to `main`. |
| `PGBACKREST_REPO1_HOST` | No | SSH host for the pgBackRest repository. Leave empty when the repository is local to the remote development host. |
| `PGBACKREST_REPO1_HOST_USER` | When repository host is set | SSH user used by pgBackRest to access the repository host. |
| `PGBACKREST_REPO1_PATH` | When repository host is set | Repository path, for example `/srv/pgbackrest`. |
| `PGBACKREST_REPO1_HOST_PORT` | No | SSH port used by pgBackRest for the repository host. Defaults to `22`. This is separate from `DEV_PG_SSH_PORT`. |

### `dev-init.sh` options

These variables are used by the optional `dev-init.sh` helper when creating a
standalone PostgreSQL development container.

| Variable | Description |
| --- | --- |
| `DEV_PG_IMAGE` | Docker image to use. Defaults to `pg-nexus-cli-dev:18`. |
| `DEV_PG_VOLUME` | Docker volume for the PostgreSQL data. Defaults to `pg-nexus-cli-dev-data`. |
| `DEV_PG_LOCAL_PORT` | Host port mapped to PostgreSQL port `5432` in the container. Defaults to `5433`. |

`DEV_PG_LOCAL_PORT` is a Docker host port, not an SSH port and not the
PostgreSQL port inside the container. `DEV_PG_CONTAINER_NAME` and
`DEV_PG_DATA_DIR` are also used by the helper.

---

## Commands

### `backup`

Runs a pgBackRest backup for the configured stanza. The default type is
incremental; use `full` or `diff` when required by the repository policy.

```bash
./pg-nexus-cli backup                  # incremental backup
./pg-nexus-cli backup --type=full      # full backup
./pg-nexus-cli backup --type=diff      # differential backup
```

**Output example:**

```text
Creating incr pgBackRest backup for stanza "main" ...
Backup complete.
```

---

### `download`

Streams a logical PostgreSQL database dump from the configured production
primary to the local machine in PostgreSQL tar format. The output can be restored with
`pg_restore`; it is not a physical pgBackRest backup and does not contain
cluster-wide objects such as roles or tablespaces.

```bash
./pg-nexus-cli download --database appdb
./pg-nexus-cli download --database appdb --output ./exports/appdb.tar
./pg-nexus-cli download --database appdb --output ./exports/appdb.tar --force
```

When `--output` is omitted, the archive is written as
`./exports/<database>.tar`. `PG_EXPORT_DIR` can override the default export
directory. The command refuses to overwrite an existing file
unless `--force` is supplied. It uses the configured
`DEV_PG_SSH_*`, `DEV_PG_RUN_AS_USER`, `PG_PRIMARY_CONTAINER_NAME`, and
`PG_REPLICA_CONTAINER_NAME` settings to discover the current Patroni primary
and run `pg_dump` there. The two container names are candidates, not permanent
roles: after failover, the former replica can be selected as primary. They are
intentionally independent of `DEV_PG_CONTAINER_NAME`.

---

### `list`

Displays the configured pgBackRest stanza, archive range, and available backup
sets from the remote PostgreSQL host.

```bash
./pg-nexus-cli list
```

**Output example:**

```text
stanza: main
  status: ok
  cipher: none

  db (current)
    wal archive min/max (18): 0000000A0000000000000026/0000000D0000000000000039

    full backup: 20260903-093014F
      timestamp start/stop: 2026-09-03 09:37:08+00 / 2026-09-03 09:47:44+00
      wal start/stop: 0000000A0000000000000026 / 0000000A0000000000000027
      database size: 74.9MB, database backup size: 74.9MB
      repo1: backup set size: 11.1MB, backup size: 11.1MB
```

---

### `restore`

Restores a physical pgBackRest backup into the configured development
PostgreSQL target. Without a backup set, pgBackRest selects the latest backup.
The target PostgreSQL instance is stopped, restored, and started again.

```bash
./pg-nexus-cli restore                              # restore latest backup
./pg-nexus-cli restore 20260903-093014F             # restore a named set
./pg-nexus-cli restore --set 20260903-093014F       # equivalent named-set form
```

---

### `remove`

Individual backup removal is not supported by the active pgBackRest CLI.
Use `prune` to invoke pgBackRest retention and expiration.

```bash
./pg-nexus-cli remove
```

### `prune`

Runs pgBackRest expiration using the retention policy configured in pgBackRest.
Use `--dry-run` first to preview expiration decisions.

```bash
./pg-nexus-cli prune --dry-run
./pg-nexus-cli prune
```

---

### `status`

Prints the raw `pgBackRest info` output for the configured stanza.

```bash
./pg-nexus-cli status
```

The output format is the same as the `list` command because both invoke
`pgBackRest info`.

---

### `dev-up`

Restores a physical pgBackRest backup into a Linux development PostgreSQL data
directory over SSH. The CLI can run on a separate workstation; only the target
Linux host needs `pgBackRest`, `pg_ctl`, and access to the repository.

```bash
pg-nexus-cli dev-up                        # restore the latest backup
pg-nexus-cli dev-up --set 20260827-180638F # restore a specific backup set
pg-nexus-cli dev-up --set 20260827-180638F --database appdb
```

`dev-up` connects to `DEV_PG_SSH_HOST`, stops PostgreSQL, runs
`pgbackrest restore --delta`, and starts PostgreSQL again. It does not use
Docker, local `pgBackRest`, local `pg_ctl`, or Windows PostgreSQL tools.
The SSH account must be allowed to run `sudo -n -u postgres` on the restore
host; configure another service account with `DEV_PG_RUN_AS_USER` when needed.
Set `DEV_PG_BIN_DIR` to the remote PostgreSQL binary directory when `pg_ctl`
is not in the service account's default `PATH`.
For least privilege, create a sudoers entry on the restore host with `visudo`,
granting the SSH account `NOPASSWD` access to the exact `pgbackrest` and
`pg_ctl` binaries used by this command. The account may also connect directly
as `postgres`, which avoids sudo entirely.

With `--database`, `dev-up` clones the selected source database. `DEV_PG_DATABASE`
selects the local development database. The
physical pgBackRest backup remains on the configured repository host. The CLI
restores it into a temporary PostgreSQL instance on the development host,
dumps the complete database as a compressed custom archive, restores it into the
running development database, and removes the temporary instance and archive.
The existing development instance is not stopped in database mode.

After each `dev-up` attempt, the CLI prints a connection report:

```text
DSN : postgresql://postgres:debug@127.0.0.1:5432/labmango_local
Log : logs/dev-up_labmango_local_20260904_170519.log
```

The `DSN` uses `DEV_PG_ROLE`, `DEV_PG_ROLE_PASSWORD`, and the reported
development database name. In container mode, the CLI inspects
`DEV_PG_CONTAINER_NAME` over SSH and uses the Docker published port for the
container's PostgreSQL port `5432/tcp`; no separate database host or port
variables are needed. The log records the operation, backup set, database,
timestamps, and final success or failure status. The path is relative to the
directory from which the CLI was run, and generated logs are ignored by Git.

---

### `check`

Validates the configured pgBackRest repository and archive without changing
backup data.

```bash
./pg-nexus-cli check       # validate pgBackRest repository and archive
```

## Notes

- **Credentials:** Never commit `.env` to version control.
- **SSH auth:** Password authentication only. Key-based auth is not yet supported.
- **Host key verification:** Disabled (acceptable for internal tooling on a trusted network).
- **Container mode:** The configured development container must already exist and include pgBackRest access to the repository.
- **No local database dependencies:** the CLI can run on a separate workstation; the remote Linux host provides pgBackRest and PostgreSQL as required by each operation.
- **Database clone mode:** `dev-up --database` uses a temporary PostgreSQL instance to extract a database from the selected physical backup. No permanent database archive is kept on the backup host.
