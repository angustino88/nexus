FROM postgres:18-bookworm

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        pgbackrest \
        openssh-client \
        gettext-base \
        python3 \
        python3-pip \
    && python3 -m pip install --break-system-packages --no-cache-dir \
        'patroni[etcd3]' \
        'psycopg[binary]' \
    && rm -rf /var/lib/apt/lists/*

RUN mkdir -p /etc/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest \
    && chown -R postgres:postgres /etc/pgbackrest /var/log/pgbackrest /var/spool/pgbackrest

COPY --chown=postgres:postgres patroni.yml /etc/patroni/patroni.yml.template
COPY --chown=postgres:postgres bootstrap.sh /usr/local/bin/patroni-bootstrap.sh
COPY --chown=postgres:postgres patroni-entrypoint.sh /usr/local/bin/patroni-entrypoint.sh
RUN chmod +x /usr/local/bin/patroni-bootstrap.sh /usr/local/bin/patroni-entrypoint.sh

ENTRYPOINT ["/usr/local/bin/patroni-entrypoint.sh"]
