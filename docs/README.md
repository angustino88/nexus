# Documentation

## Deploy

| Page | For |
| --- | --- |
| [Single-node lab](testing/single-host-lab.md) | Local development |
| [Two-member HA test](testing/two-member-ha.md) | Failover testing on one machine |
| [Single-node production](deployment/single-node-no-haproxy.md) | One production host, no failover |
| [Multi-host HA: procedure](../deploy/README.md) | Three hosts, step by step |
| [Multi-host HA: network and validation](deployment/multi-host-ha.md) | Firewall rules, host checks, failover test |
| [Application ingress](deployment/application-ingress.md) | One endpoint in front of both PgBouncers |
| [Production hardening](production-hardening.md) | Checklist, exposure, remaining gaps |

## Operate

| Page | For |
| --- | --- |
| [Cluster operations](operations/cluster-operations.md) | Status, switchover, backups, restarts, logs |
| [Upgrading an existing cluster](operations/upgrading.md) | Applying a new repository version to running data |
| [Compose and diagnostics](operations/compose-and-diagnostics.md) | Env checks, project names, diagnostic scripts |
| [Monitoring](operations/monitoring.md) | Targets, alerts, dashboards |
| [pgBackRest over SSH](operations/pgbackrest-ssh-setup.md) | Remote backup repository |
| [Restore and volumes](operations/restore-and-volumes.md) | Imports, restores, destructive cleanup |

## Reference

| Page | For |
| --- | --- |
| [Parameters and sizing](standard-setup.md) | Every tuned value, and why. The only place values are listed |
| [Architecture](architecture.md) | Components, failover, security model, limitations |
| [Testing](testing/README.md) | Validation scenarios per mode |
| [pg-cli](../pg-cli/README.md) | Backup and development-restore CLI |
