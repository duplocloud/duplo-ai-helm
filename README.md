# DuploCloud AI Helm Chart

The Helm chart for **DuploCloud AI** by [DuploCloud](https://duplocloud.com). The chart is still named `helpdesk`
and is published to `oci://quay.io/duplocloud/helpdesk`.

- [Overview](#overview)
- [Install](#deploy)
- [Argo CD and other GitOps tools](#argo-cd-and-other-gitops-tools)
- [Versioning and Releases](#versioning-and-releases)
- [Cloud-Specific Configuration](#cloud-specific-configuration)
- [Key Values Reference](#key-values-reference)
- [Support and security](#support-and-security)

## Overview

This chart deploys the DuploCloud AI application stack:

- **Backend** — ASP.NET Core API server
- **Frontend** — nginx-served SPA
- **Agent** (`duploAgent`) — the AI agent runtime that works tickets, with an optional Docker-in-Docker sidecar. Its
  environment variables use the `CCA_` prefix
- **MCP servers** — `helpdeskMcp` and `coreMcp`, Model Context Protocol servers for DuploCloud AI and the DuploCloud platform
- **MongoDB** - Bitnami subchart on MongoDB 8.0.34 (amd64 only) by default. A self-hosted StatefulSet on the hardened MongoDB 8.0 image is opt-in (see [Self-hosted MongoDB](#self-hosted-mongodb))
- **ClickHouse** — Bitnami subchart; single-node, indexed store shared by the self-service Audit Logs search screen and (when enabled) Langfuse's trace storage — one instance, not one per feature
- **Langfuse** — optional LLM observability platform, fronted by an SSO auth proxy; uses the shared ClickHouse above rather than bundling its own
- **xterm terminal** — optional web-based terminal integration
- **Slack and Teams backends** — optional Slack and Microsoft Teams bot integrations
- **Collector** — optional analytics collector
- **Qdrant** — optional vector database

The chart is **cloud-agnostic**. Cloud-specific configuration (ingress controller, file storage, object storage, IAM) is provided via values overrides documented below.

---

## Prerequisites

- `helm` >= 3.x
- `kubectl` configured for the target cluster
- A Kubernetes cluster on AWS (EKS), GCP (GKE), or Azure (AKS)
- Cloud-specific prerequisites listed in each section below

---

## Deploy

Install the published chart from the OCI registry:

```bash
helm upgrade --install <RELEASE_NAME> oci://quay.io/duplocloud/helpdesk \
  --version <VERSION> \
  --namespace <NAMESPACE> --create-namespace \
  --values ./values-myenv.yaml \
  --wait \
  --timeout 2h10m
```

Add `--kubeconfig <PATH>` if not using the default kubeconfig. The long `--timeout` is explained in the graceful-drain
note below.

To install from a clone of this repository instead, fetch the subchart dependencies first:

```bash
helm dependency update .
helm upgrade --install <RELEASE_NAME> . --namespace <NAMESPACE> --values ./values-myenv.yaml
```

> ⚠️ **Deploy with `helm install` / `helm upgrade` (or Flux's HelmRelease) when `langfuse-stack.enabled=true`.**
> Argo CD and `helm template | kubectl apply` pipelines render without a cluster, so Helm's `lookup` cannot see the
> existing `langfuse-secrets` and every sync mints fresh secrets; rotating `encryptionKey` makes stored Langfuse data
> permanently unreadable. The deploying identity also needs `get` on `secrets` in the release namespace. See
> [Argo CD and other GitOps tools](#argo-cd-and-other-gitops-tools).
>
> **Upgrading an install that pins pods with the top-level `nodeSelector`**: set
> `global.nodeSelector` to the same value first, or the render fails, since MongoDB (on by default),
> ClickHouse and Langfuse cannot read the top-level key. See
> [Pod Scheduling](#pod-scheduling--nodeselector--tolerations).

> **`gracefulDrain.enabled` is on by default**, so old pods may legitimately drain for up to
> `terminationGracePeriodSeconds` (default 30 min for the backend, 2 h for the agent) during a rollout. Raise `--timeout`
> above that (e.g. `--timeout 2h10m`) — at `5m`, `--wait`/`--atomic` would declare a
> mid-drain rollout failed and roll it back. The chart sets the Deployments'
> `progressDeadlineSeconds` to grace + 600s for the same reason.

> **Upgrade note — `duploAgent.terminationGracePeriodSeconds`.** It is now consumed *only*
> when `gracefulDrain.enabled=true`. With the flag off the agent pod renders
> `gracefulDrain.fallbackGracePeriodSeconds` (`120`, its pre-feature value) instead. An
> install that had raised the agent knob must move that number to
> `gracefulDrain.fallbackGracePeriodSeconds`; the render fails with that instruction rather
> than dropping the value silently. `backend.terminationGracePeriodSeconds` is new in this
> release, so nothing to carry over there.

---

## Versioning and Releases

This chart uses two versioning schemes:

- **Release versions**: Semantic versions (e.g., `1.2.3`), published by the release workflow. Use these.
- **Dev versions**: Published on every commit as `{chart-version}-{branch}` (e.g., `0.2.25-main`). They track the branch
  tip, change without notice, and are not supported for production.

### Installing Latest Release

```bash
helm install my-release oci://quay.io/duplocloud/helpdesk
```

### Installing Specific Version

```bash
# Release version
helm install my-release oci://quay.io/duplocloud/helpdesk --version 1.2.3

# Dev version
helm install my-dev oci://quay.io/duplocloud/helpdesk --version 0.2.25-main
```

For detailed release process documentation, see [RELEASE_PROCESS.md](docs/RELEASE_PROCESS.md).

### Upgrade notes

**Network egress control is off by default and has one switch.** Enforcement is
the admin's Global toggle on Agent Policies → Network Egress. On startup the backend writes that
setting from `bootstrap.networkEgress.enabled` (default `false`) only when none is stored yet;
after that the toggle decides and the value is ignored. The chart no longer sets
`CCA_SANDBOX_NETWORK` on the agent. An install that inherited the old `true` default stops
enforcing the egress allowlist on this upgrade. To keep it on, either set
`bootstrap.networkEgress.enabled: true` before upgrading, or turn the Global toggle on after
upgrading (no redeploy needed). `duploAgent.networkEgress.enabled` is gone: set to anything but `false`, the render fails and names `bootstrap.networkEgress.enabled`, so move the value there.

**MongoDB moves to 8.0.34 on the same volume.** The Bitnami subchart stays the default provider and only its server
image changes, from `7.0.14-debian-12-r3-p1` to `8.0.34-debian-12-p1`. An upgrade replaces the one MongoDB pod, and
the new server opens the existing data directory. Nothing is dumped or restored.

- **Rollout.** `mongodb.updateStrategy` is `RollingUpdate` with `maxUnavailable: 1` and no `maxSurge`. The data volume
  is ReadWriteOnce, so the old pod stops before the new one starts, and the backend loses MongoDB for that restart.
- **Feature compatibility version.** 8.0.34 opens data at feature compatibility version 7.0 and leaves it there. Data
  still at 6.0 makes it exit with code 62, so check first with
  `db.adminCommand({ getParameter: 1, featureCompatibilityVersion: 1 })` and raise a 6.0 release to 7.0 on its current
  chart before upgrading. A fresh install runs `mongodb.initdbScripts.pin-fcv-7.0.js`, which sets 7.0 on the new volume.
- **Rollback.** Data at 7.0 opens on 7.0.14 again, so going back to 0.2.24.3 is the same image swap in reverse. Raising
  the feature compatibility version to 8.0 removes that path, so leave it at 7.0 until 8.0 is settled.
- **Architecture.** The server image is linux/amd64 only, as the 7.0.14 image was. The backup image (`8.0.34-p1`) is
  multi-arch.
- **Self-hosted.** A release on the self-hosted StatefulSet keeps it only with `mongodb.enabled=false` and
  `mongodb.selfHosted.enabled=true` set in its values. Without them the upgrade selects Bitnami, which opens whatever
  the Bitnami volume holds (nothing, or the data kept from before the move to self-hosted) while the self-hosted volume
  is kept.

**Langfuse Sessions search follows `langfuse-stack.enabled`.** Earlier charts also
switched it on when `clickhouse.enabled`, `secrets.existingSecret` or
`secrets.langfuseClickHouseConnectionString` was set, even with no Langfuse deployed, which made
the Sessions page return 500. After upgrading:

- Without `langfuse-stack.enabled=true` the page shows "Langfuse session search is not enabled".
- **Breaking:** an external Langfuse ClickHouse is not supported. `secrets.langfuseClickHouseConnectionString`
  is removed, and setting it fails the render. A `Langfuse__ClickHouse__ConnectionString` key in your
  own `secrets.existingSecret` is still passed to the backend but no longer turns search on. Nothing
  at render time can warn about that case, so check your Secret if you relied on it.

**The official AWS CLI image for the Bedrock job is ignored.** Since 0.2.25 the
Bedrock subscription hook runs on the shell-less hardened AWS CLI, with a Debian 13 busybox copied in
to run its script. That busybox cannot start in the official AWS CLI images, which are Amazon Linux,
so an upgrade whose values still set `bedrockSubscription.image` to the old default `amazon/aws-cli:latest`
failed with `job ...-bedrock-subscription failed: BackoffLimitExceeded`. Values carry that pin when, for
example, they were copied from a full `values.yaml` or from `helm get values --all`.

The chart now runs the job on its own default whenever `bedrockSubscription.image.repository` ends in
`amazon/aws-cli` (Docker Hub) or `aws-cli/aws-cli` (ECR Public), on any registry and in any case, so
mirrors of the official image are caught too. Any other image you set there must be able to run that
Debian 13 busybox, for example a mirror of `quay.io/duplocloud/dhi-awscli`.

`helm upgrade` prints a warning naming the ignored image. Flux does not show that output, so on a
Flux-managed install check the values ConfigMap yourself. To remove the stale value:

- Values file: delete the `bedrockSubscription.image` block.
- Flux-managed install: delete the `bedrockSubscription.image` block from the HelmRelease's values
  ConfigMap. An automated upgrade process that writes values back can restore the block, so remove it at the source.
- Values Helm has stored: upgrade once with `--reset-then-reuse-values --set bedrockSubscription.image=null`
  (Helm 3.14 or later), which removes the stored key. Do not pass that `--set` without a reuse flag: it
  also removes the chart default, and the render fails on `bedrockSubscription.image.pullPolicy`.

`--reuse-values` cannot upgrade a 0.2.24 release to 0.2.25 at all. It renders the new chart with the old
chart's defaults, so every setting added in 0.2.25 is missing and the render fails before any hook runs.
Use `--reset-then-reuse-values` or pass your values with `-f`.

---

## Argo CD and other GitOps tools

Argo CD renders charts with `helm template` and applies the result itself. That works for this chart, with one
exception: values the chart generates and keeps across upgrades with Helm's `lookup` function. A client-side render
cannot read the cluster, so `lookup` returns nothing and every sync generates new random values.

Values generated this way include the application Secret (`<release>-helpdesk-secrets`), the chart-managed shared
Secret, the Langfuse secrets (`langfuse-secrets`, when `langfuse-stack.enabled=true`), the xterm and Qdrant secrets,
and the ClickHouse admin password. To deploy through Argo CD:

- Create the application Secret yourself and point `secrets.existingSecret` at it, instead of letting the chart
  generate one. Likewise use `qdrant.auth.existingSecret` if you enable Qdrant.
- If you enable Langfuse, pre-create `langfuse-secrets` with stable values before the first sync. Rotating its
  `encryptionKey` makes stored Langfuse data permanently unreadable.
- Set explicit passwords (for example `clickhouse.auth.password` and `mongodb.auth.rootPassword`) rather than relying
  on generated ones.
- Check the result after the first two syncs: if any chart-managed Secret changes between syncs, pin its values.
- The MongoDB move from the Bitnami subchart to the self-hosted StatefulSet needs a cluster lookup. Move the data by
  hand, as [Self-hosted MongoDB](#self-hosted-mongodb) describes.

Flux's HelmRelease uses the Helm SDK, which runs `lookup` against the cluster, so none of this applies there.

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
  authFrontendBaseUrl: https://duplo-ai.example.com
  authAllowedOrigins: https://duplo-ai.example.com,http://localhost:4200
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
      eks.amazonaws.com/role-arn: arn:aws:iam::123456789012:role/duplo-ai-backend-role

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
  authFrontendBaseUrl: https://duplo-ai.example.com
  authAllowedOrigins: https://duplo-ai.example.com,http://localhost:4200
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
    - secretName: duplo-ai-tls
      hosts:
        - duplo-ai.example.com

backend:
  persistence:
    enabled: true
    storageClass: filestore-rwx     # StorageClass backed by Filestore CSI driver (pre-created)
    accessModes: [ReadWriteMany]
    size: 1Ti                       # Filestore minimum is 1Ti on Basic tier
    mountPath: /data/ai-helpdesk
  serviceAccount:
    annotations:
      iam.gke.io/gcp-service-account: duplo-ai@<GCP_PROJECT>.iam.gserviceaccount.com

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
  authFrontendBaseUrl: https://duplo-ai.example.com
  authAllowedOrigins: https://duplo-ai.example.com,http://localhost:4200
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
    - secretName: duplo-ai-tls
      hosts:
        - duplo-ai.example.com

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
  name: duplo-ai-tls
  namespace: <NAMESPACE>
spec:
  secretName: duplo-ai-tls          # <-- set as gateway.tls.secretName
  issuerRef:
    name: letsencrypt-prod
    kind: ClusterIssuer
  dnsNames:
    - duplo-ai.example.com
EOF
```

**Option B — manual import:**
```bash
kubectl create secret tls duplo-ai-tls -n <NAMESPACE> \
  --cert=tls.crt --key=tls.key
```

**Option C — GCP Certificate Manager:** set `gateway.tls.certificateGroup: networking.gke.io` and `gateway.tls.certificateKind: ManagedCertificate`.

### Example values — GCP GKE with Gateway API

```yaml
config:
  authFrontendBaseUrl: https://duplo-ai.example.com   # required — used as HTTPRoute hostname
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
  # Create with: gcloud compute addresses create duplo-ai-ip --global
  # staticIpName: duplo-ai-ip
  # App traffic is served over HTTPS (443) only; port 80 always 301-redirects to
  # HTTPS. A TLS certificate source is required — set exactly one of
  # tls.certMap, tls.preSharedCerts, or tls.secretName:
  tls:
    secretName: duplo-ai-tls
    # certMap: duplo-ai-cert-map        # alternative: GCP Certificate Manager
  internal:
    enabled: true
    # className defaults to gke-l7-regional-internal-managed
    # Optional: reserved internal static IP for the internal Gateway.
    # Create with: gcloud compute addresses create duplo-ai-internal-ip \
    #   --region=<REGION> --subnet=<SUBNET> --purpose=SHARED_LOADBALANCER_VIP
    # staticIpName: duplo-ai-internal-ip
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
kubectl exec -n <NAMESPACE> deploy/<RELEASE_NAME>-helpdesk-backend -- \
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
kubectl delete secret <RELEASE_NAME>-helpdesk-secrets -n <NAMESPACE>
```

Resource names are `<RELEASE_NAME>-helpdesk-<component>`. If the release name already contains `helpdesk`, the
prefix is just `<RELEASE_NAME>-` (for example `deploy/helpdesk-backend` for a release named `helpdesk`).

> ⚠️ **Do not deploy this chart through a render-then-apply pipeline (Argo CD, `helm template | kubectl apply`, or
> similar) when `langfuse-stack.enabled=true`, unless you pre-create the secrets as described in
> [Argo CD and other GitOps tools](#argo-cd-and-other-gitops-tools).**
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
>
> The same applies to the hashing salt (`Hashing__Salt`, in the chart-managed shared Secret): a
> render-only pipeline (Argo CD, `helm template | kubectl apply`) mints a new salt on every sync,
> which silently changes every hash derived from it (for example pseudonymized identities). Pin it
> with `secrets.hashingSalt`.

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
| `secrets.duploCloudPairingAudience` | `""` | Pairing audience shared by the backend (`DuploCloud__PairingAudience`) and the collector. Auto-generated once as `duplo-helpdesk-pairing:<namespace>:<32 random chars>` and reused on upgrade. Stored in the chart-managed `<fullname>-chart-managed-shared-secrets` Secret (kept on uninstall), so it works the same with `secrets.existingSecret`: nothing to add to your own Secret. An existing value is reused from `<fullname>-secrets` or from a `DuploCloud__PairingAudience` key already in `secrets.existingSecret` (checked first). Releases deployed by rendering and applying (no `lookup`, e.g. `helm template \| kubectl apply`) get a new random value on every render, which restarts the backend and collector each time: set this value to pin it |
| `secrets.hashingSalt` | `""` | General-purpose, deployment-scoped salt (HMAC key) the backend uses to hash data so it can be correlated without being readable (`Hashing__Salt`). Its first use is pseudonymizing user emails in the audit analytics stream. Auto-generated once as 48 random alphanumeric characters and reused on upgrade. Stored in the chart-managed `<fullname>-chart-managed-shared-secrets` Secret (kept on uninstall), so it works the same with `secrets.existingSecret`: nothing to add to your own Secret. Only the backend reads it. Losing or changing it changes every hash derived from it, so identities hashed before and after no longer match. Releases deployed by rendering and applying (no `lookup`, e.g. `helm template \| kubectl apply`) get a new salt on every render and restart the backend each time: set this value to pin it |
| `mongodb.enabled` | `true` | Bitnami sub-chart, the default provider. Mutually exclusive with `mongodb.selfHosted.enabled` |
| `mongodb.image.tag` | `8.0.34-debian-12-p1` | Bitnami server image (`quay.io/duplocloud/mongodb`), linux/amd64 only |
| `mongodb.updateStrategy` | `RollingUpdate`, `maxUnavailable: 1` | One pod holds the ReadWriteOnce volume, so the old pod stops before the new one starts. No `maxSurge`, since `mongodb.useStatefulSet` renders this onto a StatefulSet, which refuses that field |
| `mongodb.initdbScripts` | `pin-fcv-7.0.js` | Runs once on an empty volume and sets feature compatibility version 7.0, so 0.2.24.3 (7.0.14) can still open the data |
| `mongodb.auth.rootPassword` | `""` | MongoDB root password. Required for the Bitnami sub-chart. The self-hosted provider reuses the release's existing password (the Bitnami Secret, then its own) when this is empty, and generates one on a fresh install. A fresh install with `secrets.existingSecret` needs it set to the password in that Secret's `MongoDB__ConnectionString`, and the render fails without it |
| `mongodb.useStatefulSet` | `false` | Use StatefulSet instead of Deployment |
| `mongodb.persistence.size` | `8Gi` | MongoDB PVC size |
| `mongodb.persistence.resourcePolicy` | `"keep"` | PVC retention — `"keep"` preserves the volume on uninstall or provider switch; `""` deletes with the release |
| `mongodb.selfHosted.enabled` | `false` | Self-hosted mongod StatefulSet, opt-in, on the amd64-only hardened images by default (`mongodb.selfHosted.hardened: false` for the multi-arch image). Set `mongodb.enabled=false` with it, since the two are mutually exclusive. A release on an external MongoDB (`secrets.mongoDbConnectionString`) leaves this `false`, and the render fails otherwise |
| `mongodb.selfHosted.migrateFromBitnami` | `true` | When the release still runs the Bitnami workload, the upgrade dumps it in a pre-upgrade hook and the bootstrap restores the dump before mongod serves. Needs `mongodbBackup` on (the dump goes on its volume) and `mongodb.persistence.existingClaim` unset. `false` leaves the move to you |
| `mongodb.selfHosted.hardened` | `true` | Run the self-hosted StatefulSet on the hardened MongoDB 8.0 images (`hardenedImage.*`) instead of `image.*`. Those images are linux/amd64 only, so the StatefulSet (and a backup on the tools image) requires amd64 nodes. Set to `false` for the upstream multi-arch image on a cluster with no amd64 capacity. A self-hosted install on the upstream image moves to the 8.0 image on its existing volume when this is on, and its pod then needs an amd64 node. That in-place switch is unrehearsed, so take a `mongodump` first |
| `mongodb.selfHosted.image.repository` | `quay.io/duplocloud/mongodb` | Self-hosted image repository (multi-arch, built from `docker.io/library/mongo`) |
| `mongodb.selfHosted.image.tag` | `"7.0.14-p1"` | Self-hosted image tag |
| `mongodb.selfHosted.image.toolsTag` | `""` | Tools image for the bootstrap and a `mongodbBackup.image: null` backup; empty means the server image, which carries `mongosh` and the database tools |
| `mongodb.selfHosted.image.digest` / `toolsDigest` | `""` | Optional digest pins; when set they replace the tags |
| `mongodb.selfHosted.hardenedImage.repository` | `quay.io/duplocloud/dhi-mongodb` | Mirror of the Docker Hardened Images MongoDB tags, kept apart from the upstream and Bitnami mirrors so the source of a tag is clear from its name |
| `mongodb.selfHosted.hardenedImage.tag` | `8.0-debian13-e75a052ad017` | Hardened MongoDB 8.0 server image (bare `mongod`: no shell, no `mongosh`). The mirror's own tag for the pinned build, which never moves |
| `mongodb.selfHosted.hardenedImage.toolsTag` | `8.0-debian13-compat-8b19fefa7e92` | Its compat flavor (`mongosh`, database tools, bash), by the same kind of tag |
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
| `mongodbBackup.image.tag` | `8.0.34-p1` | Tag for the mongodump image (multi-arch), see [MongoDB backup on arm64](#mongodb-backup-on-arm64--graviton-nodes). Falls back to `mongodb.image.tag` |
| `mongodbBackup.image.pullPolicy` | `IfNotPresent` | Pull policy for the mongodump container |
| `mongodbBackup.nodeSelector` | `{}` | nodeSelector for the backup pod (merged with the global `nodeSelector`; this wins) |
| `ingress.enabled` | `false` | Enable ingress |
| `ingress.className` | `alb` | Ingress class (`alb` / `nginx` / `azure-application-gateway`) |
| `gracefulDrain.enabled` | `true` | Drain for the backend and the agent: elevated grace periods, preStop hooks, derived app drain budgets. The agent's preStop hook waits until the pod is idle — no turn in flight, no background process a turn left running (detached scripts), no dind container — before SIGTERM reaches it; with `duploAgent.dind.enabled` the sidecar's hook waits the same way, so dockerd outlives the drain. Set `false` only for images that predate the drain |
| `gracefulDrain.fallbackGracePeriodSeconds` | `120` | Agent grace period while `gracefulDrain.enabled=false` (its pre-feature value); the backend omits the field (k8s default 30s) |
| `backend.terminationGracePeriodSeconds` / `duploAgent.terminationGracePeriodSeconds` | `1800` / `7200` | Drain grace per component (the agent's matches its 2 h turn limit, `CLAUDE_CODE_STREAM_CLOSE_TIMEOUT`) — consumed only when `gracefulDrain.enabled`. With the flag off, an agent value that is neither the chart default nor `fallbackGracePeriodSeconds` fails the render (see the upgrade note under [Deploy](#deploy)) |
| `backend.preStopSleepSeconds` / `duploAgent.preStopSleepSeconds` | `30` | preStop endpoint-propagation sleep (only when `gracefulDrain.enabled`) |
| `backend.podDisruptionBudget.enabled` / `duploAgent.podDisruptionBudget.enabled` | `false` / `true` | PDBs (`maxUnavailable: 1`): a node drain evicts one pod at a time. The agent's is on by default (a no-op at one replica); the backend's is opt-in |
| `duploAgent.rbac.create` | `false` | Role + RoleBinding (`patch` on `pods/status` in the namespace — RBAC cannot be narrowed to the pod's own annotations, but the status subresource keeps annotations and discards spec changes, so the Role cannot swap another pod's image) so the agent can annotate its own pod with how busy it is (`controller.kubernetes.io/pod-deletion-cost`; `karpenter.sh/do-not-disrupt` while a turn runs): a scale-down removes idle pods first and Karpenter leaves pods mid-turn alone. Without it the agent logs one warning and still drains on SIGTERM. Off by default because Kubernetes lets an installer grant only what it holds itself: if the identity running `helm upgrade` lacks `patch` on `pods/status`, turning this on fails the upgrade and rolls it back. Turn it on where the installer holds that permission. It needs the agent's own service account: the render fails if the binding would go to `default`. The SA token is projected into the agent container only (never the dind sidecar) and the agent hides it from tenant commands; note that the agent's documented break-glass `CCA_DISABLE_BWRAP=true` removes that hiding, so pair it with `rbac.create=false`. A busy pod is held for up to `terminationGracePeriodSeconds` on every removal and keeps `do-not-disrupt` on its node for as long as its work runs: set the Karpenter NodePool `terminationGracePeriod`, and expect EKS managed node group updates (15-minute drain limit) to need a longer window or `force` while agents are mid-turn |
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
| `xterm.proxy.image.tag` | `v1.0.1` | SSO proxy application image tag (1.0.0 or later, the first version that runs the proxy as three containers) |
| `xterm.proxy.nginxImage.tag` | `v1.0.1` | SSO proxy nginx image tag, the same version as `xterm.proxy.image.tag` |
| `xterm.proxy.port` | `8080` | Port the proxy's nginx listens on; the xterm Service targets it |
| `xterm.proxy.portalHost` | `""` | Portal URL for the proxy (CORS origin and token validation); defaults to `config.authFrontendBaseUrl`; must be a plain http(s) URL |
| `xterm.proxy.backendUrl` | `http://localhost:6060` | URL the proxy forwards authenticated requests to; must be a plain http(s) URL |
| `langfuse-stack.enabled` | `false` | Enable Langfuse (LLM observability) and its SSO auth proxy. Also the only switch for the backend's Langfuse Sessions search: it sets `Langfuse__ClickHouse__Enabled` and the connection string to the shared ClickHouse `langfuse` database. Note the key is `langfuse-stack`, not `langfuse` — the dependency is aliased because the upstream chart has its own top-level `langfuse:` key |
| `langfuse-stack.clickhouse.deploy` | `false` | Must stay `false`. Langfuse always uses the chart's shared ClickHouse instance (`clickhouse.enabled=true` required); `true` is **rejected at render time** because `langfuse-stack.clickhouse.host` is pinned to the shared Service and the Langfuse chart resolves `host` before `deploy` — a bundled instance would deploy but never be connected to |
| `langfuse-stack.clickhouse.database` | `langfuse` | Langfuse's database on the shared instance. Pre-created by `clickhouse.startdbScripts` (Langfuse's migrations never `CREATE DATABASE`); guarded to match that script and to differ from Audit Logs' `audit` database |
| `langfuse-stack.langfuse.additionalEnv[].LANGFUSE_INIT_PROJECT_ID` | `default` | The project Langfuse seeds itself with on first start (it generates a cuid when unset). **Single source of truth** — the backend's `Langfuse__ClickHouse__ProjectId` is derived from this value, so the Sessions dashboard always queries the project Langfuse actually created. Change it and the backend follows automatically; the two cannot drift. A mismatch would not error, it would filter on a project holding no traces and render the dashboard empty |
| `langfuse-stack.langfuse.nextauth.url` | `""` | Canonical Langfuse URL. **Must** equal `https://<langfuseProxy.hostname>` — a mismatch breaks the OAuth callback and causes a login loop (enforced at render time) |
| `langfuseProxy.hostname` | `""` | Public hostname users reach Langfuse on, via the SSO proxy. Required when `langfuse-stack.enabled=true` |
| `langfuseProxy.portalHost` | `""` (falls back to `config.authFrontendBaseUrl`) | The site that issues the user's login token. The proxy validates every token against `<portalHost>/admin/GetUserRoleInfo`, and also uses it as the default CSP `frame-ancestors` (who may embed Langfuse in an iframe). **Must be set explicitly on an INTEGRATED install that logs in through the DuploCloud portal** (`config.aiStudioIsMasterDisabled: false`): set it to the portal URL, e.g. `https://portal.example.com`. Left empty there, the proxy checks the token against the DuploCloud AI URL, which did not issue it, and every Langfuse login fails with `403 No Permission to view this page`. Leave it empty for STANDALONE, or INTEGRATED with DuploCloud AI's own login URL (`aiStudioIsMasterDisabled: true`): the fallback is correct there. See [Langfuse login on an INTEGRATED install](#langfuse-login-on-an-integrated-install) |
| `langfuseProxy.exposePublicApi` | `false` | Expose Langfuse's `/api/public/*` (SDK ingestion **and** the key-authenticated read API) unauthenticated on the public hostname. Off by default: `duplo-agent` reaches langfuse-web's ClusterIP Service directly and needs nothing here. Enable only for a deliberate external integration |
| `langfuseProxy.image.tag` | `duplo-ai-sso-helpdesk-bd129c34d932302d39f12745b02fe99f4cb94c41` | SSO proxy image tag. `v0.0.16` fails to embed Langfuse in an iframe (Google's OAuth challenge triggers `NS_ERROR_XFO_VIOLATION` when rendered in a frame) |
| `langfuseProxy.loginRedirectUrl` | `""` | Where unauthenticated browsers are sent for a token, including the trailing return-address parameter. Defaults to `<portalHost or config.authFrontendBaseUrl>/app/external-url-auth?redirectUrl=`: the portal form-POSTs the token it already holds, so there is no Google round-trip. The proxy hostname must be allow-listed there as an AI setting labelled `sso-proxy` |
| `langfuseProxy.workspaceId` | `""` | Set for a standalone Langfuse that belongs to one workspace: the portal then also checks that workspace's `sso-proxy` settings. Leave empty for the Langfuse bundled with DuploCloud AI (global settings only) |
| `langfuseProxy.backendUrl` | `""` | Override the upstream Langfuse URL (defaults to the bundled `<release>-langfuse-stack-web:3000`) |
| `langfuseProxy.sharedAccount.email` | `sso-shared@duplocloud.net` | Shared Langfuse account all authorised users are signed into. The default is a placeholder identity, not a mailbox. Langfuse cannot accept a proxy-asserted identity, so activity inside Langfuse is **not** attributable to individual users |
| `teamsBackend.enabled` | `false` | Enable Microsoft Teams Backend deployment |
| `teamsBackend.hostname` | `""` | Teams Backend hostname for ingress routing (e.g., `teams.example.com`) |
| `teamsBackend.image.tag` | `""` | Teams Backend container image tag |
| `teamsBackend.env.teamsPublicBaseUrl` | `""` | Public base URL of the Teams bot (e.g., `https://teams.example.com`) |
| `teamsBackend.envFromSecret.create` | `false` | Create Secret for Teams bot credentials |
| `teamsBackend.envFromSecret.data.MS_APP_ID` | `""` | Microsoft App ID from Azure Bot resource |
| `teamsBackend.envFromSecret.data.MS_APP_PASSWORD` | `""` | Microsoft App Password from Azure Bot resource |
| `teamsBackend.envFromSecret.data.MS_APP_TENANT_ID` | `""` | Microsoft Entra tenant ID |
| `duploAgent.dind.enabled` | `true` | Run a privileged Docker-in-Docker sidecar so the agent can execute `docker run`. Works with egress enforcement on, but the allowlist does not bound docker (see [Network egress allowlist](#network-egress-allowlist)) |
| `duploAgent.dind.image.repository` | `quay.io/duplocloud/docker` | DinD daemon image repository (multi-arch, built from `docker.io/library/docker`) |
| `duploAgent.dind.image.tag` | `29.9.3-dind-p1` | DinD daemon image tag |
| `duploAgent.dind.resources` | `250m/512Mi → 2/4Gi` | CPU/memory for the dind sidecar |
| `duploAgent.dind.storage.sizeLimit` | `20Gi` | Node-local emptyDir size for `/var/lib/docker` |
| `bootstrap.networkEgress.enabled` | `false` | Initial value of the Global **Enforce network egress** toggle (see [Network egress allowlist](#network-egress-allowlist)). The backend writes it (`Bootstrap__NetworkEgress__Enabled`) into its settings at startup only when no value is stored; after that the toggle on Admin → Agent Policies → Network Egress decides, both ways, on the next message — no redeploy — and this value is ignored. Must be an unquoted `true`/`false`: anything else fails the render, since the backend would refuse to start on it |
| `duploAgent.networkEgress.allowedDomains` | `[]` | Extra hosts to allow, on top of the floor and the ticket's derived hosts. A domain covers its subdomains; CIDR ranges are not supported |
| `duploAgent.networkEgress.deniedDomains` | `[]` | Hosts to deny outright. Denials win over allows |
| `duploAgent.networkEgress.allowDefaults` | `false` | Break-glass: add the agent's popular-domain suggestions (cloud control planes, source forges, package indexes) to every ticket. Leave off and add what a deployment needs through the settings page's "Add Popular Domains" or `allowedDomains` |
| `duploAgent.networkEgress.deriveHosts` | `true` | Also allow hosts a ticket's own configuration binds it to (cluster API endpoint, MCP server URLs, the callback host) |
| `collector.enabled` | `false` | Enable analytics collector deployment + bootstrap ConfigMap |
| `collector.controlPlaneUrl` | `https://controlplane.prod-apps.duplocloud.net/` | DuploCloud control plane base URL used by the collector (the default is DuploCloud's hosted control plane). Also rendered, without trailing slash, as the backend's `DuploCloud__Authority` |
| `collector.auth.enabled` | `false` | Render the bootstrap `collector.auth` block from `collector.auth.credentials`. Off by default: no block is rendered and the collector sends one cloud credential, as before. Needed once the control plane stops accepting cloud-only exchanges |
| `collector.auth.credentials` | `[]` | List of credentials in the bootstrap config format, rendered as written (for example `type: license` with `token: "{{env.COLLECTOR_LICENSE_TOKEN}}"` or `tokenFile: /path`, and `type: cloud` with `mode: auto`). Required, non-empty, when `collector.auth.enabled`. The chart does not supply the token: mount it from a Secret with `collector.extraVolumes` and `collector.extraVolumeMounts` and set `tokenFile`. If you use an env placeholder instead, set the variable in `collector.extraEnv` with `valueFrom.secretKeyRef`, never a plain `value` |
| `collector.extraVolumes` / `collector.extraVolumeMounts` | `[]` | Extra volumes and mounts for the collector container, for example a license token file from a Secret |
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
| `bedrockSubscription.image.repository` | `quay.io/duplocloud/dhi-awscli` | Hardened AWS CLI v2 (Docker Hardened Images `awscli:2-debian13`, multi-arch, mirrored to Quay under a `dhi-` name, so the source of a tag is clear from its name). The image has no shell; the job's script runs on busybox copied in from `busyboxImage`. The official AWS CLI image is ignored: `amazon/aws-cli`, the default before 0.2.25, or ECR Public's `aws-cli/aws-cli`, on any registry; see [Upgrade notes](#upgrade-notes) |
| `bedrockSubscription.image.tag` / `digest` | `2-debian13` / `""` | AWS CLI image tag, or a digest pin that replaces it |
| `frontend.customConfig.enabled` | `false` | Serve custom UI branding config at `/custom-config/config.json` |
| `frontend.customConfig.config` | `{}` | Branding JSON, rendered verbatim (see [Custom UI Branding](#custom-ui-branding)) |
| `duploAgent.callbackBaseUrl` | `""` | Override `AGENT_CALLBACK_BASE_URL` on a **standalone** install (`config.aiStudioIsMasterDisabled=true`), e.g. `http://<release>-helpdesk-backend:60021` to keep the agent's callback in-cluster. Empty = `config.authFrontendBaseUrl`. **Warning:** the agent also passes this URL to skills as `DUPLO_HOST`, so it changes where skills send API calls too. The render fails on an integrated install (`aiStudioIsMasterDisabled=false`), where `DUPLO_HOST` must stay the portal (`config.duploMasterUrl`, which is then required), if the URL does not start with `http://` or `https://`, or if `duploAgent.extraEnv` also sets `AGENT_CALLBACK_BASE_URL`. A trailing `/` is stripped |
| `duploAgent.apiAuth.enforce` | `false` | Inject `CCA_API_AUTH_TOKEN` into the agent so it **enforces** the bearer header (401 without it). The token itself is always minted; this only controls enforcement. Flip true once the backend is confirmed sending and every other agent caller has been audited. |
| `secrets.agentApiAuthToken` | `""` | Explicit shared bearer token. Empty = auto-generate on first mint and reuse across upgrades. The token is always minted; set this to bring your own value or to rotate. |
| `secrets.agentApiAuthTokenPrevious` | `""` | The token being replaced, during a rotation only (chart-managed Secret only — with `secrets.existingSecret` the previous token goes in your own Secret's `CCA_API_AUTH_TOKEN_PREVIOUS`). Both sides accept it on **inbound** requests and neither ever sends it, which is what stops a 401 while the backend and agent Deployments roll independently — mid-roll a pod holding the new token talks to a pod holding the old one, and a failed agent callback is a fail-closed deny on a human approval. Rotating takes **three** upgrades, not two: a rolled pod sends only its own current value, so going straight to (token=new, previous=old) still 401s when a rolled pod calls one that has not rolled yet. Every pod must accept the new value before any pod sends it — (1) `Previous=<new>, Token=<old>`, (2) `Previous=<old>, Token=<new>`, (3) `Previous=''` — letting both Deployments finish rolling between each step. |
| `global.nodeSelector` | `{}` | nodeSelector applied to **every** pod, sub-charts included (ClickHouse, MongoDB, Langfuse web/worker/postgresql/redis/s3, nfs-server, and their optional pods). Recommended way to pin a release to a tenant's nodes. A sub-chart's own `nodeSelector` **replaces** it rather than merging, and `clickhouse.keeper` never inherits it; see [Pod Scheduling](#pod-scheduling--nodeselector--tolerations) |
| `nodeSelector` | `{}` | nodeSelector applied to this chart's own pods only — sub-charts cannot read it (per-component `nodeSelector` merges on top and wins; `global.nodeSelector` merges underneath). On a pinned release every pair here must also be in `global.nodeSelector`, or the render fails; for a key meant only for this chart's own pods, use `<component>.nodeSelector` |
| `global.customCA.enabled` | `false` | Trust an extra CA (internal PKI, TLS-inspecting egress proxy) in backend, duploAgent, helpdeskMcp, coreMcp, collector, slackBackend and teamsBackend. See [Custom CA bundle](#custom-ca-bundle-internal-pki--tls-inspecting-proxies) |
| `global.customCA.existingConfigMap` / `existingSecret` / `pem` | `""` | The CA source; set exactly one. With `pem` the chart creates ConfigMap `<fullname>-custom-ca` and rolls the pods when it changes |
| `global.customCA.key` | `ca.crt` | Key in the ConfigMap/Secret holding the PEM certificate(s); several may be concatenated |
| `global.customCA.excludeComponents` | `[]` | Values keys of components that must not get the bundle, e.g. `[collector]` |
| `global.customCA.bundleMountPath` | `/etc/ssl/custom-ca` | Where `ca-bundle.crt` (system roots + custom CA) is mounted |
| `global.customCA.resources` / `securityContext` | small limits incl. `ephemeral-storage`; non-root, read-only root FS, all caps dropped | For the init container, so it passes restricted Pod Security and policy engines that require ephemeral-storage limits |
| `tolerations` | `[dedicated=hd:NoSchedule]` | Global tolerations applied to all pods, including the mongodb and nfs-server sub-charts (see note below) |

### Custom CA bundle (internal PKI / TLS-inspecting proxies)

Enterprises often sign internal endpoints with a private CA (e.g. Vault PKI) or re-sign all egress through
a TLS-inspecting proxy (Zscaler, Palo Alto). Pods that call those endpoints then fail with
`CERTIFICATE_VERIFY_FAILED` unless they trust that CA.

```yaml
global:
  customCA:
    enabled: true
    existingConfigMap: corp-ca      # or existingSecret: corp-ca, or pem: |- -----BEGIN CERTIFICATE----- ...
    key: ca.crt
```

An init container (`custom-ca-bundle`) concatenates the system CA bundle with your CA into an `emptyDir`
and each covered container gets it at `/etc/ssl/custom-ca/ca-bundle.crt`, with `SSL_CERT_FILE`,
`REQUESTS_CA_BUNDLE`, `CURL_CA_BUNDLE`, `GIT_SSL_CAINFO` and `NODE_EXTRA_CA_CERTS` pointing at it.

> Do not point those variables at your CA alone via `extraEnv`: `REQUESTS_CA_BUNDLE`, `CURL_CA_BUNDLE` and
> `GIT_SSL_CAINFO` **replace** the default trust store, so every call to a public endpoint (LLM provider,
> IdP, GitHub) would start failing. The combined bundle keeps the public roots.

The init container runs the chart's `busyboxImage` and takes the system roots from that image, so
mirroring or digest-pinning `busyboxImage` covers it too.

On backend, duploAgent, helpdeskMcp, coreMcp and collector, variables set in the component's `extraEnv`
are rendered after these and win. slackBackend and teamsBackend have no `extraEnv`; use
`global.customCA.excludeComponents` to opt a component out entirely.

Pods roll automatically only when the CA comes from `pem`. When it comes from `existingConfigMap` or
`existingSecret`, the chart does not own its content, so after rotating the CA (for example, renewing a
proxy certificate) run `kubectl rollout restart` on the covered Deployments.

Not covered: frontend, xterm, langfuse-proxy, Langfuse itself, the `bedrockSubscription` Job, the installer,
`mongodbBackup` and the duploAgent `dind` sidecar. gcloud in the agent image reads
`CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE`, not these variables; set it in `duploAgent.extraEnv` to the bundle path
if the agent runs gcloud through the proxy.

### Langfuse login on an INTEGRATED install

On an INTEGRATED install where users sign in through the DuploCloud portal
(`config.aiStudioIsMasterDisabled: false`), the login token comes from the **portal**, not from DuploCloud AI. The
Langfuse SSO proxy has to be told which site issued the token, so set `langfuseProxy.portalHost` explicitly:

```yaml
langfuseProxy:
  hostname: langfuse.example.com
  portalHost: https://portal.example.com   # the DuploCloud portal that issues the login token
```

The proxy calls `<portalHost>/admin/GetUserRoleInfo` with the user's token to check their role; by default only
`Administrator` is let in (`langfuseProxy.extraEnv` `ALLOWED_ROLES`). When `portalHost` is empty it falls back to `config.authFrontendBaseUrl`, the DuploCloud AI
URL. That site never issued the token, so the check fails and every user sees `403 No Permission to view this
page`. The same value is the default CSP `frame-ancestors`, so it also lets the portal embed Langfuse in its
iframe.

Leave `portalHost` empty on STANDALONE, and on INTEGRATED installs that keep DuploCloud AI's own login URL
(`aiStudioIsMasterDisabled: true`). There the token is issued by DuploCloud AI itself, so the fallback is correct.

| Setup | `aiStudioIsMasterDisabled` | `langfuseProxy.portalHost` |
|---|---|---|
| STANDALONE | `true` | leave empty |
| INTEGRATED, DuploCloud AI's own login URL | `true` | leave empty |
| INTEGRATED, login through the DuploCloud portal | `false` | **the portal URL**, e.g. `https://portal.example.com` |

### Running docker commands from the agent

The agent pod can run a Docker-in-Docker sidecar (`duploAgent.dind.enabled=true`). It is on by
default. When it is on, dockerd listens on a unix socket in an `emptyDir` shared with the agent
container, and the chart injects `DOCKER_HOST=unix:///var/run/dind/docker.sock` and `CCA_ENABLE_DOCKER=true` into the agent
container, and the agent can run `docker run <image> …` for third-party tooling without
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
- **One daemon for every ticket.** Every ticket's Bash drives the same dockerd, so
  `docker run -v /data/tickets:/x` reads other tickets' files, and `docker ps`/`exec` reach their
  containers. This holds whether or not egress is enforced. Turn dind on only where
  tickets may read each other's files.

### Network egress allowlist

Egress control, once an admin turns it on, bounds where the agent's shell commands may connect, using
Claude Code's own sandbox, which on the Bash path also takes over the filesystem and tenant boundary
from the agent's bwrap wrapper. It is the deterministic complement to the agent's
auto-mode classifier: that one reasons about what a command *means*, this one about where it can
actually reach, so an exfiltration phrased convincingly enough still has nowhere to send anything.

The chart's five values are the deployment's own policy and the **floor** beneath every
admin-authored scope: they always render, so they are in force the moment an admin turns
enforcement on. Authored allow lists add to this floor, an authored denial cannot remove a floor
host, and `allowDefaults`/`deriveHosts` are the deployment's alone.

**Whether the sandbox runs is the admin's Global toggle; this chart only seeds it.** Egress control
is opt-in. On startup the backend writes the Global toggle from `bootstrap.networkEgress.enabled`
(default `false`) when no value is stored yet, and sends it to the agent on every message. The
agent follows it, both ways, on the next message (it rebuilds the sandbox per message, so no
restart). Changing `bootstrap.networkEgress.enabled` after the first startup has no effect; use the
toggle on Admin → Agent Policies → Network Egress. Only the Global scope can switch it: workspace
settings are writable on a delegable grant, so a workspace value is refused. The agent's
`CCA_SANDBOX_NETWORK` is a local-testing fallback the chart does not set; do not set it through
`duploAgent.extraEnv`.

Switching on from the UI works without a redeploy only because the agent image always carries
`socat` and the container always gets `SYS_ADMIN`/`NET_ADMIN` and an unconfined seccomp profile.
**Keep those unconditional** — do not gate them on whether egress is enforced: the agent pins
`failIfUnavailable`, so an admin turning egress on would fail every turn instead.

Requirements and caveats:

- **No pod-spec change at all.** Earlier revisions of this feature set `procMount: Unmasked` and
  `hostUsers: false` and refused to render below Kubernetes 1.33. None of that is needed any more,
  and all three are gone. The agent now hands the filesystem to the same sandbox
  (`denyRead`/`allowWrite`) so nothing nests, and passes `enableWeakerNestedSandbox` so the sandbox
  binds `/proc` instead of mounting a fresh procfs the masked `/proc` would refuse. Dropping the
  nested bwrap alone was **not** sufficient — that was measured — the flag is the part that
  replaces `procMount`. Verified end to end against a masked `/proc`.
- **Docker works, but the allowlist does not bound it.** The sandbox runs every Bash command in an
  *empty network namespace*, so a TCP `DOCKER_HOST` on the pod's `127.0.0.1` is unreachable from
  inside it. dind therefore listens on a unix socket in a shared `emptyDir`, which is reached
  through the filesystem, and the agent sets `allowAllUnixSockets` so the sandbox lets Bash open it.
  On Linux the sandbox cannot allow a single socket path, so this opens every unix socket visible
  to Bash. The daemon itself runs outside the sandbox: containers it starts, image pulls and
  pushes, and `RUN` steps in builds reach any host, and every ticket shares the one daemon and
  whatever it mounts. With `dind.enabled`, the allowlist bounds the shell, not docker. Needs an
  agent image that sets `allowAllUnixSockets`; an older one fails every `docker` call with
  `permission denied while trying to connect to the Docker daemon socket`.
- **Seccomp must permit `pivot_root`, and `duploAgent.podSecurityContext` is empty on purpose.**
  `duploAgent.securityContext` sets `seccompProfile: type: Unconfined` explicitly, so a kubelet
  that defaults seccomp to `RuntimeDefault` does not break the Global toggle. Do **not** copy the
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
- **Off by default; opt in once the allowlist is ready.** An allowlist that is too narrow fails
  agent commands mid-run rather than at configuration time. `deriveHosts` brings each scope's own control plane (cluster API endpoint,
  MCP server URLs, the callback host); add the rest — package indexes, source forges — through the
  settings page's "Add Popular Domains" or `allowedDomains` before installing.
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

The chart-managed self-hosted StatefulSet is an opt-in alternative to the Bitnami sub-chart. It runs the hardened
MongoDB 8.0 images by default (Docker Hardened Images, mirrored to `quay.io/duplocloud/dhi-mongodb:8.0-debian13` and
`:8.0-debian13-compat`, decisions in `docs/mongodb-hardened-base.md`). To select it:

```yaml
mongodb:
  enabled: false                       # the Bitnami sub-chart
  selfHosted:
    enabled: true
```

`mongodb.enabled` and `mongodb.selfHosted.enabled` are mutually exclusive, and the render fails if both are true.

The hardened images are published for linux/amd64 only, so the chart adds a `kubernetes.io/arch: amd64` node
requirement to the StatefulSet. A cluster with no amd64 capacity can fall back to
`quay.io/duplocloud/mongodb:7.0.14-p1`, a multi-arch image built from the upstream MongoDB Inc image, which carries no
architecture requirement and is not a hardened base:

```yaml
mongodb:
  selfHosted:
    hardened: false
```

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

**Bitnami → self-hosted migration** (automatic on the upgrade that selects it, non-destructive):

A release that runs the Bitnami sub-chart moves on the `helm upgrade` that sets the two values above:

1. A pre-upgrade hook Job (`<release>-helpdesk-mongodb-migrate-dump`) dumps the running Bitnami server onto the backup
   volume, at `helpdesk-migration/bitnami.archive.gz`.
2. The self-hosted StatefulSet starts on its own empty `<release>-mongodb-selfhosted` volume. Its bootstrap creates the
   root user, restores the dump (excluding `admin`, `config` and `local`) and only then lets mongod serve, so the
   backend never connects to an empty database. The dump is renamed `*.restored-<time>.gz` afterwards.
3. The root password carries over from the Bitnami Secret, and `<release>-mongodb` keeps the `mongodb-root-password`
   key, which tooling that manages the release may read. A `<release>-mongodb` Service points at the self-hosted
   pod too, so a connection string kept in `secrets.existingSecret` still resolves.
4. The Bitnami data volume stays (`mongodb.persistence.resourcePolicy: keep`), so a rollback is the reverse flip.
   Delete it by hand once the new server is verified.

The first upgrade after the self-hosted pod is ready drops the dump volume from the StatefulSet, which restarts
mongod once. An upgrade run while the restore is still going keeps the dump mounted, since the StatefulSet carries
a `duplocloud.net/mongodb-restore-pending` annotation until then. Writes the backend makes
between the dump and its own restart are not carried over, so run the upgrade in a quiet window. A dump from 7.0.14 or
8.0.34 restores into the hardened 8.0 server, which starts at feature compatibility version 8.0, so there is nothing
to raise afterwards. A rollback to Bitnami after the move cannot use the restored volume. It opens the kept Bitnami
volume as it was at the dump.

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
- **Argo CD and other client-side renders.** The move needs a cluster lookup, which a client-side render does not do, so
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
    --image=quay.io/duplocloud/dhi-mongodb:8.0-debian13-compat-8b19fefa7e92 \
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


## Agent API Authentication

The agent runs a shell with live tenant credentials and previously had no app-level
auth — only network scoping. A shared-secret bearer gate closes that: the agent's
`ApiAuthMiddleware` requires `Authorization: Bearer <token>` on every non-health
request, and the backend sends that header on every outbound agent call. Both read
**one token** from the chart Secret:

- backend → `Agent__ApiAuthToken` (via its existing secret `envFrom` — no wiring change)
- agent → `CCA_API_AUTH_TOKEN` (injected only when `enforce` is true)

**The token is always minted** — there is no configuration in which the pair is left
unauthenticated because no secret exists. Set `secrets.agentApiAuthToken` explicitly, or
leave it empty to auto-generate a 48-char token that persists across upgrades (the Secret
carries `helm.sh/resource-policy: keep`, so the `lookup` reuses the stored value).

`enforce` controls **enforcement only**, not whether the token exists. It is the one
switch, and it is deliberately separate so that on an upgrade the backend is already
sending and accepting the header before the agent starts rejecting anything.

### Minimum image versions

`enforce` is chart plumbing only — it moves a token, it does not implement auth.
Enforcement lives in the images. Flipping it on older images renders green while
the agent stays wide open, which is worse than not enabling it, because the deploy
reports success.

| Component | Minimum tag | Provides |
| --- | --- | --- |
| `duploAgent.image.tag` | `dev-0.1.2-eefc34d` | Reads `CCA_API_AUTH_TOKEN`, enforces the bearer header (`ApiAuthMiddleware`), and logs each inbound bearer by fingerprint |
| `backend.image.tag` | `dev-1.0.6-7bbdf88e` | Reads `Agent__ApiAuthToken`, sends the header on outbound agent calls |

This chart's default `duploAgent.image.tag` and `backend.image.tag` are at or above these minimums. The backend
images come from `quay.io/duplocloud/backend`; the older `quay.io/duplocloud/duplo-ai-helpdesk` repository is no
longer published to.

Confirm both before flipping `enforce`. `enforce: true` on an agent image without
`ApiAuthMiddleware` gives you no protection and no error. On a backend image below the
minimum the header is never sent at all, so `enforce: true` `401`s every backend call
instead of failing open — loud, but still an outage.

### Staged rollout

Enforcement must never precede the sender, or every call 401s. The token is always
present, so the stages are:

1. **Deploy the chart (`enforce: false`, the default)** — token minted, backend sends the
   header on outbound calls and accepts it on the agent-callback route. The agent still
   accepts everything.

   Do **not** verify this step with a plain request. The agent does not enforce yet, so
   *any* request returns `200` — including the failure case where the backend image
   predates the minimum above and sends no header at all. A `200` here proves nothing, and the
   next step would then 401 every call. Verify the header is actually flowing:

   ```bash
   # 1. Fingerprint of the token the backend holds
   kubectl exec -n <NAMESPACE> deploy/<RELEASE>-backend -- printenv Agent__ApiAuthToken | tr -d '\n' | shasum -a 256 | cut -c1-12

   # 2. The agent logs each bearer it sees once, by fingerprint. One line must carry the value from 1
   kubectl logs -n <NAMESPACE> deploy/<RELEASE>-duplo-agent | grep "bearer fingerprint"
   ```

   The agent never logs the header itself, so do not grep for `Authorization`. It logs a
   `request with bearer fingerprint` line once per distinct bearer — the first 12 hex of the
   token's SHA-256 — so the fingerprint from step 1 must appear in step 2's output. A caller
   presenting some other token shows up as a second, different fingerprint. Only then proceed.

   While the agent is not enforcing it logs every request that arrives **without** the
   header, deduplicated by path. That list is the caller audit: anything in it besides the
   backend (Slack, Teams, MCP, or anything reaching the agent through `internalIngress` or
   the internal Gateway route) will start getting `401`s the moment you flip `enforce`.
   Empty list, or backend-only, means you are clear.

2. **`enforce: true`** — agent enforces; the backend is already sending. Zero-downtime.

Do not skip stage 1 on an existing install. Backend and agent Deployments roll
independently, so an agent pod that enforces before the old backend pods have restarted
will `401` their calls — and a streaming turn spanning that window fails in front of the
user. Stage 1 removes that pairing entirely.

### Backing the feature out

Set `enforce: false` and deploy. The agent stops requiring the header; the backend keeps
sending it, which is harmless. The token stays minted, so there is no second step and no
ordering trap.

> ⚠️ **`secrets.existingSecret`:** when set, the chart Secret is not rendered, so the
> token keys are not injected. Add both `Agent__ApiAuthToken` and `CCA_API_AUTH_TOKEN`
> (same value) to your external secret yourself, then `kubectl rollout restart` the
> backend Deployment, since its pods load these keys only at start and a change to
> that Secret does not roll them. With `enforce` on, the render fails when Helm can
> read that Secret and it lacks `CCA_API_AUTH_TOKEN` or the two keys disagree, and
> otherwise the agent pods fail to start.
>
> To rotate on these installs, put the previous token in `CCA_API_AUTH_TOKEN_PREVIOUS`
> (and `Agent__ApiAuthTokenPrevious`) in your own Secret and follow the same three
> steps. `secrets.agentApiAuthTokenPrevious` is a chart value and does nothing here —
> the agent reads the key from your Secret, and reads it as optional, so leaving it
> absent outside a rotation is correct and does not block startup.
>
> ⚠️ **Non-backend callers:** the backend change wires only the backend's outbound
> calls. **Every** other caller 401s the moment `enforce` is true. Audit and wire them
> first — including the two exposed by default:
>
> - **`internalIngress`** — enabled by default with `path: /` → `duplo-agent:8000`.
>   Anything reaching the agent through that internal ALB (portal, terminal sessions,
>   operator `curl`s, health checkers) breaks.
> - **`gateway.enabled`** — `templates/gateway/internal-httproute.yaml`, the GKE
>   equivalent of the above.
> - Slack / Teams / MCP, if they call the agent directly.
>
> An audit scoped to only Slack / Teams / MCP misses the two default surfaces.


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
> chart value (written back by an automated upgrade, for example) have `nodeSelector: {}` on every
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
    value: "duplo-ai"
    effect: "NoSchedule"
mongodb:
  tolerations: *hdTolerations
nfs-server:
  tolerations: *hdTolerations
```

## MongoDB backup on arm64 / Graviton nodes

The Bitnami image the mongodb sub-chart runs (`mongodb.image`, `8.0.34-debian-12-p1`) is
published for **linux/amd64 only**. mongod itself rarely notices — its PVC keeps it on one
node — but the `mongodump` pod is recreated from scratch on every schedule and has no such
anchor. On a mixed or Graviton cluster it eventually lands on an arm64 node and the pull
fails:

```
Failed to pull image "quay.io/duplocloud/mongodb:8.0.34-debian-12-p1":
  no match for platform in manifest: not found
```

DuploCloud surfaces that as the fault `Image '<image>' not found.`, which reads like a bad
tag — the tag is fine, the architecture isn't. The Job stays `Active` and retries forever, so
backups silently stop.

The backup CronJob therefore has its **own** image, `mongodbBackup.image`, defaulting to the
multi-arch MongoDB Inc build (`quay.io/duplocloud/mongodb:8.0.34-p1`, linux/amd64 +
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

---

## Support and security

- Questions and bugs: open a GitHub issue.
- Security vulnerabilities: do not open a public issue. See [SECURITY.md](SECURITY.md).
- Contributing: see [CONTRIBUTING.md](CONTRIBUTING.md).
- Third-party charts bundled with this chart: see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
