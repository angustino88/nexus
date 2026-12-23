# Database Import, Restore, and Volume Cleanup

This runbook covers operational database imports, physical restores, and
intentional local volume cleanup. It is not a functional test guide.

## Logical SQL Import

Import once into the current Patroni Leader. Changes replicate to the Replica:

```bash
cat dump.sql | docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec -T --user postgres \
  <leader-service> \
  /usr/lib/postgresql/18/bin/psql -X -v ON_ERROR_STOP=1 -d <database>
```

For a custom, tar, or directory dump, use `pg_restore`:

```bash
docker cp app.dump "$(docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml ps -q <leader-service>)":/tmp/app.dump
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres <leader-service> \
  /usr/lib/postgresql/18/bin/pg_restore \
  --dbname=<database> --exit-on-error --verbose /tmp/app.dump
```

Use the HAProxy write endpoint for external imports. Do not use the read
endpoint or write directly to a Replica.

## Verify Import

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres <leader-service> \
  /usr/lib/postgresql/18/bin/psql -d <database> \
  -c "select count(*) from app.<table>;"
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec --user postgres <replica-service> \
  /usr/lib/postgresql/18/bin/psql -d <database> \
  -c "select count(*) from app.<table>;"
```

## Restore a Backup

This rolls the **whole cluster** back to a point in time, or rebuilds it after
total loss. If one replica is broken and the leader is healthy, use
[`patronictl reinit`](cluster-operations.md) instead.

`scripts/restore.sh` restores one stopped member: it overwrites the data
directory, replays WAL to the target, promotes to a new timeline and stops, so
Patroni can take over. The commands use the two-member stack. On the other
stacks the services are `postgres` and `etcd`.

```bash
C="docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml"
```

1. List the backups. Any time from the end of the oldest backup that still has
   its WAL can be a target; WAL is kept for the last two full backups.

   ```bash
   $C exec --user postgres postgres-primary bash /scripts/pgbr.sh --stanza=main info
   ```

2. Stop the applications, then the replica, then the leader. On separate hosts,
   stop `postgres` on every host. Leave etcd running. Do not delete the
   replica's volume: until step 6 it still holds the data from before the
   restore.

   ```bash
   $C stop postgres-standby
   $C stop postgres-primary
   ```

3. Restore one member. The UTC offset is required.

   ```bash
   $C run --rm --no-deps --entrypoint bash postgres-primary \
     /scripts/restore.sh "2026-01-31 14:05:00+00"     # or: latest
   ```

   Continue only after `[restore] Done`. If the restore failed on an empty
   volume, starting the member would create a new, empty cluster.

4. Clear the old cluster state. Without this, Patroni compares the restored
   member with the position of the old leader and can refuse to promote it.

   ```bash
   $C exec etcd-primary etcdctl --endpoints=https://127.0.0.1:2379 \
     --cacert=/etc/etcd/tls/ca.crt --cert=/etc/etcd/tls/server.crt \
     --key=/etc/etcd/tls/server.key del --prefix /service/pg-nexus/
   ```

5. Start the restored member alone, and check the data.

   ```bash
   $C up -d --no-deps --wait postgres-primary
   $C exec postgres-primary patronictl -c /tmp/patroni.yml list    # must be Leader
   ```

6. When the data is right, rebuild the replica. This erases its old copy.

   ```bash
   $C up -d --no-deps postgres-standby
   $C exec postgres-primary patronictl -c /tmp/patroni.yml \
     reinit pg-nexus postgres-standby --force --wait
   ```

7. Take a new full backup and run the diagnostics.

   ```bash
   $C exec --user postgres postgres-primary bash /scripts/backup.sh full
   ./scripts/diagnose-two-member-ha.sh
   ```

**After total loss** (all database volumes gone), do step 3 with `latest`. If
etcd survived on other hosts, do step 4 too. Then start everything with
`$C up -d`; the replica copies itself from the restored leader. You need the
backup on another host, plus safe copies of the env file and
`pgbackrest/ssh`; see [pgBackRest over SSH](pgbackrest-ssh-setup.md).

## Remove Only a Local Two-Member HA Database Volume

This permanently deletes that member's local PostgreSQL copy. Confirm it is
not the current Leader first:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-standby \
  /usr/local/bin/patronictl -c /tmp/patroni.yml list
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml stop postgres-primary
docker volume ls --format '{{.Name}}' | grep postgres
docker volume rm <postgres-primary-volume>
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml up -d postgres-primary
```

## Remove All Volumes in a Mode

This is destructive and removes database, DCS, monitoring, or Grafana data as
declared by that Compose file:

On the Standby host use `.env.standby` instead of `.env.primary`.

```bash
docker compose --env-file .env.two-member-ha -f docker-compose.two-member-ha.yml down -v
docker compose --env-file .env.single-node -f docker-compose.single-node.yml down -v
docker compose --env-file .env.primary -f docker-compose.database-host.yml down -v
docker compose --env-file .env.witness -f docker-compose.witness.yml down -v
docker compose --env-file .env.monitoring -f docker-compose.monitoring.yml down -v
```

Run the command only on the host and mode whose data should be erased. Review
volume names first with `docker volume ls`. Never use `docker volume prune` on
a shared Docker engine without reviewing every dangling volume.
