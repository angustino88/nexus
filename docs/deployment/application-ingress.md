# Application Database Ingress

The multi-host deployment includes two PgBouncer instances, one on each
database host. Applications need one stable endpoint in front of those
instances. `docker-compose.load-balancer.yml` provides that TCP ingress on a
dedicated host.

The connection path is:

```text
Django -> database DNS/VIP:6432 -> ingress HAProxy -> PgBouncer A or B
       -> database-host HAProxy -> current Patroni leader
```

## Deploy the Ingress

Use a host in the application network that can reach PgBouncer port 6432 on
both database hosts:

```bash
cp deploy/load-balancer.env.example .env.load-balancer
# Set HOST_BIND_ADDRESS and both PGBOUNCER addresses.
docker compose --env-file .env.load-balancer \
  -f docker-compose.load-balancer.yml config --quiet
docker compose --env-file .env.load-balancer \
  -f docker-compose.load-balancer.yml up -d --build
```

Create an internal DNS record such as `postgres.service.internal` whose A or
AAAA record resolves to `HOST_BIND_ADDRESS`. Django uses that name on port
6432. Keep the DNS TTL at 30 to 60 seconds so a planned address migration
propagates promptly.

Allow these firewall flows:

| Destination | Port | Allowed sources |
| --- | ---: | --- |
| Ingress host | TCP 6432 | Application subnets |
| Ingress host | TCP 7000 | Monitoring host only |
| Database hosts | TCP 6432 | Ingress host only |

Do not expose port 7000 to application or public networks. Prometheus may
scrape `http://<ingress-private-address>:7000/metrics`.

## Verify Routing

Check the container and both PgBouncer backends:

```bash
docker compose --env-file .env.load-balancer \
  -f docker-compose.load-balancer.yml ps
curl --fail http://127.0.0.1:7000/metrics
psql "host=postgres.service.internal port=6432 dbname=appdb user=appuser" \
  -c "select pg_is_in_recovery(), inet_server_addr();"
```

Stop PgBouncer on one database host and repeat the query. New connections must
use the surviving PgBouncer. Then test Patroni failover separately and confirm
that the endpoint still reaches the new leader.

## High Availability Boundary

One ingress host provides a stable name but remains a single point of failure.
For production, use one of these patterns:

1. Use a managed layer-4 load balancer with health checks and target both
   database-host PgBouncer endpoints directly. The managed load balancer's DNS
   name becomes `DATABASE_HOST`; the Compose ingress is not needed.
2. Run this ingress stack on two dedicated hosts and place an
   infrastructure-managed floating VIP or layer-4 load balancer in front of
   them. Both ingress instances use the same two PgBouncer backends.

DNS round-robin alone is not a health-aware failover mechanism and should not
be the only production availability layer.

## Django

Use the stable endpoint, never an individual database host:

```python
import os

DATABASES = {
    "default": {
        "ENGINE": "django.db.backends.postgresql",
        "NAME": "appdb",
        "USER": "appuser",
        "PASSWORD": os.environ["DATABASE_PASSWORD"],
        "HOST": "postgres.service.internal",
        "PORT": "6432",
        "CONN_MAX_AGE": 0,
        "DISABLE_SERVER_SIDE_CURSORS": True,
    }
}
```

An in-flight transaction can fail during either ingress or database failover.
Retry only transactions known to be idempotent; do not blindly retry arbitrary
writes.
