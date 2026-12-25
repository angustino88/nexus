# Contributing

## Before You Push

```bash
scripts/lint.sh            # everything CI runs; needs Docker, and Go for pg-cli
```

For a change to `patroni/`, `pgbouncer/`, `haproxy/` or a Compose file, also start
a stack and test it. Syntax checks do not catch a cluster that never elects a
leader:

```bash
scripts/dev-setup.sh two-member-ha
scripts/diagnose-two-member-ha.sh        # expect FAIL=0
```

For a change to a dashboard, an alert rule or an exporter, run one query through
PgBouncer and then `scripts/check-dashboards.py` against that stack. A wrong
metric or label name causes no error: the panel stays empty and the alert never
fires.

If the change affects failover, stop the leader and check that clients recover
([failover test](docs/testing/two-member-ha.md#failover-test)).

## Rules

- **Same setting, every mode.** `two-member-ha` is the test bed for
  `database-host`: change both together, and the two `single-node` files together.
- **New variable:** add it to the Compose file, to every matching
  `deploy/*.env.example`, and to the entrypoint that uses it. `lint.sh` fails on
  template keys that no Compose file reads.
- **Changed `bootstrap.dcs` or `bootstrap.sh`?** Running clusters do not pick it up.
  Describe the step for them in the pull request.
- **Performance changes need a measurement.** Put the reason next to the value,
  as `patroni/patroni.yml` does. When you use `pgbench -M prepared` through
  PgBouncer, keep clients (`-c`) below `default_pool_size`: `pgbench` blocks while
  it prepares, and with more clients it can stall itself.
- **Do not rename Compose files, services or volumes.** Data volumes, cron jobs and
  running containers depend on the names.
- **Pin versions.** Images and packages that hold or route data have an exact version.
- **One place per fact.** Parameter values belong in
  [standard-setup.md](docs/standard-setup.md); link to it instead of copying.
- **No secrets.** `.env.*`, private keys and certificates are git-ignored. Templates
  contain `CHANGE_ME`.
