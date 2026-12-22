#!/bin/bash
# Priority classes at work (issue #22, scheduling/01-priority-classes.yaml):
#
#   1. every node is filled with Pods of priority 0 that take almost all of
#      its free CPU;
#   2. control: another Pod of priority 0 stays Pending, it evicts nothing;
#   3. control: a Pod of lumen-batch stays Pending (preemptionPolicy Never);
#   4. lumen-api gets one more replica, as the HPA would under load: with
#      one pod per node (topologySpreadConstraints), it can only go to the
#      node without one, which is full. It evicts a filler Pod and becomes
#      ready. The Rollout is then scaled back.
#   5. the nodes are filled again and Traefik (lumen-platform, installed by
#      Helm outside ArgoCD) gets one more replica: one pod per node too, so
#      it goes to the node without one. It evicts a filler Pod and becomes
#      ready. The Deployment is then scaled back.
#
# The filler and control Pods run in FILL_NS, a namespace the test creates
# and deletes. IMAGE is any image that can sleep. For a test cluster.
# KUBECTL overrides the kubectl command.
set -euo pipefail

K=${KUBECTL:-kubectl}
NS=${NS:-lumen}
TRAEFIK_NS=${TRAEFIK_NS:-traefik}
FILL_NS=${FILL_NS:-priority-test}
IMAGE=${IMAGE:-192.168.2.2:5000/redis:7.4.12-alpine@sha256:52d1ea8a654b10f06af3ecda4e9dbcd035c7868b5c49ee7975de917f81de13db}

kc() {
  # shellcheck disable=SC2086
  $K "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "  ok: $*"; }

RESCALE=""
RESCALE_TRAEFIK=""
cleanup() {
  [ -z "$RESCALE" ] || kc -n "$NS" scale rollout lumen-api --replicas="$RESCALE" >/dev/null 2>&1 || true
  [ -z "$RESCALE_TRAEFIK" ] || kc -n "$TRAEFIK_NS" scale deployment traefik --replicas="$RESCALE_TRAEFIK" >/dev/null 2>&1 || true
  kc delete namespace "$FILL_NS" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# millicores NODE: CPU allocatable minus the requests of its Pods
free_millicores() {
  # shellcheck disable=SC2086
  kc get node "$1" -o json | python3 -c '
import json, subprocess, sys
def m(v): return int(float(v[:-1])) if v.endswith("m") else int(float(v) * 1000)
node = json.load(sys.stdin)
alloc = m(node["status"]["allocatable"]["cpu"])
pods = json.loads(subprocess.run(sys.argv[1:] + ["get", "pods", "-A", "--field-selector",
    "spec.nodeName=" + node["metadata"]["name"] + ",status.phase!=Succeeded,status.phase!=Failed", "-o", "json"],
    capture_output=True, text=True, check=True).stdout)["items"]
used = sum(m(c.get("resources", {}).get("requests", {}).get("cpu", "0")) for p in pods for c in p["spec"]["containers"])
print(alloc - used)' $K  # word-split on purpose: KUBECTL may hold arguments
}
# pod NAME CPU [PRIORITY_CLASS] [NODE]
pod() {
  local class="" select=""
  [ -z "${3:-}" ] || class="priorityClassName: $3"
  [ -z "${4:-}" ] || select="nodeSelector: {kubernetes.io/hostname: $4}"
  kc -n "$FILL_NS" apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, labels: {app: priority-test}}
spec:
  $class
  $select
  terminationGracePeriodSeconds: 0
  automountServiceAccountToken: false  # kyverno-policies/07 (#26)
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
    - name: c
      image: $IMAGE
      command: [sleep, "3600"]
      securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
      resources: {requests: {cpu: "$2", memory: 16Mi}, limits: {cpu: "$2", memory: 32Mi}}
EOF
}
phase() { kc -n "$FILL_NS" get pod "$1" -o jsonpath='{.status.phase}'; }

kc create namespace "$FILL_NS" --dry-run=client -o yaml | kc apply -f - >/dev/null

# fill ROUND: a filler Pod on every node with room, leaving 50m (less than
# the 100m of a lumen-api pod and the 200m of a Traefik pod)
fill() {
  local n=0 node free
  for node in $(kc get nodes -o jsonpath='{.items[*].metadata.name}'); do
    n=$((n + 1))
    free=$(free_millicores "$node")
    [ "$free" -gt 150 ] || continue
    pod "fill-$1-$n" "$((free - 50))m" "" "$node"
  done
  kc -n "$FILL_NS" wait pod -l app=priority-test --for=condition=Ready --timeout=180s >/dev/null
}

echo "== 1. Fill every node"
fill 1
ok "$(kc -n "$FILL_NS" get pods --no-headers | wc -l | tr -d ' ') filler Pods running, priority 0"

echo "== 2. Control: priority 0 evicts nothing"
pod control-zero 100m
sleep 20
[ "$(phase control-zero)" = Pending ] || fail "a Pod of priority 0 was placed: the nodes are not full"
ok "a Pod of priority 0 and 100m stays Pending"
kc -n "$FILL_NS" delete pod control-zero >/dev/null

echo "== 3. Control: lumen-batch evicts nothing"
pod control-batch 100m lumen-batch
sleep 20
[ "$(phase control-batch)" = Pending ] || fail "the lumen-batch Pod was placed"
[ "$(kc -n "$FILL_NS" get pods -l app=priority-test --field-selector=status.phase=Running --no-headers | wc -l | tr -d ' ')" -ge 1 ] || fail "filler Pods are gone"
ok "a lumen-batch Pod stays Pending, no filler Pod evicted"
kc -n "$FILL_NS" delete pod control-batch >/dev/null
fillers=$(kc -n "$FILL_NS" get pods -l app=priority-test -o jsonpath='{.items[*].metadata.name}')

echo "== 4. One more lumen-api replica"
want=$(( $(kc -n "$NS" get rollout lumen-api -o jsonpath='{.spec.replicas}') + 1 ))
RESCALE=$((want - 1))
kc -n "$NS" scale rollout lumen-api --replicas="$want" >/dev/null
for _ in $(seq 1 60); do
  [ "$(kc -n "$NS" get rollout lumen-api -o jsonpath='{.status.readyReplicas}')" = "$want" ] && break
  sleep 5
done
[ "$(kc -n "$NS" get rollout lumen-api -o jsonpath='{.status.readyReplicas}')" = "$want" ] || fail "lumen-api did not get to $want ready pods"
left=$(kc -n "$FILL_NS" get pods -l app=priority-test -o jsonpath='{.items[*].metadata.name}')
[ "$left" != "$fillers" ] || fail "lumen-api has $want pods, but no filler Pod was evicted: the test did not exercise preemption"
ok "lumen-api at $want ready pods; filler Pods before [$fillers], after [$left]"
kc -n "$NS" scale rollout lumen-api --replicas="$RESCALE" >/dev/null
RESCALE=""

echo "== 5. One more Traefik replica"
[ "$(kc -n "$TRAEFIK_NS" get deployment traefik -o jsonpath='{.spec.template.spec.priorityClassName}')" = lumen-platform ] \
  || fail "Traefik has no lumen-platform class: helm upgrade with traefik-helm/values.yaml first"
fill 2
fillers=$(kc -n "$FILL_NS" get pods -l app=priority-test -o jsonpath='{.items[*].metadata.name}')
want=$(( $(kc -n "$TRAEFIK_NS" get deployment traefik -o jsonpath='{.spec.replicas}') + 1 ))
RESCALE_TRAEFIK=$((want - 1))
kc -n "$TRAEFIK_NS" scale deployment traefik --replicas="$want" >/dev/null
kc -n "$TRAEFIK_NS" rollout status deployment traefik --timeout=180s >/dev/null || fail "Traefik did not get to $want ready pods"
left=$(kc -n "$FILL_NS" get pods -l app=priority-test -o jsonpath='{.items[*].metadata.name}')
[ "$left" != "$fillers" ] || fail "Traefik has $want pods, but no filler Pod was evicted: the test did not exercise preemption"
ok "Traefik at $want ready pods; filler Pods before [$fillers], after [$left]"
kc -n "$TRAEFIK_NS" scale deployment traefik --replicas="$RESCALE_TRAEFIK" >/dev/null
RESCALE_TRAEFIK=""

echo "PASS"
