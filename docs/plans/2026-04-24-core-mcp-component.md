# Core MCP Component Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Add DuploCloud platform MCP server as an optional component and rename existing MCP server for clarity.

**Architecture:** Rename `duploMcpServer` → `helpdeskMcp` throughout the chart, then add new `coreMcp` component with HTTP transport, request-scoped authentication, and conditional deployment based on `config.duploMasterUrl`.

**Tech Stack:** Kubernetes Helm chart, YAML templates, Go templates

---

## Task 1: Create Feature Branch

**Step 1: Create feature branch**

Run:
```bash
git checkout -b feature/add-core-mcp-component
```

Expected: Branch created and switched

**Step 2: Verify clean working tree**

Run:
```bash
git status
```

Expected: "On branch feature/add-core-mcp-component" with clean working tree

---

## Task 2: Rename duploMcpServer to helpdeskMcp in values.yaml

**Files:**
- Modify: `values.yaml:809-890`

**Step 1: Rename duploMcpServer section to helpdeskMcp**

In `values.yaml`, change line 809 from:
```yaml
duploMcpServer:
```

to:
```yaml
helpdeskMcp:
```

**Step 2: Update enabled default comment**

Update the comment on line 810 to clarify it's always enabled:
```yaml
  # -- Enable the Helpdesk MCP Server deployment and service (always enabled for helpdesk functionality)
  enabled: true
```

**Step 3: Verify YAML syntax**

Run:
```bash
helm template . --debug 2>&1 | head -20
```

Expected: No YAML parsing errors

**Step 4: Commit the rename**

Run:
```bash
git add values.yaml
git commit -m "refactor(mcp): rename duploMcpServer to helpdeskMcp in values

BREAKING CHANGE: duploMcpServer configuration key renamed to helpdeskMcp.
Users with custom values must update their overrides.

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 3: Rename template directory duplo-mcp to helpdesk-mcp

**Files:**
- Rename: `templates/duplo-mcp/` → `templates/helpdesk-mcp/`

**Step 1: Rename directory**

Run:
```bash
git mv templates/duplo-mcp templates/helpdesk-mcp
```

**Step 2: Verify rename**

Run:
```bash
ls -la templates/helpdesk-mcp/
```

Expected: Shows deployment.yaml and service.yaml

**Step 3: Commit the rename**

Run:
```bash
git commit -m "refactor(mcp): rename template directory to helpdesk-mcp

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 4: Update helpdesk-mcp deployment template references

**Files:**
- Modify: `templates/helpdesk-mcp/deployment.yaml:1-70`

**Step 1: Update conditional check (line 1)**

Change:
```yaml
{{- if .Values.duploMcpServer.enabled }}
```

to:
```yaml
{{- if .Values.helpdeskMcp.enabled }}
```

**Step 2: Update component label (line 9)**

Change:
```yaml
    app.kubernetes.io/component: mcp-server
```

to:
```yaml
    app.kubernetes.io/component: helpdesk-mcp
```

**Step 3: Update resource name (line 5)**

Change:
```yaml
  name: {{ include "duplo-ai-helpdesk.fullname" . }}-mcp-server
```

to:
```yaml
  name: {{ include "duplo-ai-helpdesk.fullname" . }}-helpdesk-mcp
```

**Step 4: Update replicaCount reference (line 11)**

Change:
```yaml
  replicas: {{ .Values.duploMcpServer.replicaCount }}
```

to:
```yaml
  replicas: {{ .Values.helpdeskMcp.replicaCount }}
```

**Step 5: Update selector labels helper (line 14)**

Change:
```yaml
      {{- include "duplo-ai-helpdesk.duploMcpServer.selectorLabels" . | nindent 6 }}
```

to:
```yaml
      {{- include "duplo-ai-helpdesk.helpdeskMcp.selectorLabels" . | nindent 6 }}
```

**Step 6: Update podAnnotations reference (line 19)**

Change:
```yaml
        {{- with .Values.duploMcpServer.podAnnotations }}
```

to:
```yaml
        {{- with .Values.helpdeskMcp.podAnnotations }}
```

**Step 7: Update selector labels in pod template (line 23)**

Change:
```yaml
        {{- include "duplo-ai-helpdesk.duploMcpServer.selectorLabels" . | nindent 8 }}
```

to:
```yaml
        {{- include "duplo-ai-helpdesk.helpdeskMcp.selectorLabels" . | nindent 8 }}
```

**Step 8: Update podSecurityContext reference (line 30)**

Change:
```yaml
        {{- toYaml .Values.duploMcpServer.podSecurityContext | nindent 8 }}
```

to:
```yaml
        {{- toYaml .Values.helpdeskMcp.podSecurityContext | nindent 8 }}
```

**Step 9: Update container name (line 32)**

Change:
```yaml
        - name: mcp-server
```

to:
```yaml
        - name: helpdesk-mcp
```

**Step 10: Update all remaining .Values.duploMcpServer references**

Replace all occurrences of `.Values.duploMcpServer` with `.Values.helpdeskMcp`:
- Line 34: securityContext
- Line 35: image.repository and image.tag
- Line 36: image.pullPolicy
- Line 39: service.targetPort
- Line 42: livenessProbe
- Line 43: readinessProbe
- Line 45: startupProbe
- Line 48: resources
- Line 54: extraEnv
- Line 57: nodeSelector (appears twice)
- Line 62: affinity
- Line 66: tolerations

**Step 11: Verify template renders**

Run:
```bash
helm template . --set helpdeskMcp.enabled=true | grep -A 20 "kind: Deployment" | grep -A 20 "helpdesk-mcp"
```

Expected: Shows Deployment with updated names

**Step 12: Commit deployment template updates**

Run:
```bash
git add templates/helpdesk-mcp/deployment.yaml
git commit -m "refactor(mcp): update helpdesk-mcp deployment template references

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 5: Update helpdesk-mcp service template references

**Files:**
- Modify: `templates/helpdesk-mcp/service.yaml:1-25`

**Step 1: Update conditional check (line 1)**

Change:
```yaml
{{- if .Values.duploMcpServer.enabled -}}
```

to:
```yaml
{{- if .Values.helpdeskMcp.enabled -}}
```

**Step 2: Update service name (line 5)**

Change:
```yaml
  name: {{ include "duplo-ai-helpdesk.fullname" . }}-mcp-server
```

to:
```yaml
  name: {{ include "duplo-ai-helpdesk.fullname" . }}-helpdesk-mcp
```

**Step 3: Update component label (line 9)**

Change:
```yaml
    app.kubernetes.io/component: mcp-server
```

to:
```yaml
    app.kubernetes.io/component: helpdesk-mcp
```

**Step 4: Update selector label (line 16)**

Change:
```yaml
    app.kubernetes.io/component: mcp-server
```

to:
```yaml
    app.kubernetes.io/component: helpdesk-mcp
```

**Step 5: Update service type reference (line 13)**

Change:
```yaml
  type: {{ .Values.duploMcpServer.service.type }}
```

to:
```yaml
  type: {{ .Values.helpdeskMcp.service.type }}
```

**Step 6: Update port references (lines 20-21)**

Change:
```yaml
      port: {{ .Values.duploMcpServer.service.port }}
      targetPort: {{ .Values.duploMcpServer.service.targetPort }}
```

to:
```yaml
      port: {{ .Values.helpdeskMcp.service.port }}
      targetPort: {{ .Values.helpdeskMcp.service.targetPort }}
```

**Step 7: Update nodePort reference (line 22)**

Change:
```yaml
      {{- if and (eq .Values.duploMcpServer.service.type "NodePort") .Values.duploMcpServer.service.nodePort }}
      nodePort: {{ .Values.duploMcpServer.service.nodePort }}
```

to:
```yaml
      {{- if and (eq .Values.helpdeskMcp.service.type "NodePort") .Values.helpdeskMcp.service.nodePort }}
      nodePort: {{ .Values.helpdeskMcp.service.nodePort }}
```

**Step 8: Verify service template renders**

Run:
```bash
helm template . --set helpdeskMcp.enabled=true | grep -A 15 "kind: Service" | grep -A 15 "helpdesk-mcp"
```

Expected: Shows Service with updated names

**Step 9: Commit service template updates**

Run:
```bash
git add templates/helpdesk-mcp/service.yaml
git commit -m "refactor(mcp): update helpdesk-mcp service template references

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 6: Update _helpers.tpl with helpdeskMcp selector labels

**Files:**
- Modify: `templates/_helpers.tpl:182-187`

**Step 1: Add helpdeskMcp selector labels helper**

After line 187, add new helper:
```yaml
{{/*
HelpdeskMcp selector labels
*/}}
{{- define "duplo-ai-helpdesk.helpdeskMcp.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: helpdesk-mcp
{{- end }}
```

**Step 2: Keep duploMcpServer helper for now (deprecation)**

Leave the existing `duplo-ai-helpdesk.duploMcpServer.selectorLabels` helper at lines 182-187 unchanged (maintains backwards compatibility in templates temporarily).

**Step 3: Verify helpers render**

Run:
```bash
helm template . --set helpdeskMcp.enabled=true --show-only templates/helpdesk-mcp/deployment.yaml | grep "app.kubernetes.io/component: helpdesk-mcp"
```

Expected: Shows the component label

**Step 4: Commit helper updates**

Run:
```bash
git add templates/_helpers.tpl
git commit -m "feat(mcp): add helpdeskMcp selector labels helper

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 7: Update ingress template for helpdeskMcp routing

**Files:**
- Modify: `templates/_helpers.tpl:204-228`
- Modify: `templates/ingress.yaml:1-39`

**Step 1: Update ingress rule helper in _helpers.tpl**

Change lines 218-221 from:
```yaml
            {{- else if eq .service "mcp-server" }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-mcp-server
            port:
              number: {{ $ctx.Values.duploMcpServer.service.port }}
```

to:
```yaml
            {{- else if eq .service "helpdesk-mcp" }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-helpdesk-mcp
            port:
              number: {{ $ctx.Values.helpdeskMcp.service.port }}
```

**Step 2: Verify ingress template renders**

Run:
```bash
helm template . --set helpdeskMcp.enabled=true --set config.authFrontendBaseUrl="https://test.example.com" | grep -A 30 "kind: Ingress"
```

Expected: Shows Ingress with helpdesk-mcp service routing

**Step 3: Commit ingress helper update**

Run:
```bash
git add templates/_helpers.tpl
git commit -m "refactor(mcp): update ingress routing for helpdeskMcp

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 8: Update values.yaml ingress paths for helpdeskMcp

**Files:**
- Modify: `values.yaml:440-443`

**Step 1: Update service reference in ingress paths**

Change lines 440-443 from:
```yaml
    - path: /mcp
      pathType: Prefix
      service: mcp-server
      port: 8000
```

to:
```yaml
    - path: /mcp
      pathType: Prefix
      service: helpdesk-mcp
      port: 8000
```

**Step 2: Verify values are valid**

Run:
```bash
helm template . --set config.authFrontendBaseUrl="https://test.example.com" | grep -A 5 "/mcp"
```

Expected: Shows /mcp path routing to helpdesk-mcp service

**Step 3: Commit values.yaml ingress update**

Run:
```bash
git add values.yaml
git commit -m "refactor(mcp): update ingress path service reference to helpdesk-mcp

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 9: Update validate template for helpdeskMcp

**Files:**
- Modify: `templates/_helpers.tpl:126-152`

**Step 1: Update validation logic (line 147-148)**

Change:
```yaml
    {{- if and (eq .service "mcp-server") (not $.Values.duploMcpServer.enabled) }}
    {{- fail "internalIngress has a path routing to 'mcp-server' but duploMcpServer.enabled=false. Set duploMcpServer.enabled=true or remove the mcp-server path from internalIngress.paths." }}
```

to:
```yaml
    {{- if and (eq .service "helpdesk-mcp") (not $.Values.helpdeskMcp.enabled) }}
    {{- fail "internalIngress has a path routing to 'helpdesk-mcp' but helpdeskMcp.enabled=false. Set helpdeskMcp.enabled=true or remove the helpdesk-mcp path from internalIngress.paths." }}
```

**Step 2: Add validation for coreMcp (after existing mcp validation)**

After line 149, add:
```yaml
    {{- if and (eq .service "core-mcp") (not $.Values.coreMcp.enabled) }}
    {{- fail "internalIngress has a path routing to 'core-mcp' but coreMcp.enabled=false. Set coreMcp.enabled=true or remove the core-mcp path from internalIngress.paths." }}
    {{- end }}
```

**Step 3: Test validation works**

Run:
```bash
helm template . --set helpdeskMcp.enabled=true 2>&1 | tail -5
```

Expected: No validation errors

**Step 4: Commit validation updates**

Run:
```bash
git add templates/_helpers.tpl
git commit -m "refactor(mcp): update validation for helpdeskMcp and add coreMcp validation

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 10: Create core-mcp deployment template

**Files:**
- Create: `templates/core-mcp/deployment.yaml`

**Step 1: Create directory**

Run:
```bash
mkdir -p templates/core-mcp
```

**Step 2: Create deployment template**

Create file `templates/core-mcp/deployment.yaml`:
```yaml
{{- if and .Values.coreMcp.enabled .Values.config.duploMasterUrl }}
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ include "duplo-ai-helpdesk.fullname" . }}-core-mcp
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "duplo-ai-helpdesk.labels" . | nindent 4 }}
    app.kubernetes.io/component: core-mcp
spec:
  replicas: {{ .Values.coreMcp.replicaCount }}
  selector:
    matchLabels:
      {{- include "duplo-ai-helpdesk.coreMcp.selectorLabels" . | nindent 6 }}
  template:
    metadata:
      annotations:
        {{- include "duplo-ai-helpdesk.buildAnnotations" . | nindent 8 }}
        {{- with .Values.coreMcp.podAnnotations }}
        {{- toYaml . | nindent 8 }}
        {{- end }}
      labels:
        {{- include "duplo-ai-helpdesk.coreMcp.selectorLabels" . | nindent 8 }}
    spec:
      {{- with .Values.imagePullSecrets }}
      imagePullSecrets:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      securityContext:
        {{- toYaml .Values.coreMcp.podSecurityContext | nindent 8 }}
      containers:
        - name: core-mcp
          securityContext:
            {{- toYaml .Values.coreMcp.securityContext | nindent 12 }}
          image: "{{ .Values.coreMcp.image.repository }}:{{ .Values.coreMcp.image.tag }}"
          imagePullPolicy: {{ .Values.coreMcp.image.pullPolicy }}
          args:
            - "mcp"
            - "--transport"
            - "http"
          ports:
            - name: http
              containerPort: {{ .Values.coreMcp.service.targetPort }}
              protocol: TCP
          livenessProbe:
            {{- toYaml .Values.coreMcp.livenessProbe | nindent 12 }}
          readinessProbe:
            {{- toYaml .Values.coreMcp.readinessProbe | nindent 12 }}
          startupProbe:
            {{- toYaml .Values.coreMcp.startupProbe | nindent 12 }}
          resources:
            {{- toYaml .Values.coreMcp.resources | nindent 12 }}
          env:
            - name: DUPLO_HOST
              value: {{ .Values.config.duploMasterUrl | quote }}
            - name: DUPLO_MCP_TRANSPORT
              value: "http"
            {{- with .Values.coreMcp.extraEnv }}
            {{- toYaml . | nindent 12 }}
            {{- end }}
      {{- $nodeSelector := merge .Values.coreMcp.nodeSelector .Values.nodeSelector }}
      {{- with $nodeSelector }}
      nodeSelector:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with .Values.coreMcp.affinity }}
      affinity:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with .Values.coreMcp.tolerations }}
      tolerations:
        {{- toYaml . | nindent 8 }}
      {{- end }}
{{- end }}
```

**Step 3: Verify template syntax**

Run:
```bash
helm template . --set coreMcp.enabled=true --set config.duploMasterUrl="https://portal.example.com" --show-only templates/core-mcp/deployment.yaml
```

Expected: Valid Deployment YAML output

**Step 4: Commit core-mcp deployment**

Run:
```bash
git add templates/core-mcp/deployment.yaml
git commit -m "feat(mcp): add core-mcp deployment template

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 11: Create core-mcp service template

**Files:**
- Create: `templates/core-mcp/service.yaml`

**Step 1: Create service template**

Create file `templates/core-mcp/service.yaml`:
```yaml
{{- if and .Values.coreMcp.enabled .Values.config.duploMasterUrl -}}
apiVersion: v1
kind: Service
metadata:
  name: {{ include "duplo-ai-helpdesk.fullname" . }}-core-mcp
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "duplo-ai-helpdesk.labels" . | nindent 4 }}
    app.kubernetes.io/component: core-mcp
  annotations:
    alb.ingress.kubernetes.io/healthcheck-path: /health
spec:
  type: {{ .Values.coreMcp.service.type }}
  selector:
    {{- include "duplo-ai-helpdesk.selectorLabels" . | nindent 4 }}
    app.kubernetes.io/component: core-mcp
  ports:
    - name: http
      protocol: TCP
      port: {{ .Values.coreMcp.service.port }}
      targetPort: {{ .Values.coreMcp.service.targetPort }}
      {{- if and (eq .Values.coreMcp.service.type "NodePort") .Values.coreMcp.service.nodePort }}
      nodePort: {{ .Values.coreMcp.service.nodePort }}
      {{- end }}
{{- end }}
```

**Step 2: Verify service template renders**

Run:
```bash
helm template . --set coreMcp.enabled=true --set config.duploMasterUrl="https://portal.example.com" --show-only templates/core-mcp/service.yaml
```

Expected: Valid Service YAML output

**Step 3: Commit core-mcp service**

Run:
```bash
git add templates/core-mcp/service.yaml
git commit -m "feat(mcp): add core-mcp service template

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 12: Add coreMcp selector labels helper

**Files:**
- Modify: `templates/_helpers.tpl:189-195`

**Step 1: Add coreMcp selector labels helper**

After the helpdeskMcp helper (around line 194), add:
```yaml
{{/*
CoreMcp selector labels
*/}}
{{- define "duplo-ai-helpdesk.coreMcp.selectorLabels" -}}
{{ include "duplo-ai-helpdesk.selectorLabels" . }}
app.kubernetes.io/component: core-mcp
{{- end }}
```

**Step 2: Verify helper works**

Run:
```bash
helm template . --set coreMcp.enabled=true --set config.duploMasterUrl="https://portal.example.com" --show-only templates/core-mcp/deployment.yaml | grep "app.kubernetes.io/component: core-mcp"
```

Expected: Shows the component label

**Step 3: Commit helper addition**

Run:
```bash
git add templates/_helpers.tpl
git commit -m "feat(mcp): add coreMcp selector labels helper

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 13: Add coreMcp configuration to values.yaml

**Files:**
- Modify: `values.yaml:891-960`

**Step 1: Add coreMcp section after helpdeskMcp**

After the helpdeskMcp section (around line 890), add:
```yaml
# -----------------------------------------------------------------------------
# Core MCP Server (DuploCloud Platform)
# Optional component for DuploCloud platform MCP functionality.
# Requires config.duploMasterUrl to be set.
# -----------------------------------------------------------------------------
coreMcp:
  # -- Enable the Core MCP Server deployment and service.
  #    Only deploys if config.duploMasterUrl is also set.
  enabled: false

  image:
    # -- Core MCP Server container image repository
    repository: docker.io/duplocloud/mcp
    # -- Image tag
    tag: latest
    # -- Image pull policy
    pullPolicy: IfNotPresent

  # -- Number of Core MCP Server pod replicas
  replicaCount: 1

  service:
    # -- Kubernetes Service type for the Core MCP Server
    type: ClusterIP
    # -- Service port exposed to other cluster services
    port: 8000
    # -- Container port the Core MCP Server listens on
    targetPort: 8000
    nodePort: ""

  # -- CPU/memory resource requests and limits for the Core MCP Server container
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 512Mi

  # -- Liveness probe configuration for the Core MCP Server container
  livenessProbe:
    failureThreshold: 2
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    initialDelaySeconds: 30

  # -- Readiness probe configuration for the Core MCP Server container
  readinessProbe:
    failureThreshold: 2
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    initialDelaySeconds: 10

  # -- Startup probe configuration for the Core MCP Server container
  startupProbe:
    failureThreshold: 25
    httpGet:
      path: /health
      port: 8000
    initialDelaySeconds: 30
    periodSeconds: 10

  # -- Additional raw environment variables injected into the Core MCP Server container.
  #    DUPLO_HOST is automatically set from config.duploMasterUrl.
  #    DUPLO_TOKEN and DUPLO_TENANT are omitted to support request-scoped authentication.
  extraEnv: []
  # - name: LOG_LEVEL
  #   value: "INFO"
  # - name: DUPLO_MCP_TOOL_MODE
  #   value: "compact"

  # -- Annotations added to Core MCP Server pods
  podAnnotations: {}

  # -- Pod-level security context for the Core MCP Server pod
  podSecurityContext: {}

  # -- Container-level security context for the Core MCP Server container
  securityContext: {}

  # -- nodeSelector for Core MCP Server pods (merged with global nodeSelector)
  nodeSelector: {}
  # -- Tolerations for Core MCP Server pods
  tolerations: []
  # -- Affinity rules for Core MCP Server pods
  affinity: {}
```

**Step 2: Verify YAML syntax**

Run:
```bash
helm template . --set coreMcp.enabled=true --set config.duploMasterUrl="https://portal.example.com" 2>&1 | head -20
```

Expected: No YAML parsing errors

**Step 3: Commit coreMcp values**

Run:
```bash
git add values.yaml
git commit -m "feat(mcp): add coreMcp configuration to values.yaml

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 14: Update ingress helper to support core-mcp service

**Files:**
- Modify: `templates/_helpers.tpl:204-228`

**Step 1: Add core-mcp service routing in ingress helper**

After the helpdesk-mcp block (around line 222), add:
```yaml
            {{- else if eq .service "core-mcp" }}
            name: {{ include "duplo-ai-helpdesk.fullname" $ctx }}-core-mcp
            port:
              number: {{ .port | default 8000 }}
```

Note: Using `.port` to allow path-specific port override

**Step 2: Verify ingress helper renders**

Run:
```bash
helm template . --set coreMcp.enabled=true --set config.duploMasterUrl="https://portal.example.com" --set config.authFrontendBaseUrl="https://test.example.com" | grep -A 40 "kind: Ingress"
```

Expected: Shows Ingress configuration

**Step 3: Commit ingress helper update**

Run:
```bash
git add templates/_helpers.tpl
git commit -m "feat(mcp): add core-mcp service routing to ingress helper

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 15: Add core-mcp path to ingress configuration

**Files:**
- Modify: `values.yaml:402-447`

**Step 1: Add /core-mcp path after /mcp path**

After the /mcp path entry (around line 443), add:
```yaml
    - path: /core-mcp
      pathType: Prefix
      service: core-mcp
      port: 8000
```

**Step 2: Verify ingress paths render**

Run:
```bash
helm template . --set coreMcp.enabled=true --set config.duploMasterUrl="https://portal.example.com" --set config.authFrontendBaseUrl="https://test.example.com" | grep -A 3 "/core-mcp"
```

Expected: Shows /core-mcp path routing

**Step 3: Commit ingress path addition**

Run:
```bash
git add values.yaml
git commit -m "feat(mcp): add /core-mcp ingress path

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 16: Test complete chart rendering

**Files:**
- None (validation only)

**Step 1: Test default rendering (coreMcp disabled)**

Run:
```bash
helm template test-release . --set config.authFrontendBaseUrl="https://test.example.com" --set secrets.jwtSharedSecret="test-secret" --set mongodb.auth.rootPassword="test-password" > /tmp/default-render.yaml
```

Expected: Success with no errors

**Step 2: Verify helpdeskMcp is rendered**

Run:
```bash
grep -c "helpdesk-mcp" /tmp/default-render.yaml
```

Expected: Multiple occurrences (at least 10)

**Step 3: Verify coreMcp is NOT rendered**

Run:
```bash
grep -c "core-mcp" /tmp/default-render.yaml
```

Expected: 0 (not rendered when disabled)

**Step 4: Test with coreMcp enabled and duploMasterUrl set**

Run:
```bash
helm template test-release . \
  --set config.authFrontendBaseUrl="https://test.example.com" \
  --set config.duploMasterUrl="https://portal.example.com" \
  --set secrets.jwtSharedSecret="test-secret" \
  --set mongodb.auth.rootPassword="test-password" \
  --set coreMcp.enabled=true \
  > /tmp/coremcp-render.yaml
```

Expected: Success with no errors

**Step 5: Verify both components are rendered**

Run:
```bash
echo "helpdeskMcp count: $(grep -c 'helpdesk-mcp' /tmp/coremcp-render.yaml)" && echo "coreMcp count: $(grep -c 'core-mcp' /tmp/coremcp-render.yaml)"
```

Expected: Both counts > 0

**Step 6: Test coreMcp enabled without duploMasterUrl**

Run:
```bash
helm template test-release . \
  --set config.authFrontendBaseUrl="https://test.example.com" \
  --set secrets.jwtSharedSecret="test-secret" \
  --set mongodb.auth.rootPassword="test-password" \
  --set coreMcp.enabled=true \
  > /tmp/coremcp-no-url.yaml 2>&1
```

Expected: Success (coreMcp not rendered due to missing duploMasterUrl)

**Step 7: Verify coreMcp is NOT rendered without duploMasterUrl**

Run:
```bash
grep -c "core-mcp" /tmp/coremcp-no-url.yaml
```

Expected: 0 (conditional prevents rendering)

**Step 8: Verify ingress paths**

Run:
```bash
grep -A 2 "path: /mcp" /tmp/coremcp-render.yaml && echo "---" && grep -A 2 "path: /core-mcp" /tmp/coremcp-render.yaml
```

Expected: Shows both /mcp and /core-mcp path configurations

**Step 9: Clean up test files**

Run:
```bash
rm /tmp/default-render.yaml /tmp/coremcp-render.yaml /tmp/coremcp-no-url.yaml
```

---

## Task 17: Update Chart.yaml version

**Files:**
- Modify: `Chart.yaml:5-6`

**Step 1: Increment chart version**

Change line 5 from:
```yaml
version: 0.1.78
```

to:
```yaml
version: 0.2.0
```

Note: Using minor version bump due to breaking change

**Step 2: Verify Chart.yaml syntax**

Run:
```bash
helm show chart .
```

Expected: Shows chart metadata with version 0.2.0

**Step 3: Commit version bump**

Run:
```bash
git add Chart.yaml
git commit -m "chore: bump chart version to 0.2.0

BREAKING CHANGE: duploMcpServer renamed to helpdeskMcp

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 18: Final verification and summary

**Files:**
- None (validation only)

**Step 1: Run full chart validation**

Run:
```bash
helm lint .
```

Expected: No errors or warnings

**Step 2: Verify all commits**

Run:
```bash
git log --oneline main..HEAD
```

Expected: Shows all commits from this implementation

**Step 3: Show final diff summary**

Run:
```bash
git diff main --stat
```

Expected: Shows files changed summary

**Step 4: Create summary of changes**

Run:
```bash
echo "Implementation complete!

Changes:
- Renamed duploMcpServer → helpdeskMcp throughout chart
- Added coreMcp as optional component (enabled: false by default)
- coreMcp only deploys when config.duploMasterUrl is set
- Added /core-mcp ingress path
- Updated helpers and validation logic
- Bumped chart version to 0.2.0 (breaking change)

Test commands:
# Default (helpdeskMcp only):
helm template . --set config.authFrontendBaseUrl='https://test.example.com' --set secrets.jwtSharedSecret='test' --set mongodb.auth.rootPassword='test'

# With coreMcp enabled:
helm template . --set config.authFrontendBaseUrl='https://test.example.com' --set config.duploMasterUrl='https://portal.example.com' --set coreMcp.enabled=true --set secrets.jwtSharedSecret='test' --set mongodb.auth.rootPassword='test'
"
```

---

## Success Criteria

✅ duploMcpServer renamed to helpdeskMcp across all files  
✅ helpdeskMcp templates render correctly  
✅ coreMcp component created with deployment and service  
✅ coreMcp only deploys when enabled AND duploMasterUrl is set  
✅ Ingress routes /mcp to helpdeskMcp and /core-mcp to coreMcp  
✅ All helpers and validation logic updated  
✅ Chart renders without errors in all test scenarios  
✅ Chart version bumped to 0.2.0

## Notes

- **Breaking Change:** Existing users with `duploMcpServer` overrides must update to `helpdeskMcp`
- coreMcp uses request-scoped authentication (DUPLO_TOKEN and DUPLO_TENANT omitted from env)
- coreMcp runs in HTTP transport mode via command args
- Both MCP servers use the same health check endpoint: `/health`
