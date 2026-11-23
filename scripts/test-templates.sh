#!/usr/bin/env bash
# Renders the chart with helm and asserts on the rendered objects, so a values or template
# regression fails in CI instead of in a customer cluster. Uses `helm template --show-only`
# plus plain grep on purpose: no yq/PyYAML dependency, so it runs anywhere helm does.
#
# Usage: ./scripts/test-templates.sh
set -euo pipefail

CHART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Same placeholders the CI lint/template steps use, so required values don't fail the render.
BASE_ARGS=(
  --set secrets.existingSecret=ci-placeholder-secret
  --set backend.persistence.storageClass=standard
)

# The image the mongodump CronJob must default to. Multi-arch (linux/amd64 + linux/arm64),
# unlike the Bitnami sub-chart image, which is amd64-only and cannot be pulled on Graviton nodes.
BACKUP_IMAGE_DEFAULT="quay.io/duplocloud/mongodb:8.0.34-p1"
# The image the mongodb sub-chart itself is pinned to. The backup fix must not move this.
MONGODB_IMAGE_PINNED="quay.io/duplocloud/mongodb:8.0.34-debian-12-p1"

BACKUP_CRONJOB=templates/mongodb-backup/cronjob.yaml
MONGODB_WORKLOAD=charts/mongodb/templates/standalone/dep-sts.yaml

RENDER_DIR="$(mktemp -d)"
trap 'rm -rf "$RENDER_DIR"' EXIT

failures=0

# render <name> <template> [extra helm --set args...] — writes $RENDER_DIR/<name>.yaml.
# Called as its own command so `set -e` aborts on a render failure; inside a $(...) the
# non-zero exit would be swallowed and show up as a confusing empty assertion instead.
render() {
  local name="$1" template="$2"
  shift 2
  helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$template" "$@" \
    > "$RENDER_DIR/$name.yaml"
}

# unique_images <name> — comma-joined set of distinct `image:` values in a render
unique_images() {
  sed -n 's/^[[:space:]]*image:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$RENDER_DIR/$1.yaml" | sort -u | paste -sd, -
}

pass() { printf '  ok    %s\n' "$1"; }
fail() {
  printf '  FAIL  %s\n' "$1"
  shift
  printf '        %s\n' "$@"
  failures=$((failures + 1))
}

# assert_images <label> <expected> <name> — the render's only image is <expected>
assert_images() {
  local label="$1" expected="$2" actual
  actual="$(unique_images "$3")"
  if [ "$actual" = "$expected" ]; then
    pass "$label"
  else
    fail "$label" "expected: $expected" "actual:   $actual"
  fi
}

# assert_uses <label> <image> <name> — <image> appears among the render's images.
# Deliberately not exact equality: the sub-chart may legitimately add an init container
# with a different image, and that shouldn't fail an assertion about mongod's own image.
assert_uses() {
  local label="$1" image="$2" actual
  actual="$(unique_images "$3")"
  case ",$actual," in
    *",$image,"*) pass "$label" ;;
    *) fail "$label" "expected to include: $image" "images found:        $actual" ;;
  esac
}

# assert_not_uses <label> <image> <name> — <image> appears nowhere in the render's images
assert_not_uses() {
  local label="$1" image="$2" actual
  actual="$(unique_images "$3")"
  case ",$actual," in
    *",$image,"*) fail "$label" "must not include: $image" "images found:     $actual" ;;
    *) pass "$label" ;;
  esac
}

echo "mongodump backup image"

render backup-default "$BACKUP_CRONJOB"
assert_images "defaults to the multi-arch image" "$BACKUP_IMAGE_DEFAULT" backup-default

render backup-override "$BACKUP_CRONJOB" --set mongodbBackup.image.tag=7.0.20
assert_images "honours a mongodbBackup.image override" \
  "quay.io/duplocloud/mongodb:7.0.20" backup-override

# Selects the Bitnami sub-chart, so these cases test it whichever provider is the default.
BITNAMI=(
  --set mongodb.enabled=true
  --set mongodb.selfHosted.enabled=false
)

render backup-inherit "$BACKUP_CRONJOB" "${BITNAMI[@]}" \
  --set mongodbBackup.image=null \
  --set mongodb.image.registry=example.test \
  --set mongodb.image.repository=custom/mongodb \
  --set mongodb.image.tag=1.2.3
assert_images "falls back to mongodb.image when mongodbBackup.image is unset" \
  "example.test/custom/mongodb:1.2.3" backup-inherit

render mongodb-default "$MONGODB_WORKLOAD" "${BITNAMI[@]}"
assert_uses "leaves the mongodb sub-chart image alone" "$MONGODB_IMAGE_PINNED" mongodb-default
assert_not_uses "does not leak the backup image into mongod" \
  "$BACKUP_IMAGE_DEFAULT" mongodb-default

render backup-null "$BACKUP_CRONJOB" "${BITNAMI[@]}" --set mongodbBackup.image=null
assert_images "image=null falls back to the pinned sub-chart image" "$MONGODB_IMAGE_PINNED" backup-null

render subchart-backup charts/mongodb/templates/backup/cronjob.yaml "${BITNAMI[@]}" --set mongodb.backup.enabled=true
assert_images "the sub-chart's own mongodump CronJob runs the pinned image" "$MONGODB_IMAGE_PINNED" subchart-backup

# mongodb.selfHosted (added later) gives the backup container its own provider
# default. mongodbBackup.image must still win there, and `image: null` must fall back to
# THAT provider's image rather than to mongodb.image — otherwise enabling selfHosted
# would silently re-pin the backup to whatever the Bitnami coords happen to be.
SELF_HOSTED=(
  --set mongodb.enabled=false
  --set mongodb.selfHosted.enabled=true
  # selfHosted templates `required` these, and that fires before anything we assert on.
  --set mongodb.auth.rootUser=test-user
  --set mongodb.auth.rootPassword=test-password
)

render selfhosted-default "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}"
assert_images "selfHosted: still defaults to the multi-arch image" \
  "$BACKUP_IMAGE_DEFAULT" selfhosted-default

render selfhosted-override "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" --set mongodbBackup.image.tag=7.0.20
assert_images "selfHosted: honours a mongodbBackup.image override" \
  "quay.io/duplocloud/mongodb:7.0.20" selfhosted-override

# hardened=false: image.* is the fallback provider image, so an inherited backup follows it there.
render selfhosted-inherit "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=false \
  --set mongodbBackup.image=null \
  --set mongodb.selfHosted.image.repository=example.test/selfhosted-mongo \
  --set mongodb.selfHosted.image.tag=9.9.9
assert_images "selfHosted: image=null inherits the selfHosted provider image" \
  "example.test/selfhosted-mongo:9.9.9" selfhosted-inherit

# mongodb.selfHosted.hardened is on by default and swaps in the Docker Hardened Images tags, which
# exist for linux/amd64 only. A backup on their tools image must carry the amd64 node requirement;
# the default backup image is multi-arch and must not. Both cases set the flag explicitly so they
# still say what they test if the default moves again.
render selfhosted-hardened-inherit "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=true \
  --set mongodbBackup.image=null
assert_images "selfHosted hardened: image=null runs on the hardened tools image" \
  "quay.io/duplocloud/dhi-mongodb@sha256:8b19fefa7e92fd1540a777bcb765b0da67eae80800e7405a4a8c03ebfb9816cc" selfhosted-hardened-inherit
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-inherit.yaml"; then
  pass "selfHosted hardened: the tools-image backup requires amd64 nodes"
else
  fail "selfHosted hardened: the tools-image backup requires amd64 nodes" "no kubernetes.io/arch requirement in the render"
fi

render selfhosted-hardened-default "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" --set mongodb.selfHosted.hardened=true
assert_images "selfHosted hardened: the backup still defaults to the multi-arch image" \
  "$BACKUP_IMAGE_DEFAULT" selfhosted-hardened-default
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-default.yaml"; then
  fail "selfHosted hardened: the multi-arch backup is not pinned to amd64" "found a kubernetes.io/arch requirement"
else
  pass "selfHosted hardened: the multi-arch backup is not pinned to amd64"
fi

# render_all <name> [extra helm --set args...] writes the whole chart to $RENDER_DIR/<name>.yaml, for an assertion
# about a template that renders nothing, which --show-only refuses.
render_all() {
  local name="$1"
  shift
  helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "$@" > "$RENDER_DIR/$name.yaml"
}

# assert_has <label> <name> <block> passes when <block> appears verbatim, indentation included, in the render.
assert_has() {
  local label="$1" content
  content="$(cat "$RENDER_DIR/$2.yaml")"
  case "$content" in
    *"$3"*) pass "$label" ;;
    *) fail "$label" "missing from $2.yaml:" "$3" ;;
  esac
}

# assert_lacks <label> <name> <regex> passes when no line of the render matches <regex>.
assert_lacks() {
  if grep -qE "$3" "$RENDER_DIR/$2.yaml"; then
    fail "$1" "found /$3/ in $2.yaml: $(grep -m1 -E "$3" "$RENDER_DIR/$2.yaml")"
  else
    pass "$1"
  fi
}

# installer_sources <name> -> the comma-joined installer templates a render emitted objects from.
installer_sources() {
  sed -n 's|^# Source: helpdesk/templates/installer/||p' "$RENDER_DIR/$1.yaml" | sort -u | paste -sd, -
}

# assert_sources <label> <name> <expected> passes when the render's installer templates are exactly <expected>.
assert_sources() {
  local actual
  actual="$(installer_sources "$2")"
  if [ "$actual" = "$3" ]; then
    pass "$1"
  else
    fail "$1" "expected: $3" "actual:   $actual"
  fi
}

# render_fails <label> <message> <template> [extra helm --set args...] passes when the render exits non-zero and its
# error carries <message>.
render_fails() {
  local label="$1" message="$2" template="$3" out
  shift 3
  if out="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$template" "$@" 2>&1)"; then
    fail "$label" "the render succeeded"
  else
    case "$out" in
      *"$message"*) pass "$label" ;;
      *) fail "$label" "expected: $message" "actual:   $out" ;;
    esac
  fi
}

# assert_routes_skip_installer <label> <name> passes when the render holds an Ingress or HTTPRoute and none of them
# names the installer.
assert_routes_skip_installer() {
  local routes
  routes="$(awk '/^---/ { if (route) printf "%s", doc; doc = ""; route = 0; next }
                 /^kind: (Ingress|HTTPRoute)$/ { route = 1 }
                 { doc = doc $0 "\n" }
                 END { if (route) printf "%s", doc }' "$RENDER_DIR/$2.yaml")"
  if [ -z "$routes" ]; then
    fail "$1" "no Ingress or HTTPRoute in $2.yaml"
  elif printf '%s\n' "$routes" | grep -q 'installer'; then
    fail "$1" "a route names the installer: $(printf '%s\n' "$routes" | grep -m1 'installer')"
  else
    pass "$1"
  fi
}

# probe_command <name> <probe> -> the exec command lines of the container probe <probe> in a render.
probe_command() {
  awk -v probe="          $2:" '$0 == probe { f = 1; next } f && /^          [^ ]/ { f = 0 } f && /^              - /' \
    "$RENDER_DIR/$1.yaml"
}

# sa_keys <component> -> the sorted, comma-joined keys of <component>.serviceAccount in the chart's values.
sa_keys() {
  printf '%s\n' "$CHART_VALUES" | awk -v c="$1:" '
    $0 == c { f = 1; next }
    f && /^[^ ]/ { f = 0 }
    f && $0 == "  serviceAccount:" { s = 1; next }
    s && /^  [^ ]/ { s = 0 }
    f && s && /^    [A-Za-z]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); print }' | sort | paste -sd, -
}

echo
echo "extension installer"

INSTALLER_DIR=templates/installer
INSTALLER_OBJECTS="configmap.yaml,role.yaml,rolebinding.yaml,service.yaml,serviceaccount.yaml,statefulset.yaml"
CHART_VALUES="$(helm show values "$CHART_DIR")"

installer_values="$(printf '%s\n' "$CHART_VALUES" | awk '/^installer:/ { f = 1; next } /^[^ ]/ { f = 0 } f')"
if printf '%s\n' "$installer_values" | grep -qxF "  enabled: true"; then
  pass "values: installer carries 'enabled: true'"
else
  fail "values: installer carries 'enabled: true'" "not a line of the installer block in values.yaml"
fi
for component in collector duploAgent bedrockSubscription; do
  if [ "$(sa_keys installer)" = "$(sa_keys "$component")" ]; then
    pass "values: installer.serviceAccount has the keys $component.serviceAccount has"
  else
    fail "values: installer.serviceAccount has the keys $component.serviceAccount has" \
      "installer: $(sa_keys installer)" "$component: $(sa_keys "$component")"
  fi
done

render_all installer-all
assert_sources "renders by default, with its Service" installer-all "$INSTALLER_OBJECTS"
assert_routes_skip_installer "no Ingress routes to the installer" installer-all

render_all installer-gateway --set gateway.enabled=true --set gateway.internal.enabled=true \
  --set config.authFrontendBaseUrl=https://hd.example.test --set gateway.tls.secretName=hd-tls
assert_routes_skip_installer "no HTTPRoute routes to the installer" installer-gateway

render_all installer-off --set installer.enabled=false
assert_lacks "installer.enabled=false renders none of it" installer-off 'installer'
assert_lacks "installer.enabled=false gives the backend no Extensions__InstallerUrl" installer-off 'Extensions__InstallerUrl'

render installer-statefulset "$INSTALLER_DIR/statefulset.yaml"
case "$(unique_images installer-statefulset)" in
  quay.io/duplocloud/helpdesk-installer:*) pass "runs the helpdesk-installer image" ;;
  *) fail "runs the helpdesk-installer image" "images found: $(unique_images installer-statefulset)" ;;
esac
assert_has "a StatefulSet, which creates its pod again only once the old one is gone" installer-statefulset "kind: StatefulSet"
assert_has "one replica, Parallel so a rollback is not held behind a pod that never became Ready" installer-statefulset "spec:
  replicas: 1
  podManagementPolicy: Parallel
  serviceName: test-helpdesk-installer"
assert_lacks "no build values or podAnnotations render no empty annotations map" installer-statefulset '^      annotations:$'
render installer-annotated "$INSTALLER_DIR/statefulset.yaml" --set build.sha=abc --set installer.podAnnotations.team=ai
assert_has "podAnnotations follow the build annotations" installer-annotated "
      annotations:
        duplo.io/build-sha: \"abc\"
        team: ai
"
assert_has "the container declares its port named after its number" installer-statefulset "
          ports:
            - name: http-8080
              containerPort: 8080
              protocol: TCP
"
assert_has "runs as its own ServiceAccount" installer-statefulset "serviceAccountName: test-helpdesk-installer"
assert_has "the pod's own name reaches the container as POD_NAME" installer-statefulset "- name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name"
assert_has "the release name reaches the container as RELEASE_NAME" installer-statefulset "- name: RELEASE_NAME
              value: \"test\""

# Each endpoint value as [key] [env var the installer reads] [default].
installer_endpoints=(
  "licenseServerUrl LICENSE_SERVER_URL https://console.duplocloud.com"
  "urlRouteUrl URL_ROUTE_URL https://results.prod-apps.duplocloud.net/urls"
  "channelsBaseUrl CHANNELS_BASE_URL https://channels.prod-apps.duplocloud.net"
  "channelsBucket CHANNELS_BUCKET duplo-helpdesk-channels"
)
endpoint_overrides=()
endpoint_blanks=()
for entry in "${installer_endpoints[@]}"; do
  read -r key _ _ <<< "$entry"
  endpoint_overrides+=(--set "installer.$key=override-$key")
  endpoint_blanks+=(--set "installer.$key=")
done
render installer-endpoints "$INSTALLER_DIR/statefulset.yaml" "${endpoint_overrides[@]}"
render installer-endpoints-blank "$INSTALLER_DIR/statefulset.yaml" "${endpoint_blanks[@]}"
for entry in "${installer_endpoints[@]}"; do
  read -r key env default <<< "$entry"
  assert_has "$env defaults to $default" installer-statefulset "- name: $env
              value: \"$default\""
  assert_has "installer.$key overrides $env" installer-endpoints "- name: $env
              value: \"override-$key\""
  assert_has "a blank installer.$key still renders $env, for the installer to report" installer-endpoints-blank "- name: $env
              value: \"\""
done
assert_has "the JWT secret and license token are files from secrets.existingSecret, which the installer reads on each use" \
  installer-statefulset "
        - name: secrets
          secret:
            secretName: ci-placeholder-secret
            optional: true
            items:
              - key: Authentication__JwtSharedSecret
                path: Authentication__JwtSharedSecret
              - key: Licensing__Token
                path: Licensing__Token
"
assert_has "INSTALLER_SECRETS_DIR names where those files are mounted" installer-statefulset "
            - name: INSTALLER_SECRETS_DIR
              value: \"/var/run/secrets/helpdesk\""
assert_has "those files are mounted read-only" installer-statefulset "
            - name: secrets
              mountPath: /var/run/secrets/helpdesk
              readOnly: true"
assert_lacks "no secret is read at container start, which a later write to the Secret would never reach" installer-statefulset \
  'secretKeyRef|checksum/secret'
assert_has "resources come from installer.resources" installer-statefulset "
          resources:
            limits:
              cpu: 500m
              ephemeral-storage: 1Gi
              memory: 512Mi
            requests:
              cpu: 50m
              ephemeral-storage: 512Mi
              memory: 128Mi
"
expected_probe='              - /app/installer
              - -probe'
if [ "$(probe_command installer-statefulset livenessProbe)" = "$expected_probe" ]; then
  pass "the binary is its own liveness probe"
else
  fail "the binary is its own liveness probe" "expected:" "$expected_probe" \
    "actual:" "$(probe_command installer-statefulset livenessProbe)"
fi
if [ "$(probe_command installer-statefulset readinessProbe)" = "$expected_probe" ]; then
  pass "readiness runs the liveness check, so a --wait upgrade waits on nothing else"
else
  fail "readiness runs the liveness check, so a --wait upgrade waits on nothing else" "expected:" "$expected_probe" \
    "actual:" "$(probe_command installer-statefulset readinessProbe)"
fi
assert_has "a read-only root filesystem" installer-statefulset "readOnlyRootFilesystem: true"
assert_has "/tmp is mounted from tmp" installer-statefulset "
          volumeMounts:
            - name: tmp
              mountPath: /tmp
"
assert_has "tmp is an emptyDir, the one writable path" installer-statefulset "
      volumes:
        - name: tmp
          emptyDir: {}
"

render installer-chart-secret "$INSTALLER_DIR/statefulset.yaml" --set secrets.existingSecret=
assert_has "without existingSecret, reads the chart's own Secret" installer-chart-secret "
          secret:
            secretName: test-helpdesk-secrets
"

# The MongoDB sub-chart reads only global.nodeSelector, so the isolation check would refuse top-level-only pairs.
render installer-placed "$INSTALLER_DIR/statefulset.yaml" --set mongodb.enabled=false \
  --set nodeSelector.tenantname=duploservices-t1 \
  --set nodeSelector.pool=global \
  --set installer.nodeSelector.pool=installer \
  --set 'installer.tolerations[0].key=extra' \
  --set 'installer.tolerations[0].operator=Exists'
assert_has "the global nodeSelector merges into the installer's, and the installer's key wins" installer-placed "
      nodeSelector:
        pool: installer
        tenantname: duploservices-t1
"
assert_has "the global tolerations follow the installer's" installer-placed "
      tolerations:
        - key: extra
          operator: Exists
        - effect: NoSchedule
          key: dedicated
          operator: Equal
          value: hd"

# fullname here is release-helpdesk, 51 characters. Truncating to 42 before -installer leaves 52, which with the
# revision hash still fits the 63-character controller-revision-hash label.
helm template customer-acme-production-tenant-01-eu-west "$CHART_DIR" "${BASE_ARGS[@]}" \
  --show-only "$INSTALLER_DIR/statefulset.yaml" > "$RENDER_DIR/installer-long-release.yaml"
assert_has "a long release name stays short enough for the StatefulSet to create its pod" installer-long-release "
  name: customer-acme-production-tenant-01-eu-west-installer"
assert_lacks "a long release name is not left at the length that never creates a pod" installer-long-release \
  'customer-acme-production-tenant-01-eu-west-helpdesk-installer'

render installer-sa "$INSTALLER_DIR/serviceaccount.yaml"
assert_lacks "the IRSA annotation is absent by default" installer-sa 'eks.amazonaws.com/role-arn'
render installer-sa-irsa "$INSTALLER_DIR/serviceaccount.yaml" \
  --set installer.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/installer
assert_has "irsaRoleArn sets the IRSA annotation" installer-sa-irsa \
  'eks.amazonaws.com/role-arn: "arn:aws:iam::123456789012:role/installer"'

render installer-role "$INSTALLER_DIR/role.yaml"
expected_rules='rules:
  - apiGroups: [""]
    resources: ["pods"]
    verbs: ["get", "list", "watch"]
  - apiGroups: [""]
    resources: ["services"]
    verbs: ["list"]
  - apiGroups: ["apps"]
    resources: ["deployments"]
    verbs: ["get", "list", "watch", "patch"]
  - apiGroups: ["apps"]
    resources: ["statefulsets"]
    verbs: ["get", "list"]
  - apiGroups: ["batch"]
    resources: ["jobs"]
    verbs: ["create", "get"]
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["test-installer-selection", "test-installer-status"]
    verbs: ["get", "patch", "watch"]
  - apiGroups: [""]
    resources: ["configmaps"]
    resourceNames: ["helpdesk-enrollment"]
    verbs: ["get"]'
actual="$(sed -n '/^rules:/,$p' "$RENDER_DIR/installer-role.yaml")"
if [ "$actual" = "$expected_rules" ]; then
  pass "the Role grants exactly its seven rules"
else
  fail "the Role grants exactly its seven rules" "expected:" "$expected_rules" "actual:" "$actual"
fi
assert_lacks "no rule reaches a Secret" installer-role 'secrets|"\*"'
assert_has "the Role is namespaced" installer-role "kind: Role
metadata:
  name: test-helpdesk-installer
  namespace: default"

render installer-binding "$INSTALLER_DIR/rolebinding.yaml"
assert_has "the RoleBinding gives the Role to the installer's ServiceAccount" installer-binding "roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: test-helpdesk-installer
subjects:
  - kind: ServiceAccount
    name: test-helpdesk-installer
    namespace: default"

render_all installer-norbac --set installer.rbac.create=false
assert_sources "installer.rbac.create=false renders no Role or RoleBinding, and still the StatefulSet" installer-norbac \
  "configmap.yaml,service.yaml,serviceaccount.yaml,statefulset.yaml"

BORROWED_SA=(--set installer.serviceAccount.create=false --set installer.serviceAccount.name=helpdesk-upgrader)
render_all installer-named-sa "${BORROWED_SA[@]}"
assert_sources "serviceAccount.create=false renders no installer ServiceAccount" installer-named-sa \
  "configmap.yaml,role.yaml,rolebinding.yaml,service.yaml,statefulset.yaml"
assert_has "serviceAccount.create=false runs the StatefulSet as serviceAccount.name" installer-named-sa \
  "serviceAccountName: helpdesk-upgrader"
assert_has "serviceAccount.create=false makes serviceAccount.name the RoleBinding's subject" installer-named-sa "subjects:
  - kind: ServiceAccount
    name: helpdesk-upgrader
    namespace: default"
render_fails "serviceAccount.create=false with a blank name fails the render" "installer.serviceAccount.name is required" \
  "$INSTALLER_DIR/statefulset.yaml" --set installer.serviceAccount.create=false
render_fails "serviceAccount.create=false with a blank name fails with rbac.create=false too" \
  "installer.serviceAccount.name is required" "$INSTALLER_DIR/statefulset.yaml" \
  --set installer.serviceAccount.create=false --set installer.rbac.create=false
render_all installer-off-blank-sa --set installer.enabled=false --set installer.serviceAccount.create=false
assert_lacks "installer.enabled=false skips the ServiceAccount name check" installer-off-blank-sa 'installer'

render_all installer-borrowed --set installer.rbac.create=false "${BORROWED_SA[@]}"
assert_sources "both together render only the StatefulSet, its Service and the status ConfigMap" installer-borrowed \
  "configmap.yaml,service.yaml,statefulset.yaml"
assert_has "both together run the StatefulSet as the named ServiceAccount" installer-borrowed \
  "serviceAccountName: helpdesk-upgrader"

render_all installer-renamed-sa --set installer.serviceAccount.name=custom-installer \
  --set installer.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/installer
assert_sources "serviceAccount.name with create=true still renders the ServiceAccount" installer-renamed-sa "$INSTALLER_OBJECTS"
assert_has "serviceAccount.name with create=true renames the ServiceAccount" installer-renamed-sa "
kind: ServiceAccount
metadata:
  name: custom-installer"
assert_has "the renamed ServiceAccount carries the IRSA annotation" installer-renamed-sa \
  'eks.amazonaws.com/role-arn: "arn:aws:iam::123456789012:role/installer"'
assert_has "the StatefulSet runs as the renamed ServiceAccount" installer-renamed-sa "serviceAccountName: custom-installer"
assert_has "the RoleBinding's subject is the renamed ServiceAccount" installer-renamed-sa "subjects:
  - kind: ServiceAccount
    name: custom-installer
    namespace: default"

render installer-role-token "$INSTALLER_DIR/role.yaml" --set installer.rbac.serviceAccountToken=true
expected_token_rules="$expected_rules"'
  - apiGroups: [""]
    resources: ["serviceaccounts/token"]
    resourceNames: ["test-helpdesk-installer"]
    verbs: ["create"]'
actual="$(sed -n '/^rules:/,$p' "$RENDER_DIR/installer-role-token.yaml")"
if [ "$actual" = "$expected_token_rules" ]; then
  pass "rbac.serviceAccountToken adds only create on the installer's own token"
else
  fail "rbac.serviceAccountToken adds only create on the installer's own token" \
    "expected:" "$expected_token_rules" "actual:" "$actual"
fi
render installer-role-token-renamed "$INSTALLER_DIR/role.yaml" --set installer.rbac.serviceAccountToken=true \
  --set installer.serviceAccount.name=custom-installer
assert_has "rbac.serviceAccountToken names the renamed ServiceAccount" installer-role-token-renamed \
  'resourceNames: ["custom-installer"]'

# Asserted on the whole chart, since --show-only on a missing template aborts the suite before the checks below run.
assert_has "a ClusterIP Service targets the container's port by name" installer-all "
spec:
  type: ClusterIP
  ports:
    - name: http
      port: 8080
      targetPort: http-8080
      protocol: TCP
"
assert_has "the Service selects the installer's pod by the StatefulSet's selector" installer-all "
  selector:
    app.kubernetes.io/name: helpdesk
    app.kubernetes.io/instance: test
    app.kubernetes.io/component: installer"
assert_has "the StatefulSet's selector is the one the Service uses" installer-statefulset "
    matchLabels:
      app.kubernetes.io/name: helpdesk
      app.kubernetes.io/instance: test
      app.kubernetes.io/component: installer"

render installer-backend templates/backend/deployment.yaml
assert_has "the backend gets the installer Service's URL as Extensions__InstallerUrl" installer-backend "
            - name: Extensions__InstallerUrl
              value: \"http://test-helpdesk-installer:8080\"
            - name: Licensing__ConsoleUrl
              value: \"https://console.duplocloud.com\"
          livenessProbe:"
render installer-backend-extra templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=EXTRA' --set 'backend.extraEnv[0].value=on-call'
assert_has "backend.extraEnv follows Extensions__InstallerUrl" installer-backend-extra "
            - name: Extensions__InstallerUrl
              value: \"http://test-helpdesk-installer:8080\"
            - name: Licensing__ConsoleUrl
              value: \"https://console.duplocloud.com\"
            - name: EXTRA
              value: on-call
"
DEV_CONSOLE=https://dev-console.prod-apps.duplocloud.net
render installer-console-follow templates/backend/deployment.yaml \
  --set "installer.licenseServerUrl=$DEV_CONSOLE"
assert_has "the backend follows installer.licenseServerUrl when extraEnv sets no console URL" installer-console-follow "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE\""
render installer-console-follow-sts "$INSTALLER_DIR/statefulset.yaml" \
  --set "installer.licenseServerUrl=$DEV_CONSOLE"
assert_has "the installer follows the same installer.licenseServerUrl" installer-console-follow-sts "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE\""
render installer-console-match templates/backend/deployment.yaml \
  --set "installer.licenseServerUrl=$DEV_CONSOLE" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE" \
  --set 'backend.extraEnv[1].name=EXTRA' --set 'backend.extraEnv[1].value=on-call'
console_count="$(grep -c 'name: Licensing__ConsoleUrl' "$RENDER_DIR/installer-console-match.yaml" || true)"
if [ "$console_count" = 1 ]; then
  pass "one Licensing__ConsoleUrl when extraEnv names the same URL"
else
  fail "one Licensing__ConsoleUrl when extraEnv names the same URL" "found $console_count"
fi
assert_has "the matching extraEnv console URL is the one the backend gets" installer-console-match "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE\"
            - name: EXTRA
              value: on-call"
render installer-console-match-sts "$INSTALLER_DIR/statefulset.yaml" \
  --set "installer.licenseServerUrl=$DEV_CONSOLE" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
assert_has "the installer gets that same console URL" installer-console-match-sts "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE\""
render_fails "a different Licensing__ConsoleUrl and installer.licenseServerUrl fails the render" \
  "must be the same URL" templates/backend/deployment.yaml \
  --set installer.licenseServerUrl=https://console.duplocloud.com \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
render_fails "the installer template fails on that same split" \
  "must be the same URL" "$INSTALLER_DIR/statefulset.yaml" \
  --set installer.licenseServerUrl=https://console.duplocloud.com \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
render installer-console-case templates/backend/deployment.yaml \
  --set "installer.licenseServerUrl=$DEV_CONSOLE" \
  --set 'backend.extraEnv[0].name=licensing__consoleurl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
assert_has "another spelling of Licensing__ConsoleUrl is still the one canonical entry" installer-console-case "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE\""
assert_lacks "that spelling is not a second env entry" installer-console-case 'name: licensing__consoleurl'
render_fails "another spelling with a different URL fails the render" \
  "must be the same URL" templates/backend/deployment.yaml \
  --set installer.licenseServerUrl=https://console.duplocloud.com \
  --set 'backend.extraEnv[0].name=licensing__consoleurl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
render_fails "two Licensing__ConsoleUrl values fail the render" \
  "more than once" templates/backend/deployment.yaml \
  --set "installer.licenseServerUrl=$DEV_CONSOLE" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE" \
  --set 'backend.extraEnv[1].name=LICENSING__CONSOLEURL' --set 'backend.extraEnv[1].value=https://console.duplocloud.com'
render_fails "Licensing__ConsoleUrl with no value fails the render" \
  "needs a value" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set 'backend.extraEnv[0].value='
render_fails "Licensing__ConsoleUrl from a secret fails the render" \
  "needs a value" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' \
  --set 'backend.extraEnv[0].valueFrom.secretKeyRef.name=license' \
  --set 'backend.extraEnv[0].valueFrom.secretKeyRef.key=url'
render installer-extra "$INSTALLER_DIR/statefulset.yaml" \
  --set 'installer.extraEnv[0].name=EXTRA' --set 'installer.extraEnv[0].value=on-call'
assert_has "installer.extraEnv still appends a name the chart does not set" installer-extra "
            - name: EXTRA
              value: on-call"
render_fails "installer.extraEnv cannot set LICENSE_SERVER_URL" \
  "cannot set LICENSE_SERVER_URL" "$INSTALLER_DIR/statefulset.yaml" \
  --set 'installer.extraEnv[0].name=LICENSE_SERVER_URL' --set 'installer.extraEnv[0].value=https://console.duplocloud.com'
render installer-console-off templates/backend/deployment.yaml --set installer.enabled=false \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
assert_has "installer.enabled=false still passes a console URL through extraEnv" installer-console-off "
            - name: Licensing__ConsoleUrl
              value: $DEV_CONSOLE"
render installer-backend-off templates/backend/deployment.yaml --set installer.enabled=false
assert_lacks "without the installer, the backend gets no Extensions__InstallerUrl" installer-backend-off 'Extensions__InstallerUrl'
render installer-backend-off-extra templates/backend/deployment.yaml --set installer.enabled=false \
  --set 'backend.extraEnv[0].name=EXTRA' --set 'backend.extraEnv[0].value=on-call'
assert_has "without the installer, the backend still gets backend.extraEnv" installer-backend-off-extra "
            - name: EXTRA
              value: on-call
"
assert_lacks "without the installer, backend.extraEnv carries no Extensions__InstallerUrl" installer-backend-off-extra \
  'Extensions__InstallerUrl'

render_all installer-port --set installer.port=9090 --set fullnameOverride=hd
assert_has "installer.port moves the container port and renames it http-9090" installer-port "
            - name: http-9090
              containerPort: 9090"
assert_has "the Service's name follows fullnameOverride" installer-port "
kind: Service
metadata:
  name: hd-installer
"
assert_has "installer.port moves the Service port and its targetPort to http-9090" installer-port "
      port: 9090
      targetPort: http-9090"
assert_has "the backend's URL follows the Service's name and port" installer-port \
  'value: "http://hd-installer:9090"'
assert_has "installer.port reaches the installer as INSTALLER_PORT, which it listens and probes on" installer-port "
            - name: INSTALLER_PORT
              value: \"9090\""

render installer-status "$INSTALLER_DIR/configmap.yaml"
assert_has "renders the status ConfigMap the Role names" installer-status "name: test-installer-status"
assert_lacks "the status ConfigMap renders no data, so an upgrade keeps what the installer wrote" installer-status '^data:'

echo
echo "hardened helper images"

BUSYBOX_IMAGE_DEFAULT="quay.io/duplocloud/dhi-busybox:1-debian13"
AWSCLI_IMAGE_DEFAULT="quay.io/duplocloud/dhi-awscli:2-debian13"
BACKEND_DEPLOYMENT=templates/backend/deployment.yaml
COLLECTOR_DEPLOYMENT=templates/collector/deployment.yaml
BEDROCK_JOB=templates/bedrock-subscription/job.yaml
COLLECTOR=(
  --set collector.enabled=true
  --set collector.product.instance=test
  --set collector.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/test
)

# assert_contains <label> <needle> <name> — a literal line fragment appears in the render
assert_contains() {
  if grep -qF -- "$2" "$RENDER_DIR/$3.yaml"; then pass "$1"; else fail "$1" "missing: $2"; fi
}
# assert_count <label> <needle> <expected> <name> — how many render lines contain the fragment
assert_count() {
  local n; n=$(grep -cF -- "$2" "$RENDER_DIR/$4.yaml" || true)
  if [ "$n" = "$3" ]; then pass "$1"; else fail "$1" "expected $3 lines with: $2" "found:    $n"; fi
}

render backend-default "$BACKEND_DEPLOYMENT"
assert_uses "backend wait runs on the hardened busybox" "$BUSYBOX_IMAGE_DEFAULT" backend-default
assert_not_uses "backend wait no longer pulls busybox:1.36" "busybox:1.36" backend-default
assert_contains "backend wait connects with nc -e (busybox nc has no -z)" "until nc -w 5 test-mongodb 27017 -e true; do" backend-default
assert_contains "backend wait runs as the hardened image's nonroot uid" "runAsUser: 65532" backend-default

render backend-digest "$BACKEND_DEPLOYMENT" --set busyboxImage.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000
assert_uses "busyboxImage.digest replaces the tag" \
  "quay.io/duplocloud/dhi-busybox@sha256:0000000000000000000000000000000000000000000000000000000000000000" backend-digest

render collector-incluster "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" "${BITNAMI[@]}"
assert_uses "collector wait runs on the hardened busybox" "$BUSYBOX_IMAGE_DEFAULT" collector-incluster
assert_not_uses "collector wait no longer pulls mongo:8.3.13" "mongo:8.3.13" collector-incluster
assert_contains "collector wait targets the Bitnami Service" "if nc -w 5 test-mongodb 27017 -e true; then" collector-incluster

render collector-selfhosted "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" "${SELF_HOSTED[@]}"
assert_contains "collector wait follows the self-hosted Service" "if nc -w 5 test-mongodb-selfhosted 27017 -e true; then" collector-selfhosted

render collector-external "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" --set mongodb.enabled=false --set mongodb.selfHosted.enabled=false
assert_not_uses "no collector wait for an external MongoDB" "$BUSYBOX_IMAGE_DEFAULT" collector-external
assert_count "no empty initContainers key for an external MongoDB" "initContainers:" 0 collector-external

render collector-nowait "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" --set collector.initContainer.enabled=false
assert_count "no empty initContainers key with collector.initContainer.enabled=false" "initContainers:" 0 collector-nowait

render bedrock-default "$BEDROCK_JOB"
assert_images "Bedrock job runs on the hardened AWS CLI and busybox" \
  "$AWSCLI_IMAGE_DEFAULT,$BUSYBOX_IMAGE_DEFAULT" bedrock-default
assert_contains "Bedrock script runs on the copied busybox shell" "- /shell/busybox" bedrock-default
assert_count "Bedrock containers are nonroot with nothing to escalate" "allowPrivilegeEscalation: false" 2 bedrock-default
assert_contains "Bedrock job keeps the completion message" 'echo "Bedrock subscription setup complete."' bedrock-default

# Charts before 0.2.25 defaulted bedrockSubscription.image to amazon/aws-cli:latest, and a release whose stored values
# carry every old default still pins it. That image is Amazon Linux, where the copied Debian 13 busybox cannot load its
# libc, so the hook failed every upgrade. The chart now ignores an Amazon Linux AWS CLI image.
render bedrock-legacy "$BEDROCK_JOB" \
  --set bedrockSubscription.image.repository=amazon/aws-cli --set bedrockSubscription.image.tag=latest
assert_images "a leftover amazon/aws-cli:latest runs on the hardened AWS CLI instead" \
  "$AWSCLI_IMAGE_DEFAULT,$BUSYBOX_IMAGE_DEFAULT" bedrock-legacy

render bedrock-legacy-ecr "$BEDROCK_JOB" \
  --set bedrockSubscription.image.repository=public.ecr.aws/aws-cli/aws-cli --set bedrockSubscription.image.tag=2.15.0 \
  --set bedrockSubscription.image.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000
assert_images "the ECR Public AWS CLI, even digest-pinned, runs on the hardened AWS CLI instead" \
  "$AWSCLI_IMAGE_DEFAULT,$BUSYBOX_IMAGE_DEFAULT" bedrock-legacy-ecr

# The match is on the image name, not the registry, so a mirror of the official image is caught too.
render bedrock-legacy-mirror "$BEDROCK_JOB" --set bedrockSubscription.image.repository=registry.example.test/Amazon/aws-cli
assert_images "a mirrored amazon/aws-cli, whatever its registry or case, runs on the hardened AWS CLI instead" \
  "$AWSCLI_IMAGE_DEFAULT,$BUSYBOX_IMAGE_DEFAULT" bedrock-legacy-mirror

render bedrock-mirror "$BEDROCK_JOB" --set bedrockSubscription.image.repository=registry.example.test/mirror/dhi-awscli
assert_images "a mirrored hardened AWS CLI is still honoured" \
  "$BUSYBOX_IMAGE_DEFAULT,registry.example.test/mirror/dhi-awscli:2-debian13" bedrock-mirror

render bedrock-custom "$BEDROCK_JOB" --set bedrockSubscription.image.repository=example.test/tools/aws-cli --set bedrockSubscription.image.tag=1.0
assert_images "an AWS CLI image under another name is still honoured" \
  "example.test/tools/aws-cli:1.0,$BUSYBOX_IMAGE_DEFAULT" bedrock-custom

# The helper repeats the chart default because a template cannot read the chart's own values.yaml; this is the check
# that keeps the two the same.
if [ "$(unique_images bedrock-default)" = "$(unique_images bedrock-legacy)" ]; then
  pass "the image substituted for amazon/aws-cli is the chart default"
else
  fail "the image substituted for amazon/aws-cli is the chart default" \
    "default render: $(unique_images bedrock-default)" "legacy render:  $(unique_images bedrock-legacy)"
fi

# render_notes <name> [extra helm --set args...] writes templates/NOTES.txt, rendered with those values, to
# $RENDER_DIR/<name>.yaml. helm template never prints NOTES and `helm install --dry-run` needs a cluster, so this renders
# it through tpl in a throwaway copy of the chart.
render_notes() {
  local name="$1" chart="$RENDER_DIR/notes-chart"
  shift
  if [ ! -d "$chart" ]; then
    mkdir "$chart"
    cp -R "$CHART_DIR/Chart.yaml" "$CHART_DIR/values.yaml" "$CHART_DIR/templates" "$CHART_DIR/charts" "$chart/"
    cp "$CHART_DIR/templates/NOTES.txt" "$chart/notes.txt"
    cat > "$chart/templates/zz-notes.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: notes
data:
  notes: |
    {{- tpl (.Files.Get "notes.txt") . | nindent 4 }}
EOF
  fi
  helm template test "$chart" "${BASE_ARGS[@]}" --show-only templates/zz-notes.yaml "$@" > "$RENDER_DIR/$name.yaml"
}

render_notes notes-default
assert_contains "NOTES render through the test copy" "1. Get the application status:" notes-default
assert_count "NOTES carry no AWS CLI image warning by default" "bedrockSubscription.image is set to" 0 notes-default

render_notes notes-legacy \
  --set bedrockSubscription.image.repository=amazon/aws-cli --set bedrockSubscription.image.tag=latest
assert_contains "NOTES warn that a leftover amazon/aws-cli:latest is ignored" \
  "WARNING: bedrockSubscription.image is set to amazon/aws-cli:latest" notes-legacy
assert_contains "NOTES name the image the job runs on instead" "$AWSCLI_IMAGE_DEFAULT" notes-legacy

render_notes notes-legacy-disabled --set bedrockSubscription.enabled=false \
  --set bedrockSubscription.image.repository=amazon/aws-cli --set bedrockSubscription.image.tag=latest
assert_count "NOTES stay quiet when the Bedrock job is off" "bedrockSubscription.image is set to" 0 notes-legacy-disabled

echo
echo "imagePullSecrets"

# Every first-party template that creates pods must carry .Values.imagePullSecrets, or that
# workload ImagePullBackOffs against a private registry. Optional components are switched on
# so each template actually renders something to assert on.
PULL_SECRET=my-registry-secret

# assert_pull_secret <template> <name> — the render lists $PULL_SECRET under imagePullSecrets
assert_pull_secret() {
  if grep -A1 '^[[:space:]]*imagePullSecrets:' "$RENDER_DIR/$2.yaml" \
    | grep -q "name: $PULL_SECRET"; then
    pass "$1 renders imagePullSecrets"
  else
    fail "$1 renders imagePullSecrets" "expected imagePullSecrets entry: $PULL_SECRET"
  fi
}

PULL_SECRET_ARGS=(
  --set "imagePullSecrets[0].name=$PULL_SECRET"
  "${COLLECTOR[@]}"
  --set bedrockSubscription.enabled=true
  --set coreMcp.enabled=true
  --set config.duploMasterUrl=https://example.test
  --set duploAgent.enabled=true
  --set helpdeskMcp.enabled=true
  --set installer.enabled=true
  --set slackBackend.enabled=true
  --set teamsBackend.enabled=true
  --set xterm.enabled=true
  --set mongodbBackup.enabled=true
)
POD_TEMPLATES=(
  templates/backend/deployment.yaml
  templates/bedrock-subscription/job.yaml
  templates/collector/deployment.yaml
  templates/core-mcp/deployment.yaml
  templates/duplo-agent/deployment.yaml
  templates/frontend/deployment.yaml
  templates/helpdesk-mcp/deployment.yaml
  templates/installer/statefulset.yaml
  templates/mongodb-backup/cronjob.yaml
  templates/slack-backend/deployment.yaml
  templates/teams-backend/deployment.yaml
  templates/xterm/deployment.yaml
)

for template in "${POD_TEMPLATES[@]}"; do
  name="pullsecret-$(basename "$(dirname "$template")")"
  render "$name" "$template" "${PULL_SECRET_ARGS[@]}"
  assert_pull_secret "$template" "$name"
done

# langfuse-proxy and the self-hosted mongodb StatefulSet each need their own set of required
# values to render, so they get separate renders rather than bloating the shared args.
# langfuse-stack pins its sub-chart fullnameOverrides to release "helpdesk", so this one
# can't go through render() (release "test").
helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" \
  --show-only templates/langfuse-proxy/deployment.yaml \
  --set "imagePullSecrets[0].name=$PULL_SECRET" \
  --set langfuse-stack.enabled=true \
  --set langfuse-stack.langfuse.nextauth.url=https://langfuse.example.test \
  --set langfuseProxy.hostname=langfuse.example.test \
  --set langfuseProxy.portalHost=https://example.test \
  --set langfuseProxy.embedding.frameAncestors=https://example.test \
  --set clickhouse.enabled=true \
  --set clickhouse.auth.password=ci-placeholder \
  > "$RENDER_DIR/pullsecret-langfuse-proxy.yaml"
assert_pull_secret templates/langfuse-proxy/deployment.yaml pullsecret-langfuse-proxy

render pullsecret-mongodb-selfhosted templates/mongodb/statefulset.yaml "${SELF_HOSTED[@]}" \
  --set "imagePullSecrets[0].name=$PULL_SECRET"
assert_pull_secret templates/mongodb/statefulset.yaml pullsecret-mongodb-selfhosted

# duploAgent.callbackBaseUrl overrides AGENT_CALLBACK_BASE_URL, which the agent also hands to
# skills as DUPLO_HOST, so it is limited to standalone installs and checked at render time.
AGENT_DEPLOYMENT=templates/duplo-agent/deployment.yaml
STANDALONE=(--set config.aiStudioIsMasterDisabled=true --set config.authFrontendBaseUrl=https://hd.example.test)
INTEGRATED=(--set config.aiStudioIsMasterDisabled=false --set config.duploMasterUrl=https://portal.example.test)

render callback-standalone "$AGENT_DEPLOYMENT" "${STANDALONE[@]}"
assert_has "callback: standalone defaults to authFrontendBaseUrl" callback-standalone '            - name: AGENT_CALLBACK_BASE_URL
              value: "https://hd.example.test"'

render callback-integrated "$AGENT_DEPLOYMENT" "${INTEGRATED[@]}"
assert_has "callback: integrated defaults to duploMasterUrl" callback-integrated '            - name: AGENT_CALLBACK_BASE_URL
              value: "https://portal.example.test"'

render callback-override "$AGENT_DEPLOYMENT" "${STANDALONE[@]}" \
  --set duploAgent.callbackBaseUrl=http://test-helpdesk-backend:60021/
assert_has "callback: the override wins, trailing / stripped" callback-override '            - name: AGENT_CALLBACK_BASE_URL
              value: "http://test-helpdesk-backend:60021"'
assert_count "callback: AGENT_CALLBACK_BASE_URL is set once" "name: AGENT_CALLBACK_BASE_URL" 1 callback-override

render_fails "callback: the override is refused on an integrated install" \
  "only supported when config.aiStudioIsMasterDisabled=true" "$AGENT_DEPLOYMENT" "${INTEGRATED[@]}" \
  --set duploAgent.callbackBaseUrl=http://test-helpdesk-backend:60021
render_fails "callback: the override needs an http(s) scheme" \
  "must start with http:// or https://" "$AGENT_DEPLOYMENT" "${STANDALONE[@]}" \
  --set duploAgent.callbackBaseUrl=test-helpdesk-backend:60021
render_fails "callback: the override and an extraEnv entry of the same name are refused together" \
  "not both" "$AGENT_DEPLOYMENT" "${STANDALONE[@]}" \
  --set duploAgent.callbackBaseUrl=http://test-helpdesk-backend:60021 \
  --set "duploAgent.extraEnv[0].name=AGENT_CALLBACK_BASE_URL" \
  --set "duploAgent.extraEnv[0].value=http://other:1"
render_fails "callback: an integrated install needs duploMasterUrl" \
  "config.duploMasterUrl is required" "$AGENT_DEPLOYMENT" --set config.aiStudioIsMasterDisabled=false

# dind serves docker on a unix socket in a shared emptyDir rather than on 127.0.0.1, because the
# egress sandbox gives each Bash command an empty network namespace with no route to the pod's
# loopback. A socket is reached through the filesystem, so dind works whether egress is enforced or not.
DIND_EGRESS=(--set duploAgent.enabled=true --set duploAgent.dind.enabled=true --set bootstrap.networkEgress.enabled=true)
render dind-egress "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}"
assert_count "dind: the agent and dind both get the socket as DOCKER_HOST" \
  'value: "unix:///var/run/dind/docker.sock"' 2 dind-egress
assert_contains "dind: dockerd listens only on the socket, group-owned by the agent's gid" \
  "exec dockerd --host=unix:///var/run/dind/docker.sock --group=1001" dind-egress
assert_lacks "dind: nothing listens on TCP" dind-egress 'host=tcp://|value: "tcp://'
assert_count "dind: both containers mount the socket directory" "mountPath: /var/run/dind" 2 dind-egress
assert_has "dind: the socket directory is an emptyDir" dind-egress '        - name: dind-socket
          emptyDir: {}'

render dind-no-persistence "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}" --set duploAgent.persistence.enabled=false
assert_count "dind: the agent mounts the socket even without persistence" "mountPath: /var/run/dind" 2 dind-no-persistence

render agent-default "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true
# One switch: the Global toggle, seeded by the backend. The agent's own env is a
# local-testing fallback the chart never sets.
assert_lacks "egress: the chart does not set the agent's local fallback" agent-default 'CCA_SANDBOX_NETWORK'
assert_contains "dind: on by default, on the socket" "exec dockerd --host=unix:///var/run/dind/docker.sock" agent-default
assert_has "egress: allowDefaults is off by default" agent-default '            - name: CCA_SANDBOX_ALLOW_DEFAULTS
              value: "0"'

render dind-off "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set duploAgent.dind.enabled=false
assert_lacks "dind off: no socket volume or DOCKER_HOST" dind-off 'dind-socket|DOCKER_HOST'

# The backend seeds the Global networkEgress.enabled setting from this value at startup when none
# is stored; after that the admin's toggle is the only switch.
render backend-egress-default "$BACKEND_DEPLOYMENT"
assert_has "egress: the backend seed is off by default" backend-egress-default '            - name: Bootstrap__NetworkEgress__Enabled
              value: "false"'
render backend-egress-on "$BACKEND_DEPLOYMENT" --set bootstrap.networkEgress.enabled=true
assert_has "egress: bootstrap.networkEgress.enabled seeds on" backend-egress-on '            - name: Bootstrap__NetworkEgress__Enabled
              value: "true"'
# duploAgent.networkEgress.enabled was removed. An install that set it to turn egress on would
# otherwise come up with egress off and nothing saying why, so it fails and names the new key.
render_fails "egress: a removed duploAgent.networkEgress.enabled=true fails the render" \
  "duploAgent.networkEgress.enabled has been removed" "$BACKEND_DEPLOYMENT" \
  --set duploAgent.networkEgress.enabled=true
render_fails "egress: a removed duploAgent.networkEgress.enabled fails on any agent-only render too" \
  "set bootstrap.networkEgress.enabled instead" "$AGENT_DEPLOYMENT" \
  --set duploAgent.enabled=true --set duploAgent.networkEgress.enabled=true
# false asked for what is now the default, so a values file still carrying it keeps rendering.
render backend-egress-legacy-off "$BACKEND_DEPLOYMENT" --set duploAgent.networkEgress.enabled=false
assert_has "egress: a removed duploAgent.networkEgress.enabled=false still renders" backend-egress-legacy-off '            - name: Bootstrap__NetworkEgress__Enabled
              value: "false"'
# The backend refuses to start on a seed that is not a bool, so the chart fails the render first.
render_fails "egress: a quoted bootstrap.networkEgress.enabled fails the render" \
  "bootstrap.networkEgress.enabled must be true or false" "$BACKEND_DEPLOYMENT" \
  --set-string bootstrap.networkEgress.enabled=true
render_fails "egress: a non-bool bootstrap.networkEgress.enabled fails the render" \
  "bootstrap.networkEgress.enabled must be true or false" "$BACKEND_DEPLOYMENT" \
  --set bootstrap.networkEgress.enabled=yes
render egress-seed-on "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set bootstrap.networkEgress.enabled=true
assert_lacks "egress: seeding on still leaves the agent env unset" egress-seed-on 'CCA_SANDBOX_NETWORK'
# The admin can switch egress on from the UI without a redeploy, so the operator's own policy must
# be in force whatever the seed says.
render egress-off-floor "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set bootstrap.networkEgress.enabled=false \
  --set "duploAgent.networkEgress.allowedDomains={grafana.example.com}" \
  --set "duploAgent.networkEgress.deniedDomains={evil.example.com}"
assert_has "egress off: the operator allow list still renders" egress-off-floor '            - name: CCA_SANDBOX_ALLOWED_DOMAINS
              value: "grafana.example.com"'
assert_has "egress off: the operator deny list still renders" egress-off-floor '            - name: CCA_SANDBOX_DENIED_DOMAINS
              value: "evil.example.com"'
# The Global toggle can switch egress on without a redeploy, so the agent container must carry an
# Unconfined seccomp profile whatever the kubelet default is (RuntimeDefault blocks pivot_root).
assert_has "egress off: the agent container still pins an Unconfined seccomp profile" egress-off-floor '            seccompProfile:
              type: Unconfined'

echo
echo "mongodb providers"

MONGODB_SECRET=templates/mongodb/secret.yaml
MONGODB_STATEFULSET=templates/mongodb/statefulset.yaml

# The Bitnami sub-chart is the default. No maxSurge, since the same value lands on a StatefulSet under useStatefulSet,
# where Helm 4 server-side apply refuses the field.
render mongo-provider-default "$MONGODB_WORKLOAD"
assert_has "the Bitnami sub-chart is the default, and stops the old pod as the new one starts" mongo-provider-default "
  strategy:
    rollingUpdate:
      maxUnavailable: 1
    type: RollingUpdate"
assert_contains "the default mounts the init scripts" "mountPath: /docker-entrypoint-initdb.d" mongo-provider-default
render mongo-initdb charts/mongodb/templates/initialization-configmap.yaml
assert_contains "a fresh volume is pinned to FCV 7.0" \
  'db.adminCommand({ setFeatureCompatibilityVersion: "7.0", confirm: true });' mongo-initdb
render_all mongo-default-all
assert_count "the default renders nothing of the self-hosted provider" "mongodb-selfhosted" 0 mongo-default-all

# The self-hosted StatefulSet on the hardened image, selected explicitly. No rootPassword, unlike SELF_HOSTED, so the
# generated-password path runs.
DHI=(
  --set mongodb.enabled=false
  --set mongodb.selfHosted.enabled=true
)

render mongo-selfhosted "$MONGODB_STATEFULSET" "${DHI[@]}"
assert_uses "selfHosted runs on the hardened image" \
  "quay.io/duplocloud/dhi-mongodb@sha256:e75a052ad0179726ff0e7cb340edc4cb1929006075a18cb740f020813af7fa78" mongo-selfhosted
assert_contains "the bootstrap refuses a volume that holds something other than a MongoDB data directory" \
  "refusing to initialise it" mongo-selfhosted
assert_count "no migration mount without a Bitnami workload to move" "name: migration" 0 mongo-selfhosted

# No rootPassword is set: the render generates one, and both Secrets carry the same value.
render mongo-secret-default "$MONGODB_SECRET" "${DHI[@]}"
self_pw=$(sed -n 's/^  MONGO_INITDB_ROOT_PASSWORD: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-secret-default.yaml")
compat_pw=$(sed -n 's/^  mongodb-root-password: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-secret-default.yaml")
if [ -n "$self_pw" ] && [ "$self_pw" = "$compat_pw" ]; then
  pass "a generated root password lands in both the self-hosted Secret and the <release>-mongodb Secret"
else
  fail "a generated root password lands in both the self-hosted Secret and the <release>-mongodb Secret" \
    "self-hosted: ${self_pw:-<empty>}" "compat:      ${compat_pw:-<empty>}"
fi

render mongo-secret-existing "$MONGODB_SECRET" "${DHI[@]}" --set mongodb.auth.existingSecret=helpdesk-mongodb
assert_count "mongodb.auth.existingSecret: no <release>-mongodb Secret is rendered over it" "mongodb-root-password:" 0 mongo-secret-existing

render_all mongo-no-migration "${DHI[@]}"
assert_count "helm template renders no migration hook (the Bitnami lookup is empty)" "mongodb-migrate-dump" 0 mongo-no-migration

assert_contains "the bootstrap stops on a second move instead of serving the earlier copy" \
  "a newer Bitnami dump is waiting" mongo-selfhosted

render mongo-services "templates/mongodb/service.yaml" "${DHI[@]}"
assert_count "the self-hosted pod answers under its own name and the Bitnami one" "app.kubernetes.io/component: mongodb-selfhosted" 4 mongo-services
assert_count "a <release>-mongodb Service keeps an existingSecret connection string working (test-mongodb and test-mongodb-selfhosted)" "  name: test-mongodb" 2 mongo-services

render_fails "both providers on is refused" "mutually exclusive" "$MONGODB_STATEFULSET" \
  --set mongodb.selfHosted.enabled=true
render_fails "an external MongoDB connection string with the self-hosted provider is refused" \
  "set mongodb.selfHosted.enabled=false" "$MONGODB_STATEFULSET" "${DHI[@]}" \
  --set secrets.existingSecret= --set secrets.mongoDbConnectionString=mongodb://external:27017/
render secrets-external-mongo templates/secret.yaml --set secrets.existingSecret= \
  --set secrets.mongoDbConnectionString=mongodb://external:27017/ --set mongodb.enabled=false
assert_contains "with no in-cluster provider the external connection string is used" \
  "MongoDB__ConnectionString: \"$(printf %s mongodb://external:27017/ | base64 | tr -d '\n')\"" secrets-external-mongo

# A long release name keeps the self-hosted names within the 52 characters a StatefulSet can have.
long_release=a-release-name-of-thirty-three-ch-plus-more
helm template "$long_release" "$CHART_DIR" "${BASE_ARGS[@]}" "${DHI[@]}" --show-only "$MONGODB_STATEFULSET" \
  > "$RENDER_DIR/mongo-long-release.yaml"
assert_contains "a 43-character release name keeps the self-hosted StatefulSet name to 52 characters" \
  "  name: a-release-name-of-thirty-three-ch-mongodb-selfhosted" mongo-long-release
echo
echo "tenant nodeSelector inheritance"

# Sub-charts cannot read the parent's top-level nodeSelector, only global. global.nodeSelector
# must reach every workload -- the sub-charts (ClickHouse, MongoDB, Langfuse web/worker and its
# postgresql/redis/s3) included -- or those pods can land on another tenant's isolated nodes.
# Released as "helpdesk": the langfuse-stack fullnameOverrides are pinned to that release name.
TENANT_SELECTOR="tenantname: duploservices-t1"
LANGFUSE=(
  --set clickhouse.enabled=true
  --set langfuse-stack.enabled=true
  --set langfuseProxy.hostname=langfuse.example.test
  --set langfuseProxy.portalHost=https://portal.example.test
  --set langfuse-stack.langfuse.nextauth.url=https://langfuse.example.test
)

# render_all <name> [extra helm args...] — full render unless the extra args add --show-only.
# Helm's stderr is kept: on a failed render it is printed (minus the known, harmless coalesce
# warning about s3.nodeSelector) before `set -e` aborts, so the cause is never silent.
render_all() {
  local name="$1"
  shift
  if ! helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LANGFUSE[@]}" "$@" \
    > "$RENDER_DIR/$name.yaml" 2> "$RENDER_DIR/$name.err"; then
    grep -v 'coalesce.go' "$RENDER_DIR/$name.err" >&2 || true
    return 1
  fi
}

render_all pinned-global --set global.nodeSelector.tenantname=duploservices-t1
workloads="$(grep -cE '^kind: (Deployment|StatefulSet|Job|CronJob)$' "$RENDER_DIR/pinned-global.yaml" || true)"
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-global.yaml" || true)"
if [ "$workloads" -gt 0 ] && [ "$pinned" = "$workloads" ]; then
  pass "global.nodeSelector reaches all $workloads workloads, sub-charts included"
else
  fail "global.nodeSelector reaches every workload" \
    "workloads: $workloads" "pinned:    $pinned"
fi

render_all unpinned
if grep -q "tenantname:" "$RENDER_DIR/unpinned.yaml"; then
  fail "no nodeSelector set leaves every workload unpinned" "found a tenantname selector"
else
  pass "no nodeSelector set leaves every workload unpinned"
fi

# expect_unpinned <description> <expected problem line> [extra helm --set args...]
# The isolation check must fail the render AND name the pod that misses the pin. Asserting on the
# message keeps an unrelated error (a typo in the flags) from passing as the check firing.
expect_unpinned() {
  local desc="$1" needle="$2"
  shift 2
  local out
  if out="$(helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LANGFUSE[@]}" "$@" 2>&1)"; then
    fail "$desc" "render succeeded"
  elif grep -q "would not get this release's node pinning" <<<"$out" && grep -qF -- "$needle" <<<"$out"; then
    pass "$desc"
  else
    fail "$desc" "expected: $needle" "got: $(grep -v coalesce <<<"$out" | head -3)"
  fi
}

# Sub-charts cannot read the top-level nodeSelector: setting only that pins this chart's pods and
# leaves every sub-chart free, MongoDB included (it is enabled by default).
expect_unpinned "top-level-only nodeSelector fails the render" \
  "mongodb.nodeSelector (missing tenantname: duploservices-t1)" \
  --set nodeSelector.tenantname=duploservices-t1
expect_unpinned "top-level-only nodeSelector names the Langfuse pods too" \
  "langfuse-stack.postgresql.primary.nodeSelector (missing tenantname: duploservices-t1)" \
  --set nodeSelector.tenantname=duploservices-t1

# A non-empty global.nodeSelector that lacks a top-level key would pin this chart's own pods
# to the tenant but leave every sub-chart free -- the check must still fire.
expect_unpinned "global.nodeSelector missing a top-level key fails the render" \
  "clickhouse.nodeSelector (missing tenantname: duploservices-t1)" \
  --set nodeSelector.tenantname=duploservices-t1 --set global.nodeSelector.os=linux

render_all pinned-both --set nodeSelector.tenantname=duploservices-t1 \
  --set global.nodeSelector.tenantname=duploservices-t1
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-both.yaml" || true)"
if [ "$pinned" = "$workloads" ]; then
  pass "top-level and global carrying the same keys renders every workload pinned"
else
  fail "top-level and global carrying the same keys renders every workload pinned" \
    "workloads: $workloads" "pinned:    $pinned"
fi

# An explicit sub-chart nodeSelector REPLACES the default that renders global.nodeSelector, it does
# not add to it. `{}` (full-dump values files carry one on every component) and a custom map that
# lacks the tenant key both drop the pin, so both must fail loudly.
expect_unpinned "an explicit empty sub-chart nodeSelector under global.nodeSelector fails the render" \
  "langfuse-stack.s3.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 \
  --set-json 'clickhouse.nodeSelector={}' --set-json 'langfuse-stack.s3.nodeSelector={}'
expect_unpinned "a custom clickhouse nodeSelector without the global pairs fails the render" \
  "clickhouse.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set 'clickhouse.nodeSelector.kubernetes\.io/os=linux'
expect_unpinned "a custom langfuse web nodeSelector without the global pairs fails the render" \
  "langfuse-stack.langfuse.web.pod.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 \
  --set 'langfuse-stack.langfuse.web.pod.nodeSelector.kubernetes\.io/os=linux'
expect_unpinned "a custom mongodb arbiter nodeSelector without the global pairs fails the render" \
  "mongodb.arbiter.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set mongodb.architecture=replicaset \
  --set mongodb.arbiter.nodeSelector.a=b
render_all pinned-custom-repeat --set global.nodeSelector.tenantname=duploservices-t1 \
  --set 'clickhouse.nodeSelector.kubernetes\.io/os=linux' --set clickhouse.nodeSelector.tenantname=duploservices-t1
pass "a custom sub-chart nodeSelector that repeats the global pairs renders"

# nfs-server inherits global.nodeSelector through the 1.8.0-duplocloud.1 fork (upstream passes
# nodeSelector through toYaml only), so a release pinned through global renders with no nfs key.
render_all pinned-nfs --set global.nodeSelector.tenantname=duploservices-t1 \
  --set nfs-server.enabled=true --set backend.persistence.storageClass=
if awk '/^kind: StatefulSet$/{k=1} /^  name: helpdesk-nfs-server$/{if(k)f=1} f&&/tenantname: duploservices-t1/{print; exit} /^---/{k=0;f=0}' \
  "$RENDER_DIR/pinned-nfs.yaml" | grep -q .; then
  pass "nfs-server inherits global.nodeSelector with no nfs-server.nodeSelector set"
else
  fail "nfs-server inherits global.nodeSelector with no nfs-server.nodeSelector set" "helpdesk-nfs-server is not pinned"
fi
expect_unpinned "a custom nfs-server nodeSelector without the global pairs fails the render" \
  "nfs-server.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 \
  --set nfs-server.enabled=true --set backend.persistence.storageClass= --set nfs-server.nodeSelector.a=b

# Pods that cannot inherit global.nodeSelector: the check asks for an explicit selector instead.
expect_unpinned "ClickHouse Keeper without its own nodeSelector fails a pinned render" \
  "clickhouse.keeper.nodeSelector (missing tenantname: duploservices-t1)" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set clickhouse.keeper.enabled=true
expect_unpinned "postgresql's password-update Job fails a pinned render" \
  "langfuse-stack.postgresql.passwordUpdateJob (missing tenantname: duploservices-t1) -- this Job has no nodeSelector setting" \
  --set global.nodeSelector.tenantname=duploservices-t1 --set langfuse-stack.postgresql.passwordUpdateJob.enabled=true

# Only pods that render are checked: with primary.replicaCount 0 valkey renders no primary, so its
# (full-dump) empty selector must not fail the render.
render_all pinned-no-redis-primary --set global.nodeSelector.tenantname=duploservices-t1 \
  --set langfuse-stack.redis.primary.replicaCount=0 --set-json 'langfuse-stack.redis.primary.nodeSelector={}'
pass "a sub-chart pod that does not render (redis primary, replicaCount 0) is not checked"

# A templated sub-chart selector is checked the way the sub-chart renders it: against its own values.
SUBCHART_TPL_VALUES="$RENDER_DIR/subchart-tpl-values.yaml"
cat > "$SUBCHART_TPL_VALUES" <<'VALUES'
langfuse-stack:
  postgresql:
    primary:
      nodeSelector: '{{ toYaml .Values.primary.extraNodeLabels }}'
      extraNodeLabels:
        tenantname: duploservices-t1
VALUES
render_all pinned-subchart-tpl --set global.nodeSelector.tenantname=duploservices-t1 -f "$SUBCHART_TPL_VALUES"
pass "a templated sub-chart nodeSelector that reads the sub-chart's own values renders"
expect_unpinned "a templated sub-chart nodeSelector that resolves to the wrong tenant fails the render" \
  "langfuse-stack.postgresql.primary.nodeSelector (missing tenantname: duploservices-t2)" \
  --set global.nodeSelector.tenantname=duploservices-t2 -f "$SUBCHART_TPL_VALUES"

render_all unpinned-explicit-empty --set-json 'clickhouse.nodeSelector={}' \
  --set-json 'langfuse-stack.s3.nodeSelector={}'
pass "explicit empty sub-chart nodeSelectors still render when nothing is pinned"

# Every optional pod the sub-charts can render, not just the default topology: replica-set MongoDB
# with arbiter, hidden member and backup CronJob; Keeper; postgresql read replicas and backup
# CronJob; valkey replicas; minio provisioning; nfs-server. global.nodeSelector must reach each
# one, so a pod added by a future sub-chart bump without the default fails here.
render_all pinned-full-topology --set global.nodeSelector.tenantname=duploservices-t1 \
  --set backend.persistence.storageClass= --set nfs-server.enabled=true \
  --set mongodb.architecture=replicaset --set mongodb.hidden.enabled=true --set mongodb.backup.enabled=true \
  --set clickhouse.keeper.enabled=true --set clickhouse.keeper.nodeSelector.tenantname=duploservices-t1 \
  --set langfuse-stack.postgresql.architecture=replication --set langfuse-stack.postgresql.backup.enabled=true \
  --set langfuse-stack.redis.architecture=replication --set langfuse-stack.s3.provisioning.enabled=true
full="$(grep -cE '^kind: (Deployment|StatefulSet|Job|CronJob)$' "$RENDER_DIR/pinned-full-topology.yaml" || true)"
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-full-topology.yaml" || true)"
missing=""
for name in mongodb-arbiter mongodb-hidden mongodb-mongodump clickhouse-keeper langfuse-stack-postgresql-read \
  langfuse-stack-postgresql-primary-pgdumpall langfuse-stack-redis-replicas langfuse-stack-s3-provisioning nfs-server; do
  grep -q "^  name: helpdesk-$name$" "$RENDER_DIR/pinned-full-topology.yaml" || missing="$missing $name"
done
if [ -n "$missing" ]; then
  fail "the full-topology render contains every optional pod" "not rendered:$missing"
elif [ "$full" -gt "$workloads" ] && [ "$pinned" = "$full" ]; then
  pass "global.nodeSelector reaches all $full workloads of the full topology, optional pods included"
else
  fail "global.nodeSelector reaches every workload of the full topology" \
    "workloads: $full" "pinned:    $pinned"
fi

# A null global.nodeSelector (`--set global.nodeSelector=null`, or `nodeSelector: ~`) is "nothing
# pinned", not a type error in every template.
render_all null-global --set global.nodeSelector=null
pass "a null global.nodeSelector renders"

echo
echo "Langfuse session search gate"

# Only Langfuse creates the traces/observations tables session search reads. With the bundled
# ClickHouse on for Audit Trail but no Langfuse, the backend used to get Enabled=true plus a
# connection string to the empty "langfuse" database, and the Sessions page returned 500.
# BASE_ARGS already sets secrets.existingSecret, which on its own also used to flip Enabled on.
# assert_contains / assert_lacks <label> <name> <fixed string>
assert_contains() {
  if grep -qF -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "expected to find: $3"; fi
}
assert_lacks() {
  if grep -qF -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "must not contain: $3"; else pass "$1"; fi
}

CLICKHOUSE_ONLY=(--set clickhouse.enabled=true)
render lf-off-cm templates/configmap.yaml "${CLICKHOUSE_ONLY[@]}"
render lf-off-chsecret templates/clickhouse-secret.yaml "${CLICKHOUSE_ONLY[@]}"
render lf-off-backend templates/backend/deployment.yaml "${CLICKHOUSE_ONLY[@]}"
assert_contains "ClickHouse without Langfuse: session search is disabled" lf-off-cm \
  'Langfuse__ClickHouse__Enabled: "false"'
assert_lacks "ClickHouse without Langfuse: no Langfuse connection string in the ClickHouse Secret" \
  lf-off-chsecret "Langfuse__ClickHouse__ConnectionString"
assert_contains "ClickHouse without Langfuse: the audit connection string is still there" \
  lf-off-chsecret "Audit__ClickHouse__ConnectionString"
assert_lacks "ClickHouse without Langfuse: the backend gets no Langfuse connection string" \
  lf-off-backend "Langfuse__ClickHouse__ConnectionString"

render_all lf-on-cm --show-only templates/configmap.yaml
render_all lf-on-chsecret --show-only templates/clickhouse-secret.yaml
render_all lf-on-backend --show-only templates/backend/deployment.yaml
assert_contains "Langfuse enabled: session search is enabled" lf-on-cm \
  'Langfuse__ClickHouse__Enabled: "true"'
assert_contains "Langfuse enabled: the ClickHouse Secret carries the Langfuse connection string" \
  lf-on-chsecret "Langfuse__ClickHouse__ConnectionString"
assert_contains "Langfuse enabled: the backend reads it from the ClickHouse Secret" \
  lf-on-backend "key: Langfuse__ClickHouse__ConnectionString"

# The removed external-Langfuse value must fail loudly, not be silently ignored. An explicit ''
# (values files that carry every chart key) must still render.
removed_msg="secrets.langfuseClickHouseConnectionString has been removed"
if out="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" \
  --set secrets.langfuseClickHouseConnectionString="Host=external;Database=langfuse" 2>&1)"; then
  fail "a set secrets.langfuseClickHouseConnectionString fails the render" "render succeeded"
elif grep -qF -- "$removed_msg" <<<"$out"; then
  pass "a set secrets.langfuseClickHouseConnectionString fails the render"
else
  fail "a set secrets.langfuseClickHouseConnectionString fails the render" \
    "expected: $removed_msg" "got: $(grep -v coalesce <<<"$out" | head -3)"
fi
render lf-removed-empty templates/configmap.yaml --set-string secrets.langfuseClickHouseConnectionString=
pass "an empty secrets.langfuseClickHouseConnectionString still renders"

# ---- Pairing audience, deny list and authority ----
# lookup returns nothing under `helm template`, so the generated random part is never asserted:
# only its shape (prefix, namespace, 32 chars) is.
echo
echo "pairing audience"

COLLECTOR_ARGS=(
  --set collector.enabled=true
  --set collector.product.instance=ci-instance
  --set collector.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/ci
  --set secrets.licensingToken=ci
)

# secret_audience <name> — decoded DuploCloud__PairingAudience from a rendered Secret
secret_audience() {
  sed -n 's/^[[:space:]]*DuploCloud__PairingAudience:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$RENDER_DIR/$1.yaml" | base64 -d
}

# assert_eq <label> <expected> <actual>
assert_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected: $2" "actual:   $3"; fi
}

# assert_match <label> <extended regex> <actual>
assert_match() {
  if printf '%s' "$3" | grep -Eq "$2"; then pass "$1"; else fail "$1" "expected to match: $2" "actual: $3"; fi
}

# Renders the chart-managed shared Secret, without BASE_ARGS' existingSecret placeholder.
render_secret() {
  local name="$1"
  shift
  helm template test "$CHART_DIR" --namespace default --set backend.persistence.storageClass=standard \
    --set secrets.licensingToken=ci --show-only templates/chart-managed-shared-secrets.yaml "$@" > "$RENDER_DIR/$name.yaml"
}

render_secret aud-default
assert_match "generates duplo-helpdesk-pairing:<namespace>:<32 chars> by default" \
  '^duplo-helpdesk-pairing:default:[A-Za-z0-9]{32}$' "$(secret_audience aud-default)"
assert_match "generated audience fits the control plane audience pattern" \
  '^[A-Za-z0-9._:/-]{1,200}$' "$(secret_audience aud-default)"

render_secret aud-ns -n my-ns
assert_match "uses the release namespace in the audience" \
  '^duplo-helpdesk-pairing:my-ns:[A-Za-z0-9]{32}$' "$(secret_audience aud-ns)"

render_secret aud-legacy --set collector.product.auth.audience=AiHelpDeskV2-app
assert_match "legacy AiHelpDeskV2-app is treated as unset (generates)" \
  '^duplo-helpdesk-pairing:default:[A-Za-z0-9]{32}$' "$(secret_audience aud-legacy)"

render_secret aud-empty --set collector.product.auth.audience=
assert_match "empty collector audience is treated as unset (generates)" \
  '^duplo-helpdesk-pairing:default:[A-Za-z0-9]{32}$' "$(secret_audience aud-empty)"

render_secret aud-explicit-collector --set collector.product.auth.audience=custom:tenant-a
assert_eq "honors an explicit non-legacy collector.product.auth.audience" \
  "custom:tenant-a" "$(secret_audience aud-explicit-collector)"

render_secret aud-explicit-secret --set secrets.duploCloudPairingAudience=explicit:value \
  --set collector.product.auth.audience=custom:tenant-a
assert_eq "secrets.duploCloudPairingAudience overrides everything" \
  "explicit:value" "$(secret_audience aud-explicit-secret)"

# secrets.existingSecret must NOT stop the audience being generated: it lives in the chart-managed shared Secret.
helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only templates/chart-managed-shared-secrets.yaml \
  > "$RENDER_DIR/aud-existing.yaml" 2>&1 || true
assert_match "secrets.existingSecret still generates the audience in the chart-managed shared Secret" \
  '^duplo-helpdesk-pairing:[a-z0-9-]+:[A-Za-z0-9]{32}$' "$(secret_audience aud-existing)"

# The key must not be required in (or rendered into) the operator's own Secret any more.
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" >/dev/null 2>&1; then
  pass "existingSecret without a DuploCloud__PairingAudience key renders"
else
  fail "existingSecret without a DuploCloud__PairingAudience key renders"
fi
helm template test "$CHART_DIR" --namespace default --set backend.persistence.storageClass=standard \
  --set secrets.licensingToken=ci --show-only templates/secret.yaml > "$RENDER_DIR/secret-main.yaml"
if grep -q 'DuploCloud__PairingAudience' "$RENDER_DIR/secret-main.yaml"; then
  fail "the main chart Secret no longer carries the pairing audience"
else
  pass "the main chart Secret no longer carries the pairing audience"
fi

render backend-dep templates/backend/deployment.yaml "${BASE_ARGS[@]}"
if tr -d ' \n' < "$RENDER_DIR/backend-dep.yaml" | grep -Fq 'name:DuploCloud__PairingAudiencevalueFrom:secretKeyRef:name:test-helpdesk-chart-managed-shared-secretskey:DuploCloud__PairingAudience'; then
  pass "backend reads the audience from the chart-managed shared Secret"
else
  fail "backend reads the audience from the chart-managed shared Secret"
fi

# A changed audience must roll both workloads: env from a secretKeyRef is only read at pod start.
for pair in backend:templates/backend/deployment.yaml collector:templates/collector/deployment.yaml; do
  w="${pair%%:*}"; f="${pair#*:}"
  render "roll-a-$w" "$f" "${COLLECTOR_ARGS[@]}" --set secrets.duploCloudPairingAudience=aud:one
  render "roll-b-$w" "$f" "${COLLECTOR_ARGS[@]}" --set secrets.duploCloudPairingAudience=aud:two
  ca=$(grep 'checksum/chart-managed-shared-secrets' "$RENDER_DIR/roll-a-$w.yaml" | head -1)
  cb=$(grep 'checksum/chart-managed-shared-secrets' "$RENDER_DIR/roll-b-$w.yaml" | head -1)
  if [ -n "$ca" ] && [ "$ca" != "$cb" ]; then pass "$w rolls when the pairing audience changes"; else fail "$w rolls when the pairing audience changes"; fi
done

render collector-cm templates/collector/configmap.yaml "${COLLECTOR_ARGS[@]}"
if grep -Fq 'audience: "{{env.HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE}}"' "$RENDER_DIR/collector-cm.yaml"; then
  pass "collector bootstrap renders the env template for the audience"
else
  fail "collector bootstrap renders the env template for the audience"
fi

render collector-cm-legacy templates/collector/configmap.yaml "${COLLECTOR_ARGS[@]}" \
  --set collector.product.auth.audience=AiHelpDeskV2-app
if grep -Fq 'AiHelpDeskV2-app' "$RENDER_DIR/collector-cm-legacy.yaml"; then
  fail "legacy audience never reaches the collector bootstrap"
else
  pass "legacy audience never reaches the collector bootstrap"
fi

render collector-dep templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}"
if tr -d ' \n' < "$RENDER_DIR/collector-dep.yaml" | grep -Fq 'name:HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCEvalueFrom:secretKeyRef:name:test-helpdesk-chart-managed-shared-secretskey:DuploCloud__PairingAudience'; then
  pass "collector deployment reads HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE from the chart-managed shared Secret"
else
  fail "collector deployment reads HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE from the chart-managed shared Secret"
fi

# ---- Hashing salt: handled like the pairing audience, in the chart-managed shared Secret ----
echo
echo "hashing salt"

# secret_salt <name> — decoded Hashing__Salt from a rendered Secret
secret_salt() {
  sed -n 's/^[[:space:]]*Hashing__Salt:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$RENDER_DIR/$1.yaml" | base64 -d
}

render_secret salt-default
assert_match "generates a 48 char alphanumeric salt by default" '^[A-Za-z0-9]{48}$' "$(secret_salt salt-default)"

render_secret salt-explicit --set secrets.hashingSalt=explicit-salt-value
assert_eq "secrets.hashingSalt wins" "explicit-salt-value" "$(secret_salt salt-explicit)"

# secrets.existingSecret must not stop the salt being generated, and must not require it in the operator's Secret.
helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only templates/chart-managed-shared-secrets.yaml \
  > "$RENDER_DIR/salt-existing.yaml" 2>&1 || true
assert_match "secrets.existingSecret still generates the salt in the chart-managed shared Secret" \
  '^[A-Za-z0-9]{48}$' "$(secret_salt salt-existing)"
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" >/dev/null 2>&1; then
  pass "existingSecret without a Hashing__Salt key renders (no lookup)"
else
  fail "existingSecret without a Hashing__Salt key renders (no lookup)"
fi

if grep -q 'Hashing__Salt' "$RENDER_DIR/secret-main.yaml"; then
  fail "the main chart Secret does not carry the salt"
else
  pass "the main chart Secret does not carry the salt"
fi

if tr -d ' \n' < "$RENDER_DIR/backend-dep.yaml" | grep -Fq 'name:Hashing__SaltvalueFrom:secretKeyRef:name:test-helpdesk-chart-managed-shared-secretskey:Hashing__Salt'; then
  pass "backend reads the salt from the chart-managed shared Secret"
else
  fail "backend reads the salt from the chart-managed shared Secret"
fi

render salt-roll-a templates/backend/deployment.yaml "${BASE_ARGS[@]}" --set secrets.hashingSalt=salt-one
render salt-roll-b templates/backend/deployment.yaml "${BASE_ARGS[@]}" --set secrets.hashingSalt=salt-two
ca=$(grep 'checksum/chart-managed-shared-secrets' "$RENDER_DIR/salt-roll-a.yaml" | head -1)
cb=$(grep 'checksum/chart-managed-shared-secrets' "$RENDER_DIR/salt-roll-b.yaml" | head -1)
if [ -n "$ca" ] && [ "$ca" != "$cb" ]; then pass "backend rolls when the salt changes"; else fail "backend rolls when the salt changes"; fi

if grep -q 'Hashing__Salt' "$RENDER_DIR/collector-dep.yaml"; then
  fail "the collector is not wired to the salt"
else
  pass "the collector is not wired to the salt"
fi

echo "collector credentials"

# cred_cm / cred_dep <name> [extra helm args...] — the collector bootstrap ConfigMap / Deployment
cred_cm() { local name="$1"; shift; render "$name" templates/collector/configmap.yaml "${COLLECTOR_ARGS[@]}" "$@"; }
cred_dep() { local name="$1"; shift; render "$name" templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" "$@"; }
# assert_has / assert_lacks <label> <name> <fixed string> — the rendered file does / does not contain it
assert_has() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "missing: $3"; fi; }
assert_lacks() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "unexpected: $3"; else pass "$1"; fi; }
# assert_render_fails <label> <expected message fragment> [extra helm args...]
assert_render_fails() {
  local label="$1" fragment="$2" output
  shift 2
  if output="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${COLLECTOR_ARGS[@]}" "$@" 2>&1)"; then
    fail "$label" "render succeeded, expected a failure"
  elif printf '%s' "$output" | grep -Fq -- "$fragment"; then
    pass "$label"
  else
    fail "$label" "failure did not mention: $fragment"
  fi
}

# Credentials are declared the way the bootstrap config does, so they go in through a values file.
CRED_VALUES="$RENDER_DIR/credentials-values.yaml"
cat > "$CRED_VALUES" <<'YAML'
collector:
  auth:
    enabled: true
    credentials:
      - type: license
        token: "{{env.COLLECTOR_LICENSE_TOKEN}}"
      - type: cloud
        mode: auto
YAML
FILE_VALUES="$RENDER_DIR/credentials-file-values.yaml"
cat > "$FILE_VALUES" <<'YAML'
collector:
  auth:
    enabled: true
    credentials:
      - type: license
        tokenFile: /var/run/secrets/duplo/license/token
  extraVolumes:
    - name: license-token
      secret:
        secretName: my-license
  extraVolumeMounts:
    - name: license-token
      mountPath: /var/run/secrets/duplo/license
      readOnly: true
YAML

cred_cm cred-default
assert_lacks "collector.auth is off by default: the bootstrap has no credentials block" cred-default 'credentials:'
cred_dep cred-default-dep
assert_lacks "by default the collector deployment mounts no extra volume" cred-default-dep 'license-token'

cred_cm cred-off -f "$CRED_VALUES" --set collector.auth.enabled=false
assert_lacks "credentials listed but enabled=false renders no block" cred-off 'credentials:'

cred_cm cred-env -f "$CRED_VALUES"
# toYaml single-quotes the value and sorts keys; both are plain YAML the collector reads the same way.
assert_has "credentials render as declared: the license entry" cred-env "token: '{{env.COLLECTOR_LICENSE_TOKEN}}'"

assert_has "credentials render as declared: the cloud entry" cred-env 'mode: auto'
cred_dep cred-env-dep -f "$CRED_VALUES" --set 'collector.extraEnv[0].name=COLLECTOR_LICENSE_TOKEN' --set 'collector.extraEnv[0].value=x'
assert_has "the token env var is supplied through extraEnv" cred-env-dep 'name: COLLECTOR_LICENSE_TOKEN'

cred_cm cred-file -f "$FILE_VALUES"
assert_has "a tokenFile credential renders as declared" cred-file 'tokenFile: /var/run/secrets/duplo/license/token'
assert_lacks "a file-only list renders no cloud entry" cred-file 'type: cloud'
cred_dep cred-file-dep -f "$FILE_VALUES"
assert_has "extraVolumes reaches the collector pod" cred-file-dep 'secretName: my-license'
assert_has "extraVolumeMounts reaches the collector container" cred-file-dep 'mountPath: /var/run/secrets/duplo/license'

assert_render_fails "auth enabled with no credentials is refused" \
  'needs collector.auth.credentials' \
  --set collector.auth.enabled=true

assert_render_fails "a literal collector token is refused" \
  'collector.auth.credentials[0].token is a literal value' \
  --set collector.auth.enabled=true \
  --set 'collector.auth.credentials[0].type=license' \
  --set 'collector.auth.credentials[0].token=abc123'
assert_render_fails "the literal token check names the offending entry index" \
  'collector.auth.credentials[1].token' \
  --set collector.auth.enabled=true \
  --set 'collector.auth.credentials[0].type=cloud' \
  --set 'collector.auth.credentials[1].type=license' \
  --set 'collector.auth.credentials[1].token=abc123'
# An env placeholder, a tokenFile and a cloud entry already render in the cases above; this
# pins the guard itself against refusing them.
cred_cm cred-env-guard -f "$CRED_VALUES"
assert_has "the literal token check lets an env placeholder and a cloud entry through" cred-env-guard 'type: cloud'
cred_cm cred-file-guard -f "$FILE_VALUES"
assert_has "the literal token check lets a tokenFile through" cred-file-guard 'tokenFile:'

echo "deny list and authority"

render cfg-default templates/configmap.yaml
for i_col in "0:Payload" "1:AdditionalHeaders" "2:QueryString"; do
  if grep -Fq "Analytics__Streams__audit-api-usage__DeniedColumns__${i_col%%:*}: \"${i_col#*:}\"" "$RENDER_DIR/cfg-default.yaml"; then
    pass "default deny list renders index ${i_col%%:*} (${i_col#*:})"
  else
    fail "default deny list renders index ${i_col%%:*} (${i_col#*:})"
  fi
done
if grep -Fq 'DeniedColumns__3' "$RENDER_DIR/cfg-default.yaml"; then
  fail "default deny list has exactly three entries"
else
  pass "default deny list has exactly three entries"
fi
if grep -Fq 'DuploCloud__Authority: "https://controlplane.prod-apps.duplocloud.net"' "$RENDER_DIR/cfg-default.yaml"; then
  pass "authority is the control plane URL without the trailing slash"
else
  fail "authority is the control plane URL without the trailing slash"
fi

render cfg-override templates/configmap.yaml \
  --set 'analytics.deniedColumns={Payload,Foo}' --set collector.controlPlaneUrl=https://cp.example.test//
if grep -Fq '__DeniedColumns__1: "Foo"' "$RENDER_DIR/cfg-override.yaml" \
  && ! grep -Fq 'DeniedColumns__2' "$RENDER_DIR/cfg-override.yaml" \
  && ! grep -Fq 'AdditionalHeaders' "$RENDER_DIR/cfg-override.yaml"; then
  pass "analytics.deniedColumns override replaces the whole list"
else
  fail "analytics.deniedColumns override replaces the whole list"
fi
if grep -Fq 'DuploCloud__Authority: "https://cp.example.test"' "$RENDER_DIR/cfg-override.yaml"; then
  pass "authority trims every trailing slash"
else
  fail "authority trims every trailing slash"
fi

# A blank list item is a YAML null; `quote` skips nil, which would render a key with no value and
# make the API server reject the ConfigMap (data values must be strings).
render cfg-blank-denied templates/configmap.yaml \
  --set 'analytics.deniedColumns[0]=Payload' --set 'analytics.deniedColumns[1]=null' --set 'analytics.deniedColumns[2]=QueryString'
if grep -Fq '__DeniedColumns__1: ""' "$RENDER_DIR/cfg-blank-denied.yaml" \
  && ! grep -Eq '__DeniedColumns__[0-9]+:[[:space:]]*$' "$RENDER_DIR/cfg-blank-denied.yaml"; then
  pass "a blank analytics.deniedColumns entry renders an empty string, not a null"
else
  fail "a blank analytics.deniedColumns entry renders an empty string, not a null"
fi

echo "custom CA bundle (global.customCA)"

# A syntactically PEM-shaped placeholder: the chart only checks for the BEGIN marker, never parses it.
CA_PEM_FILE="$RENDER_DIR/custom-ca.pem"
printf -- '-----BEGIN CERTIFICATE-----\nMIIBci1jYS10ZXN0LXBsYWNlaG9sZGVy\n-----END CERTIFICATE-----\n' > "$CA_PEM_FILE"
CA_INLINE=(--set global.customCA.enabled=true --set-file "global.customCA.pem=$CA_PEM_FILE")
CA_BUNDLE='value: "/etc/ssl/custom-ca/ca-bundle.crt"'

render ca-off-backend templates/backend/deployment.yaml
render ca-off-mcp templates/helpdesk-mcp/deployment.yaml
assert_lacks "disabled: backend gets no CA init container" ca-off-backend 'custom-ca-bundle'
assert_lacks "disabled: backend gets no SSL_CERT_FILE" ca-off-backend 'SSL_CERT_FILE'
assert_lacks "disabled: helpdesk-mcp gets no volumes" ca-off-mcp 'volumes:'

for spec in "backend:templates/backend/deployment.yaml" \
            "duplo-agent:templates/duplo-agent/deployment.yaml" \
            "helpdesk-mcp:templates/helpdesk-mcp/deployment.yaml"; do
  comp="${spec%%:*}"
  render "ca-inline-$comp" "${spec#*:}" "${CA_INLINE[@]}"
  assert_has "inline: $comp runs the custom-ca-bundle init container" "ca-inline-$comp" '- name: custom-ca-bundle'
  assert_has "inline: $comp mounts the combined bundle" "ca-inline-$comp" 'mountPath: /etc/ssl/custom-ca'
  for var in SSL_CERT_FILE REQUESTS_CA_BUNDLE CURL_CA_BUNDLE GIT_SSL_CAINFO NODE_EXTRA_CA_CERTS; do
    if grep -A1 -F -- "- name: $var" "$RENDER_DIR/ca-inline-$comp.yaml" | grep -Fq -- "$CA_BUNDLE"; then
      pass "inline: $comp sets $var to the combined bundle"
    else
      fail "inline: $comp sets $var to the combined bundle"
    fi
  done
  assert_has "inline: $comp reads the chart-managed ConfigMap" "ca-inline-$comp" 'name: test-helpdesk-custom-ca'
  assert_has "inline: $comp rolls when the PEM changes" "ca-inline-$comp" 'checksum/custom-ca:'
done

render ca-inline-cm templates/custom-ca-configmap.yaml "${CA_INLINE[@]}"
assert_has "inline: the chart creates the CA ConfigMap under global.customCA.key" ca-inline-cm '  ca.crt: |'
assert_has "inline: the ConfigMap carries the PEM" ca-inline-cm 'MIIBci1jYS10ZXN0LXBsYWNlaG9sZGVy'

# The backend's wait-for-mongo / wait-for-external-db init container must share one initContainers key with
# the CA init container; a second key would silently drop one of them.
for db in "in-cluster mongo:" "external db:--set mongodb.enabled=false --set backend.initContainer.enabled=true"; do
  label="${db%%:*}"; read -r -a db_args <<< "${db#*:}"
  render ca-backend-init templates/backend/deployment.yaml "${CA_INLINE[@]}" ${db_args[@]+"${db_args[@]}"}
  if [ "$(grep -c 'initContainers:' "$RENDER_DIR/ca-backend-init.yaml")" = 1 ] \
    && grep -Fq -- '- name: custom-ca-bundle' "$RENDER_DIR/ca-backend-init.yaml" \
    && grep -Eq -- '- name: wait-for-(mongo|external-db)$' "$RENDER_DIR/ca-backend-init.yaml"; then
    pass "inline ($label): backend keeps its DB wait and the CA init container under one initContainers key"
  else
    fail "inline ($label): backend keeps its DB wait and the CA init container under one initContainers key"
  fi
done

render ca-backend-nopvc templates/backend/deployment.yaml "${CA_INLINE[@]}" --set backend.persistence.enabled=false
assert_has "inline: backend without persistence still gets the CA volume" ca-backend-nopvc '- name: custom-ca-source'
assert_lacks "inline: backend without persistence renders no PVC volume" ca-backend-nopvc 'backend-storage'

render ca-collector templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" "${CA_INLINE[@]}"
assert_has "inline: collector runs the CA init container" ca-collector '- name: custom-ca-bundle'
assert_has "inline: collector keeps its bootstrap mount" ca-collector 'mountPath: /mnt/bootstrap-config/'
render ca-core-mcp templates/core-mcp/deployment.yaml "${CA_INLINE[@]}" \
  --set coreMcp.enabled=true --set config.duploMasterUrl=https://master.example.test
assert_has "inline: core-mcp runs the CA init container" ca-core-mcp '- name: custom-ca-bundle'
render ca-slack templates/slack-backend/deployment.yaml "${CA_INLINE[@]}" --set slackBackend.enabled=true
assert_has "inline: slack-backend sets NODE_EXTRA_CA_CERTS" ca-slack '- name: NODE_EXTRA_CA_CERTS'
render ca-teams templates/teams-backend/deployment.yaml "${CA_INLINE[@]}" --set teamsBackend.enabled=true
assert_has "inline: teams-backend sets NODE_EXTRA_CA_CERTS" ca-teams '- name: NODE_EXTRA_CA_CERTS'

render ca-secret templates/helpdesk-mcp/deployment.yaml --set global.customCA.enabled=true \
  --set global.customCA.existingSecret=corp-ca --set global.customCA.key=tls.crt
assert_has "existingSecret: mounts the named Secret" ca-secret 'secretName: corp-ca'
assert_has "existingSecret: reads global.customCA.key" ca-secret '- key: tls.crt'
assert_lacks "existingSecret: no checksum annotation (the chart does not own the Secret)" ca-secret 'checksum/custom-ca'
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --set global.customCA.enabled=true \
     --set global.customCA.existingConfigMap=corp-ca | grep -Fq 'name: test-helpdesk-custom-ca'; then
  fail "existingConfigMap: the chart creates no CA ConfigMap of its own"
else
  pass "existingConfigMap: the chart creates no CA ConfigMap of its own"
fi

render ca-excluded templates/helpdesk-mcp/deployment.yaml "${CA_INLINE[@]}" \
  --set 'global.customCA.excludeComponents={helpdeskMcp}'
render ca-excluded-backend templates/backend/deployment.yaml "${CA_INLINE[@]}" \
  --set 'global.customCA.excludeComponents={helpdeskMcp}'
assert_lacks "excludeComponents: helpdesk-mcp opted out" ca-excluded 'custom-ca-bundle'
assert_has "excludeComponents: backend still gets the bundle" ca-excluded-backend '- name: custom-ca-bundle'

assert_render_fails "enabled with no CA source fails the render" 'needs exactly one of' \
  --set global.customCA.enabled=true
assert_render_fails "enabled with two CA sources fails the render" 'needs exactly one of' \
  --set global.customCA.enabled=true --set global.customCA.existingSecret=a --set global.customCA.existingConfigMap=b
assert_render_fails "inline PEM without a certificate fails the render" 'must contain one or more PEM certificates' \
  --set global.customCA.enabled=true --set global.customCA.pem=not-a-cert
assert_render_fails "a misspelled excludeComponents entry fails the render" 'unknown component "slack-backend"' \
  --set global.customCA.enabled=true --set global.customCA.existingConfigMap=corp-ca \
  --set 'global.customCA.excludeComponents={slack-backend}'

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
