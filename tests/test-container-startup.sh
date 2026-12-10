#!/usr/bin/env bash
set -euo pipefail

image="${1:-simple-foundry-hosted-agent-dotnet-aigateway:ci}"
container_id=""
cleanup() {
  if [ -n "$container_id" ]; then docker rm -f "$container_id" >/dev/null; fi
}
trap cleanup EXIT

for mode in local hosted; do
  hosting_environment=""
  if [ "$mode" = hosted ]; then hosting_environment=hosted; fi
  container_id="$(docker run --detach --publish 127.0.0.1::8088 \
    --env AZURE_AI_GATEWAY_ENDPOINT=https://gateway.example.invalid \
    --env "FOUNDRY_HOSTING_ENVIRONMENT=$hosting_environment" \
    --env FOUNDRY_PROJECT_ENDPOINT=https://example.services.ai.azure.com/api/projects/test \
    "$image")"
  port="$(docker port "$container_id" 8088/tcp | sed 's/.*://')"
  ready=0
  for attempt in $(seq 1 30); do
    status="$(curl --silent --output /dev/null --write-out '%{http_code}' \
      "http://127.0.0.1:$port/readiness" || true)"
    if [ "$status" = 200 ]; then ready=1; break; fi
    if [ "$(docker inspect --format '{{.State.Running}}' "$container_id")" != true ]; then break; fi
    sleep 1
  done
  if [ "$ready" != 1 ]; then
    docker logs "$container_id" >&2
    echo "Container readiness failed in $mode mode." >&2
    exit 1
  fi
  echo "Container readiness returned 200 in $mode mode."
  cleanup
  container_id=""
done
