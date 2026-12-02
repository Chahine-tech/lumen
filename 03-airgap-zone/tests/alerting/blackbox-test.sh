#!/bin/bash
# Real failures of the public endpoints, and the alerts the blackbox probes
# must raise (issue #25, docs/runbooks/alerting.md):
#
#   1. nothing fires for the endpoints that are up;
#   2. the ArgoCD server scaled to 0: EndpointDown for argocd;
#   3. the IngressRoute of Prometheus deleted: EndpointDown for prometheus;
#   4. lumen-api scaled to 0: LumenAPIEndpointDown;
#   5. a stale copy of airgap-tls, 7 days left, in the argocd namespace:
#      TLSCertificateExpiringSoon;
#   6. every alert clears once the copies, routes and backends are back.
#
# For a test cluster with MetalLB (VIP 192.168.2.100), Traefik, the routes of
# traefik/ and kube-prometheus-stack/blackbox/. Case 5 needs the CA that
# signed airgap-tls: CA_CRT and CA_KEY, two files. LUMEN_API is the workload
# behind lumen-api (default rollout/lumen-api in lumen); its pods must pass
# the Kyverno policies of lumen to come back.
# KUBECTL overrides the kubectl command.
set -euo pipefail

K=${KUBECTL:-kubectl}
: "${CA_CRT:?the CA certificate that signed airgap-tls}"
: "${CA_KEY:?its key}"
LUMEN_API=${LUMEN_API:-rollout/lumen-api}
ROUTES=${ROUTES:-$(cd "$(dirname "$0")/../../manifests/traefik" && pwd)/15-kube-prometheus-ingressroutes.yaml}
PROM=pod/prometheus-kube-prometheus-stack-prometheus-0
# Endpoints this test breaks, and expects up before and after
HOSTS="argocd.airgap.local prometheus.airgap.local lumen-api.airgap.local"
ALERTS="EndpointDown LumenAPIEndpointDown TLSCertificateExpiringSoon BlackboxProbesAbsent"

kc() {
  # shellcheck disable=SC2086
  $K "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "  ok: $*"; }

WORK=$(mktemp -d)
kc -n monitoring port-forward "$PROM" 19090:9090 >/dev/null 2>&1 &
PF=$!
LUMEN_REPLICAS=""
cleanup() {
  [ ! -s "$WORK/airgap-tls.json" ] || kc apply -f "$WORK/airgap-tls.json" >/dev/null 2>&1 || true
  kc -n argocd scale deployment argocd-server --replicas=1 >/dev/null 2>&1 || true
  [ -z "$LUMEN_REPLICAS" ] || kc -n lumen scale "$LUMEN_API" --replicas="$LUMEN_REPLICAS" >/dev/null 2>&1 || true
  kc apply -f "$ROUTES" >/dev/null 2>&1 || true
  kill "$PF" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
for _ in $(seq 1 30); do
  curl -fsS --max-time 2 http://127.0.0.1:19090/-/ready >/dev/null 2>&1 && break
  sleep 1
done

# firing: ALERT@host for each alert of this test that fires
firing() {
  curl -fsS --max-time 10 http://127.0.0.1:19090/api/v1/alerts | python3 -c '
import json, sys, urllib.parse
names = sys.argv[1].split()
for a in json.load(sys.stdin)["data"]["alerts"]:
    l = a["labels"]
    if a["state"] == "firing" and l["alertname"] in names:
        print(l["alertname"] + "@" + urllib.parse.urlparse(l.get("instance", "")).hostname if l.get("instance") else l["alertname"])
' "$ALERTS" | sort -u | tr '\n' ' '
}
# wait_firing SECONDS ALERT@host...: each fires at some point
wait_firing() {
  local seconds=$1 now missing a seen=" "
  shift
  for _ in $(seq 1 $((seconds / 10))); do
    now=" $(firing)"
    missing=""
    for a in "$@"; do
      [[ "$now" == *" $a "* ]] && seen="$seen$a "
      [[ "$seen" == *" $a "* ]] || missing="$missing $a"
    done
    [ -z "$missing" ] && return 0
    sleep 10
  done
  fail "never fired in ${seconds}s:$missing (firing:$now)"
}
# wait_clear SECONDS: no alert of this test for the hosts of HOSTS
wait_clear() {
  local now h busy
  for _ in $(seq 1 $(($1 / 10))); do
    now=" $(firing)"
    busy=""
    for h in $HOSTS; do [[ "$now" == *"@$h "* ]] && busy="$busy $h"; done
    [[ "$now" == *" BlackboxProbesAbsent "* ]] && busy="$busy BlackboxProbesAbsent"
    [ -z "$busy" ] && return 0
    sleep 10
  done
  fail "still firing after ${1}s:$busy (firing:$now)"
}

echo "== 1. Healthy"
wait_clear 900
ok "no alert for $HOSTS"

echo "== 2, 3, 4. Endpoints down"
kc -n argocd scale deployment argocd-server --replicas=0 >/dev/null
kc -n monitoring delete ingressroute prometheus-https >/dev/null
LUMEN_REPLICAS=$(kc -n lumen get "$LUMEN_API" -o jsonpath='{.spec.replicas}')
kc -n lumen scale "$LUMEN_API" --replicas=0 >/dev/null

echo "== 5. A stale copy of airgap-tls"
kc -n argocd get secret airgap-tls -o json \
  | python3 -c 'import json,sys; s=json.load(sys.stdin); m=s["metadata"]; s["metadata"]={"name":m["name"],"namespace":m["namespace"]}; print(json.dumps(s))' \
  >"$WORK/airgap-tls.json"
printf 'subjectAltName=DNS:*.airgap.local,DNS:airgap.local\nextendedKeyUsage=serverAuth\n' >"$WORK/ext"
openssl req -newkey rsa:2048 -nodes -keyout "$WORK/tls.key" -out "$WORK/tls.csr" -subj "/CN=*.airgap.local" 2>/dev/null
openssl x509 -req -in "$WORK/tls.csr" -CA "$CA_CRT" -CAkey "$CA_KEY" -CAcreateserial -CAserial "$WORK/ca.srl" \
  -out "$WORK/tls.crt" -days 7 -extfile "$WORK/ext" 2>/dev/null
kc -n argocd create secret generic airgap-tls --type=kubernetes.io/tls --from-file="$WORK/tls.crt" \
  --from-file="$WORK/tls.key" --from-file=ca.crt="$CA_CRT" --dry-run=client -o yaml | kc apply -f - >/dev/null

wait_firing 900 EndpointDown@argocd.airgap.local EndpointDown@prometheus.airgap.local \
  LumenAPIEndpointDown@lumen-api.airgap.local TLSCertificateExpiringSoon@argocd.airgap.local
ok "EndpointDown for argocd and prometheus, LumenAPIEndpointDown, TLSCertificateExpiringSoon fire"

echo "== 6. Back to healthy"
kc apply -f "$WORK/airgap-tls.json" >/dev/null
kc -n argocd scale deployment argocd-server --replicas=1 >/dev/null
kc -n lumen scale "$LUMEN_API" --replicas="$LUMEN_REPLICAS" >/dev/null
kc apply -f "$ROUTES" >/dev/null
wait_clear 1200
ok "the alerts have cleared"

echo "PASS"
