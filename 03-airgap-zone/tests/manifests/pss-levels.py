"""Pod Security levels of the namespaces (issue #26).

For each namespace of the rendered manifests (scripts/check/manifests.sh,
.cache/rendered), replays its workloads as server-side dry runs in probe
namespaces labelled warn=restricted and warn=baseline, and reads the
PodSecurity warnings: the strictest level they all pass. Then compares it
with the enforce level the repository declares for that namespace, on a
Namespace object or in managedNamespaceMetadata of an ArgoCD Application.

Fails when a namespace declares a level its workloads do not pass: those
Pods would be refused. Reports the namespaces that declare none, and those
that could be stricter.

Needs a cluster (any, the probe namespaces are deleted afterwards):
    python3 03-airgap-zone/tests/manifests/pss-levels.py .cache/rendered 03-airgap-zone/manifests/argocd
"""
import collections
import glob
import json
import subprocess
import sys

import yaml


class Loader(yaml.SafeLoader):
    pass


# The Loki chart renders a value with this tag
Loader.add_constructor("tag:yaml.org,2002:value", lambda loader, node: loader.construct_scalar(node))

WORKLOADS = {"Deployment", "StatefulSet", "DaemonSet", "Job", "CronJob", "Pod", "ReplicaSet"}
LEVELS = ["restricted", "baseline", "privileged"]
ENFORCE = "pod-security.kubernetes.io/enforce"


def documents(pattern):
    for path in sorted(glob.glob(pattern)):
        for doc in yaml.load_all(open(path), Loader=Loader):
            if isinstance(doc, dict):
                yield doc


def kubectl(*args, stdin=None):
    return subprocess.run(["kubectl", *args], input=stdin, capture_output=True, text=True)


rendered, applications = sys.argv[1], sys.argv[2]
workloads = collections.defaultdict(list)
declared = {}
for doc in documents(rendered + "/*.yaml"):
    meta = doc.get("metadata") or {}
    if doc.get("kind") in WORKLOADS and meta.get("namespace"):
        workloads[meta["namespace"]].append(doc)
    if doc.get("kind") == "Namespace" and ENFORCE in (meta.get("labels") or {}):
        declared[meta["name"]] = meta["labels"][ENFORCE]
for doc in documents(applications + "/*.yaml"):
    spec = doc.get("spec") or {}
    labels = ((spec.get("syncPolicy") or {}).get("managedNamespaceMetadata") or {}).get("labels") or {}
    namespace = (spec.get("destination") or {}).get("namespace")
    if namespace and ENFORCE in labels:
        declared[namespace] = labels[ENFORCE]

for level in LEVELS[:2]:
    kubectl("create", "namespace", "pss-levels-" + level)
    kubectl("label", "--overwrite", "namespace", "pss-levels-" + level, "pod-security.kubernetes.io/warn=" + level)

failed = False
try:
    for namespace, docs in sorted(workloads.items()):
        violations = {}
        for level in LEVELS[:2]:
            found = []
            for doc in docs:
                doc = json.loads(json.dumps(doc))
                if doc["kind"] == "Pod":
                    # A Pod needs its ServiceAccount to exist; a Job does not,
                    # and PodSecurity checks its template the same way
                    spec = dict(doc["spec"], restartPolicy="Never")
                    doc = {"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": doc["metadata"]["name"]},
                           "spec": {"template": {"spec": spec}}}
                doc["metadata"]["namespace"] = "pss-levels-" + level
                result = kubectl("apply", "--dry-run=server", "-f", "-", stdin=json.dumps(doc))
                # The Kyverno policies cover the probe namespaces too (issue
                # #26) and may refuse a workload. PodSecurity runs first and
                # still warns: a refusal by Kyverno is not a failure here
                refused_by_kyverno = "admission webhook" in result.stderr and "kyverno" in result.stderr
                if result.returncode != 0 and "PodSecurity" not in result.stderr and not refused_by_kyverno:
                    sys.exit(f"{namespace}: {doc['kind']}/{doc['metadata']['name']}: {result.stderr.strip()}")
                if "PodSecurity" in result.stderr:
                    found.append(f"{doc['kind']}/{doc['metadata']['name']}")
            violations[level] = found
        passes = next((level for level in LEVELS[:2] if not violations[level]), "privileged")
        wanted = declared.get(namespace)
        if wanted is None:
            note = "no enforce level declared"
        elif LEVELS.index(wanted) < LEVELS.index(passes):
            note = f"FAIL: declares {wanted}, refused there: {', '.join(violations[wanted])}"
            failed = True
        elif wanted != passes:
            note = f"declares {wanted}, could be {passes}"
        else:
            note = "ok"
        print(f"{namespace:24} passes {passes:10} {note}")
finally:
    for level in LEVELS[:2]:
        kubectl("delete", "namespace", "pss-levels-" + level, "--wait=false")
sys.exit(1 if failed else 0)
