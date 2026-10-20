# duplo-ai-helpdesk Helm Chart

## Overview

This chart deploys the **duplo-ai-helpdesk** application stack:

- **Backend** — ASP.NET Core API server
- **Frontend** — nginx-served React SPA
- **MongoDB** — Bitnami subchart (StatefulSet or Deployment, amd64-only); opt-in self-hosted StatefulSet, on the hardened MongoDB 8.0 image by default, with the upstream multi-arch image available through `mongodb.selfHosted.hardened: false` (see [Self-hosted MongoDB](#self-hosted-mongodb))
- **ClickHouse** — Bitnami subchart; single-node, indexed store shared by the self-service Audit Logs search screen and (when enabled) Langfuse's trace storage — one instance, not one per feature
- **Langfuse** — optional LLM observability platform, fronted by an SSO auth proxy; uses the shared ClickHouse above rather than bundling its own
- **XTerm terminal** — optional web-based terminal integration
- **Teams Backend** — optional Microsoft Teams bot integration

The chart is **cloud-agnostic**. Cloud-specific configuration (ingress controller, file storage, object storage, IAM) is provided via values overrides documented below.

---

## Prerequisites

- `helm` >= 3.x
- `kubectl` configured for the target cluster
- A Kubernetes cluster on AWS (EKS), GCP (GKE), or Azure (AKS)
- Cloud-specific prerequisites listed in each section below

---

## Install Chart Dependencies

```bash
helm dependency update ./helm/duplo-ai-helpdesk
```

---

## Deploy

```bash
helm upgrade --install <RELEASE_NAME> ./helm/duplo-ai-helpdesk \
  --namespace <NAMESPACE> \
  --values ./values-myenv.yaml \
  --wait \
  --timeout 5m
```

Add `--kubeconfig <PATH>` if not using the default kubeconfig.

> ⚠️ **Deploy with `helm install` / `helm upgrade` (or Flux's HelmRelease) — not ArgoCD or any
> `helm template | kubectl apply` pipeline — when `langfuse-stack.enabled=true`.** Those render
> without a cluster, so Helm's `lookup` cannot see the existing `langfuse-secrets` and every sync
> mints fresh secrets; rotating `encryptionKey` makes stored Langfuse data permanently unreadable.
> The deploying identity also needs `get` on `secrets` in the release namespace. Full explanation
> under [Uninstall](#uninstall) next to the secret-retention note.
>
> **Upgrading an existing Audit Logs install** (`clickhouse.enabled=true`) that sets the top-level
> `nodeSelector`: add `clickhouse.nodeSelector` with the same value first, or the render fails —
> see `clickhouse.nodeSelector` in the values reference.

---

## Versioning and Releases

This chart uses two versioning schemes:

- **Release versions**: Semantic versions (e.g., `1.2.3`) published manually via the release pipeline
- **Dev versions**: Auto-published on every commit (e.g., `0.0.0-main-a1b2c3d`)

### Installing Latest Release

```bash
helm install my-release oci://quay.io/duplocloud/helpdesk
```

### Installing Specific Version

```bash
# Release version
helm install my-release oci://quay.io/duplocloud/helpdesk --version 1.2.3

# Dev version
helm install my-dev oci://quay.io/duplocloud/helpdesk --version 0.0.0-feature-auth-a1b2c3d
```

For detailed release process documentation, see [RELEASE_PROCESS.md](docs/RELEASE_PROCESS.md).

---

## Cloud-Specific Configuration

### AWS (EKS)

**Prerequisites:**
- AWS Load Balancer Controller installed
- EFS CSI Driver installed + an EFS filesystem created with mount targets in each node subnet
- ACM certificate for TLS
- S3 bucket for object storage
- (Optional) IRSA role for the backend ServiceAccount with S3 + EFS permissions

```yaml
config:
  authFrontendBaseUrl: https://ai-helpdesk.example.com
  authAllowedOrigins: https://ai-helpdesk.example.com,http://localhost:4200
  authSuperUsers: admin@example.com
  infraRegion: us-east-1          # AWS region
  storageProvider: "0"            # 0 = S3
  storageLocation: my-s3-bucket   # S3 bucket name

ingress:
  enabled: true
  className: alb
  annotations:
    alb.ingress.kubernetes.io/certificate-arn: arn:aws:acm:us-east-1:123456789012:certificate/<CERT_ID>
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP": 80}, {"HTTPS": 443}]'
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/ssl-redirect: "443"
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/subnets: <SUBNET_ID_1>,<SUBNET_ID_2>
    alb.ingress.kubernetes.io/security-groups: <SG_ID_1>,<SG_ID_2>

backend:
  persistence:
    enabled: true
    storageClass: efs-sc        # StorageClass backed by EFS CSI driver (pre-created)
    accessModes: [ReadWriteMany]
    size: 10Gi
    mountPath: /data/ai-helpdesk
  serviceAccount:
    annotations:
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/ai-helpdesk-backend-role

mongodb:
  auth:
    rootUser: <DB_USERNAME>
    rootPassword: <DB_PASSWORD>
  useStatefulSet: true

nodeSelector:
  kubernetes.io/os: linux
  tenantname: <NAMESPACE>

secrets:
  # jwtSharedSecret: <RANDOM_SECRET>  # optional — auto-generated and persisted across upgrades if omitted
  googleClientId: <GOOGLE_CLIENT_ID>
  googleClientSecret: <GOOGLE_CLIENT_SECRET>
```

**EFS StorageClass** (create once outside the chart):
```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: efs-sc
provisioner: efs.csi.aws.com
parameters:
  provisioningMode: efs-ap
  fileSystemId: fs-0abc1234        # your EFS filesystem ID
  directoryPerms: "700"
```

---

### GCP (GKE)

**Prerequisites:**
- nginx Ingress Controller installed (or GKE built-in ingress)
- Filestore CSI Driver enabled on the cluster
- GCS bucket for object storage
- Workload Identity configured for the backend ServiceAccount

```yaml
config:
  authFrontendBaseUrl: https://ai-helpdesk.example.com
  authAllowedOrigins: https://ai-helpdesk.example.com,http://localhost:4200
  authSuperUsers: admin@example.com
  infraRegion: us-central1          # GCP region
  storageProvider: "0"              # 0 = GCS (S3-compatible via HMAC keys)
  storageLocation: my-gcs-bucket    # GCS bucket name

ingress:
  enabled: true
  className: nginx
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
    nginx.ingress.kubernetes.io/proxy-body-size: "1g"   # allow large extension-bundle uploads
    cert-manager.io/cluster-issuer: letsencrypt-prod   # requires cert-manager
  tls:
    - secretName: ai-helpdesk-tls
      hosts:
        - ai-helpdesk.example.com

backend:
  persistence:
    enabled: true
    storageClass: filestore-rwx     # StorageClass backed by Filestore CSI driver (pre-created)
    accessModes: [ReadWriteMany]
    size: 1Ti                       # Filestore minimum is 1Ti on Basic tier
    mountPath: /data/ai-helpdesk
  serviceAccount:
    annotations:
      iam.gke.io/gcp-service-account: ai-helpdesk@<GCP_PROJECT>.iam.gserviceaccount.com

mongodb:
  auth:
    rootUser: <DB_USERNAME>
    rootPassword: <DB_PASSWORD>
  useStatefulSet: true

nodeSelector:
  kubernetes.io/os: linux

secrets:
  # jwtSharedSecret: <RANDOM_SECRET>  # optional — auto-generated and persisted across upgrades if omitted
  googleClientId: <GOOGLE_CLIENT_ID>
  googleClientSecret: <GOOGLE_CLIENT_SECRET>
```

**Filestore StorageClass** (create once outside the chart):
```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: filestore-rwx
provisioner: filestore.csi.storage.gke.io
parameters:
  tier: standard
  network: default
volumeBindingMode: WaitForFirstConsumer
allowVolumeExpansion: true
```

---

### Azure (AKS)

**Prerequisites:**
- nginx Ingress Controller or Azure Application Gateway Ingress Controller (AGIC) installed
- Azure Files CSI Driver enabled (built-in on AKS >= 1.21)
- Azure Blob Storage container for object storage
- Azure Workload Identity or Pod Identity configured

```yaml
config:
  authFrontendBaseUrl: https://ai-helpdesk.example.com
  authAllowedOrigins: https://ai-helpdesk.example.com,http://localhost:4200
  authSuperUsers: admin@example.com
  infraRegion: eastus               # Azure region
  storageProvider: "1"              # 1 = Azure Blob Storage
  storageLocation: my-blob-container

ingress:
  enabled: true
  className: nginx
  annotations:
    nginx.ingress.kubernetes.io/ssl-redirect: "true"
    nginx.ingress.kubernetes.io/proxy-body-size: "1g"   # allow large extension-bundle uploads
    cert-manager.io/cluster-issuer: letsencrypt-prod   # requires cert-manager
  tls:
    - secretName: ai-helpdesk-tls
      hosts:
        - ai-helpdesk.example.com

  # -- Alternative: Azure Application Gateway Ingress Controller (AGIC)
  # className: azure-application-gateway
  # annotations:
  #   appgw.ingress.kubernetes.io/ssl-redirect: "true"
  #   appgw.ingress.kubernetes.io/backend-protocol: "http"

backend:
  persistence:
    enabled: true
    storageClass: azurefile-csi-nfs   # Azure Files NFS StorageClass (pre-created)
    accessModes: [ReadWriteMany]
    size: 100Gi
    mountPath: /data/ai-helpdesk
  serviceAccount:
    annotations:
      azure.workload.identity/client-id: <MANAGED_IDENTITY_CLIENT_ID>

mongodb:
  auth:
    rootUser: <DB_USERNAME>
    rootPassword: <DB_PASSWORD>
  useStatefulSet: true

nodeSelector:
  kubernetes.io/os: linux

secrets:
  # jwtSharedSecret: <RANDOM_SECRET>  # optional — auto-generated and persisted across upgrades if omitted
  googleClientId: <GOOGLE_CLIENT_ID>
  googleClientSecret: <GOOGLE_CLIENT_SECRET>
```

**Azure Files NFS StorageClass** (create once outside the chart):
```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: azurefile-csi-nfs
provisioner: file.csi.azure.com
parameters:
  protocol: nfs          # NFS is preferred over SMB for Linux containers
  skuName: Standard_LRS
mountOptions:
  - nconnect=8
volumeBindingMode: Immediate
allowVolumeExpansion: true
```

---

## Gateway API (GCP GKE)

The chart supports the **Kubernetes Gateway API** (v1) for GCP GKE deployments. The GKE Gateway API controller is built into GKE — no additional controller installation needed.

### Prerequisites (GCP GKE)

#### 1 — Enable the Gateway API controller on the cluster

```bash
gcloud container clusters update <CLUSTER> --gateway-api=standard --region=<REGION>
```

#### 2 — Install Gateway API CRDs (if not already present)

```bash
kubectl apply -f https://github.com/kubernetes-sigs/gateway-api/releases/download/v1.2.1/standard-install.yaml
```

Verify:
```bash
kubectl get crd gateways.gateway.networking.k8s.io
```

#### 3 — Provision a TLS certificate

**Option A — cert-manager (recommended):**
```bash
# Install cert-manager
kubectl apply -f https://github.com/cert-manager/cert-manager/releases/latest/download/cert-manager.yaml

# Create a ClusterIssuer (Let's Encrypt example)
kubectl apply -f - <<EOF
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: letsencrypt-prod
spec:
  acme:
    server: https://acme-v02.api.letsencrypt.org/directory
    email: ops@example.com
    privateKeySecretRef:
      name: letsencrypt-prod
    solvers:
      - http01:
          gatewayHTTPRoute:
            parentRefs:
              - name: <RELEASE_NAME>
                namespace: <NAMESPACE>
EOF

# Create a Certificate — cert-manager writes the TLS Secret automatically
kubectl apply -f - <<EOF
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: ai-helpdesk-tls
  namespace: <NAMESPACE>
spec:
  secretName: ai-helpdesk-tls          # <-- set as gateway.tls.secretName
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
    - ai-helpdesk.example.com
EOF
```

**Option B — manual import:**
```bash
kubectl create secret tls ai-helpdesk-tls -n <NAMESPACE> \
  --cert=tls.crt --key=tls.key
```

**Option C — GCP Certificate Manager:** set `gateway.tls.certificateGroup: networking.gke.io` and `gateway.tls.certificateKind: ManagedCertificate`.

### Example values — GCP GKE with Gateway API

```yaml
config:
  authFrontendBaseUrl: https://ai-helpdesk.example.com   # required — used as HTTPRoute hostname
  cloudProvider: GCP                                     # seeds Vertex AI model IDs on first deploy
  googleCloudProject: my-gcp-project-id                  # required when cloudProvider=GCP

ingress:
  enabled: false
internalIngress:
  enabled: false

gateway:
  enabled: true
  # className defaults to gke-l7-global-external-managed — override for regional:
  # className: gke-l7-regional-external-managed
  # Optional: reserved static IP for the external Gateway.
  # Create with: gcloud compute addresses create ai-helpdesk-ip --global
  # staticIpName: ai-helpdesk-ip
  # App traffic is served over HTTPS (443) only; port 80 always 301-redirects to
  # HTTPS. A TLS certificate source is required — set exactly one of
  # tls.certMap, tls.preSharedCerts, or tls.secretName:
  tls:
    secretName: ai-helpdesk-tls
    # certMap: ai-helpdesk-cert-map        # alternative: GCP Certificate Manager
  internal:
    enabled: true
    # className defaults to gke-l7-regional-internal-managed
    # Optional: reserved internal static IP for the internal Gateway.
    # Create with: gcloud compute addresses create ai-helpdesk-internal-ip \
    #   --region=<REGION> --subnet=<SUBNET> --purpose=SHARED_LOADBALANCER_VIP
    # staticIpName: ai-helpdesk-internal-ip
```

### Verify Gateway API resources

```bash
# Check Gateway status and assigned address
kubectl get gateway -n <NAMESPACE>

# Check HTTPRoute attachment and resolved hostnames
kubectl get httproute -n <NAMESPACE>

# Describe for detailed conditions (look for "Accepted" and "Programmed")
kubectl describe gateway <RELEASE_NAME> -n <NAMESPACE>
kubectl describe httproute <RELEASE_NAME> -n <NAMESPACE>
```

The Gateway is ready when its status shows `Programmed: True` and an external IP/hostname is assigned.

---

## Custom UI Branding

Optionally serve a branding `config.json` to the frontend at `/custom-config/config.json`.
Host binary assets (logos, favicons, CSS) on external HTTPS storage (e.g. S3 + CloudFront) and
reference them by absolute URL. Disabled by default — the UI uses its built-in branding.

```yaml
frontend:
  customConfig:
    enabled: true
    config:
      images:
        splashLogoImage: https://d1234abcd.cloudfront.net/splash-logo.png
        loginBackgroundImage: https://d1234abcd.cloudfront.net/login-background.jpg
        headerLogoImage: https://d1234abcd.cloudfront.net/header-logo.svg
        iconLogoImage: https://d1234abcd.cloudfront.net/icon-logo.png
        favicons:
          mainIcon: https://d1234abcd.cloudfront.net/favicon.ico
      text:
        brandtitle: AcmeAI
      elements:
        showCopyRight: true
      styleUrls:
        - https://d1234abcd.cloudfront.net/theme-custom.css
```

Notes:

- Keys deep-merge over the UI defaults; unset keys keep default branding. `enabled: true` with an
  empty `config` deploys successfully and shows default branding.
- ConfigMap edits go live without a pod restart via kubelet sync — allow up to ~2 minutes.
  Toggling `enabled` changes the pod spec and performs a rolling restart.
- CDN-hosted assets are cached by the browser/CDN; use versioned filenames or invalidate the CDN
  when replacing them.

---

## Verify

```bash
# Check pods are running
kubectl get pods -n <NAMESPACE> -l app.kubernetes.io/instance=<RELEASE_NAME>

# Check PVCs are bound
kubectl get pvc -n <NAMESPACE> -l app.kubernetes.io/instance=<RELEASE_NAME>

# Health check the backend
kubectl exec -n <NAMESPACE> deploy/<RELEASE_NAME>-helm-helpdesk-backend -- \
  curl -sf http://localhost:60021/healthz

# Tail backend logs
kubectl logs -n <NAMESPACE> \
  -l app.kubernetes.io/instance=<RELEASE_NAME>,app.kubernetes.io/component=backend \
  --tail=50
```

---

## Uninstall

```bash
helm uninstall <RELEASE_NAME> --namespace <NAMESPACE>

# Secrets are kept by default (helm.sh/resource-policy: keep). Delete manually if needed:
kubectl delete secret <RELEASE_NAME>-helm-helpdesk-secrets -n <NAMESPACE>
```

> ⚠️ **Do not deploy this chart through ArgoCD, `helm template | kubectl apply`, or any
> other render-then-apply / server-side-diffing pipeline when `langfuse-stack.enabled=true`.**
>
> The chart generates the Langfuse secrets (`langfuse-secrets`: salt, encryption key, NextAuth
> secret, datastore passwords, the agent's API key pair, the shared account password) at render
> time and preserves them across upgrades with Helm's `lookup` function, which reads the existing
> Secret from the live cluster. `lookup` returns nothing when there is no cluster to read from —
> which is exactly what a `helm template`-based pipeline does — so every render mints **fresh
> random values**, and each sync silently rotates them. Rotating `encryptionKey` makes all
> already-encrypted Langfuse data **permanently unreadable**; rotating the rest invalidates every
> session and the agent's tracing key. This is irreversible data loss triggered purely by the
> deployment method, and nothing warns at the point where that method is chosen.
>
> Use `helm install` / `helm upgrade` (or Flux's HelmRelease, which drives the Helm SDK and
> honours `lookup`). The deploying identity also needs `get` on `secrets` in the release namespace,
> or `lookup` fails open the same way for the same reason. The same applies to the existing
> `xterm` proxy secret, which uses the identical pattern.

---

## Key Values Reference

| Key | Default | Description |
|-----|---------|-------------|
| `config.authFrontendBaseUrl` | `""` | Public URL of the app |
| `config.authAllowedOrigins` | `""` | CORS allowed origins |
| `config.infraRegion` | `us-east-1` | Cloud region |
| `config.storageProvider` | `"0"` | `0` = S3/GCS, `1` = Azure Blob |
| `config.storageLocation` | `""` | Bucket / container name for object storage |
| `secrets.licensingToken` | `""` | **Required.** License token issued by DuploCloud. The backend refuses to start without a valid license (not applicable with `secrets.existingSecret`, which must then carry `Licensing__Token`) |
| `secrets.jwtSharedSecret` | `""` | JWT signing secret. Auto-generated and persisted across upgrades if left empty (not applicable with `secrets.existingSecret`) |
| `mongodb.auth.rootPassword` | `""` | **Required.** MongoDB root password |
| `mongodb.useStatefulSet` | `false` | Use StatefulSet instead of Deployment |
| `mongodb.persistence.size` | `8Gi` | MongoDB PVC size |
| `mongodb.persistence.resourcePolicy` | `"keep"` | PVC retention — `"keep"` preserves the volume on uninstall or provider switch; `""` deletes with the release |
| `mongodb.selfHosted.enabled` | `false` | Opt-in self-hosted mongod StatefulSet, on the amd64-only hardened images by default (`mongodb.selfHosted.hardened: false` for the multi-arch image). Mutually exclusive with `mongodb.enabled=true` |
| `mongodb.selfHosted.hardened` | `true` | Run the self-hosted StatefulSet on the hardened MongoDB 8.0 images (`hardenedImage.*`) instead of `image.*`. Those images are linux/amd64 only, so the StatefulSet (and a backup on the tools image) requires amd64 nodes. Set to `false` for the upstream multi-arch image on a cluster with no amd64 capacity. **Upgrade note — new in this release:** an install already on the self-hosted path moves to the 8.0 image on its existing volume at the next `helm upgrade`, with no value change, and its pod then needs an amd64 node. That in-place switch is unrehearsed, so take a `mongodump` first, or set `hardened: false` to stay on the current image |
| `mongodb.selfHosted.image.repository` | `quay.io/duplocloud/mongodb` | Self-hosted image repository (multi-arch mirror of `docker.io/library/mongo`) |
| `mongodb.selfHosted.image.tag` | `"7.0.14"` | Self-hosted image tag |
| `mongodb.selfHosted.image.toolsTag` | `""` | Tools image for the bootstrap and a `mongodbBackup.image: null` backup; empty means the server image, which carries `mongosh` and the database tools |
| `mongodb.selfHosted.image.digest` / `toolsDigest` | `""` | Optional digest pins; when set they replace the tags |
| `mongodb.selfHosted.hardenedImage.repository` | `quay.io/duplocloud/dhi-mongodb` | Mirror of the Docker Hardened Images MongoDB tags, kept apart from the upstream and Bitnami mirrors so the source of a tag is clear from its name |
| `mongodb.selfHosted.hardenedImage.tag` | `8.0-debian13` | Hardened MongoDB 8.0 server image (bare `mongod`: no shell, no `mongosh`) |
| `mongodb.selfHosted.hardenedImage.toolsTag` | `8.0-debian13-compat` | Its compat flavor (`mongosh`, database tools, bash) |
| `mongodb.selfHosted.hardenedImage.digest` / `toolsDigest` | `""` | Optional digest pins for the hardened images |
| `mongodb.selfHosted.extraArgs` | `[]` | Extra `mongod` arguments |
| `clickhouse.enabled` | `false` | Deploy the shared ClickHouse instance. **Required** (along with `clickhouse.auth.password`) when Audit Logs is used, and always when `langfuse-stack.enabled=true` — Langfuse stores its traces in this same instance rather than bundling its own (enforced at render time) |
| `clickhouse.auth.password` | `""` | **Required** when `clickhouse.enabled=true`. ClickHouse admin password |
| `clickhouse.image.repository` | `duplocloud/langfuse-clickhouse` | Mirrored to `quay.io/duplocloud/` (`clickhouse.image.registry`), same pattern as MongoDB — the sub-chart's own default `bitnami/clickhouse` repository on Docker Hub is empty (Bitnami moved free-tier images to the archived, no-longer-updated `bitnamilegacy/` in 2025) |
| `clickhouse.global.security.allowInsecureImages` | `true` | Required for the mirrored image above to render: this Bitnami sub-chart version refuses to render an image repository it doesn't recognize as its own. Scoped to this sub-chart only |
| `clickhouse.nodeSelector` | `{}` | **Required** to match the top-level `nodeSelector` on a shared multi-tenant cluster, or the pod can land on another tenant's network-isolated nodes (enforced at render time whenever the top-level `nodeSelector` is set). **Upgrade note — new in this release:** the check applies to every install with `clickhouse.enabled=true`, Langfuse or not. An existing Audit Logs install that sets the top-level `nodeSelector` but has no `clickhouse.nodeSelector` will fail to render on its next `helm upgrade` (the error names this key) — add it, matching the top-level value, before upgrading |
| `clickhouse.resourcesPreset` | `medium` | Bitnami sizing preset. The sub-chart default `small` was sized for Audit Logs alone; Langfuse shares this node for all trace storage |
| `clickhouse.persistence.size` | `20Gi` | ClickHouse PVC size |
| `config.auditClickHouseRetentionDays` | `"90"` | Audit event row TTL in ClickHouse |
| `mongodbBackup.enabled` | `true` | Chart-managed nightly `mongodump` CronJob |
| `mongodbBackup.image.registry` | `quay.io` | Registry for the mongodump image. Falls back to `mongodb.image.registry` when unset |
| `mongodbBackup.image.repository` | `duplocloud/mongodb` | Repository for the mongodump image. Falls back to `mongodb.image.repository` |
| `mongodbBackup.image.tag` | `7.0.14` | Tag for the mongodump image — multi-arch, see [MongoDB backup on arm64](#mongodb-backup-on-arm64--graviton-nodes). Falls back to `mongodb.image.tag` |
| `mongodbBackup.image.pullPolicy` | `IfNotPresent` | Pull policy for the mongodump container |
| `mongodbBackup.nodeSelector` | `{}` | nodeSelector for the backup pod (merged with the global `nodeSelector`; this wins) |
| `ingress.enabled` | `false` | Enable ingress |
| `ingress.className` | `alb` | Ingress class (`alb` / `nginx` / `azure-application-gateway`) |
| `config.cloudProvider` | `""` | Cloud provider for LLM model seeding — set `GCP` for Vertex AI model IDs |
| `config.googleCloudProject` | `""` | GCP project ID for Vertex AI calls. Required when `config.cloudProvider=GCP` |
| `gateway.enabled` | `false` | Enable Gateway API resources (Gateway + HTTPRoute) — GCP GKE only |
| `gateway.className` | `gke-l7-global-external-managed` | GKE GatewayClass. Override for regional: `gke-l7-regional-external-managed` |
| `gateway.staticIpName` | `""` | Reserved global static IP name for the external Gateway (`spec.addresses`, type `NamedAddress`) |
| `gateway.annotations` | `{}` | Annotations on the external Gateway (e.g. `networking.gke.io/certmap`) |
| `gateway.tls.certMap` | `""` | Certificate Manager cert map name (`networking.gke.io/certmap`) |
| `gateway.tls.preSharedCerts` | `""` | Google-managed SSL certificate name(s) (`networking.gke.io/pre-shared-certs`) |
| `gateway.tls.secretName` | `""` | Kubernetes TLS Secret name (required when no certMap/preSharedCerts) |
| `gateway.tls.sslPolicy` | `""` | GCP SSL policy name (`networking.gke.io/ssl-policy`) |
| `gateway.internal.enabled` | `true` | Create internal Gateway + HTTPRoute for internal services |
| `gateway.internal.className` | `gke-l7-rilb` | GKE GatewayClass for the internal (VPC-internal) Gateway |
| `gateway.internal.staticIpName` | `""` | Reserved regional internal static IP name for the internal Gateway |
| `gateway.internal.hostname` | `""` | Optional hostname filter for the internal HTTPRoute |
| `backend.persistence.enabled` | `true` | Mount shared file storage into the backend |
| `backend.persistence.storageClass` | `""` | StorageClass for the backend PVC |
| `backend.persistence.size` | `10Gi` | Backend PVC size |
| `backend.persistence.mountPath` | `/data/ai-helpdesk` | Mount path inside the backend container |
| `backend.persistence.existingClaim` | `""` | Use a pre-existing PVC (skips PVC creation) |
| `backend.serviceAccount.annotations` | `{}` | IRSA / Workload Identity / Pod Identity annotations |
| `xterm.hostname` | `""` | XTerm hostname (leave empty to disable) |
| `langfuse-stack.enabled` | `false` | Enable Langfuse (LLM observability) and its SSO auth proxy. Note the key is `langfuse-stack`, not `langfuse` — the dependency is aliased because the upstream chart has its own top-level `langfuse:` key |
| `langfuse-stack.clickhouse.deploy` | `false` | Must stay `false`. Langfuse always uses the chart's shared ClickHouse instance (`clickhouse.enabled=true` required); `true` is **rejected at render time** because `langfuse-stack.clickhouse.host` is pinned to the shared Service and the Langfuse chart resolves `host` before `deploy` — a bundled instance would deploy but never be connected to |
| `langfuse-stack.clickhouse.database` | `langfuse` | Langfuse's database on the shared instance. Pre-created by `clickhouse.startdbScripts` (Langfuse's migrations never `CREATE DATABASE`); guarded to match that script and to differ from Audit Logs' `audit` database |
| `langfuse-stack.langfuse.additionalEnv[].LANGFUSE_INIT_PROJECT_ID` | `default` | The project Langfuse seeds itself with on first start (it generates a cuid when unset). **Single source of truth** — the backend's `Langfuse__ClickHouse__ProjectId` is derived from this value, so the Sessions dashboard always queries the project Langfuse actually created. Change it and the backend follows automatically; the two cannot drift. A mismatch would not error, it would filter on a project holding no traces and render the dashboard empty |
| `langfuse-stack.langfuse.nextauth.url` | `""` | Canonical Langfuse URL. **Must** equal `https://<langfuseProxy.hostname>` — a mismatch breaks the OAuth callback and causes a login loop (enforced at render time) |
| `langfuseProxy.hostname` | `""` | Public hostname users reach Langfuse on, via the SSO proxy. Required when `langfuse-stack.enabled=true` |
| `langfuseProxy.exposePublicApi` | `false` | Expose Langfuse's `/api/public/*` (SDK ingestion **and** the key-authenticated read API) unauthenticated on the public hostname. Off by default: `duplo-agent` reaches langfuse-web's ClusterIP Service directly and needs nothing here. Enable only for a deliberate external integration |
| `langfuseProxy.image.tag` | `duploai-2641-42479232453c3cfa9a21742abbf0836311bba9fe` | SSO proxy image tag. `v0.0.16` fails to embed Langfuse in an iframe (Google's OAuth challenge triggers `NS_ERROR_XFO_VIOLATION` when rendered in a frame) |
| `langfuseProxy.backendUrl` | `""` | Override the upstream Langfuse URL (defaults to the bundled `<release>-langfuse-stack-web:3000`) |
| `langfuseProxy.sharedAccount.email` | `sso-shared@duplocloud.net` | Shared Langfuse account all authorised users are signed into. Langfuse cannot accept a proxy-asserted identity, so activity inside Langfuse is **not** attributable to individual users |
| `teamsBackend.enabled` | `false` | Enable Microsoft Teams Backend deployment |
| `teamsBackend.hostname` | `""` | Teams Backend hostname for ingress routing (e.g., `mx-teams.duplocloud.net`) |
| `teamsBackend.image.tag` | `""` | Teams Backend container image tag |
| `teamsBackend.env.teamsPublicBaseUrl` | `""` | Public base URL of the Teams bot (e.g., `https://mx-teams.duplocloud.net`) |
| `teamsBackend.envFromSecret.create` | `false` | Create Secret for Teams bot credentials |
| `teamsBackend.envFromSecret.data.MS_APP_ID` | `""` | Microsoft App ID from Azure Bot resource |
| `teamsBackend.envFromSecret.data.MS_APP_PASSWORD` | `""` | Microsoft App Password from Azure Bot resource |
| `teamsBackend.envFromSecret.data.MS_APP_TENANT_ID` | `""` | Microsoft Tenant ID (customer's Entra tenant) |
| `duploAgent.dind.enabled` | `true` | Run a privileged Docker-in-Docker sidecar so the agent can execute `docker run` |
| `duploAgent.dind.image.tag` | `27-dind` | DinD daemon image tag |
| `duploAgent.dind.port` | `2375` | TCP port dockerd listens on (pod-localhost only) |
| `duploAgent.dind.resources` | `250m/512Mi → 2/4Gi` | CPU/memory for the dind sidecar |
| `duploAgent.dind.storage.sizeLimit` | `20Gi` | Node-local emptyDir size for `/var/lib/docker` |
| `duploAgent.networkEgress.enabled` | `false` | Bound where the agent's shell commands may connect (see [Network egress allowlist](#network-egress-allowlist)). No pod-spec change and no Kubernetes floor; needs an agent image carrying `socat` and the native filesystem sandbox |
| `duploAgent.networkEgress.allowedDomains` | `[]` | Extra hosts to allow, on top of the built-in list and the ticket's own bound hosts. A domain covers its subdomains; CIDR ranges are not supported |
| `duploAgent.networkEgress.deniedDomains` | `[]` | Hosts to deny outright. Denials win over allows |
| `duploAgent.networkEgress.allowDefaults` | `true` | Include the agent's built-in allowlist (cloud control planes, source forges, package indexes) |
| `duploAgent.networkEgress.deriveHosts` | `true` | Also allow hosts a ticket's own configuration binds it to (cluster API endpoint, MCP server URLs, the callback host) |
| `collector.enabled` | `false` | Enable analytics collector deployment + bootstrap ConfigMap |
| `collector.controlPlaneUrl` | `https://controlplane.prod-apps.duplocloud.net/` | Control plane base URL used by collector |
| `collector.product.name` | `AiHelpdeskV2` | Product identifier included in collector bootstrap |
| `collector.product.instance` | `""` | Required unique operator-provided instance per cloud environment and cloud identity |
| `collector.product.features` | `[reporting]` | Feature list rendered into bootstrap config |
| `collector.image.repository` | `quay.io/duplocloud/duplo-analytics-collector` | Collector image repository |
| `collector.image.tag` | `dev-2083b562fab2ec155667eb03435359bd9d067cf2` | Collector image tag |
| `collector.serviceAccount.create` | `true` | Create dedicated ServiceAccount for collector |
| `collector.serviceAccount.irsaRoleArn` | `""` | Required when collector is enabled; IRSA IAM role ARN for collector cloud identity |
| `frontend.customConfig.enabled` | `false` | Serve custom UI branding config at `/custom-config/config.json` |
| `frontend.customConfig.config` | `{}` | Branding JSON, rendered verbatim (see [Custom UI Branding](#custom-ui-branding)) |
| `nodeSelector` | `{}` | Global nodeSelector applied to all pods (per-component `nodeSelector` merges on top and wins) |
| `tolerations` | `[dedicated=hd:NoSchedule]` | Global tolerations applied to all pods, including the mongodb and nfs-server sub-charts (see note below) |

### Running docker commands from the agent

The agent pod runs a Docker-in-Docker sidecar by default (`duploAgent.dind.enabled=true`; set it
to `false` to drop it). The chart then injects `DOCKER_HOST=tcp://127.0.0.1:2375` and `CCA_ENABLE_DOCKER=true` into the agent
container, and the agent can run `docker run <image> …` for customer third-party tooling without
installing it in the main image.

Requirements and caveats:

- **Privileged.** The `dind` sidecar runs `privileged: true`. The cluster's PodSecurity must permit
  privileged containers in the agent's namespace (the `xterm` pod already runs privileged here).
- **Agent image.** The `duplo-agent` image must ship the `docker` **client** for the agent to call
  the daemon. `CCA_ENABLE_DOCKER` independently gates whether the agent treats `docker` as
  available — set it to `"false"` via `duploAgent.extraEnv` to keep the sidecar but disable docker.
- **Storage.** `/var/lib/docker` is a node-local `emptyDir` (overlay2 cannot run on the EFS PVC) and
  is wiped on pod restart. Bind mounts (`docker run -v /data/tickets/…`) work because the sidecar
  mounts the same `efs` volume at the same paths as the agent container.

### Network egress allowlist

`duploAgent.networkEgress.enabled=true` bounds where the agent's shell commands may connect, using
Claude Code's own sandbox, which on the Bash path also takes over the filesystem and tenant boundary
from the agent's bwrap wrapper. It is the deterministic complement to the agent's
auto-mode classifier: that one reasons about what a command *means*, this one about where it can
actually reach, so an exfiltration phrased convincingly enough still has nowhere to send anything.

The chart's five values are the deployment's own policy and the **floor** beneath every
admin-authored scope: an allowlist can be enforced before anyone opens Admin → Agent Policies, and
break-glass does not depend on the backend being reachable. An authored policy can only narrow this
— allow lists intersect, deny lists union, and `allowDefaults`/`deriveHosts` are one-way (a narrower
scope may turn one off, never on).

Whether the sandbox runs at all is **this chart's decision, not the settings page's**. The agent
lets the broadest layer that states `enabled` decide, and `networkEgress.enabled` here always
states it, so an admin cannot switch the boundary off from Admin → Agent Policies — that would
remove it rather than narrow it, and workspace settings are writable on a delegable grant rather
than by platform admins alone. They cannot switch it on either: enabling needs an agent image that
carries `socat` and the native filesystem sandbox, which no UI toggle can arrange, and the agent
pins `failIfUnavailable`, so a turn would fail rather than run unbounded.

Requirements and caveats:

- **No pod-spec change at all.** Earlier revisions of this feature set `procMount: Unmasked` and
  `hostUsers: false` and refused to render below Kubernetes 1.33. None of that is needed any more,
  and all three are gone. The agent now hands the filesystem to the same sandbox
  (`denyRead`/`allowWrite`) so nothing nests, and passes `enableWeakerNestedSandbox` so the sandbox
  binds `/proc` instead of mounting a fresh procfs the masked `/proc` would refuse. Dropping the
  nested bwrap alone was **not** sufficient — that was measured — the flag is the part that
  replaces `procMount`. Verified end to end against a masked `/proc`.
- **Mutually exclusive with `duploAgent.dind.enabled`, and the render refuses the pair.** The
  sandbox runs every Bash command in an *empty network namespace*, so `127.0.0.1` inside it is the
  sandbox's own loopback with nothing listening, and the Docker client never routes a loopback
  address through the sandbox's HTTP proxy. `DOCKER_HOST=tcp://127.0.0.1:<port>` therefore resolves
  to nothing and every `docker` call from Bash fails with `Cannot connect to the Docker daemon`.
  Measured: a listener on the pod's own `127.0.0.1:2375` answers from the pod and is unreachable
  from inside the namespace, which shows no interfaces at all. Since `dind.enabled` defaults to
  **true**, the two would otherwise combine by default and docker would break partway through a
  ticket, reading as a broken agent rather than a configuration conflict — so set
  `duploAgent.dind.enabled=false` to enable egress, or leave egress off to keep docker.
- **Seccomp must permit `pivot_root`, and `duploAgent.podSecurityContext` is empty on purpose.**
  Kubernetes defaults to an Unconfined seccomp profile, which allows it. Do **not** copy the
  backend's `seccompProfile: type: RuntimeDefault` onto the agent pod: that blocks `pivot_root`,
  and every sandboxed Bash command then fails before it runs with `bwrap: pivot_root: Operation
  not permitted`, which reads as a broken allowlist rather than a seccomp denial. `SYS_ADMIN` and
  `NET_ADMIN` are still required, and are already in `duploAgent.securityContext`.
- **Why that mattered, not just tidiness.** `hostUsers: false` put the whole pod in a user
  namespace, and a user namespace idmaps every volume mount. NFS and EFS have no idmap support, so
  the `/data` volume could not be mounted: both `duplo-agent` and `dind` failed at container create
  with `failed to set MOUNT_ATTR_IDMAP on … invalid argument (maybe the filesystem used doesn't
  support idmap mounts on this kernel?)` and crash-looped. Confirmed on a test cluster against an
  EFS-backed PVC; the same pod with only the `efs` volume removed ran 2/2. Every install that keeps
  `/data` on NFS or EFS — which is all of them — would have been broken by the old shape.
- **PodSecurity.** No longer constrained by this feature, since `procMount: Unmasked` is gone. The
  agent namespace still needs the `privileged` level, since baseline does not allow the `SYS_ADMIN`
  and `NET_ADMIN` caps the agent container adds.
- **Agent image.** Needs `socat` (the sandbox runs commands in an empty network namespace and
  bridges allowed traffic out over a unix socket) and a Claude CLI whose sandbox expresses the
  filesystem lists the agent now relies on — verified on 2.1.220, which is what the agent image
  pins.
- **Off by default, deliberately.** An allowlist that is too narrow fails agent commands mid-run
  rather than at configuration time. Widen `allowedDomains` before enabling it, and leave
  `allowDefaults` on unless you have listed what `aws`/`kubectl`/`pip`/`gh` need — those break on
  the first command otherwise.
- **Hostnames only.** A URL or `host:port` is reduced to its hostname. An IP address matches
  exactly (dotted quads share suffixes by arithmetic accident, so `0.1` must not admit `10.0.0.1`),
  and a CIDR range is logged and skipped rather than honoured — the allowlist also guards
  `WebFetch`, and a range there would let `WebFetch` reach what the Bash sandbox still blocks.

Both halves were verified on CLI 2.1.220, which is the version the agent image pins. Egress
enforcement **in Docker**: an allowlisted host returns 200 and a non-allowlisted one fails with
`CONNECT tunnel failed, response 403`. The filesystem half on the same version: a thread dir under
a denied parent is isolated and still writable, and a
denied child of a writable parent keeps its denial, which is what tenant isolation and the
memory-disabled case rely on. Both were then verified end to end against the built agent
image on a **masked** `/proc`: a sibling ticket read fails `No such file or directory`, a listing
of the sessions root shows only the pod's own thread, the thread dir is writable and the write
lands on the real volume, `/app` is empty, an allowlisted host returns 200 and a non-allowlisted
one is refused, and a denied child inside the writable thread dir stays unreadable. Still not
exercised on a real cluster: the EFS/NFS mount under this shape — which is now expected to work
precisely because the pod no longer enters a user namespace.

## Self-hosted MongoDB

The Bitnami MongoDB sub-chart image is amd64-only, two years old and no longer
patched upstream. The chart-managed self-hosted StatefulSet replaces it, and runs
the hardened MongoDB 8.0 images by default (Docker Hardened Images, mirrored to
`quay.io/duplocloud/dhi-mongodb:8.0-debian13` and `:8.0-debian13-compat`;
decisions in `docs/mongodb-hardened-base.md`).

Those images are published for linux/amd64 only, so the chart adds a
`kubernetes.io/arch: amd64` node requirement to the StatefulSet. A cluster with no
amd64 capacity can fall back to the upstream MongoDB Inc image (multi-arch,
mirrored to `quay.io/duplocloud/mongodb:7.0.14`), which carries no architecture
requirement and is not a hardened base:

```yaml
mongodb:
  selfHosted:
    hardened: false
```

To switch a release from Bitnami to the self-hosted StatefulSet:

```yaml
mongodb:
  enabled: false                       # turn off the Bitnami sub-chart
  selfHosted:
    enabled: true                      # turn on the self-hosted StatefulSet
  auth:
    rootUser: authuser
    rootPassword: <secret>
  persistence:
    storageClass: <cluster-storage-class>
    size: 20Gi
```

`mongodb.enabled` and `mongodb.selfHosted.enabled` are mutually exclusive — the
render fails clearly if both are true.

The self-hosted StatefulSet, headless Service, and root-credentials Secret are
named `<release>-mongodb-selfhosted` (distinct from Bitnami's `<release>-mongodb`)
so the two providers never collide on PVC, Service, or workload names — both can
co-exist during a migration.

**Backup**: the chart-managed `mongodbBackup` CronJob works in both modes and
swaps the secret key when self-hosted is on. Its image is `mongodbBackup.image` in both
modes (multi-arch); with `mongodbBackup.image: null` the self-hosted provider dumps from its
tools image, which requires amd64 nodes when `hardened` is on.
The backup PVC (`<release>-mongodb-mongodump`) name is stable across a provider
switch and defaults to `helm.sh/resource-policy: keep`.

**Bitnami → self-hosted migration** (safe, non-destructive):

1. `mongodump` from the Bitnami Service (`<release>-mongodb`) — the built-in
   backup CronJob's most recent dump on the retained backup PVC is a good source.
2. `helm upgrade` with `mongodb.enabled=false` and `mongodb.selfHosted.enabled=true`
   (the hardened images are the default; add `mongodb.selfHosted.hardened=false` on a
   cluster with no amd64 capacity).
   The self-hosted StatefulSet comes up empty on its own
   `<release>-mongodb-selfhosted` PVC; the Bitnami data PVC is retained (chart
   default `mongodb.persistence.resourcePolicy: keep` propagates through to the
   Bitnami sub-chart) so a rollback is still possible.
3. `mongorestore` the dump into the new Service (`<release>-mongodb-selfhosted`), from
   the self-hosted tools image, excluding the `admin`, `config` and `local` databases
   (the bootstrap has already created the root user). A 7.0 dump restores into 8.0.
4. Check the feature compatibility version on the new server:
   `db.adminCommand({getParameter: 1, featureCompatibilityVersion: 1})`. A fresh 8.0 server
   starts at 8.0 and a restore does not lower it, so nothing needs raising after this switch;
   `setFeatureCompatibilityVersion` is only a step when 8.0 runs on a volume 7.0 wrote.
5. Once verified, the Bitnami data PVC can be deleted manually to reclaim disk.

The `migrate` job in `.github/workflows/mongodb-install.yml` runs these steps on kind for
the hardened images on every PR that touches the MongoDB templates.

**Credential rotation caveat** (self-hosted mode): `mongodb.auth.*` is
effectively write-once — the bootstrap init container creates the root user only
when `/data/db` is empty. Rotate by running `db.changeUserPassword()` on the
server first, then `helm upgrade` with the new value.

## Pod Scheduling — nodeSelector & tolerations

Every component exposes `nodeSelector`, `tolerations`, and `affinity`. The top-level
`nodeSelector` and `tolerations` are applied to **all** pods; per-component values are
merged/appended on top.

> ⚠️ **Tolerations are duplicated across sub-charts — keep them in sync.**
> Helm sub-charts do **not** inherit parent values, so `mongodb.tolerations` and
> `nfs-server.tolerations` are separate lists from the top-level `tolerations`. The chart
> defaults keep all three identical via a YAML anchor (`tolerations: &hdTolerations` at the
> top of `values.yaml`, aliased with `*hdTolerations` on the sub-charts), so editing the
> default in one place updates everything.
>
> **If you override `tolerations` in your own values file**, the anchor does not span files
> — you must set the same list on `mongodb.tolerations` and `nfs-server.tolerations` too, or
> those pods will stay `Pending` on tainted nodes. A `helm install/upgrade` prints a loud
> **TOLERATION DRIFT DETECTED** warning (see `NOTES.txt`) whenever an override has diverged.

Example — retaint your nodes with a different key and keep the sub-charts aligned:

```yaml
tolerations: &hdTolerations
  - key: "workload"
    operator: "Equal"
    value: "helpdesk"
    effect: "NoSchedule"
mongodb:
  tolerations: *hdTolerations
nfs-server:
  tolerations: *hdTolerations
```

## MongoDB backup on arm64 / Graviton nodes

The Bitnami image the mongodb sub-chart runs (`mongodb.image`, `7.0.14-debian-12-r3`) is
published for **linux/amd64 only**. mongod itself rarely notices — its PVC keeps it on one
node — but the `mongodump` pod is recreated from scratch on every schedule and has no such
anchor. On a mixed or Graviton cluster it eventually lands on an arm64 node and the pull
fails:

```
Failed to pull image "quay.io/duplocloud/mongodb:7.0.14-debian-12-r3":
  no match for platform in manifest: not found
```

DuploCloud surfaces that as the fault `Image '<image>' not found.`, which reads like a bad
tag — the tag is fine, the architecture isn't. The Job stays `Active` and retries forever, so
backups silently stop.

The backup CronJob therefore has its **own** image, `mongodbBackup.image`, defaulting to the
multi-arch MongoDB Inc build (`quay.io/duplocloud/mongodb:7.0.14`, linux/amd64 +
linux/arm64). It ships the same `mongodump` binary and takes the same flags, and the
CronJob overrides the image entrypoint, so nothing else about the job changes.

With `mongodbBackup.image: null` in self-hosted mode the job runs the provider's tools image
(same major version as the server).

To pin the job back to the sub-chart image instead, unset the block:

```yaml
mongodbBackup:
  image: null   # inherit mongodb.image
```

Pinning by node works too, and composes with the above:

```yaml
mongodbBackup:
  nodeSelector:
    kubernetes.io/arch: amd64
```
