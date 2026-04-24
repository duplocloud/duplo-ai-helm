# Core MCP Component Design

**Date:** 2026-04-24  
**Status:** Approved

## Overview

Add the DuploCloud platform MCP server (github.com/duplocloud/mcp) as an optional component in the helpdesk Helm chart, while renaming the existing internal MCP server for clarity.

## Background

The chart currently has one MCP server component (`duploMcpServer`) that serves helpdesk-specific MCP functionality. We need to add support for the DuploCloud platform MCP server as a separate, optional component that integrates with the core DuploCloud platform.

## Goals

1. Add core platform MCP server as opt-in component
2. Clarify naming between helpdesk and platform MCP servers
3. Expose both servers via internet-facing ingress at different paths
4. Support request-scoped authentication for platform MCP

## Non-Goals

- Backwards compatibility with existing `duploMcpServer` values (breaking change accepted)
- Shared configuration between the two MCP servers
- Advanced authentication mechanisms (testing request-scoped auth first)

## Design

### Component Architecture

Two independent MCP server deployments:

#### 1. helpdeskMcp (renamed from duploMcpServer)
- **Purpose:** Internal helpdesk MCP functionality
- **Enabled:** Always (default: true)
- **Image:** `quay.io/duplocloud/duplo-ai-helpdesk-mcp`
- **Ingress path:** `/mcp`
- **Configuration:** Maintains all existing duploMcpServer settings
- **Environment:** Uses `config.authFrontendBaseUrl` for DUPLO_HOST

#### 2. coreMcp (new)
- **Purpose:** DuploCloud platform MCP server
- **Enabled:** Opt-in (default: false)
- **Image:** `docker.io/duplocloud/mcp:latest`
- **Ingress path:** `/core-mcp`
- **Transport:** HTTP mode
- **Deployment condition:** Requires both `coreMcp.enabled=true` AND `config.duploMasterUrl` to be set

### Configuration Structure

**helpdeskMcp section in values.yaml:**
```yaml
helpdeskMcp:
  enabled: true
  image:
    repository: quay.io/duplocloud/duplo-ai-helpdesk-mcp
    tag: main-7c6b71c
    pullPolicy: IfNotPresent
  replicaCount: 1
  service:
    type: ClusterIP
    port: 8000
    targetPort: 8000
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 512Mi
  livenessProbe:
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    failureThreshold: 2
    initialDelaySeconds: 30
  readinessProbe:
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    failureThreshold: 2
    initialDelaySeconds: 10
  startupProbe:
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    failureThreshold: 25
    initialDelaySeconds: 30
  extraEnv: []
  podAnnotations: {}
  podSecurityContext: {}
  securityContext: {}
  nodeSelector: {}
  tolerations: []
  affinity: {}
```

**coreMcp section in values.yaml:**
```yaml
coreMcp:
  enabled: false
  image:
    repository: docker.io/duplocloud/mcp
    tag: latest
    pullPolicy: IfNotPresent
  replicaCount: 1
  service:
    type: ClusterIP
    port: 8000
    targetPort: 8000
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      cpu: 500m
      memory: 512Mi
  livenessProbe:
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    failureThreshold: 2
    initialDelaySeconds: 30
  readinessProbe:
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    failureThreshold: 2
    initialDelaySeconds: 10
  startupProbe:
    httpGet:
      path: /health
      port: 8000
    periodSeconds: 10
    failureThreshold: 25
    initialDelaySeconds: 30
  extraEnv: []
  podAnnotations: {}
  podSecurityContext: {}
  securityContext: {}
  nodeSelector: {}
  tolerations: []
  affinity: {}
```

### Environment Variables

**helpdeskMcp:**
- `DUPLO_HOST`: From `config.authFrontendBaseUrl`
- Other vars: Maintained from existing configuration

**coreMcp:**
- `DUPLO_HOST`: From `config.duploMasterUrl` (required)
- `DUPLO_MCP_TRANSPORT`: `http`
- `DUPLO_TOKEN`: Omitted (request-scoped)
- `DUPLO_TENANT`: Omitted (request-scoped)

### Ingress Configuration

Update `templates/ingress.yaml` to include coreMcp path:

```yaml
paths:
  - path: /mcp
    pathType: Prefix
    service: helpdesk-mcp
    port: 8000
  - path: /core-mcp
    pathType: Prefix
    service: core-mcp
    port: 8000
```

### Template Structure

**Files to modify:**
- `values.yaml`: Rename duploMcpServer → helpdeskMcp, add coreMcp section
- `templates/ingress.yaml`: Add /core-mcp path, update /mcp service reference
- `templates/duplo-mcp/` → rename to `templates/helpdesk-mcp/`
- `templates/helpdesk-mcp/deployment.yaml`: Update references
- `templates/helpdesk-mcp/service.yaml`: Update references

**Files to create:**
- `templates/core-mcp/deployment.yaml`
- `templates/core-mcp/service.yaml`

### Deployment Logic

**helpdeskMcp:** Standard conditional
```yaml
{{- if .Values.helpdeskMcp.enabled }}
```

**coreMcp:** Dual conditional
```yaml
{{- if and .Values.coreMcp.enabled .Values.config.duploMasterUrl }}
```

This ensures coreMcp only deploys when explicitly enabled AND duploMasterUrl is configured.

## Implementation Steps

1. Create feature branch
2. Rename duploMcpServer → helpdeskMcp in values.yaml
3. Rename templates/duplo-mcp/ → templates/helpdesk-mcp/
4. Update all template references from duploMcpServer to helpdeskMcp
5. Create templates/core-mcp/deployment.yaml
6. Create templates/core-mcp/service.yaml
7. Add coreMcp section to values.yaml
8. Update ingress.yaml with /core-mcp path
9. Test deployment scenarios
10. Update Chart.yaml version

## Testing Scenarios

1. **Default deployment:** helpdeskMcp enabled, coreMcp disabled
2. **coreMcp enabled without duploMasterUrl:** Should not deploy
3. **coreMcp enabled with duploMasterUrl:** Should deploy both
4. **Request-scoped auth:** Verify coreMcp accepts DUPLO_TOKEN via HTTP request
5. **Ingress routing:** Both /mcp and /core-mcp paths work correctly

## Breaking Changes

**BREAKING:** Renaming `duploMcpServer` to `helpdeskMcp` breaks existing values overrides.

Customers with customizations like:
```yaml
duploMcpServer:
  resources:
    limits:
      memory: 1Gi
```

Must update to:
```yaml
helpdeskMcp:
  resources:
    limits:
      memory: 1Gi
```

Migration will be handled separately outside this implementation.

## References

- DuploCloud MCP Server: https://github.com/duplocloud/mcp
- Docker image: docker.io/duplocloud/mcp
- Health check endpoint: /health
- Transport modes: stdio (default) or http
