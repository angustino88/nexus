#!/usr/bin/env bash
set -euo pipefail

CONTAINER_NAME="${DEV_PG_CONTAINER_NAME:-pg-nexus-dev-postgres}"
IMAGE_NAME="${DEV_PG_IMAGE:-pg-nexus-cli-dev:18}"
VOLUME_NAME="${DEV_PG_VOLUME:-pg-nexus-cli-dev-data}"
HOST_PORT="${DEV_PG_LOCAL_PORT:-5433}"
DEV_PG_ROLE="${DEV_PG_ROLE:-postgres}"
DEV_PG_ROLE_PASSWORD="${DEV_PG_ROLE_PASSWORD:-devpass}"
PGDATA="${DEV_PG_DATA_DIR:-/var/lib/postgresql/18/docker}"
SCRIPT_DIR=$(CDPATH="" cd -- "$(dirname -- "$0")" && pwd)
PROJECT_DIR=$(CDPATH="" cd -- "${SCRIPT_DIR}/.." && pwd)
PGBR_CONFIG="${PGBR_CONFIG:-${PROJECT_DIR}/pgbackrest/pgbackrest.conf}"
PGBR_KNOWN_HOSTS="${PGBR_KNOWN_HOSTS:-${PROJECT_DIR}/pgbackrest/known_hosts}"
PGBR_SSH_DIR="${PGBR_SSH_DIR:-${PROJECT_DIR}/pgbackrest/ssh}"

usage() {
    cat <<EOF
Usage: $0 {start|stop|status|remove}

Creates a standalone PostgreSQL 18 development container. It does not use
or modify the production Compose services or their volumes.

Environment:
    DEV_PG_CONTAINER_NAME container name (default: pg-nexus-dev-postgres)
    DEV_PG_IMAGE      image name (default: pg-nexus-cli-dev:18)
    DEV_PG_VOLUME     data volume (default: pg-nexus-cli-dev-data)
    DEV_PG_LOCAL_PORT host port (default: 5433)
    DEV_PG_ROLE       PostgreSQL role (default: postgres)
    DEV_PG_ROLE_PASSWORD PostgreSQL role password (default: devpass)
    DEV_PG_DATA_DIR   data path inside the container (default: /var/lib/postgresql/18/docker)
EOF
}

require_file() {
    if [ ! -f "$1" ]; then
        echo "Required file not found: $1" >&2
        exit 1
    fi
}

build_image() {
    if docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
        return
    fi
    echo "Building $IMAGE_NAME ..."
    docker build -t "$IMAGE_NAME" - <<'DOCKERFILE'
FROM postgres:18-bookworm
RUN apt-get update \
    && apt-get install -y --no-install-recommends pgbackrest openssh-client \
    && rm -rf /var/lib/apt/lists/*
DOCKERFILE
}

start() {
    require_file "$PGBR_CONFIG"
    require_file "$PGBR_KNOWN_HOSTS"
    if [ ! -d "$PGBR_SSH_DIR" ]; then
        echo "Required SSH directory not found: $PGBR_SSH_DIR" >&2
        exit 1
    fi
    if docker container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
        compose_project=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$CONTAINER_NAME")
        if [ -n "$compose_project" ]; then
            echo "Refusing to adopt Compose-managed container '$CONTAINER_NAME' (project: $compose_project)." >&2
            echo "Remove or rename that container, then run this script again to create a standalone instance." >&2
            exit 1
        fi
        docker start "$CONTAINER_NAME" >/dev/null
        echo "Started existing container: $CONTAINER_NAME"
        return
    fi
    build_image
    docker volume create "$VOLUME_NAME" >/dev/null
    docker run -d \
        --name "$CONTAINER_NAME" \
        --restart unless-stopped \
        --shm-size 256mb \
        -p "${HOST_PORT}:5432" \
        -e POSTGRES_USER="$DEV_PG_ROLE" \
        -e POSTGRES_PASSWORD="$DEV_PG_ROLE_PASSWORD" \
        -e PGDATA="$PGDATA" \
        -v "${VOLUME_NAME}:/var/lib/postgresql" \
        -v "${PGBR_CONFIG}:/etc/pgbackrest/pgbackrest.conf:ro" \
        -v "${PGBR_KNOWN_HOSTS}:/etc/ssh/ssh_known_hosts:ro" \
        -v "${PGBR_SSH_DIR}:/var/lib/postgresql/.ssh:ro" \
        --entrypoint bash \
        "$IMAGE_NAME" \
        -c 'docker-entrypoint.sh postgres & postgres_pid=$!; while kill -0 "$postgres_pid" 2>/dev/null; do sleep 1; done; tail -f /dev/null' >/dev/null
    echo "Created and started: $CONTAINER_NAME"
    echo "PostgreSQL port: 127.0.0.1:${HOST_PORT}"
}

case "${1:-}" in
    start) start ;;
    stop) docker stop "$CONTAINER_NAME" ;;
    status) docker ps -a --filter "name=^/${CONTAINER_NAME}$" --format 'table {{.Names}}\t{{.Status}}\t{{.Image}}' ;;
    remove)
        docker rm -f "$CONTAINER_NAME"
        echo "Container removed. Volume kept: $VOLUME_NAME"
        ;;
    *) usage; exit 2 ;;
esac
