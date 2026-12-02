#!/bin/bash
# lumen-api while Redis, then PostgreSQL, are cut off (issue #16,
# chaos-experiments/04 and 05). For each one:
#
#   1. from an API pod, the dependency answers;
#   2. the NetworkChaos cuts it: from the same pod, it no longer answers;
#   3. for the whole cut, no API pod restarts, is replaced or leaves the
#      Service;
#   4. the chaos removed, the dependency answers again, and still no
#      restart.
#
# The check from the pod runs nc in an ephemeral container, which shares
# the network of the pod: IMAGE needs busybox nc and must pass the
# admission policies of NS. For a test cluster with Chaos Mesh; it adds
# ephemeral containers to the API pods. KUBECTL overrides the kubectl
# command.
set -euo pipefail

K=${KUBECTL:-kubectl}
NS=${NS:-lumen}
IMAGE=${IMAGE:-192.168.2.2:5000/redis:7.4.12-alpine@sha256:52d1ea8a654b10f06af3ecda4e9dbcd035c7868b5c49ee7975de917f81de13db}
EXPERIMENTS=$(cd "$(dirname "$0")/../../manifests/chaos-experiments" && pwd)
# Seconds the pods are watched while cut; the experiments last 3 minutes
WATCH=${WATCH:-150}

kc() {
  # shellcheck disable=SC2086
  $K "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "  ok: $*"; }

APPLIED=""
# The ephemeral container must pass Pod Security restricted, like the pod:
# the restricted profile, and a user that is not root
CUSTOM=$(mktemp)
echo '{"securityContext":{"runAsUser":65534,"runAsGroup":65534}}' >"$CUSTOM"
cleanup() {
  [ -z "$APPLIED" ] || kc delete -f "$APPLIED" --ignore-not-found >/dev/null 2>&1 || true
  rm -f "$CUSTOM"
}
trap cleanup EXIT

# state: name, restarts and readiness of every API pod, and the number of
# endpoints of the Service
state() {
  echo "$(kc -n "$NS" get pods -l app=lumen-api -o jsonpath='{range .items[*]}{.metadata.name}:{.status.containerStatuses[?(@.name=="lumen-api")].restartCount}:{.status.containerStatuses[?(@.name=="lumen-api")].ready} {end}')" \
    "endpoints=$(kc -n "$NS" get endpointslices -l kubernetes.io/service-name=lumen-api -o jsonpath='{range .items[*]}{range .endpoints[?(@.conditions.ready==true)]}x{end}{end}' | wc -c | tr -d ' ')"
}
# reach POD HOST PORT: exit code of nc -z from an ephemeral container in POD
reach() {
  local name code
  name=reach-$RANDOM$RANDOM
  kc -n "$NS" debug "$1" --profile=restricted --custom="$CUSTOM" --image="$IMAGE" --target=lumen-api \
    --container="$name" -- nc -z -w 5 "$2" "$3" >/dev/null 2>&1
  for _ in $(seq 1 30); do
    code=$(kc -n "$NS" get pod "$1" -o jsonpath="{.status.ephemeralContainerStatuses[?(@.name==\"$name\")].state.terminated.exitCode}")
    [ -n "$code" ] && { echo "$code"; return 0; }
    sleep 2
  done
  echo timeout
}

# cut_off FILE HOST PORT LABEL
cut_off() {
  local file=$EXPERIMENTS/$1 host=$2 port=$3 what=$4 pod before now
  echo "== $what"
  pod=$(kc -n "$NS" get pods -l app=lumen-api -o jsonpath='{.items[0].metadata.name}')
  [ "$(reach "$pod" "$host" "$port")" = 0 ] || fail "$host:$port does not answer from $pod before the cut"
  ok "$host:$port answers from $pod"
  before=$(state)
  [[ "$before" != *":false"* ]] || fail "an API pod is not ready before the cut: $before"

  APPLIED=$file
  kc apply -f "$file" >/dev/null
  for _ in $(seq 1 30); do
    [ "$(kc get -f "$file" -o jsonpath='{.status.conditions[?(@.type=="AllInjected")].status}')" = True ] && break
    sleep 2
  done
  [ "$(reach "$pod" "$host" "$port")" != 0 ] || fail "$host:$port still answers from $pod during the cut"
  ok "$host:$port no longer answers from $pod"

  for _ in $(seq 1 $((WATCH / 5))); do
    now=$(state)
    [ "$now" = "$before" ] || fail "the API pods changed during the cut: before [$before], now [$now]"
    sleep 5
  done
  ok "for ${WATCH}s: no restart, no pod replaced or unready ($before)"

  kc delete -f "$file" >/dev/null
  APPLIED=""
  for _ in $(seq 1 30); do
    [ "$(reach "$pod" "$host" "$port")" = 0 ] && break
    sleep 2
  done
  [ "$(reach "$pod" "$host" "$port")" = 0 ] || fail "$host:$port does not answer from $pod after the cut"
  sleep 30
  [ "$(state)" = "$before" ] || fail "the API pods changed after the cut: before [$before], now [$(state)]"
  ok "$host:$port answers again, still no restart"
}

cut_off 04-networkchaos-redis-partition.yaml redis-sentinel 26379 "Redis cut off"
cut_off 05-networkchaos-postgres-partition.yaml lumen-db-rw 5432 "PostgreSQL cut off"

echo "PASS"
