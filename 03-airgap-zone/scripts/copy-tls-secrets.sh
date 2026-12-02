#!/bin/bash
set -e

# Copy TLS secret to all namespaces that need it
# Educational: Kubernetes Secrets are namespace-scoped
# IngressRoute must reference a secret in the same namespace
# Solution: Copy the secret to each namespace

# Every namespace with an IngressRoute on airgap-tls (traefik/1*.yaml and the
# chaos-mesh chart). Traefik pools the certificates of all routes: a stale
# copy in one of them was served for other *.airgap.local hosts (issue #25)
NAMESPACES=("gitea" "monitoring" "argocd" "lumen" "vault" "chaos-mesh")

echo "====================================="
echo "Copying TLS secrets to namespaces"
echo "====================================="

# The data only: a copy of the whole object carries the resourceVersion of
# the source, and kubectl apply then refused to update an existing copy
# (Conflict, measured on k3d): only a missing copy was created
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
for KEY in tls.crt tls.key ca.crt; do
    kubectl get secret airgap-tls -n traefik -o "jsonpath={.data.${KEY//./\\.}}" | base64 -d >"$WORK/$KEY"
done
FILES=(--from-file="$WORK/tls.crt" --from-file="$WORK/tls.key")
[ -s "$WORK/ca.crt" ] && FILES+=(--from-file="$WORK/ca.crt")

for NS in "${NAMESPACES[@]}"; do
    if ! kubectl get namespace "$NS" >/dev/null 2>&1; then
        echo "Skipping $NS: no such namespace"
        continue
    fi
    echo "Copying airgap-tls to namespace: $NS"

    kubectl create secret generic airgap-tls -n "$NS" --type=kubernetes.io/tls "${FILES[@]}" \
        --dry-run=client -o yaml \
        | kubectl apply -f -

    echo "✅ Secret copied to $NS"
done

echo ""
echo "✅ All TLS secrets copied successfully!"
echo ""
echo "Verify with:"
echo "  kubectl get secrets -n gitea | grep airgap-tls"
echo "  kubectl get secrets -n monitoring | grep airgap-tls"
echo "  kubectl get secrets -A --field-selector metadata.name=airgap-tls"
