# Alerting

Issue #23. Alertmanager sends its notifications to ntfy on `backup-1`, outside
the cluster. A dead man's switch there raises the alarm when the alerting chain
itself stops.

```
Prometheus ── alerts ──> Alertmanager (2 replicas, gossip)
                              │  webhook, TLS, bearer token
                              ▼
backup-1                    ntfy :2586
                              ├── lumen-alerts     critical, warning: read by people
                              └── lumen-watchdog   Watchdog, every minute
                                        ▲
                     ntfy-deadman.timer │ every minute: silent for 5 minutes?
                                        └── alarm on lumen-alerts
```

| What | Where |
|---|---|
| Routing, receivers, replicas, storage | `kube-prometheus-stack-helm/values-airgap-override.yaml` |
| ntfy and the dead man's switch | Ansible role `ntfy` |
| Publish token | Vault `lumen/alertmanager-ntfy`, `kube-prometheus-stack/alertmanager-ntfy-vso.yaml` |
| Network | `network-policies/13-allow-kube-prometheus.yaml` |
| Test | `03-airgap-zone/tests/alerting/alerting-test.sh` |

## Routing

| Alert | Receiver | Priority | Repeats |
|---|---|---|---|
| `severity=critical` | `ntfy-critical` | 5 | every hour |
| `severity=warning`, and anything else | `ntfy-warning` | 3 | every 12 hours |
| `severity=info`, `InfoInhibitor` | none | | |
| `Watchdog` | `ntfy-watchdog` | 1 | every minute |

Inhibition:
- a critical alert hides the warning with the same `alertname`, `namespace` and
  `service`;
- `KafkaOfflinePartitions` hides `KafkaUnderReplicatedPartitions`.

Every alert of this repository has a `runbook_url`: `scripts/check/rules.sh`
fails otherwise.

## Access

ntfy refuses anonymous access. Each identity reaches its topics only:

| Identity | `lumen-alerts` | `lumen-watchdog` |
|---|---|---|
| `alertmanager` (token) | write | write |
| `deadman` (token) | write | read |
| `reader` (password) | read | none |

The tokens and passwords are generated once, in `/etc/ntfy/secrets.env` on
`backup-1` (mode 0600).

## Setting it up

After the [infrastructure CA](vault-tls.md#new-cluster) and
`vault-bootstrap.sh`:

```bash
03-airgap-zone/scripts/infra-ca.sh server ~/.lumen-pki ntfy IP:192.168.2.4 DNS:ntfy.airgap.local
ansible-playbook 04-ansible/site.yml --tags ntfy
03-airgap-zone/scripts/seed-ntfy-token.sh
```

The Alertmanager pods wait for the Secret `alertmanager-ntfy`: seed the token
before they start.

## Reading the alerts

The password of `reader`:

```bash
multipass exec backup-1 -- sudo sh -c '. /etc/ntfy/secrets.env; echo "$READER_PASSWORD"'
```

Open `https://192.168.2.4:2586/lumen-alerts` in a browser that trusts the root
of the infrastructure CA, and log in as `reader`. From a terminal:

```bash
curl -s --cacert ~/.lumen-pki/root.crt -u reader:<password> \
  'https://192.168.2.4:2586/lumen-alerts/json?poll=1&since=1h'
```

## Operations

```bash
# What Alertmanager knows
kubectl port-forward -n monitoring svc/kube-prometheus-stack-alertmanager 9093 &
curl -s localhost:9093/api/v2/alerts | python3 -m json.tool

# The dead man's switch
multipass exec backup-1 -- systemctl list-timers ntfy-deadman.timer
multipass exec backup-1 -- sudo journalctl -u ntfy-deadman.service -n 20
```

Silence an alert during planned work: `POST /api/v2/silences` on port 9093, or
the Alertmanager UI. Silences are kept on the volumes of the replicas.

**Stopping the lab** with `stop.yml` stops `backup-1` a few seconds after the
cluster, so nothing fires. If `backup-1` stays up while the cluster is down,
the alarm `Lumen alerting is down` is correct, and repeats every hour.

## lumen-api SLO alerts

`LumenAPIAvailability` and `LumenAPILatency` mean that lumen-api burns its
error budget too fast (`03-airgap-zone/slo/lumen-api.yaml`). `critical` burns it
within hours or days, `warning` more slowly.

```bash
kubectl argo rollouts get rollout lumen-api -n lumen   # a rollout in progress?
kubectl logs -n lumen -l app=lumen-api --tail=100
kubectl get pods -n lumen
```

A bad release: `kubectl argo rollouts abort lumen-api -n lumen`, then
[release-v1.7.0, Rollback](release-v1.7.0.md#rollback).

## Vault availability

| Alert | Means | Do |
|---|---|---|
| `VaultPodNotReady` | a pod is sealed or not ready for 2 minutes | `kubectl exec -n vault <pod> -- vault status`. A pod that stays sealed usually cannot reach the transit Vault: [vault-auto-unseal](vault-auto-unseal.md#day-to-day) |
| `VaultRaftFailureToleranceLost` | Raft cannot lose another node | bring the missing pod back first: `vault operator raft list-peers` |
| `VaultQuorumLost` | fewer than 2 pods are ready: Vault serves nothing | check `backup-1` and the transit Vault, then the pods |

## PostgreSQL availability

| Alert | Means | Do |
|---|---|---|
| `PostgresInstanceNotReady` | an instance is not ready for 2 minutes | `kubectl describe pod -n lumen <pod>` |
| `PostgresReplicaMissing` | the primary streams to fewer than 2 replicas | `kubectl get cluster lumen-db -n lumen`, then the logs of the missing instance |
| `PostgresNoPrimary` | no instance, or several, accept writes | `kubectl get pods -n lumen -L cnpg.io/instanceRole`, then the logs of `cnpg-controller-manager` in `cnpg-system` |
| `PostgresFailover` | an instance changed role in the last 10 minutes | find out why the former primary stopped |
| `PostgresReplicationLagHigh` | a replica is more than 5 minutes behind for 5 minutes | check its disk and network |
| `PostgresConnectionsHigh` | above 80% of `max_connections` for 5 minutes | `SELECT usename, state, count(*) FROM pg_stat_activity GROUP BY 1, 2` |

## Redis

| Alert | Means | Do |
|---|---|---|
| `RedisPodNotReady` | a pod is not ready or cannot be scheduled for 2 minutes | `kubectl describe pod -n lumen <pod>` |
| `RedisNoMaster` | no pod, or several, report the master role | [redis](redis.md#operations): ask the Sentinels who the master is |
| `RedisReplicaMissing` | the master has fewer than 2 replicas for 3 minutes | check the missing pod |
| `RedisMasterChanged` | another pod became master in the last 5 minutes | writes not yet replicated were lost: find out why the former master stopped |
| `RedisMemoryHigh` | above 90% of `maxmemory` for 5 minutes | when full, writes are refused and lumen-api answers 503: `redis-cli --bigkeys` |
| `RedisKeysEvicted` | keys were dropped | `maxmemory-policy` must be `noeviction` |

## Certificates

| Alert | Means | Do |
|---|---|---|
| `CertificateExpiringSoon` | less than 14 days left | the renewal fails: `kubectl describe certificate -n <namespace> <name>`, then its `CertificateRequest` |
| `CertificateNotReady` | not ready for 10 minutes | same, and check its issuer: `kubectl get clusterissuer` |
| `CertManagerMetricsAbsent` | no cert-manager metric for 15 minutes | `kubectl get pods -n cert-manager` |

The certificates of hosts outside the cluster (`infra-ca.sh server`: the transit Vault, ntfy) are not issued by cert-manager, and these alerts do not see them.

## ArgoCD and Rollouts

| Alert | Means | Do |
|---|---|---|
| `ArgoCDAppOutOfSync` | what runs differs from git for 15 minutes | a change by hand, or a sync that cannot finish: `kubectl get application -n argocd <name>` |
| `ArgoCDAppUnhealthy` | not `Healthy` or `Progressing` for 10 minutes | the unhealthy resource is in `.status.resources` |
| `ArgoCDSyncFailed` | a sync failed in the last 15 minutes | `.status.operationState.message` |
| `RolloutFailed` | a rollout is in phase `Abort`, `Error` or `Timeout` | `kubectl argo rollouts get rollout -n <namespace> <name>`. An aborted canary leaves the stable version serving: fix and release again, or [release-v1.7.0, Rollback](release-v1.7.0.md#rollback) |
| `ArgoCDMetricsAbsent`, `RolloutMetricsAbsent` | no metrics for 15 minutes | the controller is down, or not scraped |

## Vault Secrets Operator

| Alert | Means | Do |
|---|---|---|
| `VSOVaultRequestsFailing` | Vault requests of VSO fail for 10 minutes: a login or a read refused, or Vault unreachable | `kubectl get vaultstaticsecret -A`: the conditions of the one that is not `Ready` give Vault's answer. A refused login: the Vault role and its bound service account. A refused read: the Vault policy |
| `VSOMetricsAbsent` | no VSO metric for 15 minutes | `kubectl get pods -n vault-secrets-operator` |

The Secrets already synced stay while VSO fails: applications keep running, but rotated credentials do not reach them.

## Kyverno

| Alert | Means | Do |
|---|---|---|
| `KyvernoAdmissionControllerDown` | no admission controller for 5 minutes: no policy is enforced, image signatures included | `kubectl get pods -n kyverno`, then its events and logs. Critical because of the signatures: see below |
| `KyvernoRequestDenied` | a request was denied in the last 15 minutes | `kubectl get events -n default --field-selector reason=PolicyViolation`: the events of cluster-wide policies are in `default`. A deployment blocked shows up in ArgoCD as a failed sync |
| `KyvernoPolicyError` | a rule could not be evaluated in the last 15 minutes | same events. For `verify-lumen-api-signature`: Kyverno cannot fetch the signature from the registry |
| `KyvernoMetricsAbsent` | no Kyverno metric for 15 minutes | the admission controller is down, or not scraped |

`verify-lumen-api-signature` has `failurePolicy: Fail`, yet it does not protect against a Kyverno that is down. Measured on k3d (Kyverno 1.18.1, 2 December 2026): with Kyverno scaled to 0, its `Fail` webhooks were gone, and a Pod with a lumen-api image whose signature cannot be checked was admitted. A crash or the loss of its node was not measured.

## Public endpoints

A blackbox exporter in `monitoring` probes each hostname of `airgap_domains` every 30 seconds, through the MetalLB VIP and Traefik, on an endpoint that needs no credentials (`kube-prometheus-stack/blackbox/03-probes.yaml`). lumen-api is probed with an mTLS client certificate, `blackbox-client-cert`, without a token: it answers 200 while `AUTH_MODE` is `report`, 401 once it is `enforce`, and both are its success. 401 is also the success of the Traefik dashboard, behind basic auth.

| Alert | Means | Do |
|---|---|---|
| `EndpointDown` | a hostname fails its probe for 5 minutes | `curl -kv <url>` from the lab. 404: Traefik has no route for it (`kubectl get ingressroute -A`). 502 or 503: the backend is down. A TLS error: the certificate served |
| `LumenAPIEndpointDown` | lumen-api cannot be reached through Traefik for 3 minutes | `kubectl get pods -n lumen`, the IngressRoute and the TLSOption `mtls` |
| `TLSCertificateExpiringSoon` | the certificate Traefik serves for a hostname expires in less than 14 days | see below |
| `BlackboxProbesAbsent` | no probe result for 10 minutes | `kubectl get pods -n monitoring -l app.kubernetes.io/name=blackbox-exporter`, then the targets `probe/...` in Prometheus |

`TLSCertificateExpiringSoon` and `CertificateExpiringSoon` differ. cert-manager renews `airgap-tls` in `traefik`, and `CertificateExpiringSoon` watches that one. The other namespaces hold copies, refreshed by `03-airgap-zone/scripts/copy-tls-secrets.sh` only. Traefik pools the certificates of every route: measured on k3d, a copy with 7 days left in `argocd` alone was served for `argocd.airgap.local` and for `prometheus.airgap.local`. Run `copy-tls-secrets.sh`: it refreshes the copy of every namespace with a route on `airgap-tls`. Before issue #25 it skipped `lumen`, `vault` and `chaos-mesh`, and it could not update a copy that already existed (`kubectl apply` refused it with `Conflict`, measured on k3d): the copies on the cluster may be older than the Certificate.

## Falco

Prometheus scrapes the counter of each Falco rule (`falcosecurity_falco_rules_matches_total`, port 8765). The counter has no pod or namespace: they are in the event, in the logs of Falco (`output_fields`: `k8s.ns.name`, `k8s.pod.name`, `container.name`).

| Alert | Means | Do |
|---|---|---|
| `FalcoCriticalEvent` | a rule of priority Critical or above matched in the last 15 minutes | `kubectl logs -n falco -l app.kubernetes.io/name=falco --since=20m \| grep '<rule>'`: which pod, which process, which file. Treat it as an intrusion until explained |
| `FalcoShellInContainer` | a shell with a terminal was opened in a container in the last 15 minutes: `kubectl exec -it`, or `kubectl debug -it` on an image without a shell such as lumen-api | same logs, `grep 'Terminal shell'`: if nobody on the team did it, it is an intrusion |
| `FalcoNotRunningOnAllNodes` | a node has no ready Falco pod for 10 minutes: nothing is detected there | `kubectl get pods -n falco -o wide` |
| `FalcoMetricsAbsent` | no Falco metric for 15 minutes | Falco is down, or not scraped |

The priority label of the counter is a number: 2 for Critical, 4 for Warning, 5 for Notice (Falco 0.43.0).

## Node disks

| Alert | Means | Do |
|---|---|---|
| `NodeDiskUsageHigh` | a node filesystem is more than 80% full for 15 minutes | `multipass exec <node> -- sudo du -xh --max-depth=2 / \| sort -h \| tail`. Usual suspects: `/var/lib/rancher/k3s` (images, volumes) and, on node-1, `/var/lib/registry` |
| `NodeDiskPressure` | the kubelet reports `DiskPressure`: it evicts pods | free space first, then `kubectl get pods -A --field-selector status.phase=Failed` for the evicted pods |

The volumes are `local-path` directories on the disk of their node, with no size limit: a volume fills when its node fills. kubelet reports the size and usage of the node disk for each of them, so the default `KubePersistentVolumeFillingUp` fires for every volume of a full node at once. The defaults `NodeFilesystemSpaceFillingUp` and `NodeFilesystemAlmostOutOfSpace` still apply, below 15% and 5% left.

## Tested

On 18 November 2026, on k3d (K3s v1.33.6, 3 nodes), with the chart and values of
this repository and `13-allow-kube-prometheus.yaml`. An Ubuntu 24.04 machine with
systemd and Docker played `backup-1`, with the templates of the `ntfy` role and a
certificate from `infra-ca.sh server`.

`tests/alerting/alerting-test.sh`:

| Case | Result | Control |
|---|---|---|
| Watchdog | reaches `lumen-watchdog` | |
| Critical and warning alerts | priority 5 and 3 | |
| Two replicas | one notification | |
| Info alert | not notified | the critical alert of the same rule group arrived |
| Warning with a critical twin | not notified | the critical twin arrived |
| Alert resolved | notified | |
| Silence, both replicas restarted | still active | |
| Prometheus stopped | `Lumen alerting is down` from `backup-1` | |
| Prometheus back | `Lumen alerting is back` | |

`tests/alerting/platform-failures-test.sh`, on 18 November 2026, on k3d with a 3-node Vault (Raft, Shamir, no TLS), CloudNativePG 1.30.1 and PostgreSQL 16.6:

| Real failure | Alerts that fired |
|---|---|
| One Vault pod sealed | `VaultPodNotReady`, `VaultRaftFailureToleranceLost`, and not `VaultQuorumLost` |
| Two Vault pods sealed | `VaultQuorumLost` |
| One PostgreSQL replica fenced | `PostgresInstanceNotReady`, `PostgresReplicaMissing` |
| 85 connections held open | `PostgresConnectionsHigh` |
| Primary deleted | `PostgresFailover` |
| Platform healthy, before and after | none of them |

`PostgresNoPrimary` and `PostgresReplicationLagHigh` are covered by promtool tests only.

`tests/alerting/redis-certificates-test.sh`, on 19 November 2026, on the same k3d cluster, with `app/02-redis.yaml`, cert-manager 1.17.1 and the NetworkPolicies of `lumen`, `monitoring` and `cert-manager`:

| Real failure | Alerts that fired |
|---|---|
| A replica lost, its node cordoned | `RedisPodNotReady`, `RedisReplicaMissing` |
| The master lost | `RedisMasterChanged`, with a new master |
| Redis filled to 99% of `maxmemory` | `RedisMemoryHigh` |
| `allkeys-lru`, then more writes | `RedisKeysEvicted` |
| A certificate valid for 48 hours | `CertificateExpiringSoon` |
| A certificate with a missing issuer | `CertificateNotReady` |
| Platform healthy, before and after | none of them |

`RedisNoMaster` and `CertManagerMetricsAbsent` are covered by promtool tests only, and so is a Vault or PostgreSQL pod stuck in `Pending`.

`tests/alerting/argocd-rollouts-test.sh`, on 19 November 2026, on k3d with `argocd/02-install-airgap.yaml`, the Argo Rollouts chart of this repository and the NetworkPolicies of `argocd` and `monitoring`. The test application came from GitHub (`argocd-example-apps`), not from Gitea:

| Real failure | Alerts that fired |
|---|---|
| A broken image set by hand on a synced Deployment | `ArgoCDAppOutOfSync`, `ArgoCDAppUnhealthy` |
| An application whose namespace does not exist | `ArgoCDSyncFailed` |
| A canary whose analysis fails | `RolloutFailed` |
| Healthy, before and after | none of them |

`ArgoCDSyncFailed` for the very first failure of an application, whose counter appears at 1, and the absent metrics alerts are covered by promtool tests only.

Found while testing, in the NetworkPolicies of `main`: Prometheus could reach neither the ArgoCD application controller (8082) nor the kubelets (10250). The application metrics were missing, and so were the container and volume metrics, while `KubeletDown` fired all the time.

`tests/alerting/vso-kyverno-test.sh`, on 2 December 2026, on k3d (K3s v1.33.6, a single Ready node), with the VSO and Kyverno charts of this repository, the policies of `kyverno-policies/`, a Vault in dev mode and the NetworkPolicies of `monitoring`, `vault-secrets-operator` and `kyverno`. The registry `192.168.2.2:5000` was unreachable from the cluster:

| Real failure | Alerts that fired |
|---|---|
| A VaultStaticSecret on a path its Vault role cannot read | `VSOVaultRequestsFailing` |
| A Pod with an image from `docker.io` in `default` | `KyvernoRequestDenied` |
| A lumen-api Pod whose signature cannot be fetched | `KyvernoPolicyError`, `KyvernoRequestDenied` |
| The admission controller scaled to 0 | `KyvernoAdmissionControllerDown` |
| Healthy, before and after | none of them |

A Vault login refused (the Vault service account without `system:auth-delegator`) also raised the VSO error counter, by hand before the test. `VSOMetricsAbsent` and `KyvernoMetricsAbsent` are covered by promtool tests only, and so are `NodeDiskUsageHigh` and `NodeDiskPressure`: the test cluster has no node-exporter, and filling a disk was not tried.

Found while testing:
- Neither VSO nor Kyverno was scraped: their ServiceMonitors were disabled, and the NetworkPolicy of Prometheus opened neither 8443 nor 8000.
- `controller_runtime_reconcile_errors_total` of VSO stays at 0 while a secret cannot be synced: VSO requeues instead of returning an error. The alert uses the Vault client counters.
- A request denied by a `ValidatingPolicy` is counted in `kyverno_admission_requests_total` only, not in `kyverno_policy_results_total`.
- The Kyverno counters live in the memory of the pod: a denial not yet scraped (every 30 seconds) is lost if the pod stops. A first run of the test lost one this way.

`tests/alerting/blackbox-test.sh`, on 2 December 2026, on k3d (K3s v1.33.6, a single Ready node) with MetalLB 0.15.3 on the VIP `192.168.2.100`, Traefik 3.6.8 (chart 39.0.1, `traefik-helm/values.yaml`), `traefik/08-middlewares.yaml`, the IngressRoutes of ArgoCD, Prometheus and lumen-api, and the NetworkPolicies of `monitoring`. The certificates came from a test CA, not from Vault, and an nginx answering 401 stood in for lumen-api:

| Real failure | Alerts that fired |
|---|---|
| The ArgoCD server scaled to 0 | `EndpointDown` for argocd |
| The IngressRoute of Prometheus deleted | `EndpointDown` for prometheus |
| lumen-api scaled to 0 | `LumenAPIEndpointDown` |
| A copy of `airgap-tls` with 7 days left in `argocd` | `TLSCertificateExpiringSoon` for argocd |
| Healthy, before and after | none of them, for these three hostnames |

The stand-in could not come back at first: Kyverno refused its image from `docker.io` in `lumen`, and `LumenAPIEndpointDown` kept firing until it was let through by hand. Without its client certificate, the lumen-api probe fails (`tls: certificate required`). `BlackboxProbesAbsent` is covered by promtool tests only. Not tested: `blackbox-client-cert` from Vault PKI (the Secret was made by hand), the hostnames whose backend the test cluster lacks.

Found while testing:
- An `ipBlock` on the VIP does not let the exporter reach Traefik: kube-proxy rewrites the VIP to a Traefik pod before the NetworkPolicy is checked. The egress rule names the Traefik pods.
- The Prometheus Operator only loaded the Probes after a restart; no cause found in its logs.
- `copy-tls-secrets.sh` copied the whole Secret, `resourceVersion` included: `kubectl apply` refused to update an existing copy (`Conflict`). It now rebuilds each copy from the data, and covers `lumen`, `vault` and `chaos-mesh` too. Run on k3d: a copy with 7 days left in `lumen` was replaced.

`tests/alerting/falco-test.sh`, on 2 December 2026, on an Ubuntu 24.04 VM (kernel 6.8, arm64, like the nodes of the lab) with K3s v1.33.6 and the Falco chart of this repository (`modern_ebpf`, the k8smeta plugin built as `docs/security.md` says). Prometheus ran in the k3d cluster and scraped that Falco through a port forwarded by the Mac. Falco does not start on k3d: the BPF verifier of the OrbStack kernel (7.2) rejects one of its programs.

| Real detection | Alerts that fired |
|---|---|
| `kubectl debug -it` with a shell in a pod of `lumen` whose image has none | `FalcoShellInContainer` |
| A binary copied into a container and run (`Drop and execute new binary in container`, Critical) | `FalcoCriticalEvent` |
| Quiet, before and after | none of them |

Each alert fired again within a minute of the event of the test, after clearing from an earlier run. `FalcoNotRunningOnAllNodes` and `FalcoMetricsAbsent` are covered by promtool tests only. Not tested: the lab, Alloy and Loki, and the noise of the workloads of lumen, which the VM did not run.

Found while testing:
- Falco was not scraped: no ServiceMonitor, and the NetworkPolicy of Prometheus did not open 8765.
- The priority label of the counter is a number. An alert on `priority="Critical"` would never have fired.
- Without `-U`, an event waited in the stdout buffer of Falco: a lone shell reached the logs more than a minute later, once other events filled the buffer.
- The chart sets `append_output: []`: the events had no pod and no namespace. They now carry `k8s.ns.name`, `k8s.pod.name` and `container.name`.
- A first run of the test passed its quiet step before Prometheus had evaluated the new rules, and then counted a shell opened by hand before the test. The test now waits for the rules to be evaluated.


Found while testing: a pod that cannot be scheduled has no `Ready` condition, so the "not ready" alerts of Redis, Vault and PostgreSQL also look at the `Pending` phase.


Access to ntfy, by hand: anonymous requests, a wrong token, a topic outside an
identity's rights and plain HTTP are refused; each identity reaches its own.

Found while testing: Prometheus could not scrape the `config-reloader` of
Alertmanager, because of the NetworkPolicy. `TargetDown` and
`AlertmanagerClusterDown` fired all the time. Port 8080 is now open to Prometheus.

Not tested:
- the lumen cluster, `backup-1`, the Ansible role and `seed-ntfy-token.sh`;
- VSO and Vault for the token: the Secret was created by hand;
- a real error budget burn: the test alerts come from test rules;
- the Vault and PostgreSQL alerts with the TLS and transit auto-unseal of lumen: there, a restarted pod unseals itself;
- the switch staying silent until a first Watchdog has arrived;
- the memory of `backup-1` (1 GB) with Garage, the transit Vault and ntfy.

## Limits

- **`backup-1` is a single point of failure for notifications.** While it is
  down, alerts reach nobody and no alarm is raised.
- **Both replicas restarted at once** can lose a pending notification: in the
  test, the resolved notification of a warning alert did not arrive when both
  restarted within seconds of it.
- **Phones** must trust the root of the infrastructure CA to use the ntfy app.
