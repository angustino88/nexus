# pgBackRest Remote SSH Setup

This runbook configures PostgreSQL/Patroni containers to store backups and WAL
archives on a separate Linux host over SSH.

```text
Database container -> SSH -> pgbackrest@backup-host -> /srv/pgbackrest
```

Example values:

```text
Backup host:  <host>
SSH account:  pgbackrest
Repository:   /srv/pgbackrest
Stanza:       main
Version:      2.59.1
```

The commands assume `docker-compose.two-member-ha.yml`. Use the Compose
service name for the selected deployment, such as `postgres-primary`,
`postgres-standby`, or `postgres`; do not use a generated container name.

For a two-member deployment, configure the SSH files independently on the
Primary and Standby database hosts. Both hosts use the same remote repository,
but each host should have its own private key. A local `./backup` repository is
useful for a single-host lab, but it is not independent disaster-recovery
storage.

## 1. Prepare the backup host

The commands below cover the two-member HA deployment. For the database-host
deployment, use `docker-compose.database-host.yml` and the `postgres` service.
Configure the SSH files independently on each database host, but point both
hosts to the same remote repository.

Run on the backup host as an administrative user:

```bash
sudo apt update
sudo apt install -y openssh-server pgbackrest
sudo systemctl enable --now ssh
sudo groupadd --system pgbackrest 2>/dev/null || true
sudo useradd --system --create-home --gid pgbackrest --shell /bin/bash pgbackrest 2>/dev/null || true
sudo mkdir -p /srv/pgbackrest
sudo chown -R pgbackrest:pgbackrest /srv/pgbackrest
sudo chmod 750 /srv/pgbackrest
```

Configure the remote repository path:

```bash
sudo tee /etc/pgbackrest.conf >/dev/null <<'EOF'
[global]
repo1-path=/srv/pgbackrest
EOF
sudo chown root:pgbackrest /etc/pgbackrest.conf
sudo chmod 640 /etc/pgbackrest.conf
```

The `pgbackrest` account needs a valid shell because pgBackRest starts a remote
process through SSH. If the account already exists with `nologin`, change it:

```bash
sudo usermod --shell /bin/bash pgbackrest
```

Keep the repository on persistent storage with enough capacity for full
backups, differential or incremental backups, and WAL archives.

Check the remote version:

```bash
pgbackrest version
```

The remote host and both database containers must report exactly `2.59.1`.
The GitHub source snapshot is not suitable for the release build; use the
official release archive below when the distribution package is older.

If the Ubuntu package is older than `2.59.1`, install the build tools and use
the official release archive:

```bash
sudo apt install -y build-essential meson ninja-build pkg-config curl \
  libssl-dev libxml2-dev liblz4-dev libzstd-dev libbz2-dev libpq-dev \
  libssh2-1-dev libsystemd-dev
cd /tmp
curl -fL -o pgbackrest-2.59.1.tar.gz \
  https://github.com/pgbackrest/pgbackrest/releases/download/release%2F2.59.1/pgbackrest-2.59.1.tar.gz
curl -fL -o pgbackrest-2.59.1.tar.gz.sha256sum \
  https://github.com/pgbackrest/pgbackrest/releases/download/release%2F2.59.1/pgbackrest-2.59.1.tar.gz.sha256sum
sha256sum -c pgbackrest-2.59.1.tar.gz.sha256sum
tar -xzf pgbackrest-2.59.1.tar.gz
rm -rf /tmp/pgbackrest-build
meson setup /tmp/pgbackrest-build /tmp/pgbackrest-2.59.1
ninja -C /tmp/pgbackrest-build
sudo install -m 755 /tmp/pgbackrest-build/src/pgbackrest /usr/local/bin/pgbackrest
sudo ln -sf /usr/local/bin/pgbackrest /usr/bin/pgbackrest
pgbackrest version
```

Verify the database-side binaries after the containers are running:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres postgres-primary pgbackrest version
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres postgres-standby pgbackrest version
```

If either container differs from the repository host, set
`PGBACKREST_VERSION` in the env file to the repository host's version (it is
passed to the `PGBACKREST_VERSION` build argument of `patroni/Dockerfile`; empty
installs the latest packaged version), then rebuild the database services:

```bash
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml build --no-cache postgres-primary postgres-standby
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml up -d --force-recreate postgres-primary postgres-standby
```

Do not run `stanza-create` or `backup` while the database and remote versions
differ.

## 2. Configure SSH

On each database host, from the repository root:

```bash
mkdir -p pgbackrest/ssh
ssh-keygen -t ed25519 -f pgbackrest/ssh/id_ed25519 \
  -C pgbackrest-database-host
ssh-keyscan -H <host> > pgbackrest/known_hosts
chmod 644 pgbackrest/known_hosts
```

Verify the host fingerprint before trusting `known_hosts`. Use an empty key
passphrase because pgBackRest runs unattended. Never commit the private key or
put it in an env file.

Copy the public key using your personal administrative account, then install it
for the remote runtime account:

```bash
scp pgbackrest/ssh/id_ed25519.pub \
  <admin-user>@<host>:/tmp/id_ed25519.pub
ssh <admin-user>@<host>
sudo install -d -o pgbackrest -g pgbackrest -m 700 /home/pgbackrest/.ssh
sudo sh -c 'cat /tmp/id_ed25519.pub >> /home/pgbackrest/.ssh/authorized_keys'
sudo chown pgbackrest:pgbackrest /home/pgbackrest/.ssh/authorized_keys
sudo chmod 600 /home/pgbackrest/.ssh/authorized_keys
sudo rm -f /tmp/id_ed25519.pub
exit
```

Verify the mounted SSH files on both database services:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-primary \
  sh -c 'ls -l /var/lib/postgresql/.ssh /etc/ssh/ssh_known_hosts'
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-standby \
  sh -c 'ls -l /var/lib/postgresql/.ssh /etc/ssh/ssh_known_hosts'
```

The Compose mounts are:

- `pgbackrest/ssh` -> `/run/pgbackrest-ssh-source` (read-only). The entrypoint
  copies it into `/var/lib/postgresql/.ssh` owned by `postgres`, with mode 700
  for the directory, 600 for private keys and 644 for `*.pub`, `known_hosts`
  and `config`, so the host files can keep their own owner.
- `pgbackrest/known_hosts` -> `/etc/ssh/ssh_known_hosts`

Verify the host fingerprint before trusting `known_hosts`:

```bash
ssh-keygen -F <host> -f pgbackrest/known_hosts
```

The key files must be regular files, not directories:

```bash
test -f pgbackrest/ssh/id_ed25519
test -f pgbackrest/ssh/id_ed25519.pub
test -f pgbackrest/known_hosts
```

If SSH later reports `Permission denied (publickey)`, verify the public key in
`/home/pgbackrest/.ssh/authorized_keys`, the private-key mount inside the
container, and the remote firewall. Fix SSH before running pgBackRest.

## 3. Configure and start PostgreSQL

Set these values in the database host env file (`.env.primary` / `.env.standby`, or `.env.two-member-ha` for the local test):

```dotenv
PG_ARCHIVE_MODE=on
PGBACKREST_STANZA=main
PGBACKREST_REPO1_HOST=<host>
PGBACKREST_REPO1_HOST_USER=pgbackrest
PGBACKREST_REPO1_PATH=/srv/pgbackrest
PGBACKREST_REPO1_HOST_PORT=22
PGBACKREST_VERSION=2.59.1
```

`PG_ARCHIVE_MODE` is read when the cluster is created. The two-member lab template
sets it to `off`; to turn it on in an existing cluster, change the env file and
run `scripts/apply-dcs-config.sh --apply`, then restart PostgreSQL.

Validate and start the two-member HA stack:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml config --quiet
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml up -d --build
```

Test SSH from a database container:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-primary \
  ssh -i /var/lib/postgresql/.ssh/id_ed25519 \
  -o UserKnownHostsFile=/etc/ssh/ssh_known_hosts \
  -o StrictHostKeyChecking=yes \
  pgbackrest@<host> 'echo SSH connection works'
```

## 4. Initialize and verify a backup

Patroni may elect either member as leader. Find the current leader:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-primary \
  patronictl -c /tmp/patroni.yml list
```

Set `LEADER` to the container whose role is `Leader`:

```bash
LEADER=postgres-standby

docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" \
  pgbackrest --stanza=main stanza-create
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" \
  pgbackrest --stanza=main check
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" \
  pgbackrest --stanza=main --type=full backup
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" \
  pgbackrest --stanza=main info
```

Check the backup directly on the backup host:

```bash
sudo -u pgbackrest pgbackrest \
  --config=/etc/pgbackrest.conf --stanza=main info
sudo -u pgbackrest pgbackrest \
  --config=/etc/pgbackrest.conf --stanza=main verify
```

Successful output from `info` should show `status: ok` and a full backup label.

Inspect the remote repository directly as the repository account:

```bash
sudo -u pgbackrest find /srv/pgbackrest -maxdepth 3 -type f | head
sudo -u pgbackrest test -r /srv/pgbackrest/archive/main/archive.info
sudo -u pgbackrest test -r /srv/pgbackrest/backup/main/backup.info
sudo -u pgbackrest pgbackrest --config=/etc/pgbackrest.conf --stanza=main info
```

For the single-node deployment, the project helper can initialize the stanza
and create the first full backup:

```bash
docker compose --env-file .env.single-node \
  -f docker-compose.single-node.yml exec --user postgres postgres \
  bash /scripts/init.sh
```

Run repository integrity verification when no backup is currently writing:

```bash
sudo -u pgbackrest pgbackrest --config=/etc/pgbackrest.conf --stanza=main verify
```

## Later backups

Run backups from the current Patroni leader. The project helper supports the
usual backup types where it is mounted:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" bash /scripts/backup.sh full
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" bash /scripts/backup.sh diff
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres "$LEADER" bash /scripts/backup.sh incr
```

Schedule these commands with the host scheduler or an equivalent operations
system. A successful backup is not a restore test; periodically restore to
separate infrastructure and test point-in-time recovery.

### Automatic schedule on the database host

Use the repository wrapper instead of scheduling a fixed container name. It
detects the current Patroni leader after a role swap and prevents overlapping
backups:

```bash
chmod +x scripts/scheduled-backup.sh
scripts/scheduled-backup.sh incr
```

Cron runs these lines automatically at the matching time. Install them in the
crontab of the Linux user that can run Docker. Do not use a different user
unless that user has permission to access the Docker daemon.

First test one backup manually:

```bash
cd /home/uah2hc/prj.pg-nexus
./scripts/scheduled-backup.sh incr
```

Then open that user's crontab:

```bash
crontab -e
```

Paste the following lines. Replace `/home/uah2hc/prj.pg-nexus` with the
repository path on the database host, and `.env.primary` with `.env.standby`
on the Standby host:

```cron
# Incremental backup every hour at minute 15.
15 * * * * cd /home/uah2hc/prj.pg-nexus && COMPOSE_FILE=docker-compose.database-host.yml ENV_FILE=.env.primary PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh incr >> /var/log/pgbackrest-scheduled.log 2>&1
# Differential backup every day at 02:15.
15 2 * * * cd /home/uah2hc/prj.pg-nexus && COMPOSE_FILE=docker-compose.database-host.yml ENV_FILE=.env.primary PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh diff >> /var/log/pgbackrest-scheduled.log 2>&1
# Full backup every Sunday at 03:15.
15 3 * * 0 cd /home/uah2hc/prj.pg-nexus && COMPOSE_FILE=docker-compose.database-host.yml ENV_FILE=.env.primary PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh full >> /var/log/pgbackrest-scheduled.log 2>&1
```

Create the log file first if the selected user cannot write under `/var/log`:

```bash
sudo touch /var/log/pgbackrest-scheduled.log
sudo chown <docker-user>:<docker-user> /var/log/pgbackrest-scheduled.log
crontab -e
```

If you use the user's home directory for logs, no `/var/log` setup is needed;
change the redirect to `>> /home/<docker-user>/pgbackrest-scheduled.log`.

After saving the crontab, confirm that it is installed:

```bash
crontab -l
```

Cron will start the script at the scheduled times. The wrapper checks which
configured PostgreSQL service is currently writable, runs the requested backup there, and
writes command output to the configured log file. The `flock` lock makes a
second scheduled run exit if the previous backup is still active.

Use the host's local timezone for the cron times. Confirm that cron is running
and review the log after the first scheduled run:

```bash
systemctl status cron
tail -n 50 /var/log/pgbackrest-scheduled.log
```

On Ubuntu, enable cron if it is not already running:

```bash
sudo apt install -y cron
sudo systemctl enable --now cron
systemctl status cron
```

When running the database stack on a development host, cron only runs while
that host is running. For production, install the schedule on an always-on
database host or use a systemd timer instead of relying on a suspended host.

For a single-node deployment, use the single-node Compose file and service:

```cron
15 * * * * cd /home/uah2hc/prj.pg-nexus && COMPOSE_FILE=docker-compose.single-node.yml ENV_FILE=.env.single-node PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh incr >> /var/log/pgbackrest-scheduled.log 2>&1
15 2 * * * cd /home/uah2hc/prj.pg-nexus && COMPOSE_FILE=docker-compose.single-node.yml ENV_FILE=.env.single-node PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh diff >> /var/log/pgbackrest-scheduled.log 2>&1
15 3 * * 0 cd /home/uah2hc/prj.pg-nexus && COMPOSE_FILE=docker-compose.single-node.yml ENV_FILE=.env.single-node PG_BACKUP_SERVICES=postgres ./scripts/scheduled-backup.sh full >> /var/log/pgbackrest-scheduled.log 2>&1
```

For example:

```bash
COMPOSE_FILE=docker-compose.single-node.yml \
ENV_FILE=.env.single-node \
PG_BACKUP_SERVICES=postgres \
  ./scripts/scheduled-backup.sh full
```

## Role swap

For a planned swap, promote the replica safely with Patroni:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-standby \
  patronictl -c /tmp/patroni.yml switchover pg-nexus \
  --leader postgres-standby --candidate postgres-primary --force
```

Use `switchover` for planned maintenance. Use `failover` only when the leader
cannot be reached.

After a role change, run `patronictl list` again and update `LEADER` before
running the next write operation.

## Standby database host

Repeat the SSH setup on the second database host:

1. Generate a private key under `pgbackrest/ssh/id_ed25519`.
2. Install its public key in the remote `pgbackrest` account.
3. Create and verify its `pgbackrest/known_hosts` file.
4. Use the same remote host, account, repository path, stanza, and version.
5. Validate the Compose configuration before starting the stack.

Do not copy a private key between hosts unless that is an explicit and
controlled key-management decision. The remote account must accept keys from
both database hosts.

## Troubleshooting

`no valid backups` means no completed backup exists yet. Run `stanza-create`,
`check`, and a full backup.

`unable to find primary cluster` means the selected container is a Patroni
replica. Run write operations on the current `Leader`.

If the remote path reports `Permission denied`, repair an existing repository:

```bash
sudo chown -R pgbackrest:pgbackrest /srv/pgbackrest
sudo find /srv/pgbackrest -type d -exec chmod 750 {} +
sudo find /srv/pgbackrest -type f -exec chmod 640 {} +
```

If `/srv/pgbackrest/archive/main` does not exist, run `stanza-create` first.
If output mentions `/var/lib/pgbackrest`, inspect `/etc/pgbackrest.conf` and
make sure it contains `repo1-path=/srv/pgbackrest`.

If Docker reports `not a directory` or a file/directory mount conflict, stop
and recreate the affected deployment after fixing the host path:

```bash
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml down
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml up -d --build --force-recreate
```

If `stanza-create` reports `unable to find primary cluster`, the selected
container is a Patroni replica. Find the current leader and run the command
against the container whose role is `Leader`, not necessarily the container
named `primary`.

## Security checklist

- Use the dedicated `pgbackrest` account for runtime repository operations.
- Use a personal administrative account only for initial remote setup.
- Verify the remote host fingerprint before trusting `known_hosts`.
- Do not commit `pgbackrest/ssh/id_ed25519` or put it in an env file.
- Keep the repository on persistent storage with restricted permissions.
- Do not run pgBackRest as `root`.
- Periodically test a restore, not only backup creation and `verify`.
