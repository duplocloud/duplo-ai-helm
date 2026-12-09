#!/usr/bin/env bash
# helm template does not call lookup unless --dry-run=server is set.
set -euo pipefail

cd "$(dirname "$0")/../.."

ctx=$(kubectl config current-context)
[[ "$ctx" == kind-* ]] || { echo "refusing context $ctx" >&2; exit 1; }

NS="${NS:-qdrant-claim}"
RELEASE="${RELEASE:-test}"
# Release "test" does not contain the chart name, so the StatefulSet is test-helpdesk-qdrant.
STS="${RELEASE}-helpdesk-qdrant"

kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -

apply_sts() {
  local class="${1:-}"
  local extra=""
  if [[ -n "$class" ]]; then
    extra="        storageClassName: ${class}"
  fi
  kubectl -n "$NS" delete statefulset "$STS" --ignore-not-found --wait=true >/dev/null
  # Helm 3.19 does not check release ownership. Helm 4 rejects this dry-run without the keys.
  kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: ${STS}
  namespace: ${NS}
  labels:
    app.kubernetes.io/managed-by: Helm
  annotations:
    meta.helm.sh/release-name: ${RELEASE}
    meta.helm.sh/release-namespace: ${NS}
spec:
  serviceName: ${STS}
  replicas: 0
  selector:
    matchLabels:
      app: qdrant-claim-fixture
  template:
    metadata:
      labels:
        app: qdrant-claim-fixture
    spec:
      containers:
        - name: qdrant
          image: busybox:1.36
  volumeClaimTemplates:
    - metadata:
        name: qdrant-storage
      spec:
        accessModes:
          - ReadWriteOnce
        resources:
          requests:
            storage: 10Gi
${extra}
EOF
}

render() {
  helm template "$RELEASE" . \
    --namespace "$NS" \
    --dry-run=server \
    --show-only templates/qdrant/statefulset.yaml \
    -f ./values.yaml \
    --set secrets.existingSecret=ci-placeholder-secret \
    --set backend.persistence.storageClass=standard \
    --set qdrant.enabled=true \
    "$@"
}

expect_fail() {
  local want=$1
  shift
  local out rc
  set +e
  out=$(render "$@" 2>&1)
  rc=$?
  set -e
  if [[ $rc -eq 0 ]]; then
    echo "expected the render to fail: $*" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  grep -q -- '--cascade=orphan' <<<"$out" || { echo "failure missing --cascade=orphan" >&2; printf '%s\n' "$out" >&2; exit 1; }
  grep -qF -- "$want" <<<"$out" || { echo "failure missing [$want]" >&2; printf '%s\n' "$out" >&2; exit 1; }
  if [[ "$out" != *'--cascade=orphan'*'delete pvc'*'Then upgrade again'* ]]; then
    echo "recovery steps are out of order" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
}

expect_kept() {
  local out
  out=$(render "$@")
  grep -qE 'storageClassName: "?gp3"?$' <<<"$out" || { echo "kept claim missing gp3" >&2; printf '%s\n' "$out" >&2; exit 1; }
  grep -qE 'storage: "?10Gi"?$' <<<"$out" || { echo "kept claim missing the installed size" >&2; printf '%s\n' "$out" >&2; exit 1; }
  if grep -q 'storage: 25Gi' <<<"$out"; then
    echo "render used the chart size instead of the installed claim" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
}

apply_sts ""
expect_fail 'storageClassName is ""' --set qdrant.persistence.storageClass=gp3

apply_sts gp3
expect_kept
expect_kept --set qdrant.persistence.storageClass=gp3
expect_fail 'storageClassName is "gp3"' --set qdrant.persistence.storageClass=gp2

echo "qdrant claim upgrade checks passed"
