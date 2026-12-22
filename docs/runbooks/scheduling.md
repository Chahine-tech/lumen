# Scheduling: spread, priorities, quotas

Issue #22. What keeps lumen-api and the admission chain up when a node goes,
and what decides who stays when the cluster is short of room.

## Spread

| Workload | Rule |
|---|---|
| lumen-api | one pod per node (`topologySpreadConstraints`, each ReplicaSet on its own) |
| Traefik | one pod per node, PDB `minAvailable: 1` |
| Kyverno | three replicas, one per node (anti-affinity of the chart), PDB `minAvailable: 1` |

`tests/scheduling/drain-test.sh` drains each node and checks that lumen-api
keeps a ready endpoint and that admission keeps denying a `:latest` image
and an unsigned lumen-api image.

## Priorities

`manifests/scheduling/01-priority-classes.yaml`, synced by
`argocd/24-application-scheduling.yaml`:

| Class | Value | Used by |
|---|---|---|
| `lumen-platform` | 100000 | Kyverno, Traefik |
| `lumen-data` | 50000 | lumen-db (CloudNativePG), Redis |
| `lumen-app` | 10000 | lumen-api |
| `lumen-batch` | 1000, never evicts | the migration Job |

A Pod without a class has priority 0. When no node has room, the scheduler
evicts Pods of a lower class to place a higher one.

### Deploying the classes

1. The PriorityClasses first: a Pod that names a missing class is refused
   at creation (`no PriorityClass with name ... was found`), and its
   controller retries until the class exists. On a cluster already running,
   `argocd_apps` is not replayed: create the application once.

   ```bash
   kubectl apply -f 03-airgap-zone/manifests/argocd/24-application-scheduling.yaml
   kubectl get priorityclass | grep lumen-
   ```
2. **Traefik** is installed by Helm, by hand, outside ArgoCD
   (`manifests/traefik-helm/README.md`). On a new cluster, its step 0
   creates the classes before the install. On a running one, once the
   classes exist, `helm upgrade` with `traefik-helm/values.yaml` (README,
   "Helm Operations"): the Deployment rolls its pods into `lumen-platform`.

   ```bash
   kubectl -n traefik get pods -o custom-columns=NAME:.metadata.name,PRIORITY:.spec.priority
   ```
3. **lumen-db**: CloudNativePG puts the class on new instances only. Its
   existing instances keep none until restarted. A rolling restart:

   ```bash
   kubectl -n lumen annotate cluster lumen-db \
     kubectl.kubernetes.io/restartedAt="$(date -u +%Y-%m-%dT%H:%M:%SZ)" --overwrite
   kubectl -n lumen get pods -l cnpg.io/cluster=lumen-db \
     -o custom-columns=NAME:.metadata.name,CLASS:.spec.priorityClassName
   ```

   The primary is restarted last, in place (`Primary instance is being
   restarted without a switchover`): PostgreSQL is unavailable for writes
   while it restarts.

## Quota and defaults in lumen

`manifests/app/08-resource-limits.yaml`:

- **LimitRange**: a container without resources gets 50m and 64Mi
  requested, 500m and 256Mi as limits. No container may ask for more than
  1 CPU or 1 Gi.
- **ResourceQuota**: 4 CPU and 4 Gi requested, 18 CPU and 8 Gi of limits,
  45 Pods. Sized for 20 lumen-api pods (the HPA at 10, doubled by a canary)
  with Redis, lumen-db and the Jobs. Past it, Pods are refused at creation
  (`exceeded quota`): lumen-api stops at 30 pods, on `limits.cpu`.

**`GOMEMLIMIT`** on lumen-api: 115MiB, 90% of its 128Mi limit. The Go
runtime collects harder as the heap nears it, before the kernel kills the
container at the limit. Change both together. Read back on a pod:
`go_gc_gomemlimit_bytes` on the admin port (9090) gave 120586240.

When a rollout stays short of pods, look for `exceeded quota` in
`kubectl -n lumen get events --field-selector reason=FailedCreate`, and
`kubectl -n lumen describe quota lumen-quota`.

## Tested

On k3d (K3s v1.33.6, 3 nodes), 9 and 10 December 2026, with lumen-api built
from this tree, lumen-db (CloudNativePG 1.30.1) and Redis from this
repository:

| Case | Result |
|---|---|
| A Pod naming a class that does not exist | refused |
| Every node filled with priority 0 Pods, then one more of priority 0 | stays Pending |
| Same, a `lumen-batch` Pod | stays Pending, nothing evicted |
| Same, lumen-api scaled up by one | evicts a filler Pod (`Preempted`), ready |
| Nodes filled again, Traefik scaled up by one | a filler Pod is gone, Traefik ready |
| Same, Traefik installed without the class (control) | stays Pending |
| A Pod without resources in lumen | gets the defaults of the LimitRange |
| A container asking for 2 CPU and 2 Gi | refused by the LimitRange |
| lumen-api scaled to 40 | 30 pods, then `exceeded quota` |
| lumen-db with the class, existing instances | none until the annotation above |

`tests/scheduling/priority-test.sh` runs the priority cases. The Traefik
rows: 22 December 2026, Traefik 3.6.8 from chart 39.0.1 with
`traefik-helm/values.yaml`; the filler image was busybox 1.37 imported under
`192.168.2.2:5000` (`IMAGE=` of the script).

Not tested: the lab; a node under memory or disk pressure, where the
kubelet also weighs the priority when it evicts; step 0 of the Traefik
README on a new cluster.
