FROM alpine:3.22

RUN apk add --no-cache pgbouncer \
	&& addgroup -S pgbouncer \
	&& adduser -S -D -H -s /sbin/nologin -G pgbouncer pgbouncer \
	&& mkdir -p /etc/pgbouncer /var/log/pgbouncer /var/run/pgbouncer \
	&& touch /etc/pgbouncer/userlist.txt \
	&& chown -R pgbouncer:pgbouncer \
		/etc/pgbouncer \
		/var/log/pgbouncer \
		/var/run/pgbouncer

COPY --chown=pgbouncer:pgbouncer pgbouncer.ini /etc/pgbouncer/pgbouncer.ini
COPY --chown=pgbouncer:pgbouncer docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh

RUN chmod +x /usr/local/bin/docker-entrypoint.sh

EXPOSE 6432

USER pgbouncer

ENTRYPOINT ["/usr/local/bin/docker-entrypoint.sh"]
CMD ["/etc/pgbouncer/pgbouncer.ini"]
