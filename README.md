# duplo-ai-helpdesk Helm Chart

## Overview

This chart deploys the **duplo-ai-helpdesk** application stack:

- **Backend** — ASP.NET Core API server
- **Frontend** — nginx-served React SPA
- **MongoDB** — self-hosted StatefulSet on the hardened MongoDB 8.0 image by default, with the upstream multi-arch image available through `mongodb.selfHosted.hardened: false`; a release on the Bitnami subchart moves its data over on its next upgrade (see [Self-hosted MongoDB](#self-hosted-mongodb)). The Bitnami subchart (amd64-only) stays selectable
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
> **Upgrading an install that pins pods with the top-level `nodeSelector`**: set
> `global.nodeSelector` to the same value first, or the render fails, since MongoDB (on by default),
> ClickHouse and Langfuse cannot read the top-level key. See
> [Pod Scheduling](#pod-scheduling--nodeselector--tolerations).

> **With `gracefulDrain.enabled=true`**, old pods may legitimately drain for up to
> `terminationGracePeriodSeconds` (default 30 min) during a rollout. Raise `--timeout`
> above that (e.g. `--timeout 35m`) — at `5m`, `--wait`/`--atomic` would declare a
> mid-drain rollout failed and roll it back. The chart sets the Deployments'
> `progressDeadlineSeconds` to grace + 600s for the same reason.

> **Upgrade note — `duploAgent.terminationGracePeriodSeconds`.** It is now consumed *only*
> when `gracefulDrain.enabled=true`. With the flag off (the default) the agent pod renders
> `gracefulDrain.fallbackGracePeriodSeconds` (`120`, its pre-feature value) instead. An
> install that had raised the agent knob must move that number to
> `gracefulDrain.fallbackGracePeriodSeconds`; the render fails with that instruction rather
> than dropping the value silently. `backend.terminationGracePeriodSeconds` is new in this
> release, so nothing to carry over there.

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

### Upgrade notes

**Langfuse Sessions search follows `langfuse-stack.enabled` (DUPLOAI-4514).** Earlier charts also
switched it on when `clickhouse.enabled`, `secrets.existingSecret` or
`secrets.langfuseClickHouseConnectionString` was set, even with no Langfuse deployed, which made
the Sessions page return 500. After upgrading:

- Without `langfuse-stack.enabled=true` the page shows "Langfuse session search is not enabled".
- **Breaking:** an external Langfuse ClickHouse is not supported. `secrets.langfuseClickHouseConnectionString`
  is removed, and setting it fails the render. A `Langfuse__ClickHouse__ConnectionString` key in your
  own `secrets.existingSecret` is still passed to the backend but no longer turns search on. Nothing
  at render time can warn about that case, so check your Secret if you relied on it.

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
| `secrets.duploCloudPairingAudience` | `""` | Pairing audience shared by the backend (`DuploCloud__PairingAudience`) and the collector. Auto-generated once as `duplo-helpdesk-pairing:<namespace>:<32 random chars>` and reused on upgrade. With `secrets.existingSecret` nothing is generated: the Secret must contain the `DuploCloud__PairingAudience` key, otherwise install/upgrade fails |
| `mongodb.auth.rootPassword` | `""` | MongoDB root password. Required for the Bitnami sub-chart. The self-hosted provider reuses the release's existing password (the Bitnami Secret, then its own) when this is empty, and generates one on a fresh install. A fresh install with `secrets.existingSecret` needs it set to the password in that Secret's `MongoDB__ConnectionString`, and the render fails without it |
| `mongodb.useStatefulSet` | `false` | Use StatefulSet instead of Deployment |
| `mongodb.persistence.size` | `8Gi` | MongoDB PVC size |
| `mongodb.persistence.resourcePolicy` | `"keep"` | PVC retention — `"keep"` preserves the volume on uninstall or provider switch; `""` deletes with the release |
| `mongodb.selfHosted.enabled` | `true` | Self-hosted mongod StatefulSet, the default provider, on the amd64-only hardened images by default (`mongodb.selfHosted.hardened: false` for the multi-arch image). Mutually exclusive with `mongodb.enabled=true`: to stay on Bitnami, set `mongodb.enabled=true` and this to `false`. A release on an external MongoDB (`secrets.mongoDbConnectionString`) sets this to `false`, and the render fails otherwise |
| `mongodb.selfHosted.migrateFromBitnami` | `true` | When the release still runs the Bitnami workload, the upgrade dumps it in a pre-upgrade hook and the bootstrap restores the dump before mongod serves. Needs `mongodbBackup` on (the dump goes on its volume) and `mongodb.persistence.existingClaim` unset. `false` leaves the move to you |
| `mongodb.selfHosted.hardened` | `true` | Run the self-hosted StatefulSet on the hardened MongoDB 8.0 images (`hardenedImage.*`) instead of `image.*`. Those images are linux/amd64 only, so the StatefulSet (and a backup on the tools image) requires amd64 nodes. Set to `false` for the upstream multi-arch image on a cluster with no amd64 capacity. **Upgrade note — new in this release:** an install already on the self-hosted path moves to the 8.0 image on its existing volume at the next `helm upgrade`, with no value change, and its pod then needs an amd64 node. That in-place switch is unrehearsed, so take a `mongodump` first, or set `hardened: false` to stay on the current image |
| `mongodb.selfHosted.image.repository` | `quay.io/duplocloud/mongodb` | Self-hosted image repository (multi-arch mirror of `docker.io/library/mongo`) |
| `mongodb.selfHosted.image.tag` | `"7.0.14"` | Self-hosted image tag |
| `mongodb.selfHosted.image.toolsTag` | `""` | Tools image for the bootstrap and a `mongodbBackup.image: null` backup; empty means the server image, which carries `mongosh` and the database tools |
| `mongodb.selfHosted.image.digest` / `toolsDigest` | `""` | Optional digest pins; when set they replace the tags |
| `mongodb.selfHosted.hardenedImage.repository` | `quay.io/duplocloud/dhi-mongodb` | Mirror of the Docker Hardened Images MongoDB tags, kept apart from the upstream and Bitnami mirrors so the source of a tag is clear from its name |
| `mongodb.selfHosted.hardenedImage.tag` | `8.0-debian13-3a691cc255b5` | Hardened MongoDB 8.0 server image (bare `mongod`: no shell, no `mongosh`). The mirror's own tag for the pinned build, which never moves |
| `mongodb.selfHosted.hardenedImage.toolsTag` | `8.0-debian13-compat-30a3580702a7` | Its compat flavor (`mongosh`, database tools, bash), by the same kind of tag |
| `mongodb.selfHosted.hardenedImage.digest` / `toolsDigest` | the 8.0.34 builds | Digest pins for the two images. A digest replaces its tag when both are set, so a private mirror has to keep the same digests, or these two values have to be set to the mirror's. A mirror also needs `imagePullSecrets` for its registry |
| `mongodb.selfHosted.extraArgs` | `[]` | Extra `mongod` arguments |
| `clickhouse.enabled` | `false` | Deploy the shared ClickHouse instance. **Required** (along with `clickhouse.auth.password`) when Audit Logs is used, and always when `langfuse-stack.enabled=true` — Langfuse stores its traces in this same instance rather than bundling its own (enforced at render time) |
| `clickhouse.auth.password` | `""` | ClickHouse admin password. Auto-generated and persisted across upgrades if left empty |
| `clickhouse.image.repository` | `duplocloud/langfuse-clickhouse` | Mirrored to `quay.io/duplocloud/` (`clickhouse.image.registry`), same pattern as MongoDB — the sub-chart's own default `bitnami/clickhouse` repository on Docker Hub is empty (Bitnami moved free-tier images to the archived, no-longer-updated `bitnamilegacy/` in 2025) |
| `clickhouse.global.security.allowInsecureImages` | `true` | Required for the mirrored image above to render: this Bitnami sub-chart version refuses to render an image repository it doesn't recognize as its own. Scoped to this sub-chart only |
| `clickhouse.nodeSelector` | renders `global.nodeSelector` | Inherits `global.nodeSelector`; set a map here only to override it. On a shared multi-tenant cluster the pod must be pinned, or it can land on another tenant's network-isolated nodes — a release pinned through the top-level `nodeSelector` alone fails to render with `clickhouse.enabled=true` until `global.nodeSelector` (or this key) is set |
| `clickhouse.resourcesPreset` | `medium` | Bitnami sizing preset. The sub-chart default `small` was sized for Audit Logs alone; Langfuse shares this node for all trace storage |
| `clickhouse.persistence.size` | `20Gi` | ClickHouse PVC size |
| `clickhouse.configdFiles` | low-memory configuration | Caps the bundled server's mark cache, merge pool, and system logs so Audit Logs search fits the pod |
| `clickhouse.usersdFiles` | low-memory user profile | One thread and a 512Mi cap per query, with sorts and groupings spilling to disk past 256Mi |
| `externalClickhouse.connectionUrl` | `""` | ADO.NET-style connection string for an external ClickHouse. Only read when `clickhouse.enabled=false` and `secrets.existingSecret` is unset |
| `externalClickhouse.existingSecret` | `""` | Secret holding the connection string instead, read the same way the bundled ClickHouse is, and this works regardless of `secrets.existingSecret` |
| `config.auditClickHouseRetentionDays` | `"90"` | Audit event row TTL in ClickHouse |
| `busyboxImage.repository` | `quay.io/duplocloud/dhi-busybox` | Hardened busybox (Docker Hardened Images `busybox:1-debian13`, multi-arch, mirrored to Quay under a `dhi-` name, so the source of a tag is clear from its name) for the MongoDB waits and the Bedrock subscription job's shell. Runs as uid 65532, read-only root, no capabilities |
| `busyboxImage.tag` | `1-debian13` | busybox image tag |
| `busyboxImage.digest` | `""` | Optional digest pin; replaces the tag when set |
| `backend.waitForMongo.resources` | `10m/16Mi → 100m/32Mi` | CPU/memory for the backend's `wait-for-mongo` init container (in-cluster MongoDB only) |
| `mongodbBackup.enabled` | `true` | Chart-managed nightly `mongodump` CronJob |
| `mongodbBackup.image.registry` | `quay.io` | Registry for the mongodump image. Falls back to `mongodb.image.registry` when unset |
| `mongodbBackup.image.repository` | `duplocloud/mongodb` | Repository for the mongodump image. Falls back to `mongodb.image.repository` |
| `mongodbBackup.image.tag` | `7.0.14` | Tag for the mongodump image — multi-arch, see [MongoDB backup on arm64](#mongodb-backup-on-arm64--graviton-nodes). Falls back to `mongodb.image.tag` |
| `mongodbBackup.image.pullPolicy` | `IfNotPresent` | Pull policy for the mongodump container |
| `mongodbBackup.nodeSelector` | `{}` | nodeSelector for the backup pod (merged with the global `nodeSelector`; this wins) |
| `ingress.enabled` | `false` | Enable ingress |
| `ingress.className` | `alb` | Ingress class (`alb` / `nginx` / `azure-application-gateway`) |
| `gracefulDrain.enabled` | `false` | Rolling-deploy drain: elevated grace periods, preStop hooks, derived app drain budgets. Enable only with drain-capable images (see values.yaml) |
| `gracefulDrain.fallbackGracePeriodSeconds` | `120` | Agent grace period while `gracefulDrain.enabled=false` (its pre-feature value); the backend omits the field (k8s default 30s) |
| `backend.terminationGracePeriodSeconds` / `duploAgent.terminationGracePeriodSeconds` | `1800` | Drain grace per component — consumed only when `gracefulDrain.enabled`. With the flag off, an agent value that is neither the chart default nor `fallbackGracePeriodSeconds` fails the render (see the upgrade note under [Deploy](#deploy)) |
| `backend.preStopSleepSeconds` / `duploAgent.preStopSleepSeconds` | `30` | preStop endpoint-propagation sleep (only when `gracefulDrain.enabled`) |
| `backend.podDisruptionBudget.enabled` / `duploAgent.podDisruptionBudget.enabled` | `false` | PDBs (`maxUnavailable: 1`); enable only with `replicaCount >= 2` |
| `backend.topologySpreadConstraints` / `duploAgent.topologySpreadConstraints` | `[]` | Optional pod spread (raw k8s syntax); recommended with gracefulDrain + `replicaCount >= 2` |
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
| `xterm.proxy.image.tag` | `v1.0.0` | SSO proxy application image tag (1.0.0 or later; the proxy runs as three containers from this version) |
| `xterm.proxy.nginxImage.tag` | `v1.0.0` | SSO proxy nginx image tag, the same version as `xterm.proxy.image.tag` |
| `xterm.proxy.port` | `8080` | Port the proxy's nginx listens on; the xterm Service targets it |
| `xterm.proxy.portalHost` | `""` | Portal URL for the proxy (CORS origin and token validation); defaults to `config.authFrontendBaseUrl`; must be a plain http(s) URL |
| `xterm.proxy.backendUrl` | `http://localhost:6060` | URL the proxy forwards authenticated requests to; must be a plain http(s) URL |
| `langfuse-stack.enabled` | `false` | Enable Langfuse (LLM observability) and its SSO auth proxy. Also the only switch for the backend's Langfuse Sessions search: it sets `Langfuse__ClickHouse__Enabled` and the connection string to the shared ClickHouse `langfuse` database. Note the key is `langfuse-stack`, not `langfuse` — the dependency is aliased because the upstream chart has its own top-level `langfuse:` key |
| `langfuse-stack.clickhouse.deploy` | `false` | Must stay `false`. Langfuse always uses the chart's shared ClickHouse instance (`clickhouse.enabled=true` required); `true` is **rejected at render time** because `langfuse-stack.clickhouse.host` is pinned to the shared Service and the Langfuse chart resolves `host` before `deploy` — a bundled instance would deploy but never be connected to |
| `langfuse-stack.clickhouse.database` | `langfuse` | Langfuse's database on the shared instance. Pre-created by `clickhouse.startdbScripts` (Langfuse's migrations never `CREATE DATABASE`); guarded to match that script and to differ from Audit Logs' `audit` database |
| `langfuse-stack.langfuse.additionalEnv[].LANGFUSE_INIT_PROJECT_ID` | `default` | The project Langfuse seeds itself with on first start (it generates a cuid when unset). **Single source of truth** — the backend's `Langfuse__ClickHouse__ProjectId` is derived from this value, so the Sessions dashboard always queries the project Langfuse actually created. Change it and the backend follows automatically; the two cannot drift. A mismatch would not error, it would filter on a project holding no traces and render the dashboard empty |
| `langfuse-stack.langfuse.nextauth.url` | `""` | Canonical Langfuse URL. **Must** equal `https://<langfuseProxy.hostname>` — a mismatch breaks the OAuth callback and causes a login loop (enforced at render time) |
| `langfuseProxy.hostname` | `""` | Public hostname users reach Langfuse on, via the SSO proxy. Required when `langfuse-stack.enabled=true` |
| `langfuseProxy.portalHost` | `""` (falls back to `config.authFrontendBaseUrl`) | The site that issues the user's login token. The proxy validates every token against `<portalHost>/admin/GetUserRoleInfo`, and also uses it as the default CSP `frame-ancestors` (who may embed Langfuse in an iframe). **Must be set explicitly on an INTEGRATED install that logs in through the DuploCloud portal** (`config.aiStudioIsMasterDisabled: false`): set it to the portal URL, e.g. `https://qa-aws.duplocloud.net`. Left empty there, the proxy checks the token against the Helpdesk URL, which did not issue it, and every Langfuse login fails with `403 No Permission to view this page`. Leave it empty for STANDALONE, or INTEGRATED with Helpdesk's own login URL (`aiStudioIsMasterDisabled: true`): the fallback is correct there. See [Langfuse login on an INTEGRATED install](#langfuse-login-on-an-integrated-install) |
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
| `duploAgent.dind.enabled` | `false` | Run a privileged Docker-in-Docker sidecar so the agent can execute `docker run` |
| `duploAgent.dind.image.tag` | `29.9.2-dind` | DinD daemon image tag |
| `duploAgent.dind.port` | `2375` | TCP port dockerd listens on (pod-localhost only) |
| `duploAgent.dind.resources` | `250m/512Mi → 2/4Gi` | CPU/memory for the dind sidecar |
| `duploAgent.dind.storage.sizeLimit` | `20Gi` | Node-local emptyDir size for `/var/lib/docker` |
| `collector.enabled` | `false` | Enable analytics collector deployment + bootstrap ConfigMap |
| `collector.controlPlaneUrl` | `https://controlplane.prod-apps.duplocloud.net/` | Control plane base URL used by collector. Also rendered, without trailing slash, as the backend's `DuploCloud__Authority` |
| `collector.product.auth.audience` | `""` | Leave empty. The collector reads the pairing audience from `HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE`. The legacy `AiHelpDeskV2-app` and empty are treated as unset |
| `analytics.deniedColumns` | `[Payload, AdditionalHeaders, QueryString]` | Columns of the `audit-api-usage` stream the backend never serves. Rendered into the backend ConfigMap as `Analytics__Streams__audit-api-usage__DeniedColumns__<n>` (config key `Analytics:Streams:audit-api-usage:DeniedColumns`, bound as a list by the .NET environment-variable provider). An override replaces the whole list; restart the backend to apply |
| `collector.product.name` | `AiHelpdeskV2` | Product identifier included in collector bootstrap |
| `collector.product.instance` | `""` | Required unique operator-provided instance per cloud environment and cloud identity |
| `collector.product.features` | `[reporting]` | Feature list rendered into bootstrap config |
| `collector.image.repository` | `quay.io/duplocloud/duplo-analytics-collector` | Collector image repository |
| `collector.image.tag` | `dev-2083b562fab2ec155667eb03435359bd9d067cf2` | Collector image tag |
| `collector.initContainer.enabled` | `true` | Wait for the in-cluster MongoDB Service (TCP) before starting the collector, on `busyboxImage`. No wait for an external MongoDB |
| `collector.initContainer.maxAttempts` / `retryDelaySeconds` | `30` / `10` | Attempts and delay for that wait |
| `collector.serviceAccount.create` | `true` | Create dedicated ServiceAccount for collector |
| `collector.serviceAccount.irsaRoleArn` | `""` | Required when collector is enabled; IRSA IAM role ARN for collector cloud identity |
| `bedrockSubscription.enabled` | `true` | Pre/post install and upgrade hook Job that accepts the Bedrock model agreements |
| `bedrockSubscription.image.repository` | `quay.io/duplocloud/dhi-awscli` | Hardened AWS CLI v2 (Docker Hardened Images `awscli:2-debian13`, multi-arch, mirrored to Quay under a `dhi-` name, so the source of a tag is clear from its name). The image has no shell; the job's script runs on busybox copied in from `busyboxImage` |
| `bedrockSubscription.image.tag` / `digest` | `2-debian13` / `""` | AWS CLI image tag, or a digest pin that replaces it |
| `frontend.customConfig.enabled` | `false` | Serve custom UI branding config at `/custom-config/config.json` |
| `frontend.customConfig.config` | `{}` | Branding JSON, rendered verbatim (see [Custom UI Branding](#custom-ui-branding)) |
| `global.nodeSelector` | `{}` | nodeSelector applied to **every** pod, sub-charts included (ClickHouse, MongoDB, Langfuse web/worker/postgresql/redis/s3, nfs-server, and their optional pods). Recommended way to pin a release to a tenant's nodes. A sub-chart's own `nodeSelector` **replaces** it rather than merging, and `clickhouse.keeper` never inherits it; see [Pod Scheduling](#pod-scheduling--nodeselector--tolerations) |
| `nodeSelector` | `{}` | nodeSelector applied to this chart's own pods only — sub-charts cannot read it (per-component `nodeSelector` merges on top and wins; `global.nodeSelector` merges underneath). On a pinned release every pair here must also be in `global.nodeSelector`, or the render fails; for a key meant only for this chart's own pods, use `<component>.nodeSelector` |
| `tolerations` | `[dedicated=hd:NoSchedule]` | Global tolerations applied to all pods, including the mongodb and nfs-server sub-charts (see note below) |

### Langfuse login on an INTEGRATED install

On an INTEGRATED install where users sign in through the DuploCloud portal
(`config.aiStudioIsMasterDisabled: false`), the login token comes from the **portal**, not from Helpdesk. The
Langfuse SSO proxy has to be told which site issued the token, so set `langfuseProxy.portalHost` explicitly:

```yaml
langfuseProxy:
  hostname: langfuse-helpdesk.qa-apps.duplocloud.net
  portalHost: https://qa-aws.duplocloud.net   # the DuploCloud portal that issues the login token
```

The proxy calls `<portalHost>/admin/GetUserRoleInfo` with the user's token to check their role; by default only
`Administrator` is let in (`langfuseProxy.extraEnv` `ALLOWED_ROLES`). When `portalHost` is empty it falls back to `config.authFrontendBaseUrl`, the Helpdesk
URL. That site never issued the token, so the check fails and every user sees `403 No Permission to view this
page`. The same value is the default CSP `frame-ancestors`, so it also lets the portal embed Langfuse in its
iframe.

Leave `portalHost` empty on STANDALONE, and on INTEGRATED installs that keep Helpdesk's own login URL
(`aiStudioIsMasterDisabled: true`). There the token is issued by Helpdesk itself, so the fallback is correct.

| Setup | `aiStudioIsMasterDisabled` | `langfuseProxy.portalHost` |
|---|---|---|
| STANDALONE | `true` | leave empty |
| INTEGRATED, Helpdesk's own login URL | `true` | leave empty |
| INTEGRATED, login through the DuploCloud portal | `false` | **the portal URL**, e.g. `https://qa-aws.duplocloud.net` |

### Running docker commands from the agent

Set `duploAgent.dind.enabled=true` to add a Docker-in-Docker sidecar to the agent pod. The chart
then injects `DOCKER_HOST=tcp://127.0.0.1:2375` and `CCA_ENABLE_DOCKER=true` into the agent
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

To keep a release on the Bitnami sub-chart instead:

```yaml
mongodb:
  enabled: true                        # the Bitnami sub-chart
  selfHosted:
    enabled: false
  auth:
    rootPassword: <secret>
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

**Bitnami → self-hosted migration** (automatic on upgrade, non-destructive):

A release that still runs the Bitnami sub-chart moves on its next `helm upgrade` to a chart version with the
self-hosted default, with no value change:

1. A pre-upgrade hook Job (`<release>-helpdesk-mongodb-migrate-dump`) dumps the running Bitnami server onto the backup
   volume, at `helpdesk-migration/bitnami.archive.gz`.
2. The self-hosted StatefulSet starts on its own empty `<release>-mongodb-selfhosted` volume. Its bootstrap creates the
   root user, restores the dump (excluding `admin`, `config` and `local`) and only then lets mongod serve, so the
   backend never connects to an empty database. The dump is renamed `*.restored-<time>.gz` afterwards.
3. The root password carries over from the Bitnami Secret, and `<release>-mongodb` keeps the `mongodb-root-password`
   key, which the ai-release upgrader reads before every run. A `<release>-mongodb` Service points at the self-hosted
   pod too, so a connection string kept in `secrets.existingSecret` still resolves.
4. The Bitnami data volume stays (`mongodb.persistence.resourcePolicy: keep`), so a rollback is the reverse flip.
   Delete it by hand once the new server is verified.

The first upgrade after the self-hosted pod is ready drops the dump volume from the StatefulSet, which restarts
mongod once. An upgrade run while the restore is still going keeps the dump mounted, since the StatefulSet carries
a `duplocloud.net/mongodb-restore-pending` annotation until then. Writes the backend makes
between the dump and its own restart are not carried over, so run the upgrade in a quiet window. A 7.0 dump restores
into 8.0, which starts at feature compatibility version 8.0, so there is nothing to raise afterwards.

What to plan for around the move:

- **Writes.** The dump is one `mongodump` of the live server with no write freeze, so a write that lands after it is not
  in the restore. The dump is a pre-upgrade hook, which Helm runs before it applies the upgrade's other changes, so
  `backend.replicaCount=0` on the move upgrade itself comes too late. For a window with no loss, first run an upgrade
  that stays on Bitnami (`mongodb.enabled=true`, `mongodb.selfHosted.enabled=false`) with `backend.replicaCount=0`,
  `backend.hpa.enabled=false` and `collector.replicaCount=0` (the collector only when `collector.enabled` is on), which
  stops the only two workloads that write to MongoDB. With `backend.hpa.enabled=true` the Deployment leaves its replicas
  to the autoscaler, whose `minReplicas` floor keeps a backend pod writing, so the HPA has to be off for both upgrades.
  Then run the move with those values still set, and upgrade once more with the usual values after the
  `<release>-mongodb-selfhosted` pod is ready.
- **Users.** The restore skips the `admin` database, so only the root user is recreated. A MongoDB user or role you
  created yourself is gone afterwards, and has to be created again on the new server. The backend connects as root.
- **A large database.** The restore runs in the bootstrap init container, under the pod's `mongodb.selfHosted.resources`
  limit (768Mi by default) with no cache cap. If it is OOMKilled, the next start clears what it wrote and restores
  again, so the same failure repeats as a crash loop. Raise `mongodb.selfHosted.resources.limits.memory` before
  upgrading a large database, and watch the init container's restarts.
- **arm64-only nodes.** The hardened image is amd64 only. On a cluster with no amd64 nodes the StatefulSet and the dump
  Job stay Pending, and the upgrade fails on Helm's timeout. Set `mongodb.selfHosted.hardened: false` first.
- **ArgoCD and other client-side renders.** The move needs a cluster lookup, which a client-side render does not do, so
  the self-hosted server starts empty next to the kept Bitnami volume. Move the data by hand instead, as the paragraph
  on client-side renders below describes.
- **The backup volume.** The dump Job mounts the backup PVC, which is ReadWriteOnce by default
  (`mongodbBackup.storage.accessModes`). A backup pod or any other pod still holding it on another node leaves the Job
  Pending, and the upgrade fails on Helm's timeout. Nothing is applied by then, so a rerun once the volume is free is
  clean. Keep the move clear of `mongodbBackup.schedule`, and check that `kubectl describe pvc` lists no pod under
  `Used By` before starting.
- **A shell on the server.** The hardened server image is bare `mongod`, with no shell and no `mongosh`, so
  `kubectl exec` into the MongoDB pod finds nothing to run. A runbook that needs `mongosh` or the database tools runs
  them from the tools image (`mongodb.selfHosted.hardenedImage.toolsTag`, which carries `mongosh`, bash and the tools)
  in a one-off pod that connects to the `<release>-mongodb-selfhosted` Service. The root credentials are in the Secret
  of the same name. The image runs as uid 999 and needs `HOME=/tmp`, since its root filesystem is read-only:

  ```shell
  PW=$(kubectl -n <ns> get secret <release>-mongodb-selfhosted -o jsonpath='{.data.MONGO_INITDB_ROOT_PASSWORD}' | base64 -d)
  kubectl -n <ns> run mongo-shell --rm -it --restart=Never --env=HOME=/tmp \
    --image=quay.io/duplocloud/dhi-mongodb:8.0-debian13-compat-167d4ac8c9fb \
    --overrides='{"spec":{"securityContext":{"runAsUser":999,"runAsGroup":999,"runAsNonRoot":true}}}' \
    --command -- mongosh "mongodb://<rootUser>:$PW@<release>-mongodb-selfhosted:27017/?authSource=admin"
  ```

If the dump is waiting when the pod starts and its volume already holds data (a second move after a rollback), the
bootstrap stops with "a newer Bitnami dump is waiting". Delete the StatefulSet's PVC
(`data-<release>-mongodb-selfhosted-0`) so the dump is restored onto an empty volume, then restart the pod. A restore
that is interrupted part way does not reach this stop: the marker file it left makes the next start clear the volume and
restore again by itself. A rerun of a timed-out upgrade is safe too, since the chart keeps the dump mounted until the pod
has restored it.

Nothing prunes what the move leaves behind. The backup CronJob has no retention, so the `*.restored-<time>.gz` archive
under `helpdesk-migration/` on the backup volume stays next to the nightly dumps until it is deleted by hand. The kept
Bitnami volume (`datadir-<release>-mongodb-0` for a StatefulSet install, `<release>-mongodb` for a Deployment install)
is removed with `kubectl delete pvc` once the rollback window has passed.

The move needs a cluster lookup, so `helm template | kubectl apply` and other client-side renders skip it: they
would start the self-hosted server empty, next to the kept Bitnami volume. Set `mongodb.selfHosted.migrateFromBitnami:
false` to move the data by hand instead (dump, flip, `mongorestore`, as `docs/mongodb-hardened-base.md` describes).

The `migrate` job in `.github/workflows/mongodb-install.yml` runs this move on kind, with a plain `helm upgrade`, on
every PR that touches the MongoDB templates.

**Credential rotation caveat** (self-hosted mode): `mongodb.auth.*` is
effectively write-once — the bootstrap init container creates the root user only
when `/data/db` is empty. Rotate by running `db.changeUserPassword()` on the
server first, then `helm upgrade` with the new value.

## Pod Scheduling — nodeSelector & tolerations

Every component exposes `nodeSelector`, `tolerations`, and `affinity`. The top-level
`nodeSelector` and `tolerations` are applied to all of this chart's own pods; per-component
values are merged/appended on top.

To pin a release to one tenant's nodes, set **`global.nodeSelector`**. Helm sub-charts cannot
read the parent's top-level `nodeSelector`, only `global`, so `global.nodeSelector` is the one
key every pod inherits — this chart's own pods, the ClickHouse and MongoDB sub-charts, and the
whole Langfuse stack:

```yaml
global:
  nodeSelector:
    kubernetes.io/os: linux
    tenantname: duploservices-<tenant>
```

Sub-chart pods include each sub-chart's optional pods: MongoDB's arbiter, hidden member and backup
CronJob, and Langfuse's postgresql read replicas and backup CronJob, valkey replicas and minio
provisioning Job.

> ⚠️ **A sub-chart `nodeSelector` replaces `global.nodeSelector`; it does not add to it.** This
> chart's own pods merge their selectors: per-component, then top-level, then `global`, with the
> more specific one winning on a shared key. Sub-chart pods (ClickHouse, MongoDB, Langfuse) don't
> merge. Their default *is* `global.nodeSelector`, and any explicit value, `{}` included, takes
> its place:
>
> ```yaml
> global:
>   nodeSelector: {tenantname: t1}
> clickhouse:
>   nodeSelector: {kubernetes.io/os: linux}   # ClickHouse gets ONLY kubernetes.io/os: linux
> ```
>
> If you set one, repeat every `global.nodeSelector` pair in it. Values files that carry every
> chart value (written back by the upgrader, for example) have `nodeSelector: {}` on every
> component; delete those so they inherit.

**The render fails instead of mis-placing a pod.** When the release is pinned (`global.nodeSelector`
or the top-level `nodeSelector` is set), every sub-chart pod that will render must end up with every
pair of `global.nodeSelector` with the top-level `nodeSelector` merged over it. Otherwise the render
fails, lists each pod's key with the pairs it is missing, and prints the `global.nodeSelector` block
to use. This catches:

- a release pinned through the top-level `nodeSelector` alone, which no sub-chart can read;
- a sub-chart `nodeSelector` that lacks a pinned pair, `{}` included;
- `clickhouse.keeper.nodeSelector`, which has no `global` default (Keeper is off in this chart) and must be set
  explicitly when Keeper is enabled;
- `langfuse-stack.postgresql.passwordUpdateJob`, which has no `nodeSelector` setting at all; leave
  it disabled on a pinned release.

A `null` `global.nodeSelector` (`nodeSelector: ~`) means "nothing pinned", the same as `{}`.

A sub-chart `nodeSelector` given as a template string is checked the way the sub-chart renders it, against
that sub-chart's own values, so `{{ toYaml .Values.primary.extraNodeLabels }}`-style values work.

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
