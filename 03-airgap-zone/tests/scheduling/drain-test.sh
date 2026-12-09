#!/bin/bash
# Drain each node in turn (issue #22): lumen-api keeps a ready endpoint and
# the admission chain keeps working the whole time. Every 2 seconds, during
# the drain and until the evicted pods are back:
#
#   - the Service lumen-api has at least one ready endpoint;
#   - a Pod with a :latest image is denied in NS (lumen-block-latest-tag);
#   - a Pod with an unsigned lumen-api image is denied in NS
#     (verify-lumen-api-signature).
#
# "failed calling webhook" counts as a failure: Kyverno was out of reach.
# Both test Pods are server-side dry runs. The CloudNativePG instances are
# not drained (DRAIN_SELECTOR): the primary needs a switchover first.
# NODES overrides the nodes to drain. KUBECTL overrides the kubectl command.
set -euo pipefail

K=${KUBECTL:-kubectl}
NS=${NS:-lumen}
DRAIN_SELECTOR=${DRAIN_SELECTOR:-cnpg.io/cluster notin (lumen-db)}
REGISTRY=${REGISTRY:-192.168.2.2:5000}

kc() {
  # shellcheck disable=SC2086
  $K "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "  ok: $*"; }

WORK=$(mktemp -d)
CORDONED=""
cleanup() {
  [ -z "$CORDONED" ] || kc uncordon "$CORDONED" >/dev/null 2>&1 || true
  kill "$(jobs -p)" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

endpoints() {
  kc -n "$NS" get endpointslices -l kubernetes.io/service-name=lumen-api \
    -o jsonpath='{range .items[*]}{range .endpoints[?(@.conditions.ready==true)]}x{end}{end}' | wc -c | tr -d ' '
}
# admit NAME IMAGE: denied, allowed or webhook-error for a Pod that passes
# Pod Security restricted, so that only the admission webhooks decide
admit() {
  local out
  out=$(kc -n "$NS" create --dry-run=server -o name -f - 2>&1 <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, labels: {app: drain-test}}
spec:
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $2
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: 10m, memory: 16Mi}, limits: {cpu: 50m, memory: 32Mi}}
EOF
  ) || true
  case "$out" in
    pod/*) echo allowed ;;
    *"failed calling webhook"*) echo "webhook-error:$(echo "${out#*failed calling webhook}" | tr -s ' \n' ' ' | cut -c1-400)" ;;
    *denied*) echo denied ;;
    *) echo "other:${out:0:80}" ;;
  esac
}
sample() {
  echo "$(date -u +%T) endpoints=$(endpoints) latest=$(admit drain-test-latest "$REGISTRY/redis:latest") unsigned=$(admit drain-test-unsigned "$REGISTRY/lumen-api:drain-test-unsigned")"
}
# settled: lumen-api and Kyverno back to all their replicas. Pods with a
# local-path volume on the drained node (Redis) stay Pending until the
# uncordon: their volume is on that node
settled() {
  [ "$(kc -n "$NS" get rollout lumen-api -o jsonpath='{.status.readyReplicas}')" = "$(kc -n "$NS" get rollout lumen-api -o jsonpath='{.spec.replicas}')" ] &&
    [ "$(kc -n kyverno get deployment kyverno-admission-controller -o jsonpath='{.status.readyReplicas}')" = "$(kc -n kyverno get deployment kyverno-admission-controller -o jsonpath='{.spec.replicas}')" ]
}

echo "== Before"
s=$(sample)
[[ "$s" == *"latest=denied unsigned=denied"* && "$s" != *"endpoints=0 "* ]] || fail "not healthy before the drains: $s"
ok "$s"

for node in ${NODES:-$(kc get nodes -o jsonpath='{.items[*].metadata.name}')}; do
  echo "== Drain $node"
  log=$WORK/$node.log
  ( while :; do sample; sleep 2; done ) >"$log" 2>&1 &
  watcher=$!
  CORDONED=$node
  kc drain "$node" --ignore-daemonsets --delete-emptydir-data --pod-selector="$DRAIN_SELECTOR" --timeout=300s >"$WORK/drain.log" 2>&1 ||
    { cat "$WORK/drain.log"; fail "drain of $node did not finish"; }
  for _ in $(seq 1 60); do settled && break; sleep 5; done
  settled || fail "pods still Pending or not ready after the drain of $node"
  sleep 6
  kc uncordon "$node" >/dev/null
  CORDONED=""
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  bad=$(grep -v "endpoints=[1-9][0-9]* latest=denied unsigned=denied$" "$log" || true)
  [ -z "$bad" ] || { cat "$log"; fail "during the drain of $node: $(echo "$bad" | head -3)"; }
  ok "$(wc -l <"$log" | tr -d ' ') samples, each with a ready endpoint and both Pods denied"
done

echo "PASS"
