#!/usr/bin/env bash
# Asserts per-pod release tags and that one component's tag never changes another pod's template.
set -euo pipefail

# The instance is pinned for the same reason as the audience below: unset, it is generated per render.
collector=(--set collector.enabled=true --set collector.product.instance=ci)
# The audience, the hashing salt and the bundled ClickHouse password are pinned: unset, helm template generates a
# new random one per render (lookup is empty), which changes the pods' checksum/chart-managed-shared-secrets and
# collector checksum/clickhouse-secret annotations and defeats the "must not change" comparisons.
r() {
  helm template test . -f ./values.yaml --set secrets.existingSecret=ci-placeholder-secret \
    --set backend.persistence.storageClass=standard "${collector[@]}" \
    --set secrets.duploCloudPairingAudience=ci-fixed-audience \
    --set secrets.hashingSalt=ci-fixed-salt --set clickhouse.auth.password=ci-fixed-clickhouse-password "$@"
}
fail() { echo "FAIL: $*" >&2; exit 1; }
env_value() { r "${@:2}" --show-only "templates/$1/deployment.yaml" | grep -A1 'name: RELEASE_TAG$' | sed -n 's/.*value: //p'; }

[ "$(env_value backend --set backend.image.tag=b1)" = '"b1"' ] || fail "backend RELEASE_TAG"
[ "$(env_value duplo-agent --set duploAgent.image.tag=a1)" = '"a1"' ] || fail "agent RELEASE_TAG"
[ "$(env_value backend --set backend.image.tag=null)" = '""' ] || fail "nil tag must render \"\""
[ "$(env_value duplo-agent --set duploAgent.image.tag=)" = '""' ] || fail "empty tag must render \"\""

fe=$(r --set frontend.image.tag=f1 --show-only templates/frontend/deployment.yaml)
grep -qF 'duplo.io/release-info: "{\"release_tag\":\"f1\"}"' <<< "$fe" || fail "frontend annotation"
grep -qF 'mountPath: /usr/share/nginx/html/ai-suite-dist/release' <<< "$fe" || fail "frontend mount"
grep -qF "fieldPath: metadata.annotations['duplo.io/release-info']" <<< "$fe" || fail "frontend downwardAPI"

fe=$(r --set frontend.image.tag=f1 --set-string 'frontend.podAnnotations.duplo\.io/release-info=x' \
  --set-string 'frontend.podAnnotations.team=ai' --show-only templates/frontend/deployment.yaml)
[ "$(grep -c 'duplo.io/release-info:' <<< "$fe")" = 1 ] || fail "release annotation must not duplicate"
grep -qF 'release_tag\":\"f1' <<< "$fe" || fail "generated release annotation must win"
grep -qF 'team: ai' <<< "$fe" || fail "other podAnnotations must still render"
[ "$(r --set frontend.customConfig.enabled=true --show-only templates/frontend/deployment.yaml | grep -c 'name: custom-config')" = 2 ] \
  || fail "custom-config mount"

for c in backend duploAgent; do
  if r --set "$c.extraEnv[0].name=RELEASE_TAG" --set "$c.extraEnv[0].value=x" > /dev/null 2>&1; then
    fail "$c.extraEnv RELEASE_TAG must fail the render"
  fi
done
[ "$(r --set gracefulDrain.enabled=true --set 'backend.extraEnv[0].name=X' --set 'backend.extraEnv[0].value=y' \
  --show-only templates/backend/deployment.yaml \
  | grep -cE 'name: (RELEASE_TAG|GracefulDrain__ShutdownTimeoutSeconds|GracefulDrain__MaxWaitSeconds|X)$')" = 4 ] \
  || fail "existing backend env entries"

for pair in backend:backend duploAgent:duplo-agent frontend:frontend; do
  key=${pair%%:*}
  own=${pair##*:}
  for t in backend duplo-agent frontend collector; do
    a=$(r --show-only "templates/$t/deployment.yaml")
    b=$(r --set "$key.image.tag=9.9.9" --show-only "templates/$t/deployment.yaml")
    if [ "$t" = "$own" ]; then
      [ "$a" != "$b" ] || fail "$t must change when $key.image.tag changes"
    else
      [ "$a" = "$b" ] || fail "$t must not change when $key.image.tag changes"
    fi
  done
done
echo "release tags OK"
