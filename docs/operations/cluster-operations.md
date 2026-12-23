# Cluster Operations

Day-to-day commands. Define `C` for your deployment first; every example uses it:

```bash
# single node
C="docker compose --env-file .env.single-node -f docker-compose.single-node.yml"
# single node without HAProxy
C="docker compose --env-file .env.single-node -f docker-compose.single-node-no-haproxy.yml"
# HA database host (.env.standby on the Standby host)
C="docker compose --env-file .env.primary -f docker-compose.database-host.yml"
```

The PostgreSQL service is `postgres`. In the two-member lab it is
`postgres-primary` or `postgres-standby`.

## Status

```bash
$C ps
$C exec postgres patronictl -c /tmp/patroni.yml list
$C exec postgres patronictl -c /tmp/patroni.yml show-config
```

A healthy cluster has one `Leader` in state `running`, and every `Replica` in
state `streaming`. For a full check, run the
[diagnostic script](compose-and-diagnostics.md#run-deployment-diagnostics).

## Switchover and Failover

Patroni owns promotion. **Never run `pg_ctl promote`**: it bypasses Patroni and
can cause split brain.

```bash
$C exec postgres bash /scripts/failover.sh switchover   # planned, both members healthy
$C exec postgres bash /scripts/failover.sh failover     # leader unreachable, automatic failover off
```

Automatic failover needs no command. When the leader disappears:

1. Its etcd lease expires (`ttl`, 20 s) and Patroni promotes the replica.
2. HAProxy sees the old leader fail its health check, closes the sessions to
   it, and routes to the new leader.
3. PgBouncer reconnects. Clients see an error and must retry.
4. The old leader rejoins as a replica, using `pg_rewind` if needed.

Measured on the two-member lab: writes resume 21 to 27 seconds after the leader
hangs or its host is killed. In-flight transactions fail, so applications must
retry connections, and transactions that are safe to repeat.

## Replica on a Single Host

For testing only: it shares the host, so it adds no failure protection. Set
`COMPOSE_PROFILES=replica` in `.env.single-node`, then:

```bash
$C up -d
$C stop postgres-replica postgres-replica-exporter      # stop it, keep its data
```

Patroni creates the replica itself; do not run `pg_basebackup`.

## Change PostgreSQL Settings

Settings live in etcd, not in the files on disk. To bring the running cluster
in line with `patroni/patroni.yml` and the `POSTGRES_*` values of the env file:

```bash
$C up -d --build
$C exec postgres bash /scripts/apply-dcs-config.sh           # show differences
$C exec postgres bash /scripts/apply-dcs-config.sh --apply   # apply them
```

For a one-off change use
`patronictl -c /tmp/patroni.yml edit-config -s postgresql.parameters.<name>=<value>`.
Do not use `ALTER SYSTEM`: it changes one member only.

## Restart and Rebuild a Member

```bash
$C exec postgres patronictl -c /tmp/patroni.yml restart pg-nexus --pending   # only members that need it
$C exec postgres patronictl -c /tmp/patroni.yml reinit pg-nexus <member>     # rebuild a broken replica
```

Restart replicas before the leader. `reinit` erases that member's data and copies
it again from the leader.

## Backups

pgBackRest stores backups and WAL. Set up the repository first:
[pgBackRest over SSH](pgbackrest-ssh-setup.md).

```bash
$C exec --user postgres postgres bash /scripts/init.sh          # once: stanza + first full backup
$C exec --user postgres postgres bash /scripts/backup.sh full   # or diff, incr
$C exec --user postgres postgres bash /scripts/pgbr.sh info
```

`scripts/scheduled-backup.sh` runs from the host's crontab and finds the leader
by itself; see
[automatic schedule](pgbackrest-ssh-setup.md#automatic-schedule-on-the-database-host).
Retention is in `pgbackrest/pgbackrest.conf`: 4 full and 14 differential backups.

A backup you have never restored is not a backup. Test `scripts/restore.sh` with
the [restore runbook](restore-and-volumes.md), regularly.

## Logs

```bash
$C logs --tail 200 postgres        # Patroni
$C exec postgres sh -c 'tail -n 200 /var/lib/postgresql/18/docker/log/postgresql-$(date +%a).log'
```

PostgreSQL keeps one log file per weekday and overwrites it a week later.

## Passwords

PostgreSQL reads the passwords in the env file only when the cluster is
created. To rotate one later:

1. `ALTER ROLE <role> PASSWORD '<new>'` on the leader.
2. Change the env file on every host.
3. `$C up -d`, which recreates the containers that use it.
