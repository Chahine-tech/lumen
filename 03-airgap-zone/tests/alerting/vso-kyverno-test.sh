#!/bin/bash
# Real failures of VSO and Kyverno, and the alerts they must raise
# (issue #25, docs/runbooks/alerting.md):
#
#   1. nothing fires while secrets sync and requests are allowed, and the
#      metrics are there;
#   2. a VaultStaticSecret whose path Vault refuses: VSOVaultRequestsFailing;
#   3. a Pod with an external image in default: KyvernoRequestDenied;
#   4. a lumen-api Pod whose signature cannot be fetched: KyvernoPolicyError;
#   5. the admission controller scaled to 0: KyvernoAdmissionControllerDown;
#   6. every alert clears once the platform is healthy again.
#
# For a test cluster with VSO, Vault, Kyverno and the policies of
# kyverno-policies/. It needs a VaultAuth VAULT_AUTH in namespace NS whose
# role cannot read the KV v2 path secret/alert-test-denied. Case 4 expects
# the registry 192.168.2.2:5000 to be unreachable from Kyverno. It scales
# Kyverno down: ArgoCD must not heal it during the test.
# KUBECTL overrides the kubectl command.
set -euo pipefail

K=${KUBECTL:-kubectl}
NS=${NS:-alert-test}
VAULT_AUTH=${VAULT_AUTH:-vault}
PROM=pod/prometheus-kube-prometheus-stack-prometheus-0
ALERTS="VSOVaultRequestsFailing VSOMetricsAbsent KyvernoAdmissionControllerDown KyvernoRequestDenied KyvernoPolicyError KyvernoMetricsAbsent"

kc() {
  # shellcheck disable=SC2086
  $K "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "  ok: $*"; }

kc -n monitoring port-forward "$PROM" 19090:9090 >/dev/null 2>&1 &
PF=$!
cleanup() {
  kc -n kyverno scale deployment kyverno-admission-controller --replicas=1 >/dev/null 2>&1 || true
  kc -n "$NS" delete vaultstaticsecret alert-test-denied --ignore-not-found >/dev/null 2>&1 || true
  kill "$PF" 2>/dev/null || true
}
trap cleanup EXIT
for _ in $(seq 1 30); do
  curl -fsS --max-time 2 http://127.0.0.1:19090/-/ready >/dev/null 2>&1 && break
  sleep 1
done

firing() {
  curl -fsS --max-time 10 http://127.0.0.1:19090/api/v1/alerts \
    | python3 -c 'import json,sys; print(" ".join(sorted({a["labels"]["alertname"] for a in json.load(sys.stdin)["data"]["alerts"] if a["state"]=="firing"})))'
}
# series QUERY: how many series the query returns
series() {
  curl -fsS --max-time 10 -G http://127.0.0.1:19090/api/v1/query --data-urlencode "query=$1" \
    | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["result"]))'
}
# wait_firing SECONDS ALERT...: each alert fires at some point. They need
# not fire together: KyvernoRequestDenied is over 15 minutes after the
# denial, VSOVaultRequestsFailing takes about 11
wait_firing() {
  local seconds=$1 now missing a seen=" "
  shift
  for _ in $(seq 1 $((seconds / 5))); do
    now=" $(firing) "
    missing=""
    for a in "$@"; do
      [[ "$now" == *" $a "* ]] && seen="$seen$a "
      [[ "$seen" == *" $a "* ]] || missing="$missing $a"
    done
    [ -z "$missing" ] && return 0
    sleep 5
  done
  fail "never fired in ${seconds}s:$missing (firing:$now)"
}
wait_clear() {
  local now a busy
  for _ in $(seq 1 $(($1 / 5))); do
    now=" $(firing) "
    busy=""
    for a in $ALERTS; do [[ "$now" == *" $a "* ]] && busy="$busy $a"; done
    [ -z "$busy" ] && return 0
    sleep 5
  done
  fail "still firing after ${1}s:$busy"
}

echo "== 1. Healthy"
for _ in $(seq 1 36); do
  [ "$(series 'vso_build_info')" -ge 1 ] && [ "$(series 'kyverno_info')" -ge 1 ] && break
  sleep 5
done
[ "$(series 'vso_build_info')" -ge 1 ] || fail "no VSO metrics"
[ "$(series 'kyverno_info')" -ge 1 ] || fail "no Kyverno metrics"
ok "VSO and Kyverno are scraped"
wait_clear 1200
ok "none of the alerts fires"

echo "== 2. A secret Vault refuses"
kc apply -f - >/dev/null <<EOF
apiVersion: secrets.hashicorp.com/v1beta1
kind: VaultStaticSecret
metadata: {name: alert-test-denied, namespace: $NS}
spec:
  vaultAuthRef: $VAULT_AUTH
  mount: secret
  type: kv-v2
  path: alert-test-denied
  refreshAfter: 30s
  destination: {name: alert-test-denied, create: true}
EOF

echo "== 3. A Pod with an external image"
if kc -n default run alert-test-denied --image=docker.io/library/busybox:1.37 --restart=Never -- true >/dev/null 2>&1; then
  kc -n default delete pod alert-test-denied --ignore-not-found >/dev/null
  fail "Kyverno allowed an external image in default"
fi
ok "denied at admission"

echo "== 4. A lumen-api Pod whose signature cannot be fetched"
if kc -n lumen run alert-test-unsigned --image=192.168.2.2:5000/lumen-api:alert-test-missing --restart=Never >/dev/null 2>&1; then
  kc -n lumen delete pod alert-test-unsigned --ignore-not-found >/dev/null
  fail "Kyverno allowed a lumen-api image it could not verify"
fi
ok "denied at admission"
# Before Kyverno stops: its counters live in memory, and a denial not yet
# scraped is lost with the pod (seen on a first run of this test)
wait_firing 120 KyvernoRequestDenied KyvernoPolicyError
ok "KyvernoRequestDenied and KyvernoPolicyError fire"

echo "== 5. The admission controller down"
kc -n kyverno scale deployment kyverno-admission-controller --replicas=0 >/dev/null

wait_firing 900 VSOVaultRequestsFailing KyvernoAdmissionControllerDown
ok "VSOVaultRequestsFailing and KyvernoAdmissionControllerDown fire"

echo "== 6. Back to healthy"
kc -n kyverno scale deployment kyverno-admission-controller --replicas=1 >/dev/null
kc -n kyverno rollout status deployment kyverno-admission-controller --timeout=300s >/dev/null
kc -n "$NS" delete vaultstaticsecret alert-test-denied >/dev/null
wait_clear 1500
ok "the alerts have cleared"

echo "PASS"
