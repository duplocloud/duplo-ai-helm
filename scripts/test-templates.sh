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
BACKUP_IMAGE_DEFAULT="quay.io/duplocloud/mongodb:7.0.14"
# The image the mongodb sub-chart itself is pinned to. The backup fix must not move this.
MONGODB_IMAGE_PINNED="quay.io/duplocloud/mongodb:7.0.14-debian-12-r3"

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

# The Bitnami sub-chart is no longer the default provider; these cases select it explicitly.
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

# mongodb.selfHosted (added later, PR #28) gives the backup container its own provider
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
  "quay.io/duplocloud/dhi-mongodb@sha256:167d4ac8c9fb81671f8d209fab66af103fbf94302ca7106f373fab0482a14e19" selfhosted-hardened-inherit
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

render installer-placed "$INSTALLER_DIR/statefulset.yaml" \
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
          env:
            - name: Extensions__InstallerUrl
              value: \"http://test-helpdesk-installer:8080\"
            - name: Licensing__ConsoleUrl
              value: \"https://console.duplocloud.com\"
          livenessProbe:"
render installer-backend-extra templates/backend/deployment.yaml \
  --set 'backend.extraEnv[0].name=EXTRA' --set 'backend.extraEnv[0].value=on-call'
assert_has "backend.extraEnv follows Extensions__InstallerUrl" installer-backend-extra "
          env:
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
assert_lacks "without the installer, the backend renders no env" installer-backend-off '^          env:'
render installer-backend-off-extra templates/backend/deployment.yaml --set installer.enabled=false \
  --set 'backend.extraEnv[0].name=EXTRA' --set 'backend.extraEnv[0].value=on-call'
assert_has "without the installer, the backend still gets backend.extraEnv" installer-backend-off-extra "
          env:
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
assert_contains "Bedrock job keeps the completion message" 'echo "Bedrock subscription setup complete."' bedrock-default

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
# loopback. A socket is reached through the filesystem, so dind and networkEgress render together.
DIND_EGRESS=(--set duploAgent.enabled=true --set duploAgent.dind.enabled=true --set duploAgent.networkEgress.enabled=true)
render dind-egress "$AGENT_DEPLOYMENT" "${DIND_EGRESS[@]}"
assert_has "dind: renders alongside networkEgress" dind-egress '            - name: CCA_SANDBOX_NETWORK
              value: "1"'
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
assert_has "egress: the allowlist is on by default" agent-default '            - name: CCA_SANDBOX_NETWORK
              value: "1"'
assert_contains "dind: on by default, on the socket" "exec dockerd --host=unix:///var/run/dind/docker.sock" agent-default
assert_has "egress: allowDefaults is off by default" agent-default '            - name: CCA_SANDBOX_ALLOW_DEFAULTS
              value: "0"'

render dind-off "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set duploAgent.dind.enabled=false
assert_lacks "dind off: no socket volume or DOCKER_HOST" dind-off 'dind-socket|DOCKER_HOST'
assert_has "egress: still on with dind off" dind-off '            - name: CCA_SANDBOX_NETWORK
              value: "1"'

# The agent reads an unset CCA_SANDBOX_NETWORK as on, so networkEgress.enabled=false must render "0".
render egress-off "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set duploAgent.networkEgress.enabled=false
assert_has "egress off: renders CCA_SANDBOX_NETWORK=0" egress-off '            - name: CCA_SANDBOX_NETWORK
              value: "0"'
assert_count "egress off: CCA_SANDBOX_NETWORK is set once" "name: CCA_SANDBOX_NETWORK" 1 egress-off
render egress-off-extraenv "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true --set duploAgent.networkEgress.enabled=false \
  --set "duploAgent.extraEnv[0].name=CCA_SANDBOX_NETWORK" --set-string "duploAgent.extraEnv[0].value=1"
assert_count "egress off: an extraEnv CCA_SANDBOX_NETWORK is left as the only entry" "name: CCA_SANDBOX_NETWORK" 1 egress-off-extraenv
assert_lacks "egress off: the chart does not override extraEnv with 0" egress-off-extraenv 'value: "0"$'
render egress-on-extraenv-off "$AGENT_DEPLOYMENT" --set duploAgent.enabled=true \
  --set "duploAgent.extraEnv[0].name=CCA_SANDBOX_NETWORK" --set-string "duploAgent.extraEnv[0].value=0"
assert_count "egress on: an extraEnv CCA_SANDBOX_NETWORK is left as the only entry" "name: CCA_SANDBOX_NETWORK" 1 egress-on-extraenv-off
assert_has "egress on: the chart does not override an extraEnv 0 with 1" egress-on-extraenv-off '            - name: CCA_SANDBOX_NETWORK
              value: "0"'

echo
echo "mongodb provider default (DUPLOAI-4525)"

MONGODB_SECRET=templates/mongodb/secret.yaml
MONGODB_STATEFULSET=templates/mongodb/statefulset.yaml

render mongo-provider-default "$MONGODB_STATEFULSET"
assert_uses "the self-hosted StatefulSet is the default, on the hardened image" \
  "quay.io/duplocloud/dhi-mongodb@sha256:0c95df57953768769685395fd0caacdf222ac8840587e2a4a13f46cc27946b2c" mongo-provider-default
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

assert_contains "the bootstrap stops on a second move instead of serving the earlier copy" \
  "a newer Bitnami dump is waiting" mongo-provider-default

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

if [ "$failures" -ne 0 ]; then
  printf '\n%d assertion(s) failed\n' "$failures"
  exit 1
fi

echo
echo "all template assertions passed"
