#!/usr/bin/env bash
# The installed ClickHouse claim (DUPLOAI-6172). helm template does not call lookup unless --dry-run=server is
# set, so this applies a ClickHouse StatefulSet to kind and renders the chart against it.
set -euo pipefail

cd "$(dirname "$0")/../.."

ctx=$(kubectl config current-context)
[[ "$ctx" == kind-* ]] || { echo "refusing context $ctx" >&2; exit 1; }

NS="${NS:-clickhouse-claim}"
RELEASE="${RELEASE:-test}"
# The ClickHouse StatefulSet is named <release>-clickhouse, not <fullname>-clickhouse.
STS="${RELEASE}-clickhouse"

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
  serviceName: ${STS}-headless
  replicas: 0
  selector:
    matchLabels:
      app: clickhouse-claim-fixture
  template:
    metadata:
      labels:
        app: clickhouse-claim-fixture
    spec:
      containers:
        - name: clickhouse
          image: busybox:1.36
  volumeClaimTemplates:
    - metadata:
        name: data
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
    --show-only templates/clickhouse/statefulset.yaml \
    -f ./values.yaml \
    --set secrets.existingSecret=ci-placeholder-secret \
    --set backend.persistence.storageClass=standard \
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

# expect_kept <class or empty> [render args...]: the render reuses the installed claim template.
expect_kept() {
  local class=$1
  shift
  local out
  out=$(render "$@")
  if [[ -n "$class" ]]; then
    grep -qE "storageClassName: \"?${class}\"?$" <<<"$out" || { echo "kept claim missing ${class}" >&2; printf '%s\n' "$out" >&2; exit 1; }
  elif grep -q 'storageClassName:' <<<"$out"; then
    echo "kept claim gained a storageClassName the installed one does not have" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
  grep -qE 'storage: "?10Gi"?$' <<<"$out" || { echo "kept claim missing the installed size" >&2; printf '%s\n' "$out" >&2; exit 1; }
  if grep -q 'storage: 20Gi' <<<"$out"; then
    echo "render used the chart size instead of the installed claim" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
}

# Installed with no class: a 1.0.0 install whose claim bound through the cluster default.
apply_sts ""
expect_kept "" # chart defaults
expect_kept "" --set mongodb.persistence.storageClass=gp3 # MongoDB's class must not reach an installed claim
expect_fail 'storageClassName is ""' --set clickhouse.persistence.storageClass=gp3

# Installed with gp3.
apply_sts gp3
expect_kept gp3
expect_kept gp3 --set clickhouse.persistence.storageClass=gp3
expect_kept gp3 --set mongodb.persistence.storageClass=gp2
expect_fail 'storageClassName is "gp3"' --set clickhouse.persistence.storageClass=gp2

# No StatefulSet: a new claim, so MongoDB's class applies.
kubectl -n "$NS" delete statefulset "$STS" --ignore-not-found --wait=true >/dev/null
out=$(render --set mongodb.persistence.storageClass=gp3)
grep -qE 'storageClassName: "?gp3"?$' <<<"$out" || { echo "new claim missing MongoDB's class" >&2; printf '%s\n' "$out" >&2; exit 1; }
grep -qE 'storage: "?20Gi"?$' <<<"$out" || { echo "new claim missing the chart size" >&2; printf '%s\n' "$out" >&2; exit 1; }

echo "clickhouse claim upgrade checks passed"
