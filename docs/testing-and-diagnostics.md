# Testing and Diagnostics

This document has moved. Documentation is now organized by purpose under
[`docs/testing/`](testing/README.md), [`docs/deployment/`](deployment/), and
[`docs/operations/`](operations/).

Start here:

- [Testing and diagnostics index](testing/README.md)
- [Single-node lab](testing/single-host-lab.md)
- [Local two-member HA test](testing/two-member-ha.md)
- [Production multi-host HA](deployment/multi-host-ha.md)
- [Common Docker Compose checks](operations/compose-and-diagnostics.md)
- [Monitoring](operations/monitoring.md)
- [pgBackRest remote SSH setup](operations/pgbackrest-ssh-setup.md)
- [Operational restore and volume cleanup](operations/restore-and-volumes.md)

Use the focused document for the deployment mode you are operating. Destructive
volume cleanup and restore procedures are documented separately so routine
health checks are not confused with data-removal operations.
