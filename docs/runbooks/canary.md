# Canary releases of lumen-api

Issue #21. How a new version of lumen-api reaches its users, what decides
whether it is promoted, and what to do when the Rollout stops.

## Path of a request

```
client ─▶ Traefik ─▶ IngressRoute lumen-api-https (traefik/16-lumen-api-ingressroute.yaml)
                       └─▶ TraefikService lumen-api-weighted (app/09-traefik-service.yaml)
                             ├─ weight 100 - w ─▶ Service lumen-api-stable ─▶ stable pods
                             └─ weight w       ─▶ Service lumen-api-canary ─▶ canary pods
```

Argo Rollouts writes `w` at each `setWeight` step of the Rollout
(`trafficRouting.traefik` in `app/03-lumen-api.yaml`). Traefik splits the
requests by those weights, whatever the number of canary pods. The
controller runs with `--traefik-api-group=traefik.io`
(`argo-rollouts-helm/values-airgap-override.yaml`): its default,
`traefik.containo.us`, is not defined by the CRDs of the Traefik chart.

The Service `lumen-api` stays: Prometheus scrapes the admin port through it.

## Steps

| Step | Weight | Check |
|---|---|---|
| 1 | 5% | smoke test against the canary Service (`06-smoke-test-analysis.yaml`, `lumen-api-smoke-test.md`) |
| 2 | 25% | analysis `success-rate`, about 6 minutes |
| 3 | 50% | analysis `success-rate`, about 6 minutes |
| end | 100% | the old ReplicaSet is scaled down 60s later (`scaleDownDelaySeconds`) |

On an abort, the weight goes back to 0 at once and the canary pods are
scaled down 30s later (`abortScaleDownDelaySeconds`).

## The analysis

`app/05-analysis-template.yaml`, run with the pod template hash of the new
ReplicaSet. The ServiceMonitor puts it on every series as
`rollouts_pod_template_hash`, so the queries read the canary pods only.
The kubelet probes are left out.

| Metric | Value | Passes at |
|---|---|---|
| `success-rate` | requests without a 5xx / requests | 99.5% (availability SLO) |
| `latency` | requests under 250ms / requests | 99% (latency SLO) |

Each metric waits 2 minutes, then measures 5 times, once a minute. A second
failed measurement of either metric aborts the Rollout.

**Fewer than 20 requests to the canary** in the 2-minute window: the query
returns nothing, the measurement is Inconclusive, and the Rollout pauses
with `InconclusiveAnalysisRun`. A canary that served nothing is not
promoted. On an idle cluster, that is every release: send traffic, or
decide by hand.

## When the Rollout stops

```bash
kubectl argo rollouts get rollout lumen-api -n lumen
kubectl -n lumen get analysisrun --sort-by=.metadata.creationTimestamp
kubectl -n lumen get traefikservice lumen-api-weighted -o jsonpath='{.spec.weighted.services[*].weight}'
```

| State | Meaning | Action |
|---|---|---|
| `Paused`, `InconclusiveAnalysisRun` | too few requests to the canary | decide: `kubectl argo rollouts promote lumen-api -n lumen` (next step, its analysis runs), `--full` (all the way), or `kubectl argo rollouts abort lumen-api -n lumen` |
| `Degraded`, `RolloutAborted` | a check failed; traffic is back on stable | read the message and the AnalysisRun; fix, then release again |
| `Progressing` at step 0, weight 0 | the canary pods are not ready | `kubectl -n lumen get pods -l app=lumen-api`; their logs |

A canary whose pods never become ready receives no traffic, but nothing
aborts it: on k3d it stayed `Progressing` at step 0 for 11 minutes, past
the default `progressDeadlineSeconds` of 600. Abort it by hand:
`kubectl argo rollouts abort lumen-api -n lumen`.

## Tested

On k3d, 22 December 2026, Argo Rollouts 1.8.0, Traefik 3.6.8, with the
strategy, TraefikService, AnalysisTemplate and ServiceMonitor of this tree.
The lumen-api image was a test build, and the smoke test ran with it (the
signature policy cannot reach the registry from k3d). About 140 requests
per second (`/hello` and `GET /items`) went through a temporary IngressRoute
without mTLS to the same TraefikService.

| Case | Result |
|---|---|
| Weights 25 and 50, one canary pod of 2 | 25.0% then 50.0% of the requests on the canary hash |
| Healthy canary | every measurement `[1]`, promoted; old ReplicaSet scaled down about 60s after |
| Canary whose `/items` returns 500 (half its requests), smoke test step removed for the test | `success-rate` `[0.507]` twice, aborted 3.5 minutes after the 25% step, weight back to 0 |
| Same canary with the smoke test | aborted by the smoke test within about a minute |
| Healthy canary, no traffic | Inconclusive at the 25% step, `Paused`; `promote` went on to 50%, Inconclusive again, `promote --full` finished |
| Canary pods that never start | `Progressing` at step 0, weight 0, for 11 minutes |

Not tested: the lab, the real IngressRoute with mTLS, and the HPA during a
canary.
