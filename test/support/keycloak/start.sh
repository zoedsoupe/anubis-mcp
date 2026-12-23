#!/usr/bin/env bash
# Starts a local Keycloak for the `:keycloak` tests in
# test/anubis/client/authorization/keycloak_test.exs.
#
#   test/support/keycloak/start.sh
#   mix test --only keycloak
#   docker rm -f anubis-keycloak
#
# The tests serve a Client ID Metadata Document over HTTPS at
# https://host.docker.internal:<port>/client.json. This script creates a
# self-signed certificate for that host and adds it to Keycloak's truststore.
#
# Environment:
#   KEYCLOAK_IMAGE  image to run (default quay.io/keycloak/keycloak:nightly)
#   KEYCLOAK_PORT   host port (default 8180); the tests read it too
#   KEYCLOAK_URL    tests only: base URL of a Keycloak started some other way
set -euo pipefail

root=$(cd "$(dirname "$0")/../../.." && pwd)
dir="$root/_build/keycloak"
image=${KEYCLOAK_IMAGE:-quay.io/keycloak/keycloak:nightly}
port=${KEYCLOAK_PORT:-8180}

mkdir -p "$dir"
if [ ! -f "$dir/cert.pem" ]; then
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
    -keyout "$dir/key.pem" -out "$dir/cert.pem" \
    -subj "/CN=host.docker.internal" -addext "subjectAltName=DNS:host.docker.internal" 2>/dev/null
  chmod 644 "$dir/key.pem" "$dir/cert.pem"
fi

extra_args=()
# Docker Desktop resolves host.docker.internal already; Linux needs the mapping.
# host-gateway is the bridge address, so on Linux the tests' HTTPS document
# server listens on all interfaces (see keycloak_test.exs).
if [ "$(uname)" = "Linux" ]; then
  extra_args+=(--add-host=host.docker.internal:host-gateway)
fi

docker rm -f anubis-keycloak >/dev/null 2>&1 || true

# Both features go in one flag: Keycloak keeps only the last --features option.
# ${arr[@]+...} keeps an empty array from tripping `set -u` in bash 3.2 (macOS /bin/bash).
docker run -d --name anubis-keycloak -p "127.0.0.1:$port:8080" ${extra_args[@]+"${extra_args[@]}"} \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD=admin \
  -v "$dir/cert.pem:/opt/keycloak/conf/truststore/anubis.pem:ro" \
  "$image" start-dev \
  --features=cimd,resource-indicators \
  --truststore-paths=/opt/keycloak/conf/truststore/anubis.pem >/dev/null

printf "Waiting for Keycloak on port %s" "$port"
for _ in $(seq 1 90); do
  if curl -sf "http://localhost:$port/realms/master" >/dev/null; then
    echo " ready."
    exit 0
  fi
  printf "."
  sleep 2
done

echo " timed out." >&2
docker logs --tail 50 anubis-keycloak >&2
exit 1
