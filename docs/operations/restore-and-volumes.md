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

## pgBackRest

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec <leader-service> \
  pgbackrest --stanza=main info
```

A physical restore replaces PostgreSQL data files. Stop the affected member,
verify the backup and WAL repository, and restore only that member. Do not run
`pgbackrest restore` over a live data directory. Afterward start the member and
run the appropriate diagnostic script.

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
