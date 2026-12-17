# Local Two-Member HA Test

This guide covers a local test topology with two PostgreSQL/Patroni members
and three etcd members: an initial Primary, an initial Standby, and an etcd
Witness. All containers run on one Docker host, so it validates failover
behavior but does not provide separate physical failure domains.

Implementation Compose file: `docker-compose.two-member-ha.yml`. Environment file:
`.env.two-member-ha` copied from `deploy/two-member-ha.env.example`.

Published lab ports bind to `127.0.0.1` by default. Set
`HOST_BIND_ADDRESS` to a trusted LAN address only when another machine must
access the lab, and restrict that address with the host firewall.

The filename is historical. The deployment is a local two-member HA test and
does not depend on a specific host platform.

## Start and Diagnose

Quickest: `scripts/dev-setup.sh two-member-ha` creates the env file with random
passwords, the etcd certificates and the bind-mount files, validates them and
starts the stack. The manual steps follow.

```bash
cp deploy/two-member-ha.env.example .env.two-member-ha
# Edit .env.two-member-ha and replace every CHANGE_ME value.
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml config --quiet
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml up -d --build
./scripts/diagnose-two-member-ha.sh
```

## Expected Cluster

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-standby \
  /usr/local/bin/patronictl -c /tmp/patroni.yml list
```

Expected steady state is one `Leader` with `running` and one `Replica` with
`streaming`. The initial names are not permanent roles.

## Client Ports

| Purpose | Host port |
| --- | ---: |
| HAProxy write | `5500` |
| HAProxy read | `5501` |
| PgBouncer | `6543` |
| HAProxy stats | `7500` |
| Prometheus | `9091` |
| Grafana | `3000` |

Use PgBouncer for applications and HAProxy write for administration. Do not
write directly to a member where `pg_is_in_recovery()` is `t`.

## Failover Test

Check the current `Role` first, then stop the current Leader service:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml stop <current-leader-service>
```

After the Patroni lease expires, verify the surviving member:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml exec postgres-primary \
  /usr/local/bin/patronictl -c /tmp/patroni.yml list
./scripts/diagnose-two-member-ha.sh
```

Restart the stopped service after testing:

```bash
docker compose --env-file .env.two-member-ha \
  -f docker-compose.two-member-ha.yml start <stopped-service>
```
