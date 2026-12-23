# Upgrading an Existing Cluster

How to apply a new version of this repository to a deployment that already
holds data. New files alone are not enough, because two things run **only when a
cluster is created**:

| Stored where | Comes from | How changes reach a running cluster |
| --- | --- | --- |
| etcd | `bootstrap.dcs` in `patroni/patroni.yml` | `scripts/apply-dcs-config.sh` |
| The database | `patroni/bootstrap.sh` | SQL, by hand (below) |

## Standard Procedure

Define `C` as in [cluster operations](cluster-operations.md).

1. Take a backup and check that it finished.
2. `git pull`, then compare your env file with the matching
   `deploy/*.env.example` and run `scripts/check-env.sh <env> <compose>`.
   Missing optional values fall back to defaults.
3. On an HA cluster, upgrade one host at a time: Witness, then the host whose
   member is the **replica**, then switch over, then the other host. Wait for
   `streaming` between hosts.

   ```bash
   $C up -d --build
   $C exec postgres patronictl -c /tmp/patroni.yml list
   ```

   On a single node this restarts PostgreSQL. Do it in a maintenance window.
4. Review and apply the parameter changes, once per cluster:

   ```bash
   $C exec postgres bash /scripts/apply-dcs-config.sh
   $C exec postgres bash /scripts/apply-dcs-config.sh --apply
   ```

   The list also shows values you tuned by hand. To keep one, change
   `patroni/patroni.yml` or the env file to match it before you apply.
5. Run the diagnostic script for your mode.

## Notes for This Version

**HA clusters: etcd API.** `docker-compose.database-host.yml` and
`docker-compose.two-member-ha.yml` told Patroni to use the etcd v2 API, which the
same files disable, and etcd itself rejected the empty `--cors=` flag. A cluster created from them could not start. If yours
runs because you changed those settings locally, find out which API it uses
before you upgrade:

```bash
$C exec postgres grep -A1 '^etcd' /tmp/patroni.yml
```

`etcd3:` needs no action. With `etcd:` (v2), stop: Patroni would find an empty
store through v3 and not see your cluster. Plan and rehearse that migration on a
copy first; this guide does not cover it.

**Read-only role.** `app_readonly` could not read tables created by the
application. New clusters are correct. On an existing one, run on the leader,
once per application database, and repeat the `GRANT` for every schema you use:

```sql
ALTER DEFAULT PRIVILEGES FOR ROLE appuser, app_role GRANT SELECT ON TABLES TO app_readonly;
GRANT USAGE ON SCHEMA app, public TO app_readonly;
GRANT SELECT ON ALL TABLES IN SCHEMA app, public TO app_readonly;
```

**Planner statistics.** `default_statistics_target` goes from 500 to 100. It
takes effect as tables are analyzed; run `ANALYZE` to apply it at once. If a query
gets a worse plan, raise the target for that column:
`ALTER TABLE t ALTER COLUMN c SET STATISTICS 500; ANALYZE t;`

**CPU limits.** The default for PgBouncer and HAProxy is now 1 CPU. An env file
that sets `PGBOUNCER_CPU_LIMIT=0.5` or `HAPROXY_CPU_LIMIT=0.5` keeps the old limit.

**HAProxy 2.9 to 3.2.** 2.9 is end of life; 3.2 is a long-term release. The
container is replaced, so connections through it drop once.

**Monitoring.** Prometheus now scrapes etcd on both database hosts. Allow the
monitoring host to reach TCP 2381 there. `PATRONI_RESTAPI_*` in `.env.monitoring`
is no longer used and can be removed.

**Patroni is pinned** to 4.1.5 (`PATRONI_VERSION` in `patroni/Dockerfile`).
Before, a rebuild installed the newest release, including the next major
version. Check what you run now with `$C exec postgres patroni --version`; if it is
newer than the pin, set the pin to that version instead of downgrading.
