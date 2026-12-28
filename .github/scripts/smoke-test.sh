#!/usr/bin/env bash
# Check that clients outside the container can query an image, as the `sakila`
# user, through the published HTTP and native ports.
#
# Usage: smoke-test.sh IMAGE
#
# The image's HEALTHCHECK can't show this, because it runs inside the container.
# ClickHouse 26.12 once passed it while listening only on localhost.
set -euo pipefail

image="${1:?usage: smoke-test.sh IMAGE}"
password=p_ssW0rd
query='SELECT count() FROM sakila.actor'
want=200

# Docker picks free ports on the host.
server="$(docker run -d -p 127.0.0.1::8123 -p 127.0.0.1::9000 "${image}")"
trap 'docker rm -f "${server}" >/dev/null' EXIT

fail() {
  echo "smoke-test: $*" >&2
  docker logs "${server}" >&2 || true
  exit 1
}

status=
for _ in $(seq 1 60); do
  status="$(docker inspect -f '{{.State.Health.Status}}' "${server}")"
  [ "${status}" = healthy ] && break
  sleep 1
done
[ "${status}" = healthy ] || fail "container not healthy: ${status}"

http="$(docker port "${server}" 8123/tcp)"
got="$(curl -sS --max-time 10 -u "sakila:${password}" --data-binary "${query}" "http://${http}/")" \
  || fail "HTTP port ${http}: can't connect"
[ "${got}" = "${want}" ] || fail "HTTP port ${http}: got '${got}', want ${want}"
echo "smoke-test: HTTP port OK"

# The native client runs in a second container, and connects to the first one's
# own address, as another container on the same network would.
addr="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${server}")"
got="$(docker run --rm --entrypoint clickhouse-client "${image}" --host "${addr}" --connect_timeout 10 \
  --user sakila --password "${password}" --query "${query}")" \
  || fail "native port ${addr}:9000: can't connect"
[ "${got}" = "${want}" ] || fail "native port ${addr}:9000: got '${got}', want ${want}"
echo "smoke-test: native port OK"
