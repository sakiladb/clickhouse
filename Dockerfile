# Multi-stage build for ClickHouse with pre-loaded Sakila database
# Based on the pattern from postgres/Dockerfile

# ClickHouse release to build, as YY.M (e.g. 26.10, 25.8). The CI release
# workflow overrides this per release, deriving it from the git tag (e.g.
# v25.8.0 -> 25.8). The default is the newest release, for convenient local
# `docker build`; it follows LATEST_VERSION in .github/clickhouse-policy.env
# (the weekly policy workflow bumps both, so keep this line's exact form).
ARG CH_VERSION=26.12

FROM clickhouse/clickhouse-server:${CH_VERSION}-alpine AS builder

# Re-declare to bring the global ARG into this stage (used by the version check).
ARG CH_VERSION

# Copy SQL initialization scripts
COPY ./1-clickhouse-sakila-schema.sql /docker-entrypoint-initdb.d/
COPY ./2-clickhouse-sakila-data.sql /docker-entrypoint-initdb.d/
COPY ./3-clickhouse-sakila-finalize.sql /docker-entrypoint-initdb.d/

# Copy users configuration (creates sakila user with p_ssW0rd password)
COPY ./users.xml /etc/clickhouse-server/users.d/sakila_users.xml

# BuildKit sets TARGETARCH per platform (empty under the legacy builder).
ARG TARGETARCH

# Bake the data: start a build-time server, load Sakila, stop it, and copy the
# data tree to the standard location.
#
# - `set -eu`: ANY failing command fails the build. Nothing here may be followed
#   by `|| true`; a swallowed load error once published an empty data tree.
# - A multi-platform build runs this step for each platform at the same time,
#   and the steps can share one network namespace. So the server gets a native
#   port of its own per architecture (and ephemeral ports, 0, for the protocols
#   the build doesn't use), and every client call goes through ch(), which
#   targets that port. A step can then never talk to another platform's server.
# - The server runs with ClickHouse's embedded config (no --config-file), which
#   keeps its data in the working directory, / (root); hence the copy at the end.
RUN set -eu; \
    case "${TARGETARCH:-}" in \
        amd64) port=19000 ;; \
        arm64) port=19001 ;; \
        *)     port=19002 ;; \
    esac; \
    ch() { clickhouse-client --host 127.0.0.1 --port "${port}" "$@"; }; \
    /entrypoint.sh clickhouse-server -- --listen_host=127.0.0.1 --tcp_port="${port}" \
        --http_port=0 --mysql_port=0 --postgresql_port=0 --interserver_http_port=0 & \
    server_pid=$!; \
    # Wait for our own server (up to 120 seconds). If it died, e.g. because it
    # could not bind its port, fail now rather than wait.
    ready=0; \
    for i in $(seq 1 120); do \
        kill -0 "${server_pid}" 2>/dev/null || { echo "clickhouse-server exited during startup" >&2; exit 1; }; \
        if ch --query "SELECT 1" >/dev/null 2>&1; then ready=1; break; fi; \
        sleep 1; \
    done; \
    [ "${ready}" = 1 ] || { echo "clickhouse-server not ready on port ${port}" >&2; exit 1; }; \
    # Fail the build unless the server really is ClickHouse ${CH_VERSION}.x, so
    # the published tag can never disagree with the version inside the image.
    ver="$(ch --query "SELECT version()")"; \
    echo "ClickHouse server version: ${ver} (expected ${CH_VERSION}.x), port ${port}"; \
    case "${ver}" in "${CH_VERSION}".*) ;; *) echo "version mismatch" >&2; exit 1 ;; esac; \
    # Schema, data, then film_text (which must be populated after the data load).
    ch --multiquery < /docker-entrypoint-initdb.d/1-clickhouse-sakila-schema.sql; \
    ch --multiquery < /docker-entrypoint-initdb.d/2-clickhouse-sakila-data.sql; \
    ch --multiquery < /docker-entrypoint-initdb.d/3-clickhouse-sakila-finalize.sql; \
    # Fail the build unless the result is the Sakila this image promises:
    # exactly 16 tables + 7 views, with data in them.
    objects="$(ch --query "SELECT countIf(engine != 'View'), countIf(engine = 'View') FROM system.tables WHERE database = 'sakila' FORMAT CSV")"; \
    rows="$(ch --query "SELECT (SELECT count() FROM sakila.actor), (SELECT count() FROM sakila.film_text) FORMAT CSV")"; \
    echo "sakila tables,views: ${objects} (expected 16,7); actor,film_text rows: ${rows} (expected 200,1000)"; \
    [ "${objects}" = "16,7" ] || { echo "unexpected sakila object count" >&2; exit 1; }; \
    [ "${rows}" = "200,1000" ] || { echo "unexpected sakila row counts" >&2; exit 1; }; \
    ch --query "SYSTEM FLUSH LOGS"; \
    # The server must still be ours and alive, then stop cleanly: `wait` returns
    # its exit status, so an unclean shutdown fails the build too.
    kill -0 "${server_pid}"; \
    kill "${server_pid}"; \
    wait "${server_pid}"; \
    sync; \
    # Move data from root (embedded config location) to standard location
    mkdir -p /var/lib/clickhouse; \
    cp -r /data /var/lib/clickhouse/; \
    cp -r /metadata /var/lib/clickhouse/; \
    cp -r /store /var/lib/clickhouse/; \
    cp -r /flags /var/lib/clickhouse/; \
    cp -r /format_schemas /var/lib/clickhouse/; \
    cp -r /metadata_dropped /var/lib/clickhouse/; \
    cp -r /preprocessed_configs /var/lib/clickhouse/; \
    cp -r /user_files /var/lib/clickhouse/; \
    cp /uuid /var/lib/clickhouse/; \
    chown -R clickhouse:clickhouse /var/lib/clickhouse; \
    # Last line of defence: the tree being baked must contain the database.
    [ -s /var/lib/clickhouse/metadata/sakila.sql ] || { echo "baked data tree has no sakila database" >&2; exit 1; }

# Final image
FROM clickhouse/clickhouse-server:${CH_VERSION}-alpine

# Copy pre-initialized data directory from builder
COPY --from=builder /var/lib/clickhouse /var/lib/clickhouse

# Copy users configuration from builder
COPY --from=builder /etc/clickhouse-server/users.d/sakila_users.xml /etc/clickhouse-server/users.d/

# Accept connections from outside the container. .github/scripts/smoke-test.sh checks it.
COPY ./listen.xml /etc/clickhouse-server/config.d/sakila_listen.xml

# Expose ports: 8123 (HTTP), 9000 (native protocol)
EXPOSE 8123 9000

# Report readiness once ClickHouse answers a query over the native protocol, so
# consumers can wait on `healthy` rather than guessing. (The embedded config does
# not serve the HTTP interface on localhost, so probe via clickhouse-client.)
HEALTHCHECK --interval=10s --timeout=5s --start-period=20s --retries=6 \
  CMD clickhouse-client --query "SELECT 1" || exit 1

# The default entrypoint and CMD from the base image will start ClickHouse
