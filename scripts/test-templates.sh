#!/usr/bin/env bash
# Renders the chart with helm and asserts on the rendered objects, so a values or template
# regression fails in CI instead of in a customer cluster. Uses `helm template --show-only`
# plus plain grep on purpose: no yq/PyYAML dependency, so it runs anywhere helm does.
#
# Usage: ./scripts/test-templates.sh
set -euo pipefail
# Ensure helm template always uses "default" namespace so assertions on namespace: fields
# are stable regardless of HELM_NAMESPACE set in the caller's environment.
export HELM_NAMESPACE=default

CHART_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Same placeholders the CI lint/template steps use, so required values don't fail the render.
BASE_ARGS=(
  --set secrets.existingSecret=ci-placeholder-secret
  --set backend.persistence.storageClass=standard
)

# The image the mongodump CronJob must default to. Multi-arch (linux/amd64 + linux/arm64),
# unlike the Bitnami sub-chart image, which is amd64-only and cannot be pulled on Graviton nodes.
BACKUP_IMAGE_DEFAULT="quay.io/duplocloud/mongodb:7.0.14-p1"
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

# The default provider is the hardened self-hosted one, so the default backup runs its tools image (DUPLOAI-4789).
HARDENED_TOOLS_IMAGE="quay.io/duplocloud/dhi-mongodb@sha256:a51179ea35275ef04c3ad956b6a04c51e0673d759287d0225d65bb09828e5e9a"

render backup-default "$BACKUP_CRONJOB"
assert_images "defaults to the hardened tools image" "$HARDENED_TOOLS_IMAGE" backup-default

render backup-override "$BACKUP_CRONJOB" --set mongodbBackup.image.tag=7.0.20
assert_images "honours a mongodbBackup.image override" \
  "quay.io/duplocloud/mongodb:7.0.20" backup-override

# The Bitnami sub-chart is no longer the default provider. These cases select it explicitly.
BITNAMI=(
  --set mongodb.enabled=true
  --set mongodb.selfHosted.enabled=false
)

render backup-bitnami-default "$BACKUP_CRONJOB" "${BITNAMI[@]}"
assert_images "Bitnami: defaults to the multi-arch image" "$BACKUP_IMAGE_DEFAULT" backup-bitnami-default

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
assert_images "selfHosted: defaults to the provider's tools image" \
  "$HARDENED_TOOLS_IMAGE" selfhosted-default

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

render selfhosted-upstream-default "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=false \
  --set mongodb.selfHosted.image.repository=example.test/selfhosted-mongo \
  --set mongodb.selfHosted.image.tag=9.9.9
assert_images "selfHosted: the default backup follows the selfHosted provider image" \
  "example.test/selfhosted-mongo:9.9.9" selfhosted-upstream-default

# mongodb.selfHosted.hardened is on by default and swaps in the Docker Hardened Images tags, which
# exist for linux/amd64 only. A backup on their tools image must carry the amd64 node requirement;
# a pinned multi-arch backup image must not. The cases set the flag explicitly so they still say
# what they test if the default moves again.
render selfhosted-hardened-inherit "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=true \
  --set mongodbBackup.image=null
assert_images "selfHosted hardened: image=null runs on the hardened tools image" \
  "$HARDENED_TOOLS_IMAGE" selfhosted-hardened-inherit
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-inherit.yaml"; then
  pass "selfHosted hardened: the tools-image backup requires amd64 nodes"
else
  fail "selfHosted hardened: the tools-image backup requires amd64 nodes" "no kubernetes.io/arch requirement in the render"
fi

render selfhosted-hardened-default "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" --set mongodb.selfHosted.hardened=true
assert_images "selfHosted hardened: the backup defaults to the hardened tools image" \
  "$HARDENED_TOOLS_IMAGE" selfhosted-hardened-default
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-default.yaml"; then
  pass "selfHosted hardened: the default backup requires amd64 nodes"
else
  fail "selfHosted hardened: the default backup requires amd64 nodes" "no kubernetes.io/arch requirement in the render"
fi

render selfhosted-hardened-pinned "$BACKUP_CRONJOB" "${SELF_HOSTED[@]}" \
  --set mongodb.selfHosted.hardened=true \
  --set mongodbBackup.image.tag=7.0.14-p1
assert_images "selfHosted hardened: a pinned tag runs the multi-arch image" \
  "$BACKUP_IMAGE_DEFAULT" selfhosted-hardened-pinned
if grep -q 'key: kubernetes.io/arch' "$RENDER_DIR/selfhosted-hardened-pinned.yaml"; then
  fail "selfHosted hardened: a pinned multi-arch backup is not pinned to amd64" "found a kubernetes.io/arch requirement"
else
  pass "selfHosted hardened: a pinned multi-arch backup is not pinned to amd64"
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
  quay.io/duplocloud/duplo-ai-installer:*) pass "runs the duplo-ai-installer image" ;;
  *) fail "runs the duplo-ai-installer image" "images found: $(unique_images installer-statefulset)" ;;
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
  assert_has "a blank installer.$key still renders $env from the selected console" installer-endpoints-blank "- name: $env
              value: \"$default\""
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

# Exercise root-only placement for the installer without the bundled dependency.
render installer-placed "$INSTALLER_DIR/statefulset.yaml" \
  --set clickhouse.enabled=false \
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
            - name: Licensing__TrustDevLicenseServer
              value: \"false\"
          livenessProbe:"
render installer-backend-extra templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=EXTRA' --set 'backend.extraEnv[0].value=on-call'
assert_has "backend.extraEnv follows Extensions__InstallerUrl" installer-backend-extra "
            - name: Extensions__InstallerUrl
              value: \"http://test-helpdesk-installer:8080\"
            - name: Licensing__ConsoleUrl
              value: \"https://console.duplocloud.com\"
            - name: Licensing__TrustDevLicenseServer
              value: \"false\"
            - name: EXTRA
              value: on-call
"
DEV_CONSOLE=https://dev-console.prod-apps.duplocloud.net
DEV_OVERRIDE=(
  --set "installer.licenseServerUrl=$DEV_CONSOLE"
  --set installer.urlRouteUrl=https://override-route.example/urls
  --set installer.channelsBaseUrl=https://override-cdn.example
  --set installer.channelsBucket=override-bucket
)
render installer-console-follow templates/backend/deployment.yaml "${DEV_OVERRIDE[@]}"
assert_has "the backend follows a full installer console override when extraEnv sets no console URL" installer-console-follow "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE\""
render installer-console-follow-sts "$INSTALLER_DIR/statefulset.yaml" "${DEV_OVERRIDE[@]}"
assert_has "the installer follows the same full installer console override" installer-console-follow-sts "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE\""
render installer-console-match templates/backend/deployment.yaml "${DEV_OVERRIDE[@]}" \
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
            - name: Licensing__TrustDevLicenseServer
              value: \"false\"
            - name: EXTRA
              value: on-call"
render installer-console-match-sts "$INSTALLER_DIR/statefulset.yaml" "${DEV_OVERRIDE[@]}" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
assert_has "the installer gets that same console URL" installer-console-match-sts "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE\""
render_fails "a different Licensing__ConsoleUrl and selected console fails the render" \
  "Licensing__ConsoleUrl" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
render_fails "the installer template fails on that same split" \
  "Licensing__ConsoleUrl" "$INSTALLER_DIR/statefulset.yaml" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
render installer-console-case templates/backend/deployment.yaml "${DEV_OVERRIDE[@]}" \
  --set 'backend.extraEnv[0].name=licensing__consoleurl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
assert_has "another spelling of Licensing__ConsoleUrl is still the one canonical entry" installer-console-case "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE\""
assert_lacks "that spelling is not a second env entry" installer-console-case 'name: licensing__consoleurl'
render_fails "another spelling with a different URL fails the render" \
  "Licensing__ConsoleUrl" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=licensing__consoleurl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
render_fails "two Licensing__ConsoleUrl values fail the render" \
  "more than once" templates/backend/deployment.yaml "${DEV_OVERRIDE[@]}" \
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

echo
echo "MongoDB connection string: no workload extraEnv may override it"
# The connection string lives in the release Secret (MongoDB__ConnectionString). An extraEnv entry with that name
# overrides it for one workload only (explicit env beats envFrom), so that workload reads a different database than
# every other one, with no error. The guard sends the operator to the supported values instead.
EXTERNAL_URI="mongodb://user:pw@docdb.example:27017/?tls=true"
for workload in backend collector coreMcp duploAgent helpdeskMcp installer langfuseProxy; do
  render_fails "$workload.extraEnv cannot set MongoDB__ConnectionString" \
    "$workload.extraEnv sets MongoDB__ConnectionString" templates/backend/deployment.yaml \
    --set "$workload.extraEnv[0].name=MongoDB__ConnectionString" --set "$workload.extraEnv[0].value=$EXTERNAL_URI"
done
render_fails "backend.extraEnv cannot set HELPDESK_MONGO_CONNECTION_STRING" \
  "backend.extraEnv sets HELPDESK_MONGO_CONNECTION_STRING" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=HELPDESK_MONGO_CONNECTION_STRING' --set "backend.extraEnv[0].value=$EXTERNAL_URI"
render_fails "another spelling of MongoDB__ConnectionString is refused too (config keys are case-insensitive)" \
  "backend.extraEnv sets mongodb__connectionstring" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=mongodb__connectionstring' --set "backend.extraEnv[0].value=$EXTERNAL_URI"
render_fails "a valueFrom entry is refused too, not only a literal value" \
  "backend.extraEnv sets MongoDB__ConnectionString" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=MongoDB__ConnectionString' \
  --set 'backend.extraEnv[0].valueFrom.secretKeyRef.name=docdb' --set 'backend.extraEnv[0].valueFrom.secretKeyRef.key=uri'
render_fails "the error names the supported values" \
  "secrets.mongoDbConnectionString" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=MongoDB__ConnectionString' --set "backend.extraEnv[0].value=$EXTERNAL_URI"
render_fails "the error says self-hosted must be turned off too" \
  "mongodb.selfHosted.enabled=false" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=MongoDB__ConnectionString' --set "backend.extraEnv[0].value=$EXTERNAL_URI"
render mongo-extraenv-other templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=MongoDB__DatabaseName' --set 'backend.extraEnv[0].value=custom-db'
assert_has "other MongoDB__ settings still pass through extraEnv" mongo-extraenv-other "
            - name: MongoDB__DatabaseName
              value: custom-db"
render mongo-external-supported templates/secret.yaml --set secrets.existingSecret= \
  --set mongodb.selfHosted.enabled=false --set "secrets.mongoDbConnectionString=$EXTERNAL_URI"
uri="$(sed -n 's/^  MongoDB__ConnectionString: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-external-supported.yaml" | base64 -d)"
if [ "$uri" = "$EXTERNAL_URI" ]; then
  pass "the supported route puts the external string in the release Secret, which every workload reads"
else
  fail "the supported route puts the external string in the release Secret, which every workload reads" "actual: ${uri:-<empty>}"
fi
render_fails "installer.enabled=false still refuses a mismatched extraEnv console URL" \
  "Licensing__ConsoleUrl" templates/backend/deployment.yaml --set installer.enabled=false \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE"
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

echo
echo "License console switch"
PROD_CONSOLE_URL=https://console.duplocloud.com
PROD_ROUTE_URL=https://results.prod-apps.duplocloud.net/urls
PROD_CHANNELS_URL=https://channels.prod-apps.duplocloud.net
PROD_CHANNELS_BUCKET=duplo-helpdesk-channels
DEV_CONSOLE_URL=https://console.dev.example
DEV_ROUTE_URL=https://route.dev.example/urls
DEV_CHANNELS_URL=https://cdn.dev.example
DEV_CHANNELS_BUCKET=dev-channels-bucket
DEV_CONSOLE_ARGS=(
  --set licensing.console=dev
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL"
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL"
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL"
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET"
  --set licensing.consoles.dev.trustDevKey=true
)

render licensing-default-backend templates/backend/deployment.yaml
assert_has "default values render the prod console for the backend" licensing-default-backend "
            - name: Licensing__ConsoleUrl
              value: \"$PROD_CONSOLE_URL\"
            - name: Licensing__TrustDevLicenseServer
              value: \"false\""
render licensing-default-installer "$INSTALLER_DIR/statefulset.yaml"
assert_has "default values render LICENSE_SERVER_URL from the prod console" licensing-default-installer "
            - name: LICENSE_SERVER_URL
              value: \"$PROD_CONSOLE_URL\""
assert_has "default values render URL_ROUTE_URL from the prod console" licensing-default-installer "
            - name: URL_ROUTE_URL
              value: \"$PROD_ROUTE_URL\""
assert_has "default values render CHANNELS_BASE_URL from the prod console" licensing-default-installer "
            - name: CHANNELS_BASE_URL
              value: \"$PROD_CHANNELS_URL\""
assert_has "default values render CHANNELS_BUCKET from the prod console" licensing-default-installer "
            - name: CHANNELS_BUCKET
              value: \"$PROD_CHANNELS_BUCKET\""
render licensing-default-backend-off templates/backend/deployment.yaml --set installer.enabled=false
assert_has "default values render the prod console for the backend with the installer off" licensing-default-backend-off "
            - name: Licensing__ConsoleUrl
              value: \"$PROD_CONSOLE_URL\"
            - name: Licensing__TrustDevLicenseServer
              value: \"false\""
assert_lacks "default values with the installer off still give the backend no Extensions__InstallerUrl" \
  licensing-default-backend-off 'Extensions__InstallerUrl'

render licensing-dev-backend templates/backend/deployment.yaml "${DEV_CONSOLE_ARGS[@]}"
assert_has "licensing.console=dev renders the dev console URL on the backend" licensing-dev-backend "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE_URL\"
            - name: Licensing__TrustDevLicenseServer
              value: \"true\""
render licensing-dev-installer "$INSTALLER_DIR/statefulset.yaml" "${DEV_CONSOLE_ARGS[@]}"
assert_has "licensing.console=dev renders LICENSE_SERVER_URL from the dev console" licensing-dev-installer "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE_URL\""
assert_has "licensing.console=dev renders URL_ROUTE_URL from the dev console" licensing-dev-installer "
            - name: URL_ROUTE_URL
              value: \"$DEV_ROUTE_URL\""
assert_has "licensing.console=dev renders CHANNELS_BASE_URL from the dev console" licensing-dev-installer "
            - name: CHANNELS_BASE_URL
              value: \"$DEV_CHANNELS_URL\""
assert_has "licensing.console=dev renders CHANNELS_BUCKET from the dev console" licensing-dev-installer "
            - name: CHANNELS_BUCKET
              value: \"$DEV_CHANNELS_BUCKET\""
render licensing-dev-backend-off templates/backend/deployment.yaml --set installer.enabled=false "${DEV_CONSOLE_ARGS[@]}"
assert_has "licensing.console=dev renders the dev console on the backend with the installer off" licensing-dev-backend-off "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE_URL\"
            - name: Licensing__TrustDevLicenseServer
              value: \"true\""
assert_lacks "licensing.console=dev with the installer off still gives the backend no Extensions__InstallerUrl" \
  licensing-dev-backend-off 'Extensions__InstallerUrl'

render_fails "licensing.console=dev without a dev block fails the render" \
  "licensing.console" templates/backend/deployment.yaml --set licensing.console=dev
render_fails "a selected console block missing url fails the render" \
  "licensing.consoles.dev.url" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET" \
  --set licensing.consoles.dev.trustDevKey=true
render_fails "a selected console block missing urlRouteUrl fails the render" \
  "licensing.consoles.dev.urlRouteUrl is missing" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET" \
  --set licensing.consoles.dev.trustDevKey=true
render_fails "a selected console block missing channelsBaseUrl fails the render" \
  "licensing.consoles.dev.channelsBaseUrl is missing" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET" \
  --set licensing.consoles.dev.trustDevKey=true
render_fails "a selected console block missing channelsBucket fails the render" \
  "licensing.consoles.dev.channelsBucket is missing" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set licensing.consoles.dev.trustDevKey=true
render_fails "a selected console block with a whitespace-only channelsBucket fails the render" \
  "licensing.consoles.dev.channelsBucket is missing" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set 'licensing.consoles.dev.channelsBucket= ' \
  --set licensing.consoles.dev.trustDevKey=true
render_fails "a selected console block missing trustDevKey fails the render" \
  "licensing.consoles.dev.trustDevKey is missing" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET"
render_fails "a selected console block with trustDevKey given as a string fails the render" \
  "licensing.consoles.dev.trustDevKey must be true or false" templates/backend/deployment.yaml \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET" \
  --set-string licensing.consoles.dev.trustDevKey=true
# DUPLOAI-6531: values that set only some installer console keys (accepted before DUPLOAI-6193) still render. Each key
# that is set wins, and each empty one takes the selected block's field.
PARTIAL_OVERRIDE=(--set "installer.licenseServerUrl=$DEV_CONSOLE_URL" --set "installer.channelsBaseUrl=$DEV_CHANNELS_URL")
render partial-override-sts "$INSTALLER_DIR/statefulset.yaml" "${PARTIAL_OVERRIDE[@]}"
assert_has "a partial installer override keeps its keys and fills the rest from the selected block" partial-override-sts "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE_URL\"
            - name: URL_ROUTE_URL
              value: \"https://results.prod-apps.duplocloud.net/urls\"
            - name: CHANNELS_BASE_URL
              value: \"$DEV_CHANNELS_URL\"
            - name: CHANNELS_BUCKET
              value: \"duplo-helpdesk-channels\""
render partial-override-backend templates/backend/deployment.yaml "${PARTIAL_OVERRIDE[@]}"
assert_has "the backend follows the same partially overridden console URL" partial-override-backend "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE_URL\"
            - name: Licensing__TrustDevLicenseServer
              value: \"false\""
render partial-override-single "$INSTALLER_DIR/statefulset.yaml" --set "installer.licenseServerUrl=$DEV_CONSOLE_URL"
assert_has "a single installer.licenseServerUrl renders with the block's other fields" partial-override-single "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE_URL\"
            - name: URL_ROUTE_URL
              value: \"https://results.prod-apps.duplocloud.net/urls\""
render partial-override-dev "$INSTALLER_DIR/statefulset.yaml" \
  --set installer.channelsBucket=override-bucket \
  --set licensing.console=dev \
  --set "licensing.consoles.dev.url=$DEV_CONSOLE_URL" \
  --set "licensing.consoles.dev.urlRouteUrl=$DEV_ROUTE_URL" \
  --set "licensing.consoles.dev.channelsBaseUrl=$DEV_CHANNELS_URL" \
  --set "licensing.consoles.dev.channelsBucket=$DEV_CHANNELS_BUCKET" \
  --set licensing.consoles.dev.trustDevKey=true
assert_has "a partial installer override fills from the block licensing.console selects" partial-override-dev "
            - name: LICENSE_SERVER_URL
              value: \"$DEV_CONSOLE_URL\"
            - name: URL_ROUTE_URL
              value: \"$DEV_ROUTE_URL\"
            - name: CHANNELS_BASE_URL
              value: \"$DEV_CHANNELS_URL\"
            - name: CHANNELS_BUCKET
              value: \"override-bucket\""
render partial-override-extraenv templates/backend/deployment.yaml "${PARTIAL_OVERRIDE[@]}" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE_URL" \
  --set 'backend.extraEnv[1].name=Licensing__TrustDevLicenseServer' --set 'backend.extraEnv[1].value=true'
assert_has "with an installer override, backend.extraEnv gives the trust flag as values before DUPLOAI-6193 did" \
  partial-override-extraenv "
            - name: Licensing__ConsoleUrl
              value: \"$DEV_CONSOLE_URL\"
            - name: Licensing__TrustDevLicenseServer
              value: \"true\""
render_fails "with an installer override, a backend.extraEnv trust flag that is not true or false fails the render" \
  "must be true or false" templates/backend/deployment.yaml "${PARTIAL_OVERRIDE[@]}" \
  --set 'backend.extraEnv[0].name=Licensing__TrustDevLicenseServer' --set-string 'backend.extraEnv[0].value=yes'
render_fails "with an installer override, backend.extraEnv still cannot name a different console URL" \
  "differs from the selected license console" templates/backend/deployment.yaml "${PARTIAL_OVERRIDE[@]}" \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set 'backend.extraEnv[0].value=https://other.example'
render_fails "an installer key set to the block's own value still needs a backend.extraEnv trust flag that matches the block" \
  "differs from the selected license console" templates/backend/deployment.yaml \
  --set 'installer.licenseServerUrl=https://console.duplocloud.com' \
  --set 'backend.extraEnv[0].name=Licensing__TrustDevLicenseServer' --set 'backend.extraEnv[0].value=true'
render_fails "an installer key other than licenseServerUrl cannot let backend.extraEnv change the block console's trust flag" \
  "differs from the selected license console" templates/backend/deployment.yaml \
  --set 'installer.channelsBucket=override-bucket' \
  --set 'backend.extraEnv[0].name=Licensing__TrustDevLicenseServer' --set 'backend.extraEnv[0].value=true'
render partial-override-space "$INSTALLER_DIR/statefulset.yaml" "${PARTIAL_OVERRIDE[@]}" --set 'installer.channelsBucket= '
assert_has "a whitespace-only installer key takes the block's field" partial-override-space "
            - name: CHANNELS_BUCKET
              value: \"duplo-helpdesk-channels\""
render_fails "a mismatched backend.extraEnv Licensing__ConsoleUrl fails the render" \
  "Licensing__ConsoleUrl" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=Licensing__ConsoleUrl' --set "backend.extraEnv[0].value=$DEV_CONSOLE_URL"
render_fails "a mismatched backend.extraEnv Licensing__TrustDevLicenseServer fails the render" \
  "differs from the selected license console" templates/backend/deployment.yaml \
  --set-string 'backend.extraEnv[0].name=Licensing__TrustDevLicenseServer' \
  --set-string 'backend.extraEnv[0].value=true'
render_fails "a mismatched boolean backend.extraEnv Licensing__TrustDevLicenseServer fails the render" \
  "differs from the selected license console" templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=Licensing__TrustDevLicenseServer' --set 'backend.extraEnv[0].value=true'
render licensing-trust-match templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=Licensing__TrustDevLicenseServer' --set 'backend.extraEnv[0].value=false'
trust_count="$(grep -c 'name: Licensing__TrustDevLicenseServer' "$RENDER_DIR/licensing-trust-match.yaml" || true)"
if [ "$trust_count" = 1 ]; then
  pass "one Licensing__TrustDevLicenseServer when extraEnv names the same value"
else
  fail "one Licensing__TrustDevLicenseServer when extraEnv names the same value" "found $trust_count"
fi
assert_has "the matching extraEnv trust value is the one the backend gets" licensing-trust-match "
            - name: Licensing__TrustDevLicenseServer
              value: \"false\""
render_fails "installer.extraEnv cannot set URL_ROUTE_URL" \
  "URL_ROUTE_URL" "$INSTALLER_DIR/statefulset.yaml" \
  --set 'installer.extraEnv[0].name=URL_ROUTE_URL' --set "installer.extraEnv[0].value=$DEV_ROUTE_URL"
render_fails "installer.extraEnv cannot set CHANNELS_BASE_URL" \
  "CHANNELS_BASE_URL" "$INSTALLER_DIR/statefulset.yaml" \
  --set 'installer.extraEnv[0].name=CHANNELS_BASE_URL' --set "installer.extraEnv[0].value=$DEV_CHANNELS_URL"
render_fails "installer.extraEnv cannot set CHANNELS_BUCKET" \
  "CHANNELS_BUCKET" "$INSTALLER_DIR/statefulset.yaml" \
  --set 'installer.extraEnv[0].name=CHANNELS_BUCKET' --set "installer.extraEnv[0].value=$DEV_CHANNELS_BUCKET"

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
)

# assert_contains <label> <needle> <name> - a literal line fragment appears in the render
assert_contains() {
  if grep -qF -- "$2" "$RENDER_DIR/$3.yaml"; then pass "$1"; else fail "$1" "missing: $2"; fi
}
# assert_count <label> <needle> <expected> <name> - how many render lines contain the fragment
assert_count() {
  local n; n=$(grep -cF -- "$2" "$RENDER_DIR/$4.yaml" || true)
  if [ "$n" = "$3" ]; then pass "$1"; else fail "$1" "expected $3 lines with: $2" "found:    $n"; fi
}

render backend-default "$BACKEND_DEPLOYMENT"
assert_uses "backend wait runs on the hardened busybox" "$BUSYBOX_IMAGE_DEFAULT" backend-default
assert_not_uses "backend wait no longer pulls busybox:1.36" "busybox:1.36" backend-default
assert_contains "backend wait connects with nc -e (busybox nc has no -z)" "until nc -w 5 test-mongodb-selfhosted 27017 -e true; do" backend-default
assert_contains "backend wait runs as the hardened image's nonroot uid" "runAsUser: 65532" backend-default

render backend-digest "$BACKEND_DEPLOYMENT" --set busyboxImage.digest=sha256:0000000000000000000000000000000000000000000000000000000000000000
assert_uses "busyboxImage.digest replaces the tag" \
  "quay.io/duplocloud/dhi-busybox@sha256:0000000000000000000000000000000000000000000000000000000000000000" backend-digest

render collector-incluster "$COLLECTOR_DEPLOYMENT" "${COLLECTOR[@]}" "${BITNAMI[@]}"
assert_uses "collector wait runs on the hardened busybox" "$BUSYBOX_IMAGE_DEFAULT" collector-incluster
assert_not_uses "collector wait no longer pulls mongo:8.3.4" "mongo:8.3.4" collector-incluster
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
assert_contains "Bedrock job prints a per-model summary" 'echo "Bedrock subscription setup finished."' bedrock-default
assert_contains "Bedrock summary lists models whose offer lookup failed" 'echo "  Failed:${FAILED:- none}"' bedrock-default
assert_contains "Bedrock job warns when an agreement call fails" 'if [ -n "$NOT_CONFIRMED" ]; then' bedrock-default
assert_count "Bedrock job no longer claims success unconditionally" 'echo "Bedrock subscription setup complete."' 0 bedrock-default
# Knowledge Base embedding uses Cohere Embed v4, an AWS Marketplace model; the agent role has no Marketplace
# permissions, so the account must be subscribed here (DUPLOAI-5976). Agreements use the base model id.
assert_contains "Bedrock job subscribes Cohere Embed v4 by default" 'cohere.embed-v4:0' bedrock-default
for dead in anthropic.claude-3-haiku-20240307-v1:0 anthropic.claude-3-5-sonnet-20240620-v1:0 \
  anthropic.claude-sonnet-4-20250514-v1:0 anthropic.claude-opus-4-20250514-v1:0; do
  assert_count "Bedrock job drops end-of-life model $dead" "$dead" 0 bedrock-default
done

echo
echo "imagePullSecrets"

# Every first-party template that creates pods must carry .Values.imagePullSecrets, or that
# workload ImagePullBackOffs against a private registry. Optional components are switched on
# so each template actually renders something to assert on.
PULL_SECRET=my-registry-secret

# assert_pull_secret <template> <name> - the render lists $PULL_SECRET under imagePullSecrets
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

# The proxy follows the SSO proxy release tag, not a branch build. Same three-container
# shape as xterm.proxy: render init, nginx, and the auth app.
if grep -qF 'image: "quay.io/duplocloud/duplo-ai-sso-proxy:v1.0.4"' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml" \
  && grep -qF 'image: "quay.io/duplocloud/duplo-ai-sso-proxy-nginx:v1.0.4"' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml"; then
  pass "langfuse proxy pins the v1.0.4 app and nginx release tags"
else
  fail "langfuse proxy pins the v1.0.4 app and nginx release tags" "$(grep 'image:' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml")"
fi
if grep -q 'name: proxy-render' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml" \
  && grep -q 'name: proxy-app' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml" \
  && grep -q 'containerPort: 8080' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml" \
  && grep -q 'mountPath: /hooks/post_login.py' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml"; then
  pass "langfuse proxy renders the DHI three-container shape with the post-login hook"
else
  fail "langfuse proxy renders the DHI three-container shape with the post-login hook" \
    "$(grep -E 'name: proxy|containerPort:|mountPath: /hooks' "$RENDER_DIR/pullsecret-langfuse-proxy.yaml")"
fi

render pullsecret-mongodb-selfhosted templates/mongodb/statefulset.yaml "${SELF_HOSTED[@]}" \
  --set "imagePullSecrets[0].name=$PULL_SECRET"
assert_pull_secret templates/mongodb/statefulset.yaml pullsecret-mongodb-selfhosted

echo
echo "GKE health checks"

GATEWAY=(
  --set gateway.enabled=true
  --set gateway.tls.secretName=hd-tls
  --set config.authFrontendBaseUrl=https://hd.example.test
  --set config.duploMasterUrl=https://duplo.example.test
  --set coreMcp.enabled=true
  --set duploAgent.enabled=true
  --set helpdeskMcp.enabled=true
)

# The frontend Service maps port 80 to 8080, so a probe on the Service port fails and the Gateway answers 503.
render frontend-hc templates/frontend/healthcheckpolicy.yaml "${GATEWAY[@]}"
assert_has "the frontend health check probes the Service targetPort, 8080" frontend-hc "
      httpHealthCheck:
        port: 8080"

# GKE probes the Pod IP, so each default must be the port the container serves.
for expected in backend:60021 core-mcp:8000 duplo-agent:8000 helpdesk-mcp:8000; do
  dir="${expected%%:*}"
  render "$dir-hc" "templates/$dir/healthcheckpolicy.yaml" "${GATEWAY[@]}"
  assert_has "the $dir health check defaults to containerPort ${expected#*:}" "$dir-hc" "
      httpHealthCheck:
        port: ${expected#*:}"
done
render teams-hc templates/teams-backend/healthcheckpolicy.yaml "${GATEWAY[@]}" --set teamsBackend.enabled=true
assert_has "the teams-backend health check defaults to service.targetPort, 3978" teams-hc "
        port: 3978"

# The check follows whatever moves the containerPort.
for component in frontend:frontend.service.targetPort core-mcp:coreMcp.service.targetPort \
    duplo-agent:duploAgent.service.targetPort helpdesk-mcp:helpdeskMcp.service.targetPort; do
  dir="${component%%:*}"
  render "$dir-hc-follow" "templates/$dir/healthcheckpolicy.yaml" "${GATEWAY[@]}" --set "${component#*:}=9000"
  assert_has "$dir: the health check follows ${component#*:}" "$dir-hc-follow" "
        port: 9000"
done
render xterm-hc templates/xterm/healthcheckpolicy.yaml "${GATEWAY[@]}" --set xterm.enabled=true
assert_has "the xterm health check defaults to service.targetPort, 8080" xterm-hc "
      tcpHealthCheck:
        port: 8080"
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --set xterm.proxy.port=9000 > /dev/null 2>&1; then
  fail "the removed xterm.proxy.port fails the render"
else
  pass "the removed xterm.proxy.port fails the render"
fi


echo
echo "GKE Gateway SSL policy and internal HTTPS"

# GKE ignores an ssl-policy annotation on a Gateway. Only a GCPGatewayPolicy applies it.
render gw-ext "templates/gateway/gateway.yaml" "${GATEWAY[@]}" --set gateway.tls.sslPolicy=ext-ssl
assert_lacks "the external Gateway carries no ssl-policy annotation" gw-ext 'networking.gke.io/ssl-policy'
render gw-policy templates/gateway/gateway-policy.yaml "${GATEWAY[@]}" --set gateway.tls.sslPolicy=ext-ssl
assert_has "tls.sslPolicy renders a GCPGatewayPolicy on the external Gateway" gw-policy '
    sslPolicy: "ext-ssl"
  targetRef:
    group: gateway.networking.k8s.io
    kind: Gateway
    name: test-helpdesk'

INTERNAL_TLS=(--set gateway.internal.tls.enabled=true --set gateway.internal.tls.secretName=int-tls)
render gw-int-policy templates/gateway/gateway-policy.yaml "${GATEWAY[@]}" "${INTERNAL_TLS[@]}" --set gateway.internal.tls.sslPolicy=int-ssl
assert_has "internal.tls.sslPolicy renders a GCPGatewayPolicy on the internal Gateway" gw-int-policy '
    sslPolicy: "int-ssl"
    allowGlobalAccess: true
  targetRef:
    group: gateway.networking.k8s.io
    kind: Gateway
    name: test-helpdesk-internal'

render gw-int-secret "templates/gateway/internal-gateway.yaml" "${GATEWAY[@]}" --set gateway.internal.tls.enabled=true --set gateway.internal.tls.secretName=int-tls
assert_has "internal.tls.secretName references the TLS Secret" gw-int-secret '
            kind: Secret
            name: "int-tls"'

render gw-int-route templates/gateway/internal-httproute.yaml "${GATEWAY[@]}" "${INTERNAL_TLS[@]}"
assert_has "internal TLS redirects port 80 to HTTPS by default" gw-int-route 'name: test-helpdesk-internal-http-redirect'
assert_has "the internal app route attaches to the https listener" gw-int-route 'name: test-helpdesk-internal
  namespace: default
  labels:'
echo
echo "Internal-only portal (gateway.className=gke-l7-rilb)"

RILB=(--set gateway.className=gke-l7-rilb)
render rilb-gw templates/gateway/gateway.yaml "${GATEWAY[@]}" "${RILB[@]}"
assert_has "the main Gateway takes the internal class" rilb-gw 'gatewayClassName: "gke-l7-rilb"'
render rilb-policy templates/gateway/gateway-policy.yaml "${GATEWAY[@]}" "${RILB[@]}"
assert_has "a rilb main Gateway gets allowGlobalAccess from its class" rilb-policy '
    allowGlobalAccess: true
  targetRef:
    group: gateway.networking.k8s.io
    kind: Gateway
    name: test-helpdesk'
render rilb-redirect templates/gateway/httproute.yaml "${GATEWAY[@]}" "${RILB[@]}"
assert_has "a rilb main Gateway still redirects port 80 to HTTPS" rilb-redirect '
      sectionName: http'
assert_has "the rilb redirect route sends a 301 to https" rilb-redirect '
        - type: RequestRedirect
          requestRedirect:
            scheme: https
            statusCode: 301'
render rilb-cm templates/gateway/gateway.yaml "${GATEWAY[@]}" "${RILB[@]}" --set gateway.tls.secretName= \
  --set gateway.tls.certManagerCerts=portal-cert
assert_has "certManagerCerts puts regional Certificate Manager certs on the https listener" rilb-cm '
      tls:
        mode: Terminate
        options:
          networking.gke.io/cert-manager-certs: "portal-cert"'
render int-cm templates/gateway/internal-gateway.yaml "${GATEWAY[@]}" --set gateway.internal.tls.enabled=true \
  --set gateway.internal.tls.certManagerCerts=agent-cert
assert_has "internal.tls.certManagerCerts sets the cert-manager-certs option" int-cm 'networking.gke.io/cert-manager-certs: "agent-cert"'
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${GATEWAY[@]}" --set gateway.tls.secretName= \
    --set gateway.tls.certManagerCerts=c > /dev/null 2>&1; then
  fail "certManagerCerts on a global class fails the render"
else
  pass "certManagerCerts on a global class fails the render"
fi
render int-ga templates/gateway/gateway-policy.yaml "${GATEWAY[@]}"
assert_has "the rilb internal Gateway gets allowGlobalAccess from its class" int-ga '
    allowGlobalAccess: true
  targetRef:
    group: gateway.networking.k8s.io
    kind: Gateway
    name: test-helpdesk-internal'
helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${GATEWAY[@]}" \
  --set gateway.internal.className=gke-l7-regional-external-managed > "$RENDER_DIR/int-ga-other.yaml"
assert_lacks "allowGlobalAccess is left out on a non-rilb internal class" int-ga-other 'allowGlobalAccess'
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${GATEWAY[@]}" "${RILB[@]}" --set gateway.tls.certMap=cm > /dev/null 2>&1; then
  fail "certMap on an internal class fails the render"
else
  pass "certMap on an internal class fails the render"
fi
# sslPolicy keeps the policy rendering, so the assertion sees a real policy without the field.
render ext-ga templates/gateway/gateway-policy.yaml "${GATEWAY[@]}" --set gateway.tls.sslPolicy=p \
  --set gateway.internal.enabled=false
assert_has "the external Gateway policy still renders" ext-ga 'sslPolicy: "p"'
assert_lacks "allowGlobalAccess is left out on an external class" ext-ga 'allowGlobalAccess'


echo
echo "GKE Gateway request logging"

# GKE logs every request when no policy says otherwise, so the chart turns it off by default.
render gw-log-off templates/gateway/logging-policy.yaml "${GATEWAY[@]}"
assert_has "logging is rendered off by default" gw-log-off '
    logging:
      enabled: false
  targetRef:
    group: ""
    kind: Service
    name: test-helpdesk-backend'
assert_lacks "no sampleRate when logging is off" gw-log-off 'sampleRate:'
# No --set for the rate: values.yaml's 1000000 arrives as a float64, which toString writes as 1e+06.
render gw-log-default templates/gateway/logging-policy.yaml "${GATEWAY[@]}" --set gateway.logging.enabled=true
assert_has "the default sampleRate, 1000000, renders" gw-log-default "sampleRate: 1000000"
render gw-log templates/gateway/logging-policy.yaml "${GATEWAY[@]}" --set gateway.logging.enabled=true --set gateway.logging.sampleRate=250000
assert_has "logging.enabled logs the backend Service's requests at sampleRate" gw-log '
    logging:
      enabled: true
      sampleRate: 250000
  targetRef:
    group: ""
    kind: Service
    name: test-helpdesk-backend'
assert_has "logging covers the internal Gateway's duplo-agent Service" gw-log 'name: test-helpdesk-duplo-agent'

# GKE's load balancer cuts a request off after 30 s by default. The agent's approval and ask_human callbacks wait on
# the backend for up to 1860 s, so every backend Service gets gateway.timeoutSec (1900 by default).
assert_has "backend Services get the default 1900 s request timeout" gw-log-off '
  default:
    timeoutSec: 1900
    logging:'
render gw-timeout templates/gateway/logging-policy.yaml "${GATEWAY[@]}" --set gateway.timeoutSec=600
assert_has "gateway.timeoutSec sets the request timeout" gw-timeout 'timeoutSec: 600'
render gw-timeout-off templates/gateway/logging-policy.yaml "${GATEWAY[@]}" --set gateway.timeoutSec=0
assert_lacks "gateway.timeoutSec=0 leaves GKE's default" gw-timeout-off 'timeoutSec:'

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
DIND_EGRESS=(--set duploAgent.enabled=true --set duploAgent.dind.enabled=true --set bootstrap.networkEgress.enabled=true \
  --set duploAgent.dind.egress.enabled=true)
render dind-egress "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}"
assert_lacks "dind: nothing listens on TCP" dind-egress 'host=tcp://|value: "tcp://'
assert_count "dind: both containers mount the socket directory" "mountPath: /var/run/dind" 2 dind-egress
assert_has "dind: the socket directory is an emptyDir" dind-egress '        - name: dind-socket
          emptyDir: {}'

# dind.egress (opt-in): sealed dind. The start script and helper come from the agent
# image through an initContainer. Each turn gets its own ticket socket, so no container-wide DOCKER_HOST.
assert_has "dind egress: on when set" dind-egress '            - name: CCA_DIND_EGRESS
              value: "1"'
assert_has "dind egress: api mode defaults to enforce" dind-egress '            - name: CCA_DIND_DOCKER_API_MODE
              value: "enforce"'
assert_count "dind egress: only dind's own docker CLI gets DOCKER_HOST, not the agent" \
  'value: "unix:///var/run/dind/docker.sock"' 1 dind-egress
assert_contains "dind egress: dind runs the sealed start script" 'command: ["/opt/cca-dind/start.sh"]' dind-egress
assert_lacks "dind egress: dockerd is not started inline" dind-egress 'exec dockerd'
assert_contains "dind egress: initContainer copies the tools out of the agent image" \
  'exec cp -R /opt/cca-dind/. /tools/' dind-egress
assert_count "dind egress: tools mounted by the initContainer and dind only" "mountPath: /opt/cca-dind" 1 dind-egress
assert_count "dind egress: both containers share the proxy socket dir" "mountPath: /run/egress" 2 dind-egress
assert_count "dind egress: both containers share the ticket socket dir" "mountPath: /run/cca-docker" 2 dind-egress
assert_count "dind egress: the control dir is agent-only" "mountPath: /run/cca-dind" 1 dind-egress
assert_contains "dind egress: dind has a startup probe covering the proxy wait" "failureThreshold: 40" dind-egress

render dind-egress-audit "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}" --set duploAgent.dind.egress.apiMode=audit
assert_has "dind egress: apiMode reaches the agent" dind-egress-audit '            - name: CCA_DIND_DOCKER_API_MODE
              value: "audit"'

render dind-egress-args "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}" --set "duploAgent.dind.extraArgs[0]=--debug"
assert_has "dind egress: extraArgs are passed to the start script" dind-egress-args '          args:
            - --debug'

# dind.egress off (the default) is the shared-daemon layout, one daemon on DOCKER_HOST.
DIND_OPEN=("${DIND_EGRESS[@]}" --set duploAgent.dind.egress.enabled=false)
render dind-open "$AGENT_DEPLOYMENT" "${DIND_OPEN[@]}"
assert_count "dind open: the agent and dind both get the socket as DOCKER_HOST" \
  'value: "unix:///var/run/dind/docker.sock"' 2 dind-open
assert_contains "dind open: dockerd listens only on the socket, group-owned by the agent's gid" \
  "exec dockerd --host=unix:///var/run/dind/docker.sock --group=1001" dind-open
assert_lacks "dind open: no egress pieces" dind-open 'CCA_DIND_EGRESS|cca-dind-tools|/run/cca-docker|initContainers'
assert_lacks "dind open: the stale CCA_ENABLE_DOCKER is gone" dind-open 'CCA_ENABLE_DOCKER'

render dind-no-persistence "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}" --set duploAgent.persistence.enabled=false
assert_count "dind: the agent mounts the socket even without persistence" "mountPath: /var/run/dind" 2 dind-no-persistence
assert_count "dind egress: the agent mounts the egress dirs even without persistence" "mountPath: /run/egress" 2 dind-no-persistence

render agent-default "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true
# One switch (DUPLOAI-5259): the Global toggle, seeded by the backend. The agent's own env is a
# local-testing fallback the chart never sets.
assert_lacks "egress: the chart does not set the agent's local fallback" agent-default 'CCA_SANDBOX_NETWORK'
# dind.egress is opt-in: a default install keeps the shared daemon and needs no /opt/cca-dind.
assert_contains "dind: on by default, shared daemon" "exec dockerd --host=unix:///var/run/dind/docker.sock" agent-default
assert_lacks "dind egress: off by default" agent-default 'CCA_DIND_EGRESS|cca-dind-tools|/opt/cca-dind|initContainers'
assert_has "egress: allowDefaults is off by default" agent-default '            - name: CCA_SANDBOX_ALLOW_DEFAULTS
              value: "0"'

render dind-off "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set duploAgent.dind.enabled=false
assert_lacks "dind off: no socket volume, DOCKER_HOST or egress pieces" dind-off 'dind-socket|DOCKER_HOST|CCA_DIND_EGRESS|initContainers'

# The backend seeds the Global networkEgress.enabled setting from this value at startup when none
# is stored. After that the admin's toggle is the only switch.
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
# containerd's default AppArmor profile denies the bwrap sandbox's mounts on GKE and AKS nodes
# ("bwrap: Failed to make / slave: Permission denied"), so the agent container is exempt by default.
assert_has "the agent container is exempt from the default AppArmor profile" egress-off-floor '            appArmorProfile:
              type: Unconfined'
# Kubernetes before 1.30 does not know the appArmorProfile field. The README's recipe there is null plus the annotation.
render agent-apparmor-off "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true \
  --set duploAgent.securityContext.appArmorProfile=null \
  --set-string 'duploAgent.podAnnotations.container\.apparmor\.security\.beta\.kubernetes\.io/duplo-agent=unconfined'
assert_lacks "a null appArmorProfile removes the agent's AppArmor exemption" agent-apparmor-off 'appArmorProfile'
assert_has "a null appArmorProfile keeps the agent's capabilities" agent-apparmor-off '              - SYS_ADMIN'
assert_has "the pre-1.30 AppArmor annotation renders on the agent pod" agent-apparmor-off \
  '        container.apparmor.security.beta.kubernetes.io/duplo-agent: unconfined'

echo
echo "mongodb provider default (DUPLOAI-4525)"

MONGODB_SECRET=templates/mongodb/secret.yaml
MONGODB_STATEFULSET=templates/mongodb/statefulset.yaml

render mongo-provider-default "$MONGODB_STATEFULSET"
assert_uses "the self-hosted StatefulSet is the default, on the hardened image" \
  "quay.io/duplocloud/dhi-mongodb@sha256:e71410c07a58c1860ef488db0188b2c2b8f8ec701934aae1205b75e54e384dd9" mongo-provider-default
assert_contains "the bootstrap refuses a volume that holds something other than a MongoDB data directory" \
  "refusing to initialise it" mongo-provider-default
assert_count "no migration mount without a Bitnami workload to move" "name: migration" 0 mongo-provider-default

# No rootPassword is set: the render generates one, and both Secrets carry the same value.
render mongo-secret-default "$MONGODB_SECRET"
self_pw=$(sed -n 's/^  MONGO_INITDB_ROOT_PASSWORD: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-secret-default.yaml")
compat_pw=$(sed -n 's/^  mongodb-root-password: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-secret-default.yaml")
if [ -n "$self_pw" ] && [ "$self_pw" = "$compat_pw" ]; then
  pass "a generated root password lands in both the self-hosted Secret and the <release>-mongodb Secret"
else
  fail "a generated root password lands in both the self-hosted Secret and the <release>-mongodb Secret" \
    "self-hosted: ${self_pw:-<empty>}" "compat:      ${compat_pw:-<empty>}"
fi

render mongo-secret-existing "$MONGODB_SECRET" --set mongodb.auth.existingSecret=helpdesk-mongodb
assert_count "mongodb.auth.existingSecret: no <release>-mongodb Secret is rendered over it" "mongodb-root-password:" 0 mongo-secret-existing

render_all mongo-no-migration
assert_count "helm template renders no migration hook (the Bitnami lookup is empty)" "mongodb-migrate-dump" 0 mongo-no-migration
assert_count "helm template renders no hook data claim (the Bitnami lookup is empty)" \
  "helm.sh/hook-delete-policy: \"\"" 0 mongo-no-migration

assert_contains "the bootstrap reads a migration dump from its own data volume" \
  "value: /data/db/helpdesk-migration/bitnami.archive.gz" mongo-provider-default
assert_count "the bootstrap's clearing and empty-volume check leave the migration dump alone" \
  "! -name lost+found ! -name helpdesk-migration" 2 mongo-provider-default
assert_count "the bootstrap deletes the dump once restored, and on a start after a restore that stopped before that" \
  "rm -rf \"\$DBPATH/helpdesk-migration\"" 2 mongo-provider-default

render mongo-services "templates/mongodb/service.yaml"
assert_count "the self-hosted pod answers under its own name and the Bitnami one" "app.kubernetes.io/component: mongodb-selfhosted" 4 mongo-services
assert_count "a <release>-mongodb Service keeps an existingSecret connection string working (test-mongodb and test-mongodb-selfhosted)" "  name: test-mongodb" 2 mongo-services

render_fails "both providers on is still refused" "mutually exclusive" "$MONGODB_STATEFULSET" \
  --set mongodb.enabled=true
render_fails "an external MongoDB connection string with the self-hosted default is refused" \
  "set mongodb.selfHosted.enabled=false" "$MONGODB_STATEFULSET" \
  --set secrets.existingSecret= --set secrets.mongoDbConnectionString=mongodb://external:27017/
render secrets-external-mongo templates/secret.yaml --set secrets.existingSecret= \
  --set secrets.mongoDbConnectionString=mongodb://external:27017/ --set mongodb.selfHosted.enabled=false
assert_contains "with mongodb.selfHosted.enabled=false the external connection string is used" \
  "MongoDB__ConnectionString: \"$(printf %s mongodb://external:27017/ | base64 | tr -d '\n')\"" secrets-external-mongo

# A long release name keeps the self-hosted names within the 52 characters a StatefulSet can have.
long_release=a-release-name-of-thirty-three-ch-plus-more
helm template "$long_release" "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$MONGODB_STATEFULSET" > "$RENDER_DIR/mongo-long-release.yaml"
assert_contains "a 43-character release name keeps the self-hosted StatefulSet name to 52 characters" \
  "  name: a-release-name-of-thirty-three-ch-mongodb-selfhosted" mongo-long-release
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
assert_contains "backend wait connects with nc -e (busybox nc has no -z)" "until nc -w 5 test-mongodb-selfhosted 27017 -e true; do" backend-default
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
assert_contains "Bedrock job prints a per-model summary" 'echo "Bedrock subscription setup finished."' bedrock-default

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

# DUPLOAI-6531: values that set only some installer console keys render, and NOTES names the keys the block filled.
render_notes notes-console-partial \
  --set installer.licenseServerUrl=https://console.dev.example --set installer.channelsBaseUrl=https://cdn.dev.example
assert_contains "NOTES warn which installer console keys came from the block" \
  "installer.urlRouteUrl, installer.channelsBucket came from" notes-console-partial
assert_contains "NOTES name the block those keys came from" "licensing.consoles.prod." notes-console-partial
render_notes notes-console-full \
  --set installer.licenseServerUrl=https://console.dev.example --set installer.urlRouteUrl=https://route.dev.example/urls \
  --set installer.channelsBaseUrl=https://cdn.dev.example --set installer.channelsBucket=dev-channels-bucket
assert_count "NOTES give no console warning for a full override" "license-console keys are set" 0 notes-console-full
assert_count "NOTES give no console warning when no installer key is set" "license-console keys are set" 0 notes-default
render_notes notes-console-same --set installer.licenseServerUrl=https://console.duplocloud.com
assert_count "NOTES give no console warning when the set keys equal the block" "license-console keys are set" 0 \
  notes-console-same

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

# The agent offers extension tools only when it knows the DuploCloud AI MCP server's address.
render ext-tools "$AGENT_DEPLOYMENT" --set helpdeskMcp.service.port=8123
assert_has "extension tools: the agent gets the in-cluster MCP server address" ext-tools '            - name: EXTENSION_TOOLS_MCP_URL
              value: "http://test-helpdesk-helpdesk-mcp:8123/mcp"'
render ext-tools-service templates/helpdesk-mcp/service.yaml
assert_has "extension tools: the address names the MCP Service" ext-tools-service '  name: test-helpdesk-helpdesk-mcp'
render ext-tools-off "$AGENT_DEPLOYMENT" --set helpdeskMcp.enabled=false
assert_lacks "extension tools: no address without the MCP server" ext-tools-off 'EXTENSION_TOOLS_MCP_URL'
render ext-tools-own "$AGENT_DEPLOYMENT" \
  --set "duploAgent.extraEnv[0].name=EXTENSION_TOOLS_MCP_URL" --set-string "duploAgent.extraEnv[0].value="
assert_count "extension tools: an extraEnv entry replaces the default" "name: EXTENSION_TOOLS_MCP_URL" 1 ext-tools-own
assert_lacks "extension tools: an empty extraEnv value turns them off" ext-tools-own 'helpdesk-mcp:'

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

# Bitnami is opt-in. No maxSurge, since the same value lands on a StatefulSet under useStatefulSet,
# where Helm 4 server-side apply refuses the field.
BITNAMI_PASSWORD=(--set mongodb.auth.rootPassword=ci-placeholder-password)
render mongo-provider-default "$MONGODB_WORKLOAD" "${BITNAMI[@]}" "${BITNAMI_PASSWORD[@]}"
assert_has "Bitnami, when selected, stops the old pod as the new one starts" mongo-provider-default "
  strategy:
    rollingUpdate:
      maxUnavailable: 1
    type: RollingUpdate"
assert_contains "a Bitnami volume mounts the init scripts" "mountPath: /docker-entrypoint-initdb.d" mongo-provider-default
render mongo-initdb charts/mongodb/templates/initialization-configmap.yaml "${BITNAMI[@]}" "${BITNAMI_PASSWORD[@]}"
assert_contains "a fresh Bitnami volume is pinned to FCV 7.0" \
  'db.adminCommand({ setFeatureCompatibilityVersion: "7.0", confirm: true });' mongo-initdb
render_all mongo-bitnami-all "${BITNAMI[@]}" "${BITNAMI_PASSWORD[@]}"
assert_count "selecting Bitnami renders nothing of the self-hosted provider" "mongodb-selfhosted" 0 mongo-bitnami-all

# The self-hosted StatefulSet on the hardened image, selected explicitly. No rootPassword, unlike SELF_HOSTED, so the
# generated-password path runs.
DHI=(
  --set mongodb.enabled=false
  --set mongodb.selfHosted.enabled=true
)

render mongo-selfhosted "$MONGODB_STATEFULSET" "${DHI[@]}"
assert_uses "selfHosted runs on the hardened image" \
  "quay.io/duplocloud/dhi-mongodb@sha256:e71410c07a58c1860ef488db0188b2c2b8f8ec701934aae1205b75e54e384dd9" mongo-selfhosted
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

# The second-move stop renders only when a cluster lookup finds a Bitnami workload. helm template
# takes the other branch, which deletes a dump this bootstrap already restored.
assert_contains "helm template renders the post-restore dump cleanup" \
  'rm -rf "$DBPATH/helpdesk-migration"' mongo-selfhosted

render mongo-services "templates/mongodb/service.yaml" "${DHI[@]}"
assert_count "the self-hosted pod answers under its own name and the Bitnami one" "app.kubernetes.io/component: mongodb-selfhosted" 4 mongo-services
assert_count "a <release>-mongodb Service keeps an existingSecret connection string working (test-mongodb and test-mongodb-selfhosted)" "  name: test-mongodb" 2 mongo-services

render_fails "both providers on is refused" "mutually exclusive" "$MONGODB_STATEFULSET" \
  --set mongodb.enabled=true --set mongodb.selfHosted.enabled=true
render_fails "an external MongoDB connection string with the self-hosted provider is refused" \
  "set mongodb.selfHosted.enabled=false" "$MONGODB_STATEFULSET" "${DHI[@]}" \
  --set secrets.existingSecret= --set secrets.mongoDbConnectionString=mongodb://external:27017/
render secrets-external-mongo templates/secret.yaml --set secrets.existingSecret= \
  --set secrets.mongoDbConnectionString=mongodb://external:27017/ --set mongodb.enabled=false --set mongodb.selfHosted.enabled=false
assert_contains "with no in-cluster provider the external connection string is used" \
  "MongoDB__ConnectionString: \"$(printf %s mongodb://external:27017/ | base64 | tr -d '\n')\"" secrets-external-mongo

# A long release name keeps the self-hosted names within the 52 characters a StatefulSet can have.
long_release=a-release-name-of-thirty-three-ch-plus-more
helm template "$long_release" "$CHART_DIR" "${BASE_ARGS[@]}" "${DHI[@]}" --show-only "$MONGODB_STATEFULSET" \
  > "$RENDER_DIR/mongo-long-release.yaml"
assert_contains "a 43-character release name keeps the self-hosted StatefulSet name to 52 characters" \
  "  name: a-release-name-of-thirty-three-ch-mongodb-selfhosted" mongo-long-release
echo
echo "default ClickHouse and Audit Logs"

CLICKHOUSE_STATEFULSET=templates/clickhouse/statefulset.yaml
render_all audit-default
assert_has "default installs render the bundled ClickHouse StatefulSet" audit-default \
  '# Source: helpdesk/templates/clickhouse/statefulset.yaml'
CLICKHOUSE_IMAGE='image: "quay.io/duplocloud/dhi-clickhouse-server@sha256:5e67aabd16d6d7b3c2ec681aa138b210b9cedb31c6132a6d89df422f8b8e6ffa"'
assert_has "ClickHouse runs the pinned Quay image" audit-default "$CLICKHOUSE_IMAGE"
optimize_tag=number_of_free_entries_in_pool_to_execute_optimize_entire_partition
assert_has "ClickHouse keeps the optimize setting on one line" audit-default "<${optimize_tag}>2</${optimize_tag}>"
render ch-legacy-image "$CLICKHOUSE_STATEFULSET" \
  --set clickhouse.image.registry=quay.io \
  --set clickhouse.image.repository=duplocloud/langfuse-clickhouse
assert_has "a stored Bitnami ClickHouse repository renders the pinned image" ch-legacy-image "$CLICKHOUSE_IMAGE"
render_fails "a split ClickHouse image registry is rejected" \
  "clickhouse.image.registry is not used" "$CLICKHOUSE_STATEFULSET" \
  --set clickhouse.image.registry=quay.io --set clickhouse.image.repository=duplocloud/custom-clickhouse
render_fails "clickhouse.fullnameOverride is rejected" \
  "are not supported" "$CLICKHOUSE_STATEFULSET" --set clickhouse.fullnameOverride=custom
render_fails "clickhouse.fullnameOverride is rejected on the ConfigMap" \
  "are not supported" templates/clickhouse/configmap.yaml --set clickhouse.fullnameOverride=custom
render_fails "clickhouse.nameOverride is rejected" \
  "are not supported" "$CLICKHOUSE_STATEFULSET" --set clickhouse.nameOverride=custom
render ch-ephemeral "$CLICKHOUSE_STATEFULSET" --set clickhouse.persistence.enabled=false
assert_has "ClickHouse without persistence mounts an emptyDir at the data path" ch-ephemeral \
  $'        - name: data\n          emptyDir: {}'
assert_has "ClickHouse without persistence still mounts the data directory" ch-ephemeral \
  'mountPath: /var/lib/clickhouse'
assert_lacks "ClickHouse without persistence creates no volume claim" ch-ephemeral 'volumeClaimTemplates:'
# DUPLOAI-6172: a 0.2.x install upgraded to 1.0 gets ClickHouse for the first time, and its saved values name no
# ClickHouse class. On a cluster with no default StorageClass the claim stayed Pending. The new claim takes
# MongoDB's class when ClickHouse has none. helm template has no cluster, so lookup is empty and these are the
# new-install claims; .github/scripts/clickhouse-claim-upgrade.sh covers an installed StatefulSet on kind.
render ch-class-none "$CLICKHOUSE_STATEFULSET"
assert_has "ClickHouse claims 20Gi by default" ch-class-none 'storage: 20Gi'
assert_lacks "no ClickHouse or MongoDB class: the claim leaves the class to the cluster default" ch-class-none \
  'storageClassName:'
render ch-class-mongo "$CLICKHOUSE_STATEFULSET" --set mongodb.persistence.storageClass=gp3
assert_has "no ClickHouse class: the claim takes MongoDB's class" ch-class-mongo 'storageClassName: "gp3"'
render ch-class-own "$CLICKHOUSE_STATEFULSET" \
  --set clickhouse.persistence.storageClass=fast --set mongodb.persistence.storageClass=gp3
assert_has "clickhouse.persistence.storageClass wins over MongoDB's class" ch-class-own 'storageClassName: "fast"'
assert_lacks "clickhouse.persistence.storageClass: MongoDB's class is not used" ch-class-own 'storageClassName: "gp3"'
render ch-class-existing "$CLICKHOUSE_STATEFULSET" \
  --set clickhouse.persistence.existingClaim=my-claim --set mongodb.persistence.storageClass=gp3
assert_lacks "existingClaim: no claim template, so MongoDB's class is not used" ch-class-existing \
  'volumeClaimTemplates:'
# The fallback follows the MongoDB this chart runs. An external MongoDB leaves mongodb.persistence.storageClass
# unused, and a leftover value there could name a class this cluster lacks.
render ch-class-mongo-external "$CLICKHOUSE_STATEFULSET" --set mongodb.selfHosted.enabled=false \
  --set secrets.mongoDbConnectionString=mongodb://external.invalid:27017 --set mongodb.persistence.storageClass=gp3
assert_lacks "external MongoDB: the claim does not take mongodb.persistence.storageClass" ch-class-mongo-external \
  'storageClassName:'
render ch-class-mongo-bitnami "$CLICKHOUSE_STATEFULSET" --set mongodb.enabled=true \
  --set mongodb.selfHosted.enabled=false --set mongodb.persistence.storageClass=gp3
assert_has "Bitnami MongoDB: the claim takes MongoDB's class" ch-class-mongo-bitnami 'storageClassName: "gp3"'
render ch-class-mongo-off "$CLICKHOUSE_STATEFULSET" --set mongodb.persistence.storageClass=gp3 \
  --set clickhouse.persistence.useMongoStorageClass=false
assert_lacks "useMongoStorageClass=false: the claim does not take MongoDB's class" ch-class-mongo-off \
  'storageClassName'
render ch-class-mongo-off-own "$CLICKHOUSE_STATEFULSET" --set mongodb.persistence.storageClass=gp3 \
  --set clickhouse.persistence.useMongoStorageClass=false --set clickhouse.persistence.storageClass=fast
assert_has "useMongoStorageClass=false: clickhouse.persistence.storageClass still applies" ch-class-mongo-off-own \
  'storageClassName: "fast"'
render ch-class-mongo-null "$CLICKHOUSE_STATEFULSET" --set mongodb.persistence.storageClass=gp3 \
  --set clickhouse.persistence.useMongoStorageClass=null
assert_has "useMongoStorageClass missing (reused values): the claim takes MongoDB's class" ch-class-mongo-null \
  'storageClassName: "gp3"'
cat > "$RENDER_DIR/ch-sched-values.yaml" <<'EOF'
clickhouse:
  podAnnotations:
    team: ai
  affinity:
    podAntiAffinity:
      requiredDuringSchedulingIgnoredDuringExecution:
      - topologyKey: kubernetes.io/hostname
EOF
render ch-sched "$CLICKHOUSE_STATEFULSET" -f "$RENDER_DIR/ch-sched-values.yaml"
assert_has "ClickHouse renders podAnnotations" ch-sched "team: ai"
assert_has "ClickHouse renders affinity" ch-sched "topologyKey: kubernetes.io/hostname"
long_ch_sts=a-release-name-of-thirty-three-ch-plus-more
helm template "$long_ch_sts" "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$CLICKHOUSE_STATEFULSET" \
  > "$RENDER_DIR/ch-long-sts.yaml"
assert_has "a 43-character release keeps the ClickHouse StatefulSet name within 52 characters" ch-long-sts \
  "  name: a-release-name-of-thirty-three-ch-plus-mo-clickhouse"
helm template "$long_ch_sts" "$CHART_DIR" "${BASE_ARGS[@]}" --show-only templates/clickhouse/service.yaml \
  > "$RENDER_DIR/ch-long-svc.yaml"
assert_has "a 43-character release keeps the full ClickHouse Service name" ch-long-svc \
  "  name: a-release-name-of-thirty-three-ch-plus-more-clickhouse"
assert_has "ClickHouse mounts its data volume at /var/lib/clickhouse" audit-default \
  'mountPath: /var/lib/clickhouse'
assert_has "ClickHouse adds its low-memory file beside the image config" audit-default \
  'mountPath: /etc/clickhouse-server/config.d/low-memory.xml'
assert_has "the ClickHouse Service publishes 8123 and 9000" audit-default \
  $'    - name: http\n      port: 8123\n      targetPort: http\n    - name: tcp\n      port: 9000\n      targetPort: tcp'
assert_has "the StatefulSet governs the headless ClickHouse Service" audit-default \
  'serviceName: test-clickhouse-headless'
assert_has "ClickHouse sets a RuntimeDefault seccomp profile" audit-default \
  $'        fsGroup: 1001\n        seccompProfile:\n          type: RuntimeDefault\n      containers:\n        - name: clickhouse'
assert_has "the ClickHouse container drops all capabilities" audit-default \
  $'            allowPrivilegeEscalation: false\n            capabilities:\n              drop:\n                - ALL'
render ch-svc templates/clickhouse/service.yaml
assert_has "the client ClickHouse Service stays ClusterIP" ch-svc \
  $'spec:\n  type: ClusterIP\n  selector:'
assert_has "the governing ClickHouse Service is headless" ch-svc \
  $'  name: test-clickhouse-headless\n'
assert_has "the headless ClickHouse Service sets clusterIP to None" ch-svc \
  '  clusterIP: None'
long_ch_release=$(printf 'r%.0s' {1..51})
if helm template "$long_ch_release" "$CHART_DIR" "${BASE_ARGS[@]}" --show-only templates/clickhouse/service.yaml \
  >"$RENDER_DIR/ch-long.yaml" 2>"$RENDER_DIR/ch-long.err"; then
  fail "a 51-character release is rejected when the headless name would match the client" "the render succeeded"
else
  if grep -q 'Use a shorter release name' "$RENDER_DIR/ch-long.err"; then
    pass "a 51-character release is rejected when the headless name would match the client"
  else
    fail "a 51-character release is rejected when the headless name would match the client" "$(cat "$RENDER_DIR/ch-long.err")"
  fi
fi
assert_has "ClickHouse authenticates as the audit user" audit-default \
  'value: "audit"'
assert_has "default installs enable Audit Logs" audit-default 'Audit__ClickHouse__Enabled: "true"'
assert_has "default installs reference the bundled Secret even with a shared application Secret" audit-default \
  $'name: test-clickhouse-auth\n                  key: Audit__ClickHouse__ConnectionString'

render_all audit-disabled --set clickhouse.enabled=false
assert_lacks "explicit opt-out omits all bundled ClickHouse resources" audit-disabled \
  '^# Source: helpdesk/(charts/clickhouse/|templates/clickhouse/|templates/clickhouse-secret\.yaml)'
assert_has "explicit opt-out disables Audit Logs without an external store" audit-disabled \
  'Audit__ClickHouse__Enabled: "false"'

render_all audit-external-secret --set clickhouse.enabled=false \
  --set externalClickhouse.existingSecret=external-audit --set externalClickhouse.existingSecretKey=connection
assert_lacks "external Secret with opt-out omits the bundled ClickHouse StatefulSet" audit-external-secret \
  '^# Source: helpdesk/(charts/clickhouse/|templates/clickhouse/)'
assert_has "external Secret with opt-out keeps Audit Logs enabled" audit-external-secret \
  'Audit__ClickHouse__Enabled: "true"'
assert_has "external audit connection uses the configured Secret and key" audit-external-secret \
  $'name: external-audit\n                  key: connection'

# The connection URL is supported when the chart creates the application Secret.
render_all audit-external-url --set secrets.existingSecret= --set clickhouse.enabled=false \
  --set-string 'externalClickhouse.connectionUrl=Host=audit.example.test;Database=audit'
assert_has "external URL with opt-out keeps Audit Logs enabled" audit-external-url \
  'Audit__ClickHouse__Enabled: "true"'
assert_has "external URL is stored in the chart-managed application Secret" audit-external-url \
  "Audit__ClickHouse__ConnectionString: \"$(printf '%s' 'Host=audit.example.test;Database=audit' | base64)\""

render audit-bundled-precedence templates/backend/deployment.yaml \
  --set externalClickhouse.existingSecret=external-audit --set externalClickhouse.existingSecretKey=connection
assert_has "bundled ClickHouse retains precedence over an external configuration" audit-bundled-precedence \
  $'name: test-clickhouse-auth\n                  key: Audit__ClickHouse__ConnectionString'

render audit-shared-pin "$CLICKHOUSE_STATEFULSET" --set global.nodeSelector.tenantname=shared
assert_has "default ClickHouse inherits a shared pin" audit-shared-pin 'tenantname: shared'

render_fails "default ClickHouse rejects an unmatched legacy root-only pin" \
  "clickhouse.nodeSelector (missing tenantname: legacy)" "$CLICKHOUSE_STATEFULSET" \
  --set nodeSelector.tenantname=legacy
render audit-legacy-pin "$CLICKHOUSE_STATEFULSET" \
  --set nodeSelector.tenantname=legacy --set clickhouse.nodeSelector.tenantname=legacy
assert_has "an explicit matching selector satisfies the legacy root-only guard" audit-legacy-pin 'tenantname: legacy'

render_fails "default ClickHouse rejects conflicting global and root pins" \
  "clickhouse.nodeSelector (missing tenantname: root)" "$CLICKHOUSE_STATEFULSET" \
  --set global.nodeSelector.tenantname=global --set nodeSelector.tenantname=root
render audit-conflict-resolved "$CLICKHOUSE_STATEFULSET" \
  --set global.nodeSelector.tenantname=global --set nodeSelector.tenantname=root \
  --set clickhouse.nodeSelector.tenantname=root
assert_has "an explicit selector matching the effective root pin resolves the conflict" audit-conflict-resolved \
  'tenantname: root'
render_fails "an explicitly empty ClickHouse selector overrides the global pin and fails" \
  "clickhouse.nodeSelector (missing tenantname: shared)" "$CLICKHOUSE_STATEFULSET" \
  --set global.nodeSelector.tenantname=shared --set-json 'clickhouse.nodeSelector={}'

# A backend-only selector is not a release pin: the guard is skipped and ClickHouse stays unpinned
# unless it gets a selector of its own.
render audit-backend-only-pin "$CLICKHOUSE_STATEFULSET" --set backend.nodeSelector.tenantname=backend
assert_has "a backend-only pin leaves default ClickHouse with an empty node selector" audit-backend-only-pin \
  $'nodeSelector:\n        {}'
render audit-backend-only-explicit "$CLICKHOUSE_STATEFULSET" --set backend.nodeSelector.tenantname=backend \
  --set clickhouse.nodeSelector.tenantname=audit
assert_has "with a backend-only pin, an explicit ClickHouse selector is applied as written" \
  audit-backend-only-explicit $'nodeSelector:\n        tenantname: audit'

echo
echo "ClickHouse Bitnami import (DUPLOAI-6148)"
# An upgrade from the Bitnami ClickHouse sub-chart (0.2.x) copies the history left on data-<release>-clickhouse-shard0-0
# into the chart's own ClickHouse (files/clickhouse-import/import.sh, tested against real servers by
# scripts/test-clickhouse-import.sh). helm template has no cluster, so the claim lookup finds nothing.
# clickhouse.bitnamiClaim names the claim instead and renders the Job.
CH_IMPORT_JOB=templates/clickhouse/import-bitnami-job.yaml
CH_IMPORT_CM=templates/clickhouse/import-bitnami-configmap.yaml
CH_IMPORT_CLAIM=(--set clickhouse.bitnamiClaim=data-test-clickhouse-shard0-0)
CH_IMPORT_SOURCES='^# Source: helpdesk/templates/clickhouse/import-bitnami'
render_all ch-import-none
assert_lacks "no import objects when no Bitnami claim is found" ch-import-none "$CH_IMPORT_SOURCES"
if grep -q '^  migrateFromBitnami: true$' "$CHART_DIR/values.yaml"; then
  pass "clickhouse.migrateFromBitnami defaults to true"
else
  fail "clickhouse.migrateFromBitnami defaults to true" "not found in values.yaml"
fi
render ch-import-job "$CH_IMPORT_JOB" "${CH_IMPORT_CLAIM[@]}"
assert_has "the import runs after install and upgrade" ch-import-job 'helm.sh/hook: post-install,post-upgrade'
assert_has "the import runs after the chart's other post-upgrade hooks (weight 10)" ch-import-job \
  'helm.sh/hook-weight: "15"'
assert_has "Helm keeps a succeeded import Job, which later upgrades look up to skip the import" ch-import-job \
  $'helm.sh/hook-delete-policy: before-hook-creation\n'
assert_has "the import Job records the claim and Langfuse state it ran with" ch-import-job \
  'duplocloud.net/clickhouse-import-inputs: "data-test-clickhouse-shard0-0 langfuse=false"'
assert_has "a refusal (exit 3) fails the import Job without a retry" ch-import-job 'values: [3]'
assert_has "the import Job mounts the named Bitnami claim" ch-import-job 'claimName: data-test-clickhouse-shard0-0'
assert_has "the import Job leaves an already-grouped volume alone" ch-import-job 'fsGroupChangePolicy: OnRootMismatch'
assert_has "the import Job runs the pinned ClickHouse image" ch-import-job "$CLICKHOUSE_IMAGE"
assert_has "the import Job writes to the chart's ClickHouse Service" ch-import-job \
  $'- name: NEW_HOST\n              value: "test-clickhouse"'
assert_has "the import Job reads the password from the ClickHouse auth Secret" ch-import-job \
  $'name: test-clickhouse-auth\n                  key: admin-password'
assert_has "the import Job knows Langfuse is off" ch-import-job $'- name: LANGFUSE_ENABLED\n              value: "false"'
# A StatefulSet's claim template cannot change size, so a short volume is grown on the claim itself, named here.
assert_has "the import Job names the chart's ClickHouse claim for a short-of-room refusal" ch-import-job \
  $'- name: NEW_CLAIM\n              value: "data-test-clickhouse-0"'
assert_has "the import Job runs the chart's script" ch-import-job '/opt/clickhouse-import/import.sh'
# Helm and Flux wait 5 minutes for a hook by default. The Langfuse wait ends well inside that, so its refusal message,
# not a bare timeout, reaches the person upgrading.
assert_has "the import Job waits at most 180s for Langfuse's tables" ch-import-job \
  $'- name: LANGFUSE_SCHEMA_WAIT_SECONDS\n              value: "180"'
render ch-import-cm "$CH_IMPORT_CM" "${CH_IMPORT_CLAIM[@]}"
assert_has "the import ConfigMap carries the script" ch-import-cm 'already imported from'
assert_has "the import ConfigMap carries the localhost-only server config" ch-import-cm '<listen_host>127.0.0.1</listen_host>'
render_all ch-import-optout "${CH_IMPORT_CLAIM[@]}" --set clickhouse.migrateFromBitnami=false
assert_lacks "migrateFromBitnami=false renders no import" ch-import-optout "$CH_IMPORT_SOURCES"
render_all ch-import-existing "${CH_IMPORT_CLAIM[@]}" --set clickhouse.persistence.existingClaim=mine
assert_lacks "a release on its own existingClaim renders no import" ch-import-existing "$CH_IMPORT_SOURCES"
render_all ch-import-ephemeral "${CH_IMPORT_CLAIM[@]}" --set clickhouse.persistence.enabled=false
assert_lacks "ClickHouse without persistence renders no import" ch-import-ephemeral "$CH_IMPORT_SOURCES"
render_all ch-import-off "${CH_IMPORT_CLAIM[@]}" --set clickhouse.enabled=false
assert_lacks "external ClickHouse renders no import" ch-import-off "$CH_IMPORT_SOURCES"
render_notes notes-ch-import "${CH_IMPORT_CLAIM[@]}"
assert_contains "NOTES point at the import Job's log" \
  "kubectl logs -n default job/test-helpdesk-clickhouse-import" notes-ch-import
assert_count "NOTES say nothing of an import that does not run" "clickhouse-import" 0 notes-default
# Langfuse builds its ClickHouse tables only when its pods start. Its pod spec does not change when the chart's ClickHouse
# replaces the Bitnami one, so an annotation that 0.2.x and 1.0.0 lack makes the upgrade roll it.
LF_ON=(--set langfuse-stack.enabled=true --set langfuseProxy.hostname=langfuse.example.test
  --set langfuseProxy.portalHost=https://portal.example.test --set langfuse-stack.langfuse.nextauth.url=https://langfuse.example.test)
for part in web worker; do
  helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LF_ON[@]}" \
    --show-only "charts/langfuse-stack/templates/$part/deployment.yaml" > "$RENDER_DIR/lf-$part.yaml"
  assert_has "Langfuse $part rolls when the chart's ClickHouse replaces the Bitnami one" "lf-$part" \
    'duplocloud.net/clickhouse-server: chart-owned'
done

echo
echo "tenant nodeSelector inheritance"

# Sub-charts cannot read the parent's top-level nodeSelector, only global. global.nodeSelector
# must reach every workload -- the sub-charts (ClickHouse, MongoDB, Langfuse web/worker and its
# postgresql/redis/s3) included -- or those pods can land on another tenant's isolated nodes.
# Released as "helpdesk": the langfuse-stack fullnameOverrides are pinned to that release name.
TENANT_SELECTOR="tenantname: duploservices-t1"
# DUPLOAI-4525 made the self-hosted StatefulSet the default provider, which has no arbiter/hidden
# members and isn't a sub-chart in the first place -- pin back to the Bitnami sub-chart these
# tests were written against (still a fully supported mongodb.enabled=true configuration).
LANGFUSE=(
  --set mongodb.enabled=true
  --set mongodb.selfHosted.enabled=false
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
render_fails "ClickHouse Keeper is not part of this chart" \
  "does not deploy Keeper" "$CLICKHOUSE_STATEFULSET" --set clickhouse.keeper.enabled=true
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

# ClickHouse Keeper is absent here. clickhouse.keeper.enabled fails the render, and the chart runs one server.
render_all pinned-full-topology --set global.nodeSelector.tenantname=duploservices-t1 \
  --set backend.persistence.storageClass= --set nfs-server.enabled=true \
  --set mongodb.architecture=replicaset --set mongodb.hidden.enabled=true --set mongodb.backup.enabled=true \
  --set langfuse-stack.postgresql.architecture=replication --set langfuse-stack.postgresql.backup.enabled=true \
  --set langfuse-stack.redis.architecture=replication --set langfuse-stack.s3.provisioning.enabled=true
full="$(grep -cE '^kind: (Deployment|StatefulSet|Job|CronJob)$' "$RENDER_DIR/pinned-full-topology.yaml" || true)"
pinned="$(grep -c "$TENANT_SELECTOR" "$RENDER_DIR/pinned-full-topology.yaml" || true)"
missing=""
for name in mongodb-arbiter mongodb-hidden mongodb-mongodump langfuse-stack-postgresql-read \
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

render lf-off-cm templates/configmap.yaml
render lf-off-chsecret templates/clickhouse-secret.yaml
render lf-off-backend templates/backend/deployment.yaml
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

# The key must not be required in (or rendered into) the operator's own Secret any more (DUPLOAI-4760).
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

# secret_salt <name> - decoded Hashing__Salt from a rendered Secret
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

# The collector hashes with the same key as the backend (COLLECTOR_HMAC_KEY), also with secrets.existingSecret set
# (BASE_ARGS sets it): the key lives in the chart-managed shared Secret, not the operator's.
if tr -d ' \n' < "$RENDER_DIR/collector-dep.yaml" | grep -Fq 'name:COLLECTOR_HMAC_KEYvalueFrom:secretKeyRef:name:test-helpdesk-chart-managed-shared-secretskey:Hashing__Salt'; then
  pass "the collector reads COLLECTOR_HMAC_KEY from the chart-managed shared Secret"
else
  fail "the collector reads COLLECTOR_HMAC_KEY from the chart-managed shared Secret"
fi

# A salt change must roll the collector too: env from a secretKeyRef is only read at pod start.
render salt-roll-a-collector templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" --set secrets.hashingSalt=salt-one
render salt-roll-b-collector templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" --set secrets.hashingSalt=salt-two
ca=$(grep 'checksum/chart-managed-shared-secrets' "$RENDER_DIR/salt-roll-a-collector.yaml" | head -1)
cb=$(grep 'checksum/chart-managed-shared-secrets' "$RENDER_DIR/salt-roll-b-collector.yaml" | head -1)
if [ -n "$ca" ] && [ "$ca" != "$cb" ]; then pass "collector rolls when the salt changes"; else fail "collector rolls when the salt changes"; fi

echo "collector ClickHouse connection string"

# env_secret_ref <name> <env var> — "<secret name> <key> <optional or empty>" of the env var's secretKeyRef in a render
env_secret_ref() {
  awk -v var="$2" '
    $0 ~ "- name: " var "$" { found = 1; next }
    found && /secretKeyRef:/ { inref = 1; next }
    found && inref && /^ *name:/ { n = $2 }
    found && inref && /^ *key:/ { k = $2 }
    found && inref && /^ *optional:/ { o = $2 }
    found && inref && /^ *- name:/ { exit }
    END { if (found) print n, k, o }
  ' "$RENDER_DIR/$1.yaml" | sed 's/ *$//'
}
# backend_connection_string_ref <name> — "<secret name> <key>" the backend reads Audit__ClickHouse__ConnectionString
# from: its explicit env entry, else the Key in the Secret envFrom reads
backend_connection_string_ref() {
  local ref
  ref=$(env_secret_ref "$1" Audit__ClickHouse__ConnectionString | cut -d' ' -f1,2)
  if [ -z "$ref" ]; then
    ref="$(awk '/secretRef:/ { getline; n = $2 } END { print n }' "$RENDER_DIR/$1.yaml") Audit__ClickHouse__ConnectionString"
  fi
  printf '%s' "$ref"
}
# assert_collector_matches_backend <label> <name> [helm args...] — the collector resolves the Secret like the backend
assert_collector_matches_backend() {
  local label="$1" name="$2"
  shift 2
  render "$name-backend" templates/backend/deployment.yaml "$@"
  render "$name-collector" templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" "$@"
  assert_eq "$label" "$(backend_connection_string_ref "$name-backend")" \
    "$(env_secret_ref "$name-collector" HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING | cut -d' ' -f1,2)"
}

assert_collector_matches_backend "bundled ClickHouse: the collector reads the backend's Secret and key" chcs-bundled
assert_eq "bundled ClickHouse: that is the dedicated Secret, key required" \
  "test-clickhouse-auth Audit__ClickHouse__ConnectionString" \
  "$(env_secret_ref chcs-bundled-collector HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING)"

EXTERNAL_SECRET_ARGS=(--set clickhouse.enabled=false
  --set externalClickhouse.existingSecret=external-audit --set externalClickhouse.existingSecretKey=connection)
assert_collector_matches_backend "external existingSecret: the collector reads the backend's Secret and key" chcs-external \
  "${EXTERNAL_SECRET_ARGS[@]}"
assert_eq "external existingSecret: that is the named Secret and key, key required" \
  "external-audit connection" \
  "$(env_secret_ref chcs-external-collector HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING)"

# envFrom has no Secret to name on the collector, so it names the one the backend's envFrom reads, and tolerates the
# key being absent (the Secret may be the operator's own and not carry it).
assert_collector_matches_backend "externalClickhouse.connectionUrl: the collector reads the backend's Secret and key" chcs-url \
  --set secrets.existingSecret= --set clickhouse.enabled=false --set-string 'externalClickhouse.connectionUrl=Host=audit.example.test'
assert_eq "externalClickhouse.connectionUrl: the chart-managed application Secret, key optional" \
  "test-helpdesk-secrets Audit__ClickHouse__ConnectionString true" \
  "$(env_secret_ref chcs-url-collector HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING)"

assert_collector_matches_backend "secrets.clickHouseConnectionString: the collector reads the backend's Secret and key" chcs-alias \
  --set secrets.existingSecret= --set clickhouse.enabled=false --set-string 'secrets.clickHouseConnectionString=Host=audit.example.test'
assert_eq "secrets.clickHouseConnectionString: the chart-managed application Secret, key optional" \
  "test-helpdesk-secrets Audit__ClickHouse__ConnectionString true" \
  "$(env_secret_ref chcs-alias-collector HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING)"

render chcs-disabled-collector templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" --set clickhouse.enabled=false
assert_lacks "ClickHouse disabled: no connection string entry" chcs-disabled-collector HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING
assert_has "ClickHouse disabled: the hashing key is still wired" chcs-disabled-collector 'name: COLLECTOR_HMAC_KEY'

# The collector's own entries are chart-owned `env` items, never written into collector.extraEnv.
render chcs-extra-env templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" \
  --set 'collector.extraEnv[0].name=CUSTOMER_SAMPLE' --set 'collector.extraEnv[0].value=1'
for var in CUSTOMER_SAMPLE COLLECTOR_HMAC_KEY HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING; do
  assert_eq "$var appears once with collector.extraEnv set" "1" "$(grep -c -- "- name: $var\$" "$RENDER_DIR/chcs-extra-env.yaml")"
done
# extraEnv stays after the chart's entries, so a customer entry of the same name still overrides the chart's.
assert_eq "collector.extraEnv follows the chart's entries" "true" \
  "$([ "$(grep -n -- '- name: CUSTOMER_SAMPLE$' "$RENDER_DIR/chcs-extra-env.yaml" | cut -d: -f1)" -gt \
       "$(grep -n -- '- name: HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING$' "$RENDER_DIR/chcs-extra-env.yaml" | cut -d: -f1)" ] && echo true)"

# The bundled Secret's password is read only at pod start, so rotating it must roll the collector.
render chcs-roll-a templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" --set clickhouse.auth.password=password-one
render chcs-roll-b templates/collector/deployment.yaml "${COLLECTOR_ARGS[@]}" --set clickhouse.auth.password=password-two
ca=$(grep 'checksum/clickhouse-secret' "$RENDER_DIR/chcs-roll-a.yaml" | head -1)
cb=$(grep 'checksum/clickhouse-secret' "$RENDER_DIR/chcs-roll-b.yaml" | head -1)
if [ -n "$ca" ] && [ "$ca" != "$cb" ]; then pass "collector rolls when the bundled ClickHouse password changes"; else fail "collector rolls when the bundled ClickHouse password changes"; fi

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
assert_has "collector.auth is on by default: the license credential reads its token file from the env placeholder" cred-default "tokenFile: '{{env.COLLECTOR_LICENSE_TOKEN_FILE}}'"
assert_has "collector.auth is on by default: a cloud credential rides along" cred-default 'type: cloud'
assert_lacks "the default license credential carries no literal token" cred-default 'token: '
cred_dep cred-default-dep
assert_has "the collector sets COLLECTOR_LICENSE_TOKEN_FILE to the mounted license key" cred-default-dep 'value: "/var/run/secrets/duplo/license/Licensing__Token"'
assert_has "the collector mounts the license directory read-only" cred-default-dep 'mountPath: /var/run/secrets/duplo/license'
assert_lacks "the license is a directory mount, never a subPath" cred-default-dep 'subPath'
assert_has "the license volume reads the Secret the backend reads (existingSecret here)" cred-default-dep 'secretName: ci-placeholder-secret'
assert_has "the license volume exposes only Licensing__Token" cred-default-dep 'path: Licensing__Token'
assert_has "the license volume is optional" cred-default-dep 'optional: true'
cred_dep cred-own-secret-dep --set secrets.existingSecret=
assert_has "without existingSecret the license volume reads <fullname>-secrets" cred-own-secret-dep 'secretName: test-helpdesk-secrets'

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
  --set collector.auth.enabled=true \
  --set collector.auth.credentials=null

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

assert_has "GET auditing is on by default" cfg-default 'Audit__Http__IncludeGetRequests: "true"'
render cfg-get-off templates/configmap.yaml --set config.auditIncludeGetRequests=false
assert_has "config.auditIncludeGetRequests=false turns GET auditing off" cfg-get-off 'Audit__Http__IncludeGetRequests: "false"'
render cfg-get-off-str templates/configmap.yaml --set-string config.auditIncludeGetRequests=false
assert_has "the string \"false\" also turns GET auditing off" cfg-get-off-str 'Audit__Http__IncludeGetRequests: "false"'
render cfg-get-null templates/configmap.yaml --set config.auditIncludeGetRequests=null
assert_has "a null value falls back to the default (on)" cfg-get-null 'Audit__Http__IncludeGetRequests: "true"'
# The point of the dedicated value: it must not touch backend.extraEnv, a list that a values override replaces whole.
render backend-get-on templates/backend/deployment.yaml --set config.auditIncludeGetRequests=true \
  --set 'backend.extraEnv[0].name=KEEP_ME' --set 'backend.extraEnv[0].value=1'
assert_has "turning GET auditing on leaves a customer's backend.extraEnv entries alone" backend-get-on 'name: KEEP_ME'
assert_lacks "GET auditing is not injected through backend env" backend-get-on 'Audit__Http__IncludeGetRequests'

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

# --- collector RBAC ---------------------------------------------------------------------------
# The collector's Kubernetes read access comes only from these values-driven objects. Verbs are
# fixed by the chart. Empty rules render nothing, so an upgrade alone changes nothing.
RBAC_NS=duploservices-test
RBAC_ARGS=(--namespace "$RBAC_NS" "${COLLECTOR[@]}")

# rbac_verbs <name> - the items under every `verbs:` key, comma-joined, in render order
rbac_verbs() {
  awk '/verbs:/{f=1;next} f&&/^[[:space:]]*- /{gsub(/^[[:space:]]*- /,"");print;next} {f=0}' \
    "$RENDER_DIR/$1.yaml" | paste -sd, -
}

# assert_not_rendered <label> <template> [helm args...] - --show-only exits non-zero when the
# template renders empty, so that exit code is the assertion.
assert_not_rendered() {
  local label="$1" template="$2"
  shift 2
  if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only "$template" "$@" \
    > /dev/null 2>&1; then
    fail "$label"
  else
    pass "$label"
  fi
}

# assert_rbac_has <label> <name> <fixed string>...
assert_rbac_has() {
  local label="$1" name="$2" needle
  shift 2
  for needle in "$@"; do
    if ! grep -Fq -- "$needle" "$RENDER_DIR/$name.yaml"; then
      fail "$label" "missing: $needle"
      return
    fi
  done
  pass "$label"
}

# Defaults ship the read grants the kubernetes source and the k8s_* workloads need, so a collector starts with no extra values.
# NORULES is the opt-out: empty rule lists render nothing.
NORULES=(--set-json 'collector.rbac.namespaced.rules=[]' --set-json 'collector.rbac.cluster.rules=[]')
assert_not_rendered "collector RBAC: empty rules render no Role" templates/collector/role.yaml "${RBAC_ARGS[@]}" "${NORULES[@]}"
assert_not_rendered "collector RBAC: empty rules render no RoleBinding" templates/collector/rolebinding.yaml "${RBAC_ARGS[@]}" "${NORULES[@]}"
render rbac-default-role templates/collector/role.yaml "${RBAC_ARGS[@]}"
assert_rbac_has "collector RBAC: defaults render the namespaced Role for the kubernetes source" rbac-default-role \
  'kind: Role' '- pods' '- events' '- persistentvolumeclaims' '- deployments' '- jobs' '- horizontalpodautoscalers' '- ingresses' '- targetgroupbindings' '- metrics.k8s.io'
render rbac-default-cr templates/collector/clusterrole.yaml "${RBAC_ARGS[@]}"
assert_rbac_has "collector RBAC: defaults render the ClusterRole for nodes and volumes" rbac-default-cr \
  'kind: ClusterRole' '- nodes' '- persistentvolumes' '- metrics.k8s.io'
render rbac-default-crb templates/collector/clusterrolebinding.yaml "${RBAC_ARGS[@]}"
assert_rbac_has "collector RBAC: defaults render the ClusterRoleBinding" rbac-default-crb 'kind: ClusterRoleBinding'
assert_not_rendered "collector RBAC: cluster.enabled=false opts out of the default ClusterRole" templates/collector/clusterrole.yaml \
  "${RBAC_ARGS[@]}" --set collector.rbac.cluster.enabled=false

RBAC_NS_RULES=(--set 'collector.rbac.namespaced.rules[0].apiGroups[0]=' --set 'collector.rbac.namespaced.rules[0].resources[0]=pods')
assert_not_rendered "collector RBAC: rules with collector disabled render no Role" templates/collector/role.yaml \
  --namespace "$RBAC_NS" --set collector.enabled=false "${RBAC_NS_RULES[@]}"

render rbac-role templates/collector/role.yaml "${RBAC_ARGS[@]}" "${RBAC_NS_RULES[@]}"
assert_rbac_has "collector RBAC: Role is namespaced with the rule" rbac-role \
  'kind: Role' 'name: test-helpdesk-collector' "namespace: $RBAC_NS" '- pods' 'app.kubernetes.io/component: analytics-collector'
if [ "$(rbac_verbs rbac-role)" = "get,list,watch" ]; then
  pass "collector RBAC: Role verbs are exactly get, list, watch"
else
  fail "collector RBAC: Role verbs are exactly get, list, watch"
fi

render rbac-rb templates/collector/rolebinding.yaml "${RBAC_ARGS[@]}" "${RBAC_NS_RULES[@]}"
subject="$(sed -n '/^subjects:/,$p' "$RENDER_DIR/rbac-rb.yaml")"
if grep -Fq 'kind: ServiceAccount' <<<"$subject" && grep -Fq 'name: test-helpdesk-collector' <<<"$subject" && grep -Fq "namespace: $RBAC_NS" <<<"$subject"; then
  pass "collector RBAC: RoleBinding subject is the collector service account in the release namespace"
else
  fail "collector RBAC: RoleBinding subject is the collector service account in the release namespace" "$subject"
fi

render rbac-rb-custom templates/collector/rolebinding.yaml "${RBAC_ARGS[@]}" "${RBAC_NS_RULES[@]}" \
  --set collector.serviceAccount.name=custom-sa
subject="$(sed -n '/^subjects:/,$p' "$RENDER_DIR/rbac-rb-custom.yaml")"
if grep -Fq 'name: custom-sa' <<<"$subject" && grep -Fq "namespace: $RBAC_NS" <<<"$subject"; then
  pass "collector RBAC: overridden service account name keeps the release namespace as subject namespace"
else
  fail "collector RBAC: overridden service account name keeps the release namespace as subject namespace" "$subject"
fi

# cluster-scoped objects
RBAC_CL_RULES=(--set 'collector.rbac.cluster.rules[0].apiGroups[0]=' --set 'collector.rbac.cluster.rules[0].resources[0]=nodes')
assert_not_rendered "collector RBAC: cluster rules with cluster.enabled=false render no ClusterRole" templates/collector/clusterrole.yaml \
  "${RBAC_ARGS[@]}" "${RBAC_CL_RULES[@]}" --set collector.rbac.cluster.enabled=false
assert_not_rendered "collector RBAC: cluster rules with cluster.enabled=false render no ClusterRoleBinding" templates/collector/clusterrolebinding.yaml \
  "${RBAC_ARGS[@]}" "${RBAC_CL_RULES[@]}" --set collector.rbac.cluster.enabled=false
assert_not_rendered "collector RBAC: cluster.enabled with empty rules renders no ClusterRole" templates/collector/clusterrole.yaml \
  "${RBAC_ARGS[@]}" --set collector.rbac.cluster.enabled=true --set-json 'collector.rbac.cluster.rules=[]'

render rbac-cr templates/collector/clusterrole.yaml "${RBAC_ARGS[@]}" "${RBAC_CL_RULES[@]}" --set collector.rbac.cluster.enabled=true
assert_rbac_has "collector RBAC: ClusterRole name includes the release namespace" rbac-cr \
  'kind: ClusterRole' "name: test-helpdesk-collector-$RBAC_NS" '- nodes'
if [ "$(rbac_verbs rbac-cr)" = "get,list,watch" ]; then
  pass "collector RBAC: ClusterRole verbs are exactly get, list, watch"
else
  fail "collector RBAC: ClusterRole verbs are exactly get, list, watch"
fi

render rbac-crb templates/collector/clusterrolebinding.yaml "${RBAC_ARGS[@]}" "${RBAC_CL_RULES[@]}" --set collector.rbac.cluster.enabled=true
assert_rbac_has "collector RBAC: ClusterRoleBinding refs the ClusterRole and binds the service account in the release namespace" rbac-crb \
  'kind: ClusterRoleBinding' "name: test-helpdesk-collector-$RBAC_NS" 'kind: ClusterRole'
subject="$(sed -n '/^subjects:/,$p' "$RENDER_DIR/rbac-crb.yaml")"
if grep -Fq 'kind: ServiceAccount' <<<"$subject" && grep -Fq 'name: test-helpdesk-collector' <<<"$subject" && grep -Fq "namespace: $RBAC_NS" <<<"$subject"; then
  pass "collector RBAC: ClusterRoleBinding subject is the collector service account in the release namespace"
else
  fail "collector RBAC: ClusterRoleBinding subject is the collector service account in the release namespace" "$subject"
fi

# refuse binding to the default ServiceAccount
DEF_MSG="collector.serviceAccount.name is required when collector.serviceAccount.create=false and collector.rbac rules are set"
NOSA=(--set collector.serviceAccount.create=false)
render_fails "collector RBAC: create=false, blank name, namespaced rules fails" "$DEF_MSG" templates/collector/rolebinding.yaml \
  "${RBAC_ARGS[@]}" "${NOSA[@]}" "${RBAC_NS_RULES[@]}"
render_fails "collector RBAC: create=false, blank name, cluster rules fails" "$DEF_MSG" templates/collector/clusterrolebinding.yaml \
  "${RBAC_ARGS[@]}" "${NOSA[@]}" "${RBAC_CL_RULES[@]}" --set collector.rbac.cluster.enabled=true
render_fails "collector RBAC: explicit name default with rules fails" "$DEF_MSG" templates/collector/rolebinding.yaml \
  "${RBAC_ARGS[@]}" "${NOSA[@]}" --set collector.serviceAccount.name=default "${RBAC_NS_RULES[@]}"
render rbac-rb-sa templates/collector/rolebinding.yaml "${RBAC_ARGS[@]}" "${NOSA[@]}" --set collector.serviceAccount.name=collector-sa "${RBAC_NS_RULES[@]}"
if sed -n '/^subjects:/,$p' "$RENDER_DIR/rbac-rb-sa.yaml" | grep -Fq 'name: collector-sa'; then
  pass "collector RBAC: create=false with a named service account binds that account"
else
  fail "collector RBAC: create=false with a named service account binds that account"
fi
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${RBAC_ARGS[@]}" "${NOSA[@]}" "${NORULES[@]}" > /dev/null 2>&1; then
  pass "collector RBAC: create=false, blank name, no rules still renders"
else
  fail "collector RBAC: create=false, blank name, no rules still renders"
fi

# rules need apiGroups and resources
render_fails "collector RBAC: rule without apiGroups fails" "collector.rbac.namespaced.rules[0]: apiGroups is required" templates/collector/role.yaml \
  "${RBAC_ARGS[@]}" --set 'collector.rbac.namespaced.rules[0].resources[0]=pods'
render_fails "collector RBAC: rule without resources fails" "collector.rbac.namespaced.rules[0]: resources is required" templates/collector/role.yaml \
  "${RBAC_ARGS[@]}" --set 'collector.rbac.namespaced.rules[0].apiGroups[0]='
render_fails "collector RBAC: cluster rule without resources names the cluster block" "collector.rbac.cluster.rules[0]: resources is required" templates/collector/clusterrole.yaml \
  "${RBAC_ARGS[@]}" --set collector.rbac.cluster.enabled=true --set 'collector.rbac.cluster.rules[0].apiGroups[0]='
if helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --show-only templates/collector/role.yaml "${RBAC_ARGS[@]}" "${RBAC_NS_RULES[@]}" > /dev/null 2>&1; then
  pass "collector RBAC: apiGroups [\"\"] with resources renders"
else
  fail "collector RBAC: apiGroups [\"\"] with resources renders"
fi

# --- collector RBAC rule validation -------------------------------------------------------------
# assert_render_fails <label> <expected stderr substring> [helm args...]
assert_render_fails() {
  local label="$1" expected="$2" err rc
  shift 2
  err="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "$@" 2>&1 > /dev/null)" && rc=0 || rc=$?
  if [ "$rc" -ne 0 ] && grep -Fq -- "$expected" <<<"$err"; then
    pass "$label"
  else
    fail "$label" "exit=$rc expected stderr to contain: $expected; got: $err"
  fi
}

# assert_render_ok <label> [helm args...]
assert_render_ok() {
  local label="$1" err
  shift
  if err="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "$@" 2>&1 > /dev/null)"; then
    pass "$label"
  else
    fail "$label" "$err"
  fi
}

assert_render_fails "collector RBAC: verbs key in namespaced rule is refused" \
  "collector.rbac.namespaced.rules[0]: verbs are not configurable (the chart grants get, list, watch only)" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["pods"],"verbs":["delete"]}]'
assert_render_fails "collector RBAC: verbs key in cluster rule is refused with its index" \
  "collector.rbac.cluster.rules[1]: verbs are not configurable (the chart grants get, list, watch only)" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.cluster.rules=[{"apiGroups":[""],"resources":["nodes"]},{"apiGroups":[""],"resources":["pods"],"verbs":["get"]}]'
assert_render_fails "collector RBAC: misspelt resourceName in a namespaced rule is refused with its index" \
  "collector.rbac.namespaced.rules[0]: unknown key 'resourceName' (a rule takes apiGroups, resources and resourceNames)" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["configmaps"],"resourceName":["app-config"]}]'
assert_render_fails "collector RBAC: unknown key in a cluster rule is refused even when cluster.enabled=false" \
  "collector.rbac.cluster.rules[1]: unknown key 'resourcenames' (a rule takes apiGroups, resources and resourceNames)" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.cluster.rules=[{"apiGroups":[""],"resources":["nodes"]},{"apiGroups":[""],"resources":["pods"],"resourcenames":["x"]}]'
rn_out="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${RBAC_ARGS[@]}" --show-only templates/collector/role.yaml --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["configmaps"],"resourceNames":["app-config"]}]' 2>&1)" || true
if grep -Fq 'resourceNames' <<<"$rn_out" && grep -Fq 'app-config' <<<"$rn_out"; then
  pass "collector RBAC: correctly spelt resourceNames renders into the Role"
else
  fail "collector RBAC: correctly spelt resourceNames renders into the Role" "$rn_out"
fi
assert_render_fails "collector RBAC: secrets are refused" \
  "collector.rbac.namespaced.rules[0]: resource 'secrets' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["secrets"]}]'
assert_render_fails "collector RBAC: Secrets (mixed case) are refused" \
  "resource 'Secrets' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["pods","Secrets"]}]'
assert_render_fails "collector RBAC: serviceaccounts/token in cluster block is refused even when cluster.enabled=false" \
  "collector.rbac.cluster.rules[0]: resource 'serviceaccounts/token' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.cluster.rules=[{"apiGroups":[""],"resources":["serviceaccounts/token"]}]'
assert_render_fails "collector RBAC: nodes/proxy is refused" \
  "resource 'nodes/proxy' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set collector.rbac.cluster.enabled=true \
  --set-json 'collector.rbac.cluster.rules=[{"apiGroups":[""],"resources":["nodes/proxy"]}]'
assert_render_fails "collector RBAC: wildcard resource is refused" \
  "collector.rbac.namespaced.rules[0]: resource '*' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["*"]}]'
assert_render_fails "collector RBAC: nodes/* is refused" \
  "collector.rbac.cluster.rules[0]: resource 'nodes/*' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.cluster.rules=[{"apiGroups":[""],"resources":["nodes/*"]}]'
assert_render_fails "collector RBAC: */proxy is refused" \
  "resource '*/proxy' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["*/proxy"]}]'
assert_render_fails "collector RBAC: subresource pods/log is refused" \
  "collector.rbac.namespaced.rules[0]: resource 'pods/log' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["pods/log"]}]'
assert_render_fails "collector RBAC: secrets refused even with apiGroups wildcard" \
  "collector.rbac.namespaced.rules[0]: resource 'secrets' is never granted to the collector" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":["*"],"resources":["secrets"]}]'
assert_render_ok "collector RBAC: apiGroups wildcard with pods renders" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":["*"],"resources":["pods"]}]'
assert_render_ok "collector RBAC: configmaps render fine" \
  "${RBAC_ARGS[@]}" --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["configmaps"]}]'

# --- POD_NAMESPACE and kubernetes source validation ---------------------------------------------
render collector-deploy templates/collector/deployment.yaml "${RBAC_ARGS[@]}"
if grep -A3 -F 'name: POD_NAMESPACE' "$RENDER_DIR/collector-deploy.yaml" | grep -Fq 'fieldPath: metadata.namespace' \
  && [ "$(grep -n -F 'name: POD_NAMESPACE' "$RENDER_DIR/collector-deploy.yaml" | cut -d: -f1)" -lt \
       "$(grep -n -F 'name: COLLECTOR_BOOTSTRAP_CONFIG_PATH' "$RENDER_DIR/collector-deploy.yaml" | cut -d: -f1)" ]; then
  pass "collector: POD_NAMESPACE comes from the pod namespace, before COLLECTOR_BOOTSTRAP_CONFIG_PATH"
else
  fail "collector: POD_NAMESPACE comes from the pod namespace, before COLLECTOR_BOOTSTRAP_CONFIG_PATH"
fi

# The BI collections do not touch Kubernetes, so they stay in the default features next to the k8s_* workloads.
render features-default templates/collector/configmap.yaml "${RBAC_ARGS[@]}"
assert_rbac_has "collector features: defaults include reporting, billing, extension_engagement, entity_graph and audit_api_usage" features-default \
  '- "reporting"' '- "billing"' '- "extension_engagement"' '- "entity_graph"' '- "audit_api_usage"'
KSRC=(--set collector.product.sources.enabled=true)
# Defaults: Mongo and Kubernetes sources preconfigured, with the features the control plane's k8s_* workloads require.
render ksrc-default templates/collector/configmap.yaml "${RBAC_ARGS[@]}"
assert_rbac_has "collector sources: defaults render the portal Mongo and cluster Kubernetes sources" ksrc-default \
  'sources:' 'name: portal' 'kind: mongo' 'name: cluster' 'kind: kubernetes' '{{env.POD_NAMESPACE}}' 'k8s_state' 'k8s_usage' 'k8s_events' 'reporting' 'billing' 'extension_engagement' 'entity_graph' 'audit_api_usage'
k8s_defs() { # k8s_defs <access> <namespaces json>
  printf '[{"name":"cluster","kind":"kubernetes","params":{"access":"%s","namespaces":%s}}]' "$1" "$2"
}

render ksrc-ok templates/collector/configmap.yaml "${RBAC_ARGS[@]}" "${KSRC[@]}" \
  --set-json "collector.product.sources.definitions=$(k8s_defs in_cluster '["{{env.POD_NAMESPACE}}"]')"
assert_rbac_has "collector kubernetes source: {{env.POD_NAMESPACE}} renders verbatim" ksrc-ok \
  'kind: kubernetes' '{{env.POD_NAMESPACE}}'

assert_render_fails "collector kubernetes source: multiple namespaces refused" \
  "kubernetes source 'cluster': multiple namespaces are not currently supported" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" --set-json "collector.product.sources.definitions=$(k8s_defs kubeconfig '["a","b"]')"
assert_render_fails "collector kubernetes source: empty namespaces refused" \
  "kubernetes source 'cluster': namespaces must have exactly one entry" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" --set-json "collector.product.sources.definitions=$(k8s_defs in_cluster '[]')"
assert_render_fails "collector kubernetes source: scalar namespaces refused" \
  "kubernetes source 'cluster': namespaces must have exactly one entry" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" --set-json "collector.product.sources.definitions=$(k8s_defs in_cluster '"x"')"
assert_render_fails "collector kubernetes source: in_cluster other namespace refused" \
  "kubernetes source 'cluster': namespace 'other-ns' is not the release namespace '$RBAC_NS'; in_cluster sources can only read the namespace the collector runs in (use \"{{env.POD_NAMESPACE}}\")" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" --set-json "collector.product.sources.definitions=$(k8s_defs in_cluster '["other-ns"]')"
assert_render_ok "collector kubernetes source: in_cluster release namespace renders" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" --set-json "collector.product.sources.definitions=$(k8s_defs in_cluster "[\"$RBAC_NS\"]")"
assert_render_ok "collector kubernetes source: kubeconfig access skips the release namespace check" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" --set-json "collector.product.sources.definitions=$(k8s_defs kubeconfig '["anything"]')"
assert_render_ok "collector kubernetes source: mongo entry with a namespaces param renders" \
  "${RBAC_ARGS[@]}" "${KSRC[@]}" \
  --set-json 'collector.product.sources.definitions=[{"name":"m","kind":"mongo","params":{"namespaces":["a","b"]}}]'
assert_render_ok "collector kubernetes source: not validated when sources.enabled=false" \
  "${RBAC_ARGS[@]}" --set collector.product.sources.enabled=false \
  --set-json "collector.product.sources.definitions=$(k8s_defs in_cluster '["a","b"]')"

# --- the audit ClickHouse source ------------------------------------------------------------------
# The template appends it after the values-defined sources whenever the audit ClickHouse is configured.
# audit_source <render name> -> the rendered `audit` source block ("" when there is none)
audit_source() {
  sed -n '/^          - kind: clickhouse$/,/^              table: /p' "$RENDER_DIR/$1.yaml"
}
# source_names <render name> -> the bootstrap's source names, comma-joined, in render order
source_names() {
  sed -n 's/^            name: //p' "$RENDER_DIR/$1.yaml" | paste -sd, -
}
AUDIT_SOURCE="          - kind: clickhouse
            name: audit
            params:
              connectionString: '{{env.HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING}}'
              table: audit_events"

render audit-src templates/collector/configmap.yaml "${RBAC_ARGS[@]}"
assert_eq "collector audit source: rendered with the connection string env and the table" "$AUDIT_SOURCE" "$(audit_source audit-src)"
assert_eq "collector audit source: after the values-defined sources" "portal,cluster,audit" "$(source_names audit-src)"

render audit-src-table templates/collector/configmap.yaml "${RBAC_ARGS[@]}" --set config.auditClickHouseTableName=custom_events
assert_eq "collector audit source: table follows config.auditClickHouseTableName" \
  '              table: custom_events' "$(audit_source audit-src-table | tail -1)"

render audit-src-off templates/collector/configmap.yaml "${RBAC_ARGS[@]}" --set clickhouse.enabled=false
assert_eq "collector audit source: absent when ClickHouse is disabled" "portal,cluster" "$(source_names audit-src-off)"

render audit-src-external templates/collector/configmap.yaml "${RBAC_ARGS[@]}" --set clickhouse.enabled=false \
  --set externalClickhouse.existingSecret=ch-secret
assert_eq "collector audit source: present for an external ClickHouse" "$AUDIT_SOURCE" "$(audit_source audit-src-external)"

render audit-src-hints templates/collector/configmap.yaml "${RBAC_ARGS[@]}" --set collector.product.sources.enabled=false
assert_lacks "collector audit source: absent in hints mode, which still renders" audit-src-hints 'name: audit'
assert_rbac_has "collector audit source: hints mode keeps the legacy storage block" audit-src-hints 'hints:'

render audit-src-empty templates/collector/configmap.yaml "${RBAC_ARGS[@]}" --set-json 'collector.product.sources.definitions=[]'
assert_eq "collector audit source: renders alone when no sources are defined" "$AUDIT_SOURCE" "$(audit_source audit-src-empty)"

assert_render_fails "collector audit source: a user source named audit is refused" \
  "source name 'audit' is reserved for the chart's audit ClickHouse source" \
  "${RBAC_ARGS[@]}" --set-json 'collector.product.sources.definitions=[{"name":"audit","kind":"mongo","params":{}}]'
assert_render_ok "collector audit source: a user source named audit is allowed when ClickHouse is disabled" \
  "${RBAC_ARGS[@]}" --set clickhouse.enabled=false \
  --set-json 'collector.product.sources.definitions=[{"name":"audit","kind":"mongo","params":{}}]'

echo
echo "GCP Filestore backend storage"

# BASE_ARGS sets backend.persistence.storageClass, which conflicts with filestore.enabled.
FILESTORE=(--set filestore.enabled=true --set backend.persistence.storageClass=)
FS_EXISTING=(--set filestore.existingInstance.ip=10.0.0.2 --set filestore.existingInstance.shareName=vol1
  --set filestore.existingInstance.instanceName=helpdesk-fs --set filestore.existingInstance.location=us-central1-a)

# Dynamic provisioning: a release-derived StorageClass, and the PVC asks for it at filestore.size.
render fs-dynamic-sc templates/backend/filestore.yaml "${FILESTORE[@]}"
render fs-dynamic-pvc templates/backend/pvc.yaml "${FILESTORE[@]}"
# duplo-agent, not the backend: backend.podSecurityContext already sets fsGroup 1001, so only the agent's empty one
# depends on the Filestore merge.
render fs-dynamic-agent templates/duplo-agent/deployment.yaml "${FILESTORE[@]}"
assert_contains "filestore: renders a Filestore CSI StorageClass" fs-dynamic-sc "provisioner: filestore.csi.storage.gke.io"
assert_contains "filestore: the StorageClass name is release-derived" fs-dynamic-sc "name: default-test-helpdesk-filestore"
assert_contains "filestore: connect mode defaults to PSA" fs-dynamic-sc 'connect-mode: "PRIVATE_SERVICE_ACCESS"'
assert_contains "filestore: the PVC asks for the chart's StorageClass" fs-dynamic-pvc 'storageClassName: "default-test-helpdesk-filestore"'
assert_contains "filestore: the PVC requests filestore.size" fs-dynamic-pvc "storage: 100Gi"
assert_contains "filestore: the duplo-agent pod gets fsGroup 1001" fs-dynamic-agent "fsGroup: 1001"
assert_contains "filestore: with fsGroupChangePolicy OnRootMismatch" fs-dynamic-agent "fsGroupChangePolicy: OnRootMismatch"
render fs-off-agent templates/duplo-agent/deployment.yaml
assert_lacks "without filestore the duplo-agent pod gets no fsGroup" fs-off-agent "fsGroup:"

render fs-named-pvc templates/backend/pvc.yaml "${FILESTORE[@]}" \
  --set filestore.storageClass.create=false --set filestore.storageClass.name=filestore-rwx
assert_contains "filestore: create=false with a name uses that class" fs-named-pvc 'storageClassName: "filestore-rwx"'

# A named class is looked up cluster-wide, which a namespaced upgrader identity can't do, so only an install renders
# it. A release-derived class needs no lookup and renders on every upgrade.
render fs-named-install templates/backend/filestore.yaml "${FILESTORE[@]}" --set filestore.storageClass.name=shared-filestore
assert_contains "filestore: an install renders the named StorageClass" fs-named-install "name: shared-filestore"
# A whole-chart render, since the template renders nothing. The MongoDB sub-chart refuses an offline upgrade render.
render_all fs-named-upgrade "${FILESTORE[@]}" --set filestore.storageClass.name=shared-filestore --is-upgrade \
  --set mongodb.enabled=false
assert_lacks "filestore: an upgrade does not render the named StorageClass" fs-named-upgrade "kind: StorageClass"
assert_contains "filestore: the upgraded PVC still asks for the named class" fs-named-upgrade \
  'storageClassName: "shared-filestore"'
render fs-derived-upgrade templates/backend/filestore.yaml "${FILESTORE[@]}" --is-upgrade
assert_contains "filestore: an upgrade renders the release-derived StorageClass" fs-derived-upgrade \
  "name: default-test-helpdesk-filestore"

# Existing instance: a static PV pre-bound to the backend PVC, and no StorageClass.
render fs-existing-pv templates/backend/filestore.yaml "${FILESTORE[@]}" "${FS_EXISTING[@]}"
render fs-existing-pvc templates/backend/pvc.yaml "${FILESTORE[@]}" "${FS_EXISTING[@]}"
assert_contains "filestore existingInstance: renders a PersistentVolume" fs-existing-pv "kind: PersistentVolume"
assert_lacks "filestore existingInstance: renders no StorageClass" fs-existing-pv "kind: StorageClass"
assert_contains "filestore existingInstance: the PV's volumeHandle names the instance" fs-existing-pv \
  'volumeHandle: "modeInstance/us-central1-a/helpdesk-fs/vol1"'
assert_contains "filestore existingInstance: the PV points at the instance IP" fs-existing-pv 'ip: "10.0.0.2"'
assert_contains "filestore existingInstance: the PV is pre-bound to the backend PVC" fs-existing-pv "name: test-helpdesk-backend"
assert_contains "filestore existingInstance: the PVC binds the static PV" fs-existing-pvc "volumeName: default-test-helpdesk-filestore"
assert_contains "filestore existingInstance: the PVC opts out of dynamic provisioning" fs-existing-pvc 'storageClassName: ""'

render_fails "filestore: create=false without a name is refused" "filestore.storageClass.create=false needs filestore.storageClass.name" \
  templates/backend/pvc.yaml "${FILESTORE[@]}" --set filestore.storageClass.create=false
render_fails "filestore: existingInstance.ip without the rest is refused" "shareName, instanceName and location are also required" \
  templates/backend/pvc.yaml "${FILESTORE[@]}" --set filestore.existingInstance.ip=10.0.0.2
render_fails "filestore and nfs-server together are refused" "mutually exclusive" \
  templates/backend/pvc.yaml "${FILESTORE[@]}" --set nfs-server.enabled=true

echo
echo "MongoDB connection string encoding"

# A password with URI delimiters must not break the connection string, from either provider.
for provider in selfhosted bitnami; do
  args=(--set secrets.existingSecret= --set 'mongodb.auth.rootPassword=p@ss:w/rd x')
  [ "$provider" = bitnami ] && args+=(--set mongodb.enabled=true --set mongodb.selfHosted.enabled=false)
  render "mongo-uri-$provider" templates/secret.yaml "${args[@]}"
  uri="$(sed -n 's/^  MongoDB__ConnectionString: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-uri-$provider.yaml" | base64 -d)"
  case "$uri" in
    mongodb://authuser:p%40ss%3Aw%2Frd%20x@*) pass "$provider: the root password is URL-encoded in the connection string" ;;
    *) fail "$provider: the root password is URL-encoded in the connection string" "actual: ${uri:-<empty>}" ;;
  esac
done

# The Bitnami sub-chart reads mongodb.auth.existingSecret itself, so a password the chart cannot see would be wrong.
render_fails "bitnami: a mongodb.auth.existingSecret the render cannot read is refused, not replaced" \
  'Secret "my-mongo" in namespace "default" was not found' templates/secret.yaml --set secrets.existingSecret= \
  --set mongodb.enabled=true --set mongodb.selfHosted.enabled=false --set mongodb.auth.existingSecret=my-mongo

# With neither rootPassword nor existingSecret the sub-chart generates a password the connection string cannot know.
render_fails "bitnami: no rootPassword and no existingSecret is refused, not rendered empty" \
  "mongodb.auth.rootPassword is required with the Bitnami MongoDB sub-chart" templates/secret.yaml \
  --set secrets.existingSecret= --set mongodb.enabled=true --set mongodb.selfHosted.enabled=false

# ...unless rootPassword is set: a render without cluster access (Argo CD, helm template) falls back to it.
render mongo-uri-bitnami-fallback templates/secret.yaml --set secrets.existingSecret= --set mongodb.enabled=true \
  --set mongodb.selfHosted.enabled=false --set mongodb.auth.existingSecret=my-mongo --set mongodb.auth.rootPassword=fallback-pw
uri="$(sed -n 's/^  MongoDB__ConnectionString: "\(.*\)"$/\1/p' "$RENDER_DIR/mongo-uri-bitnami-fallback.yaml" | base64 -d)"
case "$uri" in
  mongodb://authuser:fallback-pw@test-mongodb:27017/*) pass "bitnami: an unreadable existingSecret falls back to rootPassword when it is set" ;;
  *) fail "bitnami: an unreadable existingSecret falls back to rootPassword when it is set" "actual: ${uri:-<empty>}" ;;
esac

echo
echo "Upgrader bootstrap hook"

# helm template cannot see lookup, so the managed-image skip is asserted on the template itself.
if grep -qF 'contains "duplo-helpdesk-upgrader" $cimage' "$CHART_DIR/templates/upgrader-bootstrap/_helpers.tpl" \
  && grep -qF 'contains "duplo-ai-upgrader" $cimage' "$CHART_DIR/templates/upgrader-bootstrap/_helpers.tpl"; then
  pass "bootstrap: either upgrader image name counts as already managed"
else
  fail "bootstrap: either upgrader image name counts as already managed"
fi

UB_SRC="# Source: helpdesk/templates/upgrader-bootstrap/"
# The Role-sync cases render the upgrader chart the hook installs, pulled from chartRef at bootstrapVersion, or an
# unreleased one at UPGRADER_CHART_DIR.
ub_ver="$(awk '/^    bootstrapVersion:/ {print $2; exit}' "$CHART_DIR/values.yaml")"
ub_ref="$(awk '/^    chartRef:/ {print $2; exit}' "$CHART_DIR/values.yaml")"
UB_UPGRADER_CHART="${UPGRADER_CHART_DIR:-}"
if [ -z "$UB_UPGRADER_CHART" ]; then
  if ub_pull="$(helm pull "$ub_ref" --version "$ub_ver" --untar --untardir "$RENDER_DIR/ub-upgrader" 2>&1)"; then
    # helm untars under the chart's own name, which stays helpdesk-upgrader while the OCI path no longer matches it.
    UB_UPGRADER_CHART="$(dirname "$(find "$RENDER_DIR/ub-upgrader" -maxdepth 2 -name Chart.yaml | head -n 1)")"
  else
    fail "bootstrap: pull the upgrader chart $ub_ref at $ub_ver" "$ub_pull"
  fi
fi

# The API versions the cluster serves. helm template serves none of the optional CRD groups unless told. The hook Role
# and the upgrader Role both gate on them, so ub_render and ub_sync take the same set, by default the maximal Role.
UB_APIS=(--api-versions gateway.networking.k8s.io/v1 --api-versions monitoring.coreos.com/v1
  --api-versions helm.toolkit.fluxcd.io/v2)

# ub_render <name> [helm args...] - a full render split into the bootstrap objects (<name>.yaml) and the rest
# (<name>.rest.yaml). The chart ships the hook off. These cases turn it on, and a later --set of the same key wins.
ub_render() {
  local name="$1"
  shift
  helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" ${UB_APIS[@]+"${UB_APIS[@]}"} \
    --set upgrader.bootstrap.enabled=true "$@" > "$RENDER_DIR/$name.all.yaml"
  awk -v src="$UB_SRC" -v ub="$RENDER_DIR/$name.yaml" -v rest="$RENDER_DIR/$name.rest.yaml" '
    index($0, "# Source: ") == 1 { keep = index($0, src) == 1 }
    { print > (keep ? ub : rest) }' "$RENDER_DIR/$name.all.yaml"
  touch "$RENDER_DIR/$name.yaml"
}
ub_has() { if grep -qF -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "missing: $3"; fi; }
ub_lacks() { if grep -qF -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "unexpected: $3"; else pass "$1"; fi; }
# ub_values <name> - the values JSON the hook ConfigMap hands the upgrader
ub_values() { sed -n '/^  values.yaml: |$/{n;s/^ *//;p;}' "$RENDER_DIR/$1.yaml"; }
# ub_env <name> <var> - a plain env value of the hook Job
ub_env() {
  awk -v v="$2" '$0 ~ "- name: " v "$" { getline; sub(/^ *value: */, ""); gsub(/"/, ""); print; exit }' "$RENDER_DIR/$1.yaml"
}
# ub_env_is <label> <name> <VAR=value> - the hook Job sets VAR to value
ub_env_is() {
  local got
  got="$(ub_env "$2" "${3%%=*}")"
  if [ "$got" = "${3#*=}" ]; then pass "$1"; else fail "$1" "actual: ${got:-<unset>}"; fi
}
# ub_flag <name> <flag> - a namespaceScopeExtensions flag in the hook's values JSON
ub_flag() { ub_values "$1" | grep -o "\"$2\":[a-z]*" | cut -d: -f2 || true; }
# ub_triples <skip named rules 0|1> - group|resource|verb for every rule of the one Role on stdin, flow or block style.
# Assumes each rule at "  - " and its keys at "    key:", so a reindented upgrader Role fails ub_sync here.
ub_triples() {
  awk -v skipnamed="$1" '
    function val(s) { gsub(/""/, "core", s); gsub(/[][" ]/, "", s); return s }
    function setkey(k, x) { if (k == "apiGroups") g = x; else if (k == "resources") r = x; else if (k == "verbs") v = x }
    function additem(x) { setkey(key, (key == "apiGroups" ? g : key == "resources" ? r : key == "verbs" ? v : "") "," x) }
    function keyline(s,   rest) {
      key = s; sub(/:.*/, "", key); rest = s; sub(/^[^:]*:[ ]*/, "", rest)
      if (key == "resourceNames") named = 1
      if (rest != "") setkey(key, val(rest))
    }
    function flush(   i, j, k, ng, nr, nv, G, R, V) {
      if (inrule && !(skipnamed && named)) {
        ng = split(g, G, ","); nr = split(r, R, ","); nv = split(v, V, ",")
        for (i = 1; i <= ng; i++) for (j = 1; j <= nr; j++) for (k = 1; k <= nv; k++)
          if (G[i] != "" && R[j] != "" && V[k] != "") print G[i] "|" R[j] "|" V[k]
      }
      inrule = 0; named = 0; g = r = v = key = ""
    }
    /^rules:/ { inrules = 1; next }
    !inrules { next }
    /^[^ ]/ { flush(); inrules = 0; next }
    /^  - / { flush(); inrule = 1; keyline(substr($0, 5)); next }
    /^    [A-Za-z]+:/ { keyline(substr($0, 5)); next }
    /^ +- / { s = $0; sub(/^ +- /, "", s); additem(val(s)); next }
    END { flush() }' | LC_ALL=C sort -u
}
# ub_role <file> - the kind: Role document of a render
ub_role() { awk '/^---/ { r = 0 } /^kind: Role$/ { r = 1 } r' "$1"; }

# ub_sync <name> - the hook Role holds every rule of the upgrader Role the hook's values render
ub_sync() {
  local name="$1" missing
  if [ ! -f "$UB_UPGRADER_CHART/Chart.yaml" ]; then
    fail "bootstrap $name: the hook Role holds every rule of the upgrader Role it installs" "no upgrader chart at $UB_UPGRADER_CHART"
    return 0
  fi
  ub_values "$name" > "$RENDER_DIR/$name.values.json"
  # environment stands in for what the binary sets over the hook's values.
  helm template helpdesk-upgrader "$UB_UPGRADER_CHART" --namespace default -f "$RENDER_DIR/$name.values.json" \
    ${UB_APIS[@]+"${UB_APIS[@]}"} --set environment=default --show-only templates/rbac.yaml > "$RENDER_DIR/$name.upgrader.yaml"
  ub_role "$RENDER_DIR/$name.upgrader.yaml" | ub_triples 0 > "$RENDER_DIR/$name.upgrader.triples"
  ub_role "$RENDER_DIR/$name.yaml" | ub_triples 1 > "$RENDER_DIR/$name.hook.triples"
  missing="$(LC_ALL=C comm -23 "$RENDER_DIR/$name.upgrader.triples" "$RENDER_DIR/$name.hook.triples" | paste -sd' ' -)"
  if [ -s "$RENDER_DIR/$name.upgrader.triples" ] && [ -z "$missing" ]; then
    pass "bootstrap $name: the hook Role holds every rule of the upgrader Role it installs"
  else
    fail "bootstrap $name: the hook Role holds every rule of the upgrader Role it installs" "missing: ${missing:-<no upgrader Role>}"
  fi
}

# ub_check <name> [helm args...] - each namespaceScopeExtensions flag is on exactly when the release renders what it
# covers, no cluster-scoped RBAC renders for the bootstrap, and the hook Role stays in step with the upgrader's
ub_check() {
  local name="$1" want got roles
  shift
  ub_render "$name" "$@"
  roles="$(ub_role "$RENDER_DIR/$name.rest.yaml")"
  want="subchartRbac=$(grep -q . <<<"$roles" && echo true || echo false)"
  want="$want serviceAccountToken=$(grep -qF 'serviceaccounts/token' <<<"$roles" && echo true || echo false)"
  want="$want gkeHealthCheckPolicy=$(grep -qx 'kind: HealthCheckPolicy' "$RENDER_DIR/$name.rest.yaml" && echo true || echo false)"
  want="$want gkeGatewayPolicy=$(grep -qxE 'kind: GCP(Backend|Gateway)Policy' "$RENDER_DIR/$name.rest.yaml" && echo true || echo false)"
  got="subchartRbac=$(ub_flag "$name" subchartRbac) serviceAccountToken=$(ub_flag "$name" serviceAccountToken)"
  got="$got gkeHealthCheckPolicy=$(ub_flag "$name" gkeHealthCheckPolicy) gkeGatewayPolicy=$(ub_flag "$name" gkeGatewayPolicy)"
  if [ "$want" = "$got" ]; then
    pass "bootstrap $name: namespaceScopeExtensions follow the release's own render ($got)"
  else
    fail "bootstrap $name: namespaceScopeExtensions follow the release's own render" "want: $want" "got:  $got"
  fi
  if grep -qE '^kind: Cluster(Role|RoleBinding)$' "$RENDER_DIR/$name.yaml"; then
    fail "bootstrap $name: no ClusterRole or ClusterRoleBinding renders for the bootstrap"
  else
    pass "bootstrap $name: no ClusterRole or ClusterRoleBinding renders for the bootstrap"
  fi
  ub_sync "$name"
}

if out="$(helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" 2>&1)" && ! grep -qF "$UB_SRC" <<<"$out"; then
  pass "bootstrap: the hook stays off unless enabled is set"
else
  fail "bootstrap: the hook stays off unless enabled is set" "$(printf '%s\n' "$out" | grep '^kind:' | paste -sd' ' -)"
fi

ub_render ub-default
for kind in ServiceAccount Role RoleBinding ConfigMap Job; do
  if grep -qx "kind: $kind" "$RENDER_DIR/ub-default.yaml"; then
    pass "bootstrap: enabled renders the hook $kind"
  else
    fail "bootstrap: enabled renders the hook $kind"
  fi
done
ub_render ub-off --set upgrader.bootstrap.enabled=false
if [ -s "$RENDER_DIR/ub-off.yaml" ]; then
  fail "bootstrap: enabled=false renders no hook object" "$(grep '^kind:' "$RENDER_DIR/ub-off.yaml" | paste -sd' ' -)"
else
  pass "bootstrap: enabled=false renders no hook object"
fi

ub_has "bootstrap: the Job runs the upgrader image at bootstrapVersion" ub-default \
  "image: \"quay.io/duplocloud/duplo-ai-upgrader:$ub_ver\""
ub_has "bootstrap: the Job runs the binary's -bootstrap entrypoint" ub-default '- -bootstrap'
for pair in RELEASE_NAME=helpdesk UPGRADER_RELEASE_NAME=helpdesk-upgrader "BOOTSTRAP_VERSION=$ub_ver" \
  BOOTSTRAP_CHART_DIGEST= CHART_RELEASE_OCI_URL=oci://quay.io/duplocloud/duplo-ai-upgrader-chart \
  BOOTSTRAP_VALUES_FILE=/etc/upgrader-bootstrap/values.yaml HOME=/tmp; do
  ub_env_is "bootstrap: the Job sets $pair" ub-default "$pair"
done
ub_render ub-chart-digest --set upgrader.bootstrap.chartDigest=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
ub_env_is "bootstrap: a chartDigest sets BOOTSTRAP_CHART_DIGEST" ub-chart-digest \
  BOOTSTRAP_CHART_DIGEST=sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
for pair in NAMESPACE:metadata.namespace POD_NAME:metadata.name; do
  if grep -A3 -x "            - name: ${pair%%:*}" "$RENDER_DIR/ub-default.yaml" | grep -qF "fieldPath: ${pair#*:}"; then
    pass "bootstrap: ${pair%%:*} comes from the downward API"
  else
    fail "bootstrap: ${pair%%:*} comes from the downward API"
  fi
done
ub_has "bootstrap: the Job never retries" ub-default 'backoffLimit: 0'
ub_has "bootstrap: the hook pod mounts its ServiceAccount token" ub-default 'automountServiceAccountToken: true'
ub_has "bootstrap: the hook pod tolerates the release's taints" ub-default 'key: dedicated'
ub_has "bootstrap: the Job fails at its deadline before helm's default timeout" ub-default 'activeDeadlineSeconds: 270'
ub_render ub-deadline-zero --set upgrader.bootstrap.activeDeadlineSeconds=0
ub_lacks "bootstrap: activeDeadlineSeconds 0 omits the bound" ub-deadline-zero 'activeDeadlineSeconds:'
ub_render ub-deadline-null --set upgrader.bootstrap.activeDeadlineSeconds=null
ub_lacks "bootstrap: a null activeDeadlineSeconds omits the bound" ub-deadline-null 'activeDeadlineSeconds:'
ub_has "bootstrap: the finished Job goes after its TTL" ub-default 'ttlSecondsAfterFinished: 3600'
ub_has "bootstrap: the Job's limits cap cpu" ub-default 'cpu: 500m'

ub_render ub-image --set upgrader.bootstrap.image.repository=registry.example.test/mirror/upgrader \
  --set upgrader.bootstrap.image.digest=sha256:0123abcd --set upgrader.bootstrap.image.pullPolicy=Always
ub_has "bootstrap: an image digest replaces the bootstrapVersion tag" ub-image \
  'image: "registry.example.test/mirror/upgrader@sha256:0123abcd"'
ub_has "bootstrap: the image pullPolicy comes from values" ub-image 'imagePullPolicy: Always'

ub_render ub-override --set upgrader.bootstrap.chartRef=oci://registry.example.test/upgrader \
  --set upgrader.bootstrap.bootstrapVersion=0.7.1 --set upgrader.bootstrap.releaseName=hd-upgrader
ub_has "bootstrap: a bootstrapVersion override picks the image tag" ub-override \
  'image: "quay.io/duplocloud/duplo-ai-upgrader:0.7.1"'
for pair in UPGRADER_RELEASE_NAME=hd-upgrader BOOTSTRAP_VERSION=0.7.1 CHART_RELEASE_OCI_URL=oci://registry.example.test/upgrader; do
  ub_env_is "bootstrap: an override sets $pair" ub-override "$pair"
done

ub_values ub-default > "$RENDER_DIR/ub-default-values.yaml"
ub_lacks "bootstrap: the hook's values leave rbac.clusterScope to the binary, which forces it false" ub-default-values '"clusterScope"'
ub_has "bootstrap: the hook's values name this release" ub-default-values '"releaseName":"helpdesk"'
ub_has "bootstrap: the hook's values carry the release tolerations" ub-default-values '"key":"dedicated"'
ub_lacks "bootstrap: an unpinned release passes no nodeSelector" ub-default-values '"nodeSelector"'
ub_has "bootstrap: the hook's values mark the upgrader as chart-bootstrapped" ub-default-values '"provenance":"chart-bootstrap"'

ub_render ub-passthrough --set upgrader.bootstrap.values.environment=prod \
  --set global.nodeSelector.tenantname=duploservices-t1
ub_values ub-passthrough > "$RENDER_DIR/ub-passthrough-values.yaml"
ub_has "bootstrap: upgrader.bootstrap.values pass through to the upgrader" ub-passthrough-values '"environment":"prod"'
ub_has "bootstrap: a pinned release passes its nodeSelector" ub-passthrough-values '"nodeSelector":{"tenantname":"duploservices-t1"}'
ub_has "bootstrap: the hook pod schedules where the release is pinned" ub-passthrough "$TENANT_SELECTOR"

hook_line='"helm.sh/hook": post-install,post-upgrade'
n="$(grep -cxF "    $hook_line" "$RENDER_DIR/ub-default.yaml" || true)"
ub_label="bootstrap: all five hook objects run post-install and post-upgrade"
if [ "$n" = 5 ]; then pass "$ub_label"; else fail "$ub_label" "count: $n"; fi
n="$(grep -cxF '    "helm.sh/hook-delete-policy": before-hook-creation,hook-succeeded' "$RENDER_DIR/ub-default.yaml" || true)"
ub_label="bootstrap: the hook RBAC and values go once the hook succeeds"
if [ "$n" = 4 ]; then pass "$ub_label"; else fail "$ub_label" "count: $n"; fi
ub_job="$(awk '/^---/ { j = 0 } /^kind: Job$/ { j = 1 } j' "$RENDER_DIR/ub-default.yaml")"
if grep -qxF '    "helm.sh/hook-delete-policy": before-hook-creation' <<<"$ub_job" \
  && grep -qxF '    "helm.sh/hook-weight": "10"' <<<"$ub_job" \
  && [ "$(grep -cxF '    "helm.sh/hook-weight": "-10"' "$RENDER_DIR/ub-default.yaml")" = 4 ]; then
  pass "bootstrap: the Job runs after its RBAC and outlives a success"
else
  fail "bootstrap: the Job runs after its RBAC and outlives a success"
fi

for kind in ConfigMap RoleBinding; do
  doc="$(awk -v k="kind: $kind" '/^---/ { d = 0 } $0 == k { d = 1 } d' "$RENDER_DIR/ub-default.yaml")"
  if grep -qxF '    app.kubernetes.io/component: upgrader-bootstrap' <<<"$doc" \
    && grep -qxF '    app.kubernetes.io/instance: helpdesk' <<<"$doc"; then
    pass "bootstrap: the hook $kind carries the labels the binary deletes it by"
  else fail "bootstrap: the hook $kind carries the labels the binary deletes it by"; fi
done

assert_render_fails "bootstrap: a mode other than install-if-missing fails the render" \
  "install-if-missing is the only mode" --set upgrader.bootstrap.enabled=true --set upgrader.bootstrap.mode=always-upgrade
assert_render_fails "bootstrap: a null bootstrapVersion fails the render instead of tagging the image <nil>" \
  "upgrader.bootstrap.bootstrapVersion is required" --set upgrader.bootstrap.enabled=true --set upgrader.bootstrap.bootstrapVersion=null

ub_check flags-default
ub_check flags-no-roles --set installer.enabled=false
ub_check flags-collector --set installer.enabled=false "${RBAC_ARGS[@]}" \
  --set-json 'collector.rbac.namespaced.rules=[{"apiGroups":[""],"resources":["pods"]}]'
ub_check flags-sa-token --set installer.rbac.serviceAccountToken=true
ub_check flags-gateway "${GATEWAY[@]}"
ub_has "bootstrap: a gateway release's hook Role grants the GKE gateway policies" flags-gateway \
  'resources: ["gcpbackendpolicies", "gcpgatewaypolicies"]'
ub_lacks "bootstrap: a release without gateway gets no GKE gateway policy grant" flags-default \
  'resources: ["gcpbackendpolicies", "gcpgatewaypolicies"]'
ub_check flags-mongodb --set installer.enabled=false "${LANGFUSE[@]}" --set mongodb.rbac.create=true
ub_check flags-postgresql --set installer.enabled=false "${LANGFUSE[@]}" --set langfuse-stack.postgresql.rbac.create=true
ub_check flags-valkey --set installer.enabled=false "${LANGFUSE[@]}" --set langfuse-stack.redis.rbac.create=true
for path in rbac rbac.namespaceScopeExtensions; do
  ub_label="bootstrap: a null upgrader.bootstrap.values.$path still renders the hook Role"
  if out="$(helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" --set upgrader.bootstrap.enabled=true \
    --set-json "upgrader.bootstrap.values.$path=null" 2>&1)" \
    && grep -qF "${UB_SRC}role.yaml" <<<"$out"; then pass "$ub_label"; else fail "$ub_label" "$(tail -1 <<<"$out")"; fi
done
ub_render ub-null-image --set upgrader.bootstrap.image=null
ub_has "bootstrap: a null image still renders the hook Job" ub-null-image 'kind: Job'
ub_has "bootstrap: a null image falls back to the quay repository" ub-null-image \
  "image: \"quay.io/duplocloud/duplo-ai-upgrader:$ub_ver\""
ub_render extra-rules \
  --set-json 'upgrader.bootstrap.values.rbac.extraRules=[{"apiGroups":["example.test"],"resources":["widgets"],"verbs":["get"]}]' \
  --set upgrader.bootstrap.values.rbac.namespaceScopeExtensions.gkeHealthCheckPolicy=true
ub_sync extra-rules

# ub_gate <name> [api-version...] - a render where the cluster serves only the named API versions, and the hook Role
# still holds every rule of the upgrader Role rendered the same way
ub_gate() {
  local name="$1" saved=(${UB_APIS[@]+"${UB_APIS[@]}"}) a
  shift
  UB_APIS=()
  for a in "$@"; do UB_APIS+=(--api-versions "$a"); done
  ub_render "$name"
  ub_sync "$name"
  UB_APIS=(${saved[@]+"${saved[@]}"})
}
UB_GW='apiGroups: ["gateway.networking.k8s.io"]'
UB_MON='apiGroups: ["monitoring.coreos.com"]'
UB_FLUX='apiGroups: ["helm.toolkit.fluxcd.io"]'

ub_gate gate-none
ub_lacks "bootstrap: no optional group served, the hook Role omits the gateway rule" gate-none "$UB_GW"
ub_lacks "bootstrap: no optional group served, the hook Role omits the monitoring rule" gate-none "$UB_MON"
ub_lacks "bootstrap: no optional group served, the hook Role omits the flux rule" gate-none "$UB_FLUX"
ub_has "bootstrap: no optional group served, the hook Role keeps the core rules" gate-none \
  'resources: ["configmaps", "persistentvolumeclaims", "secrets", "serviceaccounts", "services"]'
ub_gate gate-gateway gateway.networking.k8s.io/v1
ub_has "bootstrap: gateway served, the hook Role grants the gateway rule" gate-gateway "$UB_GW"
ub_lacks "bootstrap: only gateway served, the hook Role omits the monitoring rule" gate-gateway "$UB_MON"
ub_lacks "bootstrap: only gateway served, the hook Role omits the flux rule" gate-gateway "$UB_FLUX"
ub_gate gate-monitoring monitoring.coreos.com/v1
ub_has "bootstrap: monitoring served, the hook Role grants the monitoring rule" gate-monitoring "$UB_MON"
ub_lacks "bootstrap: only monitoring served, the hook Role omits the gateway rule" gate-monitoring "$UB_GW"
ub_gate gate-flux helm.toolkit.fluxcd.io/v2
ub_has "bootstrap: flux served, the hook Role grants the flux rule" gate-flux "$UB_FLUX"
ub_lacks "bootstrap: only flux served, the hook Role omits the gateway rule" gate-flux "$UB_GW"
ub_gate gate-lookalike monitoring.coreos.com.example/v1 gateway.networking.k8s.io.example/v1
ub_lacks "bootstrap: a group that only shares the prefix does not grant gateway" gate-lookalike "$UB_GW"
ub_lacks "bootstrap: a group that only shares the prefix does not grant monitoring" gate-lookalike "$UB_MON"
ub_has "bootstrap: every optional group served, the hook Role grants the gateway rule" ub-default "$UB_GW"
ub_has "bootstrap: every optional group served, the hook Role grants the monitoring rule" ub-default "$UB_MON"
ub_has "bootstrap: every optional group served, the hook Role grants the flux rule" ub-default "$UB_FLUX"

# Every template that renders a namespaced Role, so a new one fails here until the subchartRbac helper gates on it.
mkdir -p "$RENDER_DIR/ub-charts"
for t in "$CHART_DIR"/charts/*.tgz; do tar -xzf "$t" -C "$RENDER_DIR/ub-charts"; done
ub_role_templates="$( {
  (cd "$CHART_DIR" && grep -rlx 'kind: Role' templates | grep -v '^templates/upgrader-bootstrap/')
  (cd "$RENDER_DIR/ub-charts" && grep -rlx 'kind: Role' . | grep '/templates/' | sed 's|^\./|charts/|')
} | LC_ALL=C sort | paste -sd' ' -)"
ub_role_known="charts/langfuse/charts/postgresql/templates/role.yaml charts/langfuse/charts/valkey/templates/role.yaml"
ub_role_known="$ub_role_known charts/mongodb/templates/role.yaml templates/collector/role.yaml templates/duplo-agent/rbac.yaml templates/installer/role.yaml"
if [ "$ub_role_templates" = "$ub_role_known" ]; then
  pass "bootstrap: the subchartRbac helper gates on every Role template in the chart"
else
  fail "bootstrap: the subchartRbac helper gates on every Role template in the chart" "known: $ub_role_known" \
    "found: $ub_role_templates"
fi

echo "collector instance and identity"

# secret_instance <name> - decoded DuploCloud__CollectorInstance from a rendered chart-managed Secret
secret_instance() {
  sed -n 's/^[[:space:]]*DuploCloud__CollectorInstance:[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' \
    "$RENDER_DIR/$1.yaml" | base64 -d
}
render_instance() {
  local name="$1"; shift
  helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${COLLECTOR_ARGS[@]}" --namespace my-ns \
    --show-only templates/chart-managed-shared-secrets.yaml "$@" > "$RENDER_DIR/$name.yaml" 2>&1 || true
}

render_instance inst-default
assert_match "an unset instance is generated as <namespace>-<release>-<8 hex>" \
  '^my-ns-test-[0-9a-f]{8}$' "$(secret_instance inst-default)"
render_instance inst-explicit --set collector.product.instance=pinned-env
assert_eq "an explicit collector.product.instance wins and is what gets stored" \
  "pinned-env" "$(secret_instance inst-explicit)"
render_instance inst-off --set collector.enabled=false
assert_match "the instance is generated even with the collector off, so enabling it later keeps one identity" \
  '^my-ns-test-[0-9a-f]{8}$' "$(secret_instance inst-off)"

cred_cm inst-cm
assert_has "the bootstrap reads the instance from the env placeholder" inst-cm 'instance: "{{env.COLLECTOR_PRODUCT_INSTANCE}}"'
cred_dep inst-dep
if tr -d ' \n' < "$RENDER_DIR/inst-dep.yaml" | grep -Fq 'name:COLLECTOR_PRODUCT_INSTANCEvalueFrom:secretKeyRef:name:test-helpdesk-chart-managed-shared-secretskey:DuploCloud__CollectorInstance'; then
  pass "the collector reads COLLECTOR_PRODUCT_INSTANCE from the chart-managed shared Secret"
else
  fail "the collector reads COLLECTOR_PRODUCT_INSTANCE from the chart-managed shared Secret"
fi

render collector-sa-bare templates/collector/serviceaccount.yaml "${COLLECTOR_ARGS[@]}"
assert_lacks "no IRSA role renders no role-arn annotation" collector-sa-bare 'eks.amazonaws.com/role-arn'
assert_lacks "no IRSA role and no annotations renders no annotations key" collector-sa-bare 'annotations:'
render collector-sa-arn templates/collector/serviceaccount.yaml "${COLLECTOR_ARGS[@]}" \
  --set collector.serviceAccount.irsaRoleArn=arn:aws:iam::123456789012:role/ci
assert_has "an IRSA role still renders the role-arn annotation" collector-sa-arn 'eks.amazonaws.com/role-arn: "arn:aws:iam::123456789012:role/ci"'
render collector-sa-ann templates/collector/serviceaccount.yaml "${COLLECTOR_ARGS[@]}" \
  --set-string 'collector.serviceAccount.annotations.example\.com/x=y'
assert_has "extra annotations render without an IRSA role" collector-sa-ann 'example.com/x: "y"'
assert_lacks "extra annotations alone add no role-arn" collector-sa-ann 'eks.amazonaws.com/role-arn'

helm template test "$CHART_DIR" "${BASE_ARGS[@]}" > "$RENDER_DIR/default-on.yaml" 2>&1 || true
assert_has "collector.enabled defaults to true and renders with no instance or role ARN set" default-on 'name: test-helpdesk-collector'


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

echo "first-run setup: provisioning token (DUPLOAI-5822)"

# helm template sees no cluster, so a generated token would change on every render (Argo CD). None is generated.
render prov-secret-none templates/chart-managed-shared-secrets.yaml
render prov-backend-none templates/backend/deployment.yaml
assert_lacks "no cluster: the managed Secret carries no provisioning token" prov-secret-none 'Authentication__ProvisioningToken'
assert_lacks "no cluster: the backend reads no provisioning token from the managed Secret" prov-backend-none 'key: Authentication__ProvisioningToken'

# An explicit token always wins, and the backend reads it from the managed Secret (works with existingSecret too).
render prov-secret-explicit templates/chart-managed-shared-secrets.yaml --set secrets.authProvisioningToken=dahp_test123
render prov-backend-explicit templates/backend/deployment.yaml --set secrets.authProvisioningToken=dahp_test123
assert_has "explicit token: stored in the managed Secret" prov-secret-explicit \
  "Authentication__ProvisioningToken: \"$(printf dahp_test123 | base64)\""
if tr -d ' \n' < "$RENDER_DIR/prov-backend-explicit.yaml" | grep -Fq 'name:Authentication__ProvisioningTokenvalueFrom:secretKeyRef:name:test-helpdesk-chart-managed-shared-secretskey:Authentication__ProvisioningToken'; then
  pass "explicit token: the backend reads it from the managed Secret"
else
  fail "explicit token: the backend reads it from the managed Secret"
fi

echo "first-run setup: hook Job (DUPLOAI-5822)"

FRS_JOB=templates/first-run-setup/job.yaml
FRS_ARGS=(
  --set secrets.authProvisioningToken=dahp_x
  --set firstRunSetup.llm.bedrock.iamRoleArn=arn:aws:iam::1:role/r
  --set config.infraRegion=eu-west-1
)

# frs_full <name> [args...] — the whole chart, for "renders nothing" cases (--show-only errors on an empty template).
frs_full() { local name="$1"; shift; helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "$@" > "$RENDER_DIR/$name.yaml"; }

# No token (helm template, upgrades): nothing to seed with, so no Job and no script ConfigMap.
frs_full frs-none
assert_lacks "no token: no first-run setup Job or ConfigMap" frs-none 'name: test-helpdesk-first-run-setup'

render frs-job "$FRS_JOB" "${FRS_ARGS[@]}"
render frs-cm templates/configmap.yaml "${FRS_ARGS[@]}"
if grep -Eq '^ *"helm.sh/hook": post-install$' "$RENDER_DIR/frs-job.yaml"; then
  pass "Job is a post-install hook only"
else
  fail "Job is a post-install hook only" "$(grep 'helm.sh/hook"' "$RENDER_DIR/frs-job.yaml")"
fi
assert_has "Job runs on the bundled agent image" frs-job \
  "image: \"$(sed -n 's/^    repository: \(quay.io\/duplocloud\/duplo-agent\)$/\1/p' "$CHART_DIR/values.yaml"):"
assert_has "Job passes the Bedrock role" frs-job 'value: "arn:aws:iam::1:role/r"'
assert_has "Job passes the Bedrock region (defaults to config.infraRegion)" frs-job 'value: "eu-west-1"'
if grep -A1 'name: MODELS_JSON' "$RENDER_DIR/frs-job.yaml" | grep -Fq '[{\"displayName\":\"Claude Sonnet 5.5\",\"modelId\":\"eu.anthropic.claude-sonnet-5-5\"}'; then
  pass "models are region-prefixed (eu.) with Sonnet 5.5 first"
else
  fail "models are region-prefixed (eu.) with Sonnet 5.5 first" "$(grep -A1 'name: MODELS_JSON' "$RENDER_DIR/frs-job.yaml")"
fi
agent_base="$(sed -n 's/^  AgentBaseUrl: //p' "$RENDER_DIR/frs-cm.yaml")"
assert_has "Job points at the backend's AgentBaseUrl ($agent_base)" frs-job "value: $agent_base"
if tr -d ' \n' < "$RENDER_DIR/frs-job.yaml" | grep -Fq 'secret:secretName:test-helpdesk-chart-managed-shared-secretsitems:-key:Authentication__ProvisioningToken'; then
  pass "Job mounts the token from the managed Secret"
else
  fail "Job mounts the token from the managed Secret"
fi

if grep -A1 'name: RUN_BUDGET_SECONDS' "$RENDER_DIR/frs-job.yaml" | grep -Fq 'value: "150"'; then
  pass "the script's run budget is the Job deadline (270, under helm's default 5m timeout) minus 120s"
else
  fail "the script's run budget is the Job deadline (270, under helm's default 5m timeout) minus 120s" "$(grep -A1 'name: RUN_BUDGET_SECONDS' "$RENDER_DIR/frs-job.yaml")"
fi

render frs-us "$FRS_JOB" "${FRS_ARGS[@]}" --set config.infraRegion=us-west-2
assert_has "us-* regions use the us. prefix" frs-us 'us.anthropic.claude-sonnet-5-5'
assert_has "bedrock default models: Sonnet 5.5, Sonnet 5, Opus 5.5, Sonnet 4.6, Haiku 4.5" frs-us '[{\"displayName\":\"Claude Sonnet 5.5\",\"modelId\":\"us.anthropic.claude-sonnet-5-5\"},{\"displayName\":\"Claude Sonnet 5\",\"modelId\":\"us.anthropic.claude-sonnet-5\"},{\"displayName\":\"Claude Opus 5.5\",\"modelId\":\"us.anthropic.claude-opus-5-5\"},{\"displayName\":\"Claude Sonnet 4.6\",\"modelId\":\"us.anthropic.claude-sonnet-4-6\"},{\"displayName\":\"Claude Haiku 4.5\",\"modelId\":\"us.anthropic.claude-haiku-4-5-20251001-v1:0\"}]'
render frs-ap "$FRS_JOB" "${FRS_ARGS[@]}" --set config.infraRegion=ap-southeast-2
assert_has "ap-* regions use the apac. prefix" frs-ap 'apac.anthropic.claude-sonnet-5-5'
render frs-other "$FRS_JOB" "${FRS_ARGS[@]}" --set config.infraRegion=ca-central-1
assert_has "other regions use the global. prefix" frs-other 'global.anthropic.claude-sonnet-5-5'

frs_full frs-off "${FRS_ARGS[@]}" --set firstRunSetup.enabled=false
assert_lacks "firstRunSetup.enabled=false: no Job or ConfigMap" frs-off 'name: test-helpdesk-first-run-setup'

render frs-script templates/first-run-setup/configmap.yaml "${FRS_ARGS[@]}"
assert_has "ConfigMap carries the setup script" frs-script 'def ensure_agent(api, url):'
assert_lacks "ConfigMap does not ship the tests" frs-script 'class FakeBackend'

echo "first-run setup: bundled Qdrant"

# Qdrant is off by default, so a default install renders no Qdrant and setup registers no Knowledge Base provider.
frs_full qdrant-default
assert_lacks "Qdrant is off by default" qdrant-default 'name: test-helpdesk-qdrant'
assert_lacks "default: Job passes no Qdrant URL" frs-job 'QDRANT_URL'
assert_lacks "default: Job mounts no Qdrant Secret" frs-job 'qdrant-api-key'

# With qdrant.enabled, setup registers it with the key from the chart's Qdrant Secret.
FRS_QDRANT=("${FRS_ARGS[@]}" --set qdrant.enabled=true)
render frs-qdrant "$FRS_JOB" "${FRS_QDRANT[@]}"
assert_has "Job passes the bundled Qdrant URL" frs-qdrant 'value: "http://test-helpdesk-qdrant.default.svc:6333"'
assert_has "Job reads the Qdrant key from a file" frs-qdrant 'value: /qdrant/api-key'
if tr -d ' \n' < "$RENDER_DIR/frs-qdrant.yaml" | grep -Fq 'secret:secretName:test-helpdesk-qdrantoptional:trueitems:-key:api-keypath:api-key'; then
  pass "Job mounts the key from the chart's Qdrant Secret (optional, so a missing Secret fails only that step)"
else
  fail "Job mounts the key from the chart's Qdrant Secret"
fi
render qdrant-on templates/qdrant/statefulset.yaml --set qdrant.enabled=true
assert_has "qdrant.enabled: Qdrant runs" qdrant-on 'name: test-helpdesk-qdrant'
assert_has "Qdrant pulls the pinned Quay digest" qdrant-on \
  'image: "quay.io/duplocloud/dhi-qdrant@sha256:6bc2ad33d34ffb4f726ced46b4646333ca4974e7901b2fa634705e2f951c155c"'
# The hardened image runs as 65532 and a new volume is root-owned, so the pod's fsGroup must let it write storage/.
assert_has "Qdrant can write its volume (fsGroup 65532)" qdrant-on 'fsGroup: 65532'
assert_has "Qdrant runs as the image's non-root user" qdrant-on 'runAsUser: 65532'

render frs-qdrant-existing "$FRS_JOB" "${FRS_QDRANT[@]}" \
  --set qdrant.auth.existingSecret=my-qdrant --set qdrant.auth.existingSecretKey=key
if tr -d ' \n' < "$RENDER_DIR/frs-qdrant-existing.yaml" | grep -Fq 'secret:secretName:my-qdrantoptional:trueitems:-key:keypath:api-key'; then
  pass "qdrant.auth.existingSecret: Job mounts the key from that Secret"
else
  fail "qdrant.auth.existingSecret: Job mounts the key from that Secret"
fi

render frs-qdrant-off "$FRS_JOB" "${FRS_ARGS[@]}" --set qdrant.enabled=false
assert_lacks "qdrant.enabled=false: Job passes no Qdrant URL" frs-qdrant-off 'QDRANT_URL'
assert_lacks "qdrant.enabled=false: Job mounts no Qdrant Secret" frs-qdrant-off 'qdrant-api-key'


echo "first-run setup: workspace and embedding model"

assert_has "starter workspace is named devops" frs-job 'value: "devops"'
assert_lacks "default (no Qdrant): no embedding model" frs-job 'EMBEDDING_MODEL_JSON'
# FRS_QDRANT: Bedrock in eu-west-1 with the bundled Qdrant -> Cohere Embed v4 through the eu. profile.
assert_has "Bedrock + Qdrant: registers Cohere Embed v4 (eu. profile)" frs-qdrant \
  '{\"dimension\":1536,\"displayName\":\"Cohere Embed v4\",\"modelId\":\"eu.cohere.embed-v4:0\",\"provider\":\"bedrock\"}'
render frs-embed-us "$FRS_JOB" "${FRS_QDRANT[@]}" --set firstRunSetup.llm.bedrock.region=us-west-2
assert_has "us- region: us. profile" frs-embed-us 'us.cohere.embed-v4:0'
render frs-embed-ap "$FRS_JOB" "${FRS_QDRANT[@]}" --set firstRunSetup.llm.bedrock.region=ap-southeast-2
assert_has "other regions: global. profile (no apac. profile for Cohere Embed v4)" frs-embed-ap 'global.cohere.embed-v4:0'
render frs-embed-custom "$FRS_JOB" "${FRS_QDRANT[@]}" --set firstRunSetup.embedding.modelId=amazon.titan-embed-text-v2:0 \
  --set firstRunSetup.embedding.dimension=1024 --set firstRunSetup.embedding.displayName=Titan
assert_has "firstRunSetup.embedding.modelId/dimension override the default" frs-embed-custom \
  '{\"dimension\":1024,\"displayName\":\"Titan\",\"modelId\":\"amazon.titan-embed-text-v2:0\",\"provider\":\"bedrock\"}'
render frs-embed-off "$FRS_JOB" "${FRS_QDRANT[@]}" --set firstRunSetup.embedding.enabled=false
assert_lacks "firstRunSetup.embedding.enabled=false: no embedding model" frs-embed-off 'EMBEDDING_MODEL_JSON'
render frs-embed-noqdrant "$FRS_JOB" "${FRS_ARGS[@]}" --set qdrant.enabled=false
assert_lacks "qdrant.enabled=false: no embedding model" frs-embed-noqdrant 'EMBEDDING_MODEL_JSON'
render frs-embed-nollm "$FRS_JOB" --set secrets.authProvisioningToken=dahp_x
assert_lacks "no Bedrock: no embedding model" frs-embed-nollm 'EMBEDDING_MODEL_JSON'

echo "first-run setup: providers (DUPLOAI-5822 Azure/GCP)"

AZ_ARGS=(
  --set secrets.authProvisioningToken=dahp_x
  --set firstRunSetup.llm.azureFoundry.baseUrl=https://acme.services.ai.azure.com/anthropic
  --set firstRunSetup.llm.azureFoundry.clientId=11111111-2222-3333-4444-555555555555
  --set firstRunSetup.llm.azureFoundry.accountId=/subscriptions/s/resourceGroups/rg/providers/Microsoft.CognitiveServices/accounts/acme
  --set 'firstRunSetup.llm.azureFoundry.deployments[0].name=claude-sonnet-4-6'
  --set 'firstRunSetup.llm.azureFoundry.deployments[0].model=claude-sonnet-4-6'
  --set-string 'firstRunSetup.llm.azureFoundry.deployments[0].version=1'
  --set 'firstRunSetup.llm.azureFoundry.deployments[0].capacity=1'
  --set firstRunSetup.llm.azureFoundry.organization.name=Contoso
  --set firstRunSetup.llm.azureFoundry.organization.industry=Law
  --set firstRunSetup.llm.azureFoundry.organization.country=US
)
GCP_ARGS=(
  --set secrets.authProvisioningToken=dahp_x
  --set firstRunSetup.llm.gcpVertex.projectId=proj-1
  --set firstRunSetup.llm.gcpVertex.serviceAccount=llm@proj-1.iam.gserviceaccount.com
)
render frs-az "$FRS_JOB" "${AZ_ARGS[@]}"
render frs-gcp "$FRS_JOB" "${GCP_ARGS[@]}"
render frs-bedrock "$FRS_JOB" "${FRS_ARGS[@]}"
for kv in "LLM_PROVIDER=azurefoundry" "AZURE_FOUNDRY_BASE_URL=https://acme.services.ai.azure.com/anthropic" \
          "AZURE_FOUNDRY_CLIENT_ID=11111111-2222-3333-4444-555555555555" \
          "AZURE_FOUNDRY_ACCOUNT_ID=/subscriptions/s/resourceGroups/rg/providers/Microsoft.CognitiveServices/accounts/acme"; do
  k="${kv%%=*}"; v="${kv#*=}"
  if grep -A1 "name: $k\$" "$RENDER_DIR/frs-az.yaml" | grep -Fq "value: \"$v\""; then pass "azure Job env $k"; else fail "azure Job env $k" "$(grep -A1 "name: $k\$" "$RENDER_DIR/frs-az.yaml")"; fi
done
for kv in "AZURE_FOUNDRY_ORG_NAME=Contoso" "AZURE_FOUNDRY_ORG_INDUSTRY=Law" "AZURE_FOUNDRY_ORG_COUNTRY=US"; do
  k="${kv%%=*}"; v="${kv#*=}"
  if grep -A1 "name: $k\$" "$RENDER_DIR/frs-az.yaml" | grep -Fq "value: \"$v\""; then pass "azure Job env $k (the organization Azure requires for Claude)"; else fail "azure Job env $k" "$(grep -A1 "name: $k\$" "$RENDER_DIR/frs-az.yaml")"; fi
done
assert_has "azure Job env AZURE_FOUNDRY_DEPLOY carries the deployments" frs-az '[{\"capacity\":1,\"model\":\"claude-sonnet-4-6\",\"name\":\"claude-sonnet-4-6\",\"version\":\"1\"}]'
assert_has "azure Job MODELS_JSON is the deployment names" frs-az '[{\"displayName\":\"claude-sonnet-4-6\",\"modelId\":\"claude-sonnet-4-6\"}]'
assert_has "azure Job runs as the backend service account" frs-az "serviceAccountName: test-helpdesk"
assert_has "azure Job pod carries the workload identity label" frs-az 'azure.workload.identity/use: "true"'
assert_has "gcp Job env LLM_PROVIDER" frs-gcp '- name: LLM_PROVIDER
              value: "gcpvertex"'
assert_has "gcp Job env GCP_PROJECT_ID" frs-gcp '- name: GCP_PROJECT_ID
              value: "proj-1"'
assert_has "gcp Job env GCP_REGION defaults to global" frs-gcp '- name: GCP_REGION
              value: "global"'
assert_has "gcp Job env GCP_SERVICE_ACCOUNT" frs-gcp '- name: GCP_SERVICE_ACCOUNT
              value: "llm@proj-1.iam.gserviceaccount.com"'
assert_has "gcp default models are the Vertex ids" frs-gcp 'claude-haiku-4-5@20251001'
assert_has "gcp default models: Sonnet 5.5, Opus 5.5, Sonnet 5, Sonnet 4.6, Opus 4.8, Haiku 4.5 (newest first)" frs-gcp '[{\"displayName\":\"Claude Sonnet 5.5\",\"modelId\":\"claude-sonnet-5-5\"},{\"displayName\":\"Claude Opus 5.5\",\"modelId\":\"claude-opus-5-5\"},{\"displayName\":\"Claude Sonnet 5\",\"modelId\":\"claude-sonnet-5\"},{\"displayName\":\"Claude Sonnet 4.6\",\"modelId\":\"claude-sonnet-4-6\"},{\"displayName\":\"Claude Opus 4.8\",\"modelId\":\"claude-opus-4-8\"},{\"displayName\":\"Claude Haiku 4.5\",\"modelId\":\"claude-haiku-4-5@20251001\"}]'
assert_lacks "gcp default models carry no Bedrock ids" frs-gcp 'anthropic\.claude'
assert_has "gcp Job runs as the backend service account" frs-gcp "serviceAccountName: test-helpdesk"
assert_lacks "gcp Job pod has no azure workload identity label" frs-gcp 'azure.workload.identity'
assert_has "bedrock Job env LLM_PROVIDER" frs-bedrock '- name: LLM_PROVIDER
              value: "bedrock"'
assert_has "bedrock Job runs as the backend service account (IRSA may assume the LLM role for the model check)" frs-bedrock "serviceAccountName: test-helpdesk"
assert_has "bedrock Job mounts the service account token (IRSA)" frs-bedrock "automountServiceAccountToken: true"
render_fails "two providers fail the render" "set only one of bedrock, azureFoundry, gcpVertex" "$FRS_JOB" \
  "${FRS_ARGS[@]}" --set firstRunSetup.llm.gcpVertex.projectId=proj-1
render backend-podlabels templates/backend/deployment.yaml --set 'backend.podLabels.azure\.workload\.identity/use=true'
assert_has "backend.podLabels reach the backend pod" backend-podlabels 'azure.workload.identity/use: "true"'

# ── Backend active/standby (backend.activeStandby.enabled) ───────────────────────────────────
# Uses grep-based checks under its own names: assert_has/assert_lacks are redefined more than once above.
ha_has() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "missing: $3"; fi; }
ha_lacks() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "unexpected: $3"; else pass "$1"; fi; }
ha_render_fails() {
  local label="$1" fragment="$2" output
  shift 2
  if output="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "$@" 2>&1)"; then
    fail "$label" "render succeeded, expected a failure"
  elif printf '%s' "$output" | grep -Fq -- "$fragment"; then
    pass "$label"
  else
    fail "$label" "expected: $fragment" "actual:   $output"
  fi
}
HA=(
  --set backend.activeStandby.enabled=true
  --set mongodb.selfHosted.enabled=false
)
HA_GATEWAY=(
  --set gateway.enabled=true
  --set gateway.tls.secretName=hd-tls
  --set config.authFrontendBaseUrl=https://hd.example.test
)

echo
echo "backend active/standby"
helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${HA_GATEWAY[@]}" > "$RENDER_DIR/ha-off.yaml"
ha_lacks "off by default: backend is not told to run active/standby" ha-off 'HighAvailability__Enabled'
ha_has "off by default: ALB checks /healthz" ha-off 'alb.ingress.kubernetes.io/healthcheck-path: /healthz'
ha_lacks "off by default: no load balancer check on /readyz" ha-off '/readyz'

helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${HA_GATEWAY[@]}" "${HA[@]}" > "$RENDER_DIR/ha-on.yaml"
ha_has "on: backend is told to run active/standby" ha-on '- name: HighAvailability__Enabled'
ha_has "on: ALB sends users only to the active backend" ha-on 'alb.ingress.kubernetes.io/healthcheck-path: /readyz'
ha_has "on: GKE health check follows the active backend" ha-on 'requestPath: /readyz'

# The pod's own probes stay on /healthz: a standby must be Ready, or rollouts and `helm --wait` never finish.
render ha-backend "$BACKEND_DEPLOYMENT" "${HA[@]}"
ha_lacks "on: no pod probe moves to /readyz" ha-backend 'path: /readyz'
ha_has "on: rollout still surges one pod, which stands by until the old one stops" ha-backend 'maxSurge: 1'

ha_render_fails "on: an in-cluster MongoDB is refused" "needs a MongoDB that every install of the pair can reach" \
  --set backend.activeStandby.enabled=true
ha_render_fails "on: the Bitnami MongoDB is refused" "needs a MongoDB that every install of the pair can reach" \
  "${HA[@]}" --set mongodb.enabled=true --set mongodb.auth.rootPassword=x
# More than one backend pod in one install: the chart turns the lease gate on by itself, and the Service and the
# rollout have to follow the one active pod.
render ha-multi "$BACKEND_DEPLOYMENT" --set backend.replicaCount=2
ha_has "two replicas: backend is told to run lease-gated without the flag" ha-multi '- name: HighAvailability__Enabled'
ha_has "two replicas: readiness follows the active pod" ha-multi 'path: /readyz'
ha_has "two replicas: readiness outlasts the backend's own database check" ha-multi 'timeoutSeconds: 4'
ha_has "two replicas: liveness and startup stay on /healthz" ha-multi 'path: /healthz'
ha_has "two replicas: the rollout may take every pod down, or it would stall on unready standbys" ha-multi 'maxUnavailable: 100%'
render ha-multi-svc templates/backend/service.yaml --set backend.replicaCount=2
ha_has "two replicas: ALB sends users only to the active pod" ha-multi-svc 'healthcheck-path: /readyz'

ha_render_fails "two replicas: a backend PodDisruptionBudget is refused" "would block every eviction" \
  --set backend.replicaCount=2 --set backend.podDisruptionBudget.enabled=true

render ha-hpa "$BACKEND_DEPLOYMENT" --set backend.hpa.enabled=true
ha_has "HPA: backend is told to run lease-gated" ha-hpa '- name: HighAvailability__Enabled'
ha_has "HPA: readiness follows the active pod" ha-hpa 'path: /readyz'

render ha-single "$BACKEND_DEPLOYMENT"
ha_lacks "one replica, flag off: backend is not lease-gated" ha-single 'HighAvailability__Enabled'
ha_lacks "one replica, flag off: readiness stays on /healthz" ha-single 'path: /readyz'
ha_has "one replica, flag off: rollout never drops the running pod" ha-single 'maxUnavailable: 0'

render ha-pair-multi "$BACKEND_DEPLOYMENT" "${HA[@]}" --set backend.replicaCount=2
ha_has "pair with two replicas each: allowed, readiness follows the active pod" ha-pair-multi 'path: /readyz'

echo
echo "helpdesk-mcp spec source (DUPLOAI-5969)"
# The Helpdesk MCP server stays not-ready until it has fetched the backend's OpenAPI spec. Through the public URL that
# waits on the load balancer, DNS and certificate (about 8 minutes on a new GKE Gateway), and never succeeds where a
# pod can't reach its own public URL. The spec is unauthenticated, so it comes from the backend Service in-cluster.
# DUPLO_HOST stays the public URL: tool calls carry the user's token, as the portal would see it.
# assert_has/assert_lacks here are the fixed-string, any-line versions redefined above: keep each needle on one line.
render mcp templates/helpdesk-mcp/deployment.yaml --set config.authFrontendBaseUrl=https://hd.example.com
assert_has "helpdesk-mcp fetches its spec from the in-cluster backend Service" mcp \
  'value: "http://test-helpdesk-backend:60021/swagger/v1/swagger.json"'
assert_has "helpdesk-mcp still sends tool calls to the public URL" mcp 'value: "https://hd.example.com"'
assert_lacks "helpdesk-mcp does not fetch its spec through the public URL" mcp 'hd.example.com/swagger'
render mcp-port templates/helpdesk-mcp/deployment.yaml --set backend.service.port=8080 --set fullnameOverride=hd
assert_has "the spec URL follows the backend Service's name and port" mcp-port \
  'value: "http://hd-backend:8080/swagger/v1/swagger.json"'

echo
echo "customer pod hooks: priorityClassName and extraVolumes / extraVolumeMounts / extraInitContainers (DUPLOAI-6282)"
# Every workload takes the same four customer-owned values, so a customer can mount a CA, add an init container or set a
# priority class without a patch. They are purely additive: the chart's own entries render first and are untouched, and
# with none of them set the pod spec carries no trace of them.
HOOK_ENABLE=(
  --set coreMcp.enabled=true
  --set config.duploMasterUrl=https://example.test
  --set duploAgent.enabled=true
  --set helpdeskMcp.enabled=true
  --set installer.enabled=true
  --set slackBackend.enabled=true
  --set teamsBackend.enabled=true
  --set xterm.enabled=true
  --set qdrant.enabled=true
  --set collector.enabled=true
  --set bedrockSubscription.enabled=true
  --set mongodbBackup.enabled=true
  --set secrets.authProvisioningToken=dahp_x
  --set firstRunSetup.llm.bedrock.iamRoleArn=arn:aws:iam::1:role/r
  --set config.infraRegion=eu-west-1
  "${CH_IMPORT_CLAIM[@]}"
)
# <values path>|<template>. Pods that run as more than one workload share a template, never a values path.
HOOK_PODS=(
  "backend|templates/backend/deployment.yaml"
  "duploAgent|templates/duplo-agent/deployment.yaml"
  "helpdeskMcp|templates/helpdesk-mcp/deployment.yaml"
  "coreMcp|templates/core-mcp/deployment.yaml"
  "collector|templates/collector/deployment.yaml"
  "frontend|templates/frontend/deployment.yaml"
  "xterm|templates/xterm/deployment.yaml"
  "slackBackend|templates/slack-backend/deployment.yaml"
  "teamsBackend|templates/teams-backend/deployment.yaml"
  "qdrant|templates/qdrant/statefulset.yaml"
  "installer|templates/installer/statefulset.yaml"
  "clickhouse|templates/clickhouse/statefulset.yaml"
  "mongodb.selfHosted|templates/mongodb/statefulset.yaml"
)
HOOK_JOBS=(
  "firstRunSetup|templates/first-run-setup/job.yaml"
  "bedrockSubscription|templates/bedrock-subscription/job.yaml"
  "mongodbBackup|templates/mongodb-backup/cronjob.yaml"
  "clickhouse|templates/clickhouse/import-bitnami-job.yaml"
)

for entry in "${HOOK_PODS[@]}" "${HOOK_JOBS[@]}"; do
  path="${entry%%|*}"
  template="${entry#*|}"
  name="hook-$(basename "$(dirname "$template")")-$(basename "$template" .yaml)"
  render "$name-off" "$template" "${HOOK_ENABLE[@]}" "${SELF_HOSTED[@]}"
  assert_lacks "$path ($name): no priorityClassName unless set" "$name-off" 'priorityClassName'
  # assert_lacks here is the fixed-string version, so a regex alternation would be searched for literally.
  assert_lacks "$path ($name): no extraInitContainers unless set" "$name-off" 'extra-init'
  assert_lacks "$path ($name): no extraVolumes unless set" "$name-off" 'extra-vol'
done
for entry in "${HOOK_PODS[@]}"; do
  path="${entry%%|*}"
  template="${entry#*|}"
  name="hook-$(basename "$(dirname "$template")")-$(basename "$template" .yaml)"
  render "$name-on" "$template" "${HOOK_ENABLE[@]}" "${SELF_HOSTED[@]}" \
    --set "$path.priorityClassName=hook-pc" \
    --set "$path.extraInitContainers[0].name=extra-init" \
    --set "$path.extraInitContainers[0].image=busybox" \
    --set "$path.extraVolumes[0].name=extra-vol" \
    --set "$path.extraVolumes[0].emptyDir.sizeLimit=1Mi" \
    --set "$path.extraVolumeMounts[0].name=extra-vol" \
    --set "$path.extraVolumeMounts[0].mountPath=/extra"
  assert_has "$path ($name): priorityClassName renders" "$name-on" 'priorityClassName: "hook-pc"'
  assert_has "$path ($name): extraInitContainers render" "$name-on" 'name: extra-init'
  assert_has "$path ($name): extraVolumes render" "$name-on" 'name: extra-vol'
  assert_has "$path ($name): extraVolumeMounts render" "$name-on" 'mountPath: /extra'
done
for entry in "${HOOK_JOBS[@]}"; do
  path="${entry%%|*}"
  template="${entry#*|}"
  name="hook-$(basename "$(dirname "$template")")-$(basename "$template" .yaml)"
  render "$name-on" "$template" "${HOOK_ENABLE[@]}" "${SELF_HOSTED[@]}" --set "$path.priorityClassName=hook-pc"
  assert_has "$path ($name): Job priorityClassName renders" "$name-on" 'priorityClassName: "hook-pc"'
done

# langfuse-stack pins its sub-chart fullnameOverrides to release "helpdesk", so this one can't go through render().
helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" \
  --show-only templates/langfuse-proxy/deployment.yaml \
  --set langfuse-stack.enabled=true \
  --set langfuse-stack.langfuse.nextauth.url=https://langfuse.example.test \
  --set langfuseProxy.hostname=langfuse.example.test \
  --set langfuseProxy.portalHost=https://example.test \
  --set clickhouse.enabled=true --set clickhouse.auth.password=ci-placeholder \
  --set langfuseProxy.priorityClassName=hook-pc \
  --set 'langfuseProxy.extraInitContainers[0].name=extra-init' --set 'langfuseProxy.extraInitContainers[0].image=busybox' \
  --set 'langfuseProxy.extraVolumes[0].name=extra-vol' --set 'langfuseProxy.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'langfuseProxy.extraVolumeMounts[0].name=extra-vol' --set 'langfuseProxy.extraVolumeMounts[0].mountPath=/extra' \
  > "$RENDER_DIR/hook-langfuse-proxy.yaml"
assert_has "langfuseProxy: priorityClassName renders" hook-langfuse-proxy 'priorityClassName: "hook-pc"'
assert_has "langfuseProxy: extraInitContainers render" hook-langfuse-proxy 'name: extra-init'
assert_has "langfuseProxy: extraVolumes render" hook-langfuse-proxy 'name: extra-vol'
assert_has "langfuseProxy: extraVolumeMounts render" hook-langfuse-proxy 'mountPath: /extra'

# global.priorityClassName is the default for every pod and Job; a component's own value wins.
for entry in "${HOOK_PODS[@]}" "${HOOK_JOBS[@]}"; do
  path="${entry%%|*}"
  template="${entry#*|}"
  name="hook-$(basename "$(dirname "$template")")-$(basename "$template" .yaml)"
  render "$name-global" "$template" "${HOOK_ENABLE[@]}" "${SELF_HOSTED[@]}" --set global.priorityClassName=global-pc
  assert_has "$path ($name): global.priorityClassName is the default" "$name-global" 'priorityClassName: "global-pc"'
  render "$name-own" "$template" "${HOOK_ENABLE[@]}" "${SELF_HOSTED[@]}" --set global.priorityClassName=global-pc \
    --set "$path.priorityClassName=own-pc"
  assert_has "$path ($name): its own priorityClassName wins over the global one" "$name-own" 'priorityClassName: "own-pc"'
  assert_lacks "$path ($name): the global value is not rendered as well" "$name-own" 'global-pc'
done

echo "customer pod hooks: upgrader bootstrap Job and langfuse-proxy allowedRoles"
ub_render ub-pc-off
ub_lacks "upgrader bootstrap: no priorityClassName unless set" ub-pc-off 'priorityClassName'
ub_render ub-pc --set upgrader.bootstrap.priorityClassName=ub-pc
ub_has "upgrader bootstrap: its own priorityClassName renders" ub-pc 'priorityClassName: "ub-pc"'
ub_render ub-pc-global --set global.priorityClassName=global-pc
ub_has "upgrader bootstrap: global.priorityClassName is the default" ub-pc-global 'priorityClassName: "global-pc"'
ub_render ub-pc-own --set global.priorityClassName=global-pc --set upgrader.bootstrap.priorityClassName=ub-pc
ub_has "upgrader bootstrap: its own priorityClassName wins over the global one" ub-pc-own 'priorityClassName: "ub-pc"'
ub_lacks "upgrader bootstrap: the global value is not rendered as well" ub-pc-own 'global-pc'

# ALLOWED_ROLES is a chart value that renders ahead of extraEnv, so extraEnv stays empty and the customer's.
LF_ARGS=(
  --show-only templates/langfuse-proxy/deployment.yaml
  --set langfuse-stack.enabled=true
  --set langfuse-stack.langfuse.nextauth.url=https://langfuse.example.test
  --set langfuseProxy.hostname=langfuse.example.test
  --set langfuseProxy.portalHost=https://example.test
  --set clickhouse.enabled=true --set clickhouse.auth.password=ci-placeholder
)
helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LF_ARGS[@]}" > "$RENDER_DIR/lf-roles-default.yaml"
assert_has "langfuseProxy: ALLOWED_ROLES defaults to Administrator" lf-roles-default 'name: ALLOWED_ROLES'
helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LF_ARGS[@]}" --set langfuseProxy.allowedRoles=Operator \
  --set 'langfuseProxy.extraEnv[0].name=CUSTOM_VAR' --set 'langfuseProxy.extraEnv[0].value=1' > "$RENDER_DIR/lf-roles-extra.yaml"
assert_has "langfuseProxy: allowedRoles sets the roles" lf-roles-extra 'value: "Operator"'
assert_has "langfuseProxy: a customer extraEnv keeps ALLOWED_ROLES" lf-roles-extra 'name: ALLOWED_ROLES'
assert_has "langfuseProxy: extraEnv renders" lf-roles-extra 'name: CUSTOM_VAR'
helm template helpdesk "$CHART_DIR" "${BASE_ARGS[@]}" "${LF_ARGS[@]}" --set langfuseProxy.allowedRoles= > "$RENDER_DIR/lf-roles-none.yaml"
assert_lacks "langfuseProxy: an empty allowedRoles renders no ALLOWED_ROLES" lf-roles-none 'ALLOWED_ROLES'

# The extras come after the chart's own entries and never displace them, with the custom CA wired in as well.
render hook-order templates/helpdesk-mcp/deployment.yaml "${CA_INLINE[@]}" \
  --set 'helpdeskMcp.extraInitContainers[0].name=extra-init' --set 'helpdeskMcp.extraInitContainers[0].image=busybox' \
  --set 'helpdeskMcp.extraVolumes[0].name=extra-vol' --set 'helpdeskMcp.extraVolumes[0].emptyDir.sizeLimit=1Mi' \
  --set 'helpdeskMcp.extraVolumeMounts[0].name=extra-vol' --set 'helpdeskMcp.extraVolumeMounts[0].mountPath=/extra'
hook_order() { # <label> <first> <second>: <first> appears before <second> in the render
  local first second
  first="$(grep -n -m1 -- "$2" "$RENDER_DIR/hook-order.yaml" | cut -d: -f1)"
  second="$(grep -n -m1 -- "$3" "$RENDER_DIR/hook-order.yaml" | cut -d: -f1)"
  if [ -n "$first" ] && [ -n "$second" ] && [ "$first" -lt "$second" ]; then pass "$1"; else fail "$1" "$2 line ${first:-none}, $3 line ${second:-none}"; fi
}
hook_order "the chart's CA init container renders before extraInitContainers" 'name: custom-ca-bundle' 'name: extra-init'
# Anchored on the volume bodies: the first `name: custom-ca-source` is the init container's mount, which precedes the
# volumes whichever way they are ordered.
hook_order "the chart's CA volume renders before extraVolumes" 'sizeLimit: 5Mi' 'sizeLimit: 1Mi'
hook_order "the chart's CA mount renders before extraVolumeMounts" 'mountPath: /etc/ssl/custom-ca' 'mountPath: /extra'

# ── Backend active/standby (backend.activeStandby.enabled) ───────────────────────────────────
# Uses grep-based checks under its own names: assert_has/assert_lacks are redefined more than once above.
ha_has() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then pass "$1"; else fail "$1" "missing: $3"; fi; }
ha_lacks() { if grep -Fq -- "$3" "$RENDER_DIR/$2.yaml"; then fail "$1" "unexpected: $3"; else pass "$1"; fi; }
ha_render_fails() {
  local label="$1" fragment="$2" output
  shift 2
  if output="$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "$@" 2>&1)"; then
    fail "$label" "render succeeded, expected a failure"
  elif printf '%s' "$output" | grep -Fq -- "$fragment"; then
    pass "$label"
  else
    fail "$label" "expected: $fragment" "actual:   $output"
  fi
}
HA=(
  --set backend.activeStandby.enabled=true
  --set mongodb.enabled=false
  --set mongodb.selfHosted.enabled=false
)
HA_GATEWAY=(
  --set gateway.enabled=true
  --set gateway.tls.secretName=hd-tls
  --set config.authFrontendBaseUrl=https://hd.example.test
)

echo
echo "backend active/standby"
helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${HA_GATEWAY[@]}" > "$RENDER_DIR/ha-off.yaml"
ha_lacks "off by default: backend is not told to run active/standby" ha-off 'HighAvailability__Enabled'
ha_has "off by default: ALB checks /healthz" ha-off 'alb.ingress.kubernetes.io/healthcheck-path: /healthz'
ha_lacks "off by default: no load balancer check on /readyz" ha-off '/readyz'

helm template test "$CHART_DIR" "${BASE_ARGS[@]}" "${HA_GATEWAY[@]}" "${HA[@]}" > "$RENDER_DIR/ha-on.yaml"
ha_has "on: backend is told to run active/standby" ha-on '- name: HighAvailability__Enabled'
ha_has "on: ALB sends users only to the active backend" ha-on 'alb.ingress.kubernetes.io/healthcheck-path: /readyz'
ha_has "on: GKE health check follows the active backend" ha-on 'requestPath: /readyz'

# The pod's own probes stay on /healthz: a standby must be Ready, or rollouts and `helm --wait` never finish.
render ha-backend "$BACKEND_DEPLOYMENT" "${HA[@]}"
ha_lacks "on: no pod probe moves to /readyz" ha-backend 'path: /readyz'
ha_has "on: rollout still surges one pod, which stands by until the old one stops" ha-backend 'maxSurge: 1'

ha_render_fails "on: an in-cluster MongoDB is refused" "needs a MongoDB that every install of the pair can reach" \
  --set backend.activeStandby.enabled=true
ha_render_fails "on: the Bitnami MongoDB is refused" "needs a MongoDB that every install of the pair can reach" \
  "${HA[@]}" --set mongodb.enabled=true --set mongodb.auth.rootPassword=x
# More than one backend pod in one install: the chart turns the lease gate on by itself, and the Service and the
# rollout have to follow the one active pod.
render ha-multi "$BACKEND_DEPLOYMENT" --set backend.replicaCount=2
ha_has "two replicas: backend is told to run lease-gated without the flag" ha-multi '- name: HighAvailability__Enabled'
ha_has "two replicas: readiness follows the active pod" ha-multi 'path: /readyz'
ha_has "two replicas: readiness outlasts the backend's own database check" ha-multi 'timeoutSeconds: 4'
ha_has "two replicas: liveness and startup stay on /healthz" ha-multi 'path: /healthz'
ha_has "two replicas: the rollout may take every pod down, or it would stall on unready standbys" ha-multi 'maxUnavailable: 100%'
render ha-multi-svc templates/backend/service.yaml --set backend.replicaCount=2
ha_has "two replicas: ALB sends users only to the active pod" ha-multi-svc 'healthcheck-path: /readyz'

render ha-hpa "$BACKEND_DEPLOYMENT" --set backend.hpa.enabled=true
ha_has "HPA: backend is told to run lease-gated" ha-hpa '- name: HighAvailability__Enabled'
ha_has "HPA: readiness follows the active pod" ha-hpa 'path: /readyz'

render ha-single "$BACKEND_DEPLOYMENT"
ha_lacks "one replica, flag off: backend is not lease-gated" ha-single 'HighAvailability__Enabled'
ha_lacks "one replica, flag off: readiness stays on /healthz" ha-single 'path: /readyz'
ha_has "one replica, flag off: rollout never drops the running pod" ha-single 'maxUnavailable: 0'

render ha-pair-multi "$BACKEND_DEPLOYMENT" "${HA[@]}" --set backend.replicaCount=2
ha_has "pair with two replicas each: allowed, readiness follows the active pod" ha-pair-multi 'path: /readyz'

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
