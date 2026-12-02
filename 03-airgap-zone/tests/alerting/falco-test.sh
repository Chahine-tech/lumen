#!/bin/bash
# Real detections of Falco, and the alerts they must raise (issue #25,
# docs/runbooks/alerting.md):
#
#   1. none of the Falco alerts fires, and Falco is scraped;
#   2. a shell opened with kubectl debug -it in a pod of NS:
#      FalcoShellInContainer;
#   3. a binary copied into a container and run (Falco rule "Drop and
#      execute new binary in container", Critical): FalcoCriticalEvent;
#   4. both clear 15 minutes later.
#
# TARGET is the pod of NS to open the shell in (default: a lumen-api pod),
# IMAGE an image of the internal registry with sh and busybox. PROMETHEUS
# is the URL of Prometheus; without it, the test port-forwards the one of
# the cluster. KUBECTL overrides the kubectl command.
set -euo pipefail

K=${KUBECTL:-kubectl}
NS=${NS:-lumen}
IMAGE=${IMAGE:-192.168.2.2:5000/redis:7.4.12-alpine@sha256:52d1ea8a654b10f06af3ecda4e9dbcd035c7868b5c49ee7975de917f81de13db}
ALERTS="FalcoCriticalEvent FalcoShellInContainer FalcoNotRunningOnAllNodes FalcoMetricsAbsent"

kc() {
  # shellcheck disable=SC2086
  $K "$@"
}
fail() { echo "FAIL: $*"; exit 1; }
ok() { echo "  ok: $*"; }

PF=""
if [ -z "${PROMETHEUS:-}" ]; then
  kc -n monitoring port-forward pod/prometheus-kube-prometheus-stack-prometheus-0 19090:9090 >/dev/null 2>&1 &
  PF=$!
  PROMETHEUS=http://127.0.0.1:19090
fi
cleanup() {
  kc -n "$NS" delete pod falco-test-drop --ignore-not-found >/dev/null 2>&1 || true
  [ -z "$PF" ] || kill "$PF" 2>/dev/null || true
}
trap cleanup EXIT
for _ in $(seq 1 30); do
  curl -fsS --max-time 2 "$PROMETHEUS/-/ready" >/dev/null 2>&1 && break
  sleep 1
done

firing() {
  curl -fsS --max-time 10 "$PROMETHEUS/api/v1/alerts" \
    | python3 -c 'import json,sys; print(" ".join(sorted({a["labels"]["alertname"] for a in json.load(sys.stdin)["data"]["alerts"] if a["state"]=="firing"})))'
}
series() {
  curl -fsS --max-time 10 -G "$PROMETHEUS/api/v1/query" --data-urlencode "query=$1" \
    | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]["result"]))'
}
wait_firing() {
  local seconds=$1 now missing a seen=" "
  shift
  for _ in $(seq 1 $((seconds / 10))); do
    now=" $(firing) "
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
wait_clear() {
  local now a busy
  for _ in $(seq 1 $(($1 / 10))); do
    now=" $(firing) "
    busy=""
    for a in $ALERTS; do [[ "$now" == *" $a "* ]] && busy="$busy $a"; done
    [ -z "$busy" ] && return 0
    sleep 10
  done
  fail "still firing after ${1}s:$busy"
}

echo "== 1. Quiet"
[ "$(series 'up{namespace="falco"} == 1')" -ge 1 ] || fail "Falco is not scraped"
ok "Falco is scraped"
# Until Prometheus has evaluated the rules once, nothing fires, whatever
# the counters say (a first run of this test passed step 1 that way)
for _ in $(seq 1 30); do
  curl -fsS --max-time 10 "$PROMETHEUS/api/v1/rules" \
    | python3 -c 'import json,sys; sys.exit(0 if any(g["name"]=="falco" and not g["lastEvaluation"].startswith("0001") for g in json.load(sys.stdin)["data"]["groups"]) else 1)' && break
  sleep 10
done
wait_clear 1200
ok "none of the alerts fires"

echo "== 2. A shell in a pod of $NS"
TARGET=${TARGET:-$(kc -n "$NS" get pods -l app=lumen-api -o jsonpath='{.items[0].metadata.name}')}
container=$(kc -n "$NS" get pod "$TARGET" -o jsonpath='{.spec.containers[0].name}')
# Falco only reports a shell with a terminal: run kubectl debug -it in a
# pseudo-terminal, type a command, then exit
# shellcheck disable=SC2086
python3 - $K -n "$NS" debug -it "$TARGET" --image="$IMAGE" --target="$container" -- sh <<'PY'
import os, pty, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execvp(sys.argv[1], sys.argv[1:])
time.sleep(10)
os.write(fd, b"id\nexit\n")
try:
    while os.read(fd, 1024):
        pass
except OSError:
    pass
os.waitpid(pid, 0)
PY
ok "shell opened in $TARGET"

echo "== 3. A binary dropped and run"
kc -n "$NS" run falco-test-drop --image="$IMAGE" --restart=Never --command -- \
  sh -c 'cp /bin/busybox /tmp/x && /tmp/x true' >/dev/null

wait_firing 300 FalcoShellInContainer FalcoCriticalEvent
ok "FalcoShellInContainer and FalcoCriticalEvent fire"

echo "== 4. Cleared"
kc -n "$NS" delete pod falco-test-drop --ignore-not-found >/dev/null
wait_clear 1500
ok "the alerts have cleared"

echo "PASS"
