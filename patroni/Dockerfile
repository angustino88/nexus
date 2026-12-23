FROM postgres:18-bookworm

# pgBackRest must be the same version here and on a remote repository host.
# Empty = latest from the PGDG apt repository; otherwise e.g. 2.59.0
# (installed as pgbackrest=2.59.0-*, so it must still be published there).
ARG PGBACKREST_VERSION=

# Pinned: an unpinned install would move a running cluster to a new major
# version (5.x) on the next image rebuild. Read the release notes, test a
# failover, then upgrade one member at a time.
ARG PATRONI_VERSION=4.1.5

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        "pgbackrest${PGBACKREST_VERSION:+=${PGBACKREST_VERSION}-*}" \
        openssh-client \
        gettext-base \
        python3 \
        python3-pip \
    && python3 -m pip install --break-system-packages --no-cache-dir \
        "patroni[etcd3]==${PATRONI_VERSION}" \
        'psycopg[binary]' \
    && rm -rf /var/lib/apt/lists/*

RUN mkdir -p /etc/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest \
    && chown -R postgres:postgres /etc/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest

COPY --chown=postgres:postgres patroni.yml /etc/patroni/patroni.yml.template
COPY --chown=postgres:postgres bootstrap.sh /usr/local/bin/patroni-bootstrap.sh
COPY --chown=postgres:postgres patroni-entrypoint.sh /usr/local/bin/patroni-entrypoint.sh
RUN chmod +x /usr/local/bin/patroni-bootstrap.sh /usr/local/bin/patroni-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/patroni-entrypoint.sh"]
