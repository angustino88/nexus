# Testing

Focused, repeatable validation scenarios for this repository's deployment modes.
All commands use Docker Compose v2 and a standard Linux shell. They apply to
any host with Docker Engine and Docker Compose v2.

- [Single-node lab](single-host-lab.md)
- [Single-node without HAProxy](single-node-no-haproxy.md)
- [Local two-member HA test](two-member-ha.md)
- Deployment topology and failover setup: [docs/deployment/](../deployment/)
- Compose administration and diagnostics: [docs/operations/compose-and-diagnostics.md](../operations/compose-and-diagnostics.md)
- Monitoring and exporters: [docs/operations/monitoring.md](../operations/monitoring.md)
- pgBackRest remote SSH setup: [docs/operations/pgbackrest-ssh-setup.md](../operations/pgbackrest-ssh-setup.md)
- Database imports, restores, and volume cleanup: [docs/operations/restore-and-volumes.md](../operations/restore-and-volumes.md)

## Compose Files

| Deployment | Compose file | Environment file |
| --- | --- | --- |
| Single-node lab | `docker-compose.single-node.yml` | `.env.single-node` from `deploy/single-node.env.example` |
| Single-node without HAProxy | `docker-compose.single-node-no-haproxy.yml` | `.env.single-node` from `deploy/single-node.env.example` (lab or production) |
| Local two-member HA test | `docker-compose.two-member-ha.yml` | `.env.two-member-ha` from `deploy/two-member-ha.env.example` |
| HA database host | `docker-compose.database-host.yml` | `.env.primary` / `.env.standby` from the matching example |
| Witness | `docker-compose.witness.yml` | `.env.witness` from `deploy/witness.env.example` |
| Central monitoring | `docker-compose.monitoring.yml` | `.env.monitoring` from `deploy/monitoring.env.example` |

Validate a selected configuration:

```bash
docker compose --env-file <env-file> \
  -f <compose-file> config --quiet
```

Diagnostic commands:

```bash
./scripts/diagnose-deployments.sh root
./scripts/diagnose-deployments.sh direct
./scripts/diagnose-deployments.sh ha
./scripts/diagnose-deployments.sh witness
./scripts/diagnose-deployments.sh monitoring
./scripts/diagnose-two-member-ha.sh
```

Never remove a PostgreSQL volume or run `docker compose down -v` unless data
loss is intentional and a backup has been verified.
