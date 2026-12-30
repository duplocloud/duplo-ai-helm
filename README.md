# DuploCloud AI Helm Chart

The Helm chart for **DuploCloud AI** by [DuploCloud](https://duplocloud.com). The chart is still named `helpdesk`
and is published to `oci://quay.io/duplocloud/duplo-ai`.

- [Overview](#overview)
- [Install](#deploy)
- [First-run setup](#first-run-setup)
- [User provisioning from Okta or Microsoft Entra ID](#user-provisioning-from-okta-or-microsoft-entra-id)
- [Argo CD and other GitOps tools](#argo-cd-and-other-gitops-tools)
- [Versioning and Releases](#versioning-and-releases)
- [Cloud-Specific Configuration](#cloud-specific-configuration)
- [Key Values Reference](#key-values-reference)
- [Support and security](#support-and-security)
- [License](#license)

## Overview

This chart deploys the DuploCloud AI application stack:

- **Backend** — ASP.NET Core API server
- **Frontend** — nginx-served SPA
- **Agent** (`duploAgent`) — the AI agent runtime that works tickets, with an optional Docker-in-Docker sidecar. Its
  environment variables use the `CCA_` prefix
- **MCP servers** — `helpdeskMcp` and `coreMcp`, Model Context Protocol servers for DuploCloud AI and the DuploCloud platform
- **MongoDB** - Bitnami subchart on MongoDB 8.0.34 (amd64 only) by default. A self-hosted StatefulSet on the hardened MongoDB 8.0 image is opt-in (see [Self-hosted MongoDB](#self-hosted-mongodb))
- **ClickHouse** - chart-owned single node on the hardened ClickHouse 25.8 image. Indexed store shared by Audit Logs and, when enabled, Langfuse. One instance, not one per feature
- **Langfuse** — optional LLM observability platform, fronted by an SSO auth proxy; uses the shared ClickHouse above rather than bundling its own
- **xterm terminal** — optional web-based terminal integration
- **Slack and Teams backends** — optional Slack and Microsoft Teams bot integrations
- **Collector** — optional analytics collector
- **Qdrant** — optional vector database for the Knowledge Base, off by default (`qdrant.enabled`)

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
helm upgrade --install <RELEASE_NAME> oci://quay.io/duplocloud/duplo-ai \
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

- **Release versions**: Semantic versions (e.g., `1.2.3`), published by the release workflow. Use these.
- **Dev versions**: Published on every commit as `{chart-version}-{branch}` (e.g., `0.2.25-main`). They track the branch
  tip, change without notice, and are not supported for production.

### Installing Latest Release

```bash
helm install my-release oci://quay.io/duplocloud/duplo-ai
```

### Installing Specific Version

```bash
# Release version
helm install my-release oci://quay.io/duplocloud/duplo-ai --version 1.2.3

# Dev version
helm install my-dev oci://quay.io/duplocloud/duplo-ai --version 0.2.25-main
```

For detailed release process documentation, see [RELEASE_PROCESS.md](docs/RELEASE_PROCESS.md).

### Upgrade notes

**The collector bootstrap gains an `audit` source.** While audit ClickHouse is configured and `collector.product.sources.enabled` is true, the chart appends a source named `audit` to the collector bootstrap. An existing `collector.product.sources.definitions` entry named `audit` fails the render: rename or remove it before upgrading.

**Bundled ClickHouse and Audit Logs are enabled by default.** ClickHouse requests 500m CPU
and 1Gi memory and uses a 20Gi PVC. To skip the
bundled instance, set `clickhouse.enabled: false`. This also disables Audit Logs unless an
external Audit Logs ClickHouse is configured. Langfuse requires the bundled instance.

- **Placement.** ClickHouse inherits `global.nodeSelector`. Releases pinned only through the
  top-level `nodeSelector` need a matching `clickhouse.nodeSelector` before enabling ClickHouse.
  An explicit ClickHouse selector replaces the inherited selector, even if it is empty. On a
  pinned release it must carry every required label pair.
- **Upgrades.** A stored `clickhouse.enabled: false` takes precedence over the new default.
  Helm's `--reuse-values` can also carry forward the old default. To enable ClickHouse on an
  existing release, set `clickhouse.enabled: true` in the effective upgrade values and check placement.
- **Storage class.** A new ClickHouse claim uses `clickhouse.persistence.storageClass`, else
  `mongodb.persistence.storageClass` when this chart runs MongoDB (self-hosted or Bitnami), else the
  cluster's default StorageClass. With an external MongoDB, set `clickhouse.persistence.storageClass`
  on a cluster that has no default StorageClass. A 0.2.x release that
  names a class only for MongoDB gets the same class for ClickHouse, so it upgrades on a cluster
  with no default StorageClass. An upgrade keeps the claim template already on the ClickHouse
  StatefulSet, including its class and size, because that template is immutable. Setting
  `clickhouse.persistence.storageClass` to a class other than the installed one fails the render
  with the steps to recreate the StatefulSet.
- **Storage class under Argo CD.** `helm template` and Argo CD do not see the cluster, so they render
  the class from the values instead of keeping the installed claim template, and the sync is rejected
  when the two differ. A 1.0.0 release that sets `mongodb.persistence.storageClass` and whose
  ClickHouse claim template has no class is that case. Set
  `clickhouse.persistence.useMongoStorageClass: false` there so the render has no class either. When
  the installed template names a class, set `clickhouse.persistence.storageClass` to it.
- **ClickHouse claim left Pending by 1.0.0.** This chart does not change a ClickHouse claim or claim
  template that already exists, so an upgrade does not free a claim that 1.0.0 created with no class.
  That covers a release still on 1.0.0, and a 1.0.0 upgrade that was rolled back or uninstalled, which
  leaves `data-[RELEASE_NAME]-clickhouse-0` behind for the next StatefulSet to reuse. Either make a
  StorageClass the cluster default (Kubernetes 1.28 or later assigns it to the waiting claim), or
  recreate the claim, which holds no data while it is Pending:

  ```bash
  kubectl -n <NAMESPACE> delete statefulset <RELEASE_NAME>-clickhouse --cascade=orphan
  kubectl -n <NAMESPACE> delete pvc data-<RELEASE_NAME>-clickhouse-0
  ```

  Then upgrade again with `clickhouse.persistence.storageClass` or `mongodb.persistence.storageClass`
  set. Skip the first command when the StatefulSet no longer exists.
- **Stored image values.** A values file with `clickhouse.image.repository` set to
  `duplocloud/langfuse-clickhouse` runs the pinned image. `clickhouse.image.registry` beside any other
  repository fails the render. Set `clickhouse.image.repository` to the full reference.
- **Bitnami volume.** Chart 0.2.x ran ClickHouse from the Bitnami subchart on
  `data-[RELEASE_NAME]-clickhouse-shard0-0`. This server keeps its data on a new claim,
  `data-[RELEASE_NAME]-clickhouse-0`, and does not mount the old one, so chart 1.0.0 lost sight of the
  Audit Logs history and Langfuse traces. From 1.0.1, while the old claim exists, a post-install and
  post-upgrade Job copies them:
  - It starts a temporary ClickHouse on the old claim, listening on localhost only and with merges off,
    so the old claim stays as Bitnami left it for a rollback. It copies every MergeTree table of the
    `audit` and `langfuse` databases into this server. Rows this server already holds are kept, and the
    old rows are added, in the columns both tables share. Views and Langfuse's `schema_migrations` are
    not copied, and a Langfuse table the current schema no longer has is skipped.
  - Langfuse builds its ClickHouse tables when its pods start. Chart 1.0.1 adds the pod annotation
    `duplocloud.net/clickhouse-server` to Langfuse, so the upgrade restarts it once. The Job waits up to
    3 minutes for Langfuse's migrations to reach the version the old server had. With Langfuse off, the
    `langfuse` database stays on the old claim until an upgrade turns Langfuse on.
  - `default.bitnami_import` on this server records each table copied (`done`) or skipped (`skipped`),
    and a `('*', '*')` row ends the work. Repeating a failed or timed-out upgrade is safe. Tables
    already copied are skipped, and a table that was being moved in is finished, not copied twice.
  - The Job that succeeds is kept as `[RELEASE_NAME]-clickhouse-import`. While it stands, later
    upgrades render no import and start no pod on the old claim. Turning Langfuse on later runs it
    once more, for the `langfuse` database. To run it again yourself, delete that Job and upgrade.
  - The Job runs after the chart's other post-upgrade hooks, so an import that stops does not keep the
    upgrader bootstrap or the Bedrock subscription from running.
  - **History already copied back by hand.** The import cannot tell, and adds the old rows a second
    time: Audit Logs would show each old event twice. Set `clickhouse.migrateFromBitnami: false`
    before upgrading such a release.
  - Helm waits for the Job within `--timeout` (default 5m; Flux: `spec.timeout`). Raise it for a large
    history. When the time runs out the upgrade fails with `timed out waiting for the condition` while
    the Job keeps copying; its log shows how far it got, and the next upgrade carries on from there.
  - Three checks fail the upgrade without a retry, before anything more is copied: the old claim
    holds no ClickHouse data (set `clickhouse.migrateFromBitnami: false` if it is empty on purpose),
    this server's volume has less free space than 1.2 times the history (grow
    `data-[RELEASE_NAME]-clickhouse-0` with `kubectl patch pvc`, which needs a StorageClass that allows
    volume expansion), or Langfuse has not built its tables (restart Langfuse web, then upgrade again). When this server itself does not
    answer for 3 minutes, the Job fails and names the claim to check; a claim that stays Pending is
    the case above ("ClickHouse claim left Pending by 1.0.0"). The Job's log says which:
    `kubectl logs -n [NAMESPACE] -l app.kubernetes.io/instance=[RELEASE_NAME],app.kubernetes.io/component=clickhouse-import`.
  - The old claim is kept. Delete it by hand once Audit Logs and Langfuse show the old history, the
    kept Job first: Kubernetes keeps a claim in `Terminating` while a finished pod that mounted it
    still exists.

    ```bash
    kubectl -n [NAMESPACE] delete job [RELEASE_NAME]-clickhouse-import
    kubectl -n [NAMESPACE] delete pvc data-[RELEASE_NAME]-clickhouse-shard0-0
    ```

    With a `Delete` reclaim policy that deletes the volume too. The next upgrade then renders no import, unless
    `clickhouse.bitnamiClaim` is set: unset it when you delete the claim, or the Job waits for a claim
    that is gone until the upgrade times out.
  - `clickhouse.migrateFromBitnami: false` turns the import off and leaves the history on the old
    claim. To copy it later, render the Job from the release's chart version and values, and apply it:

    ```bash
    helm get values [RELEASE_NAME] -n [NAMESPACE] -o yaml > values.yaml
    helm template [RELEASE_NAME] oci://quay.io/duplocloud/helpdesk --version [VERSION] -n [NAMESPACE] \
      -f values.yaml --set clickhouse.migrateFromBitnami=true \
      --set clickhouse.bitnamiClaim=data-[RELEASE_NAME]-clickhouse-shard0-0 \
      --show-only templates/clickhouse/import-bitnami-configmap.yaml \
      --show-only templates/clickhouse/import-bitnami-job.yaml | kubectl apply -n [NAMESPACE] -f -
    SELECTOR=app.kubernetes.io/instance=[RELEASE_NAME],app.kubernetes.io/component=clickhouse-import
    kubectl logs -n [NAMESPACE] -f -l "$SELECTOR"
    kubectl delete job,configmap -n [NAMESPACE] -l "$SELECTOR"   # once the log says done
    ```
  - Helm's `lookup` finds the old claim. When the claim has another name, or the chart is rendered without
    the cluster (`helm template`), set `clickhouse.bitnamiClaim` to it, and unset it again once the claim is deleted.
  - `clickhouse.persistence.existingClaim` does not take the old claim. Its root is the Bitnami tree, so
    the entrypoint sees a data directory and skips creating the databases. A release on `existingClaim`
    gets no import.
- **External ClickHouse.** With bundled ClickHouse enabled, the backend uses it even when an
  external connection is configured. Set `clickhouse.enabled: false` to keep using an external
  Audit Logs store. Use `externalClickhouse.existingSecret` with a shared application Secret,
  or `externalClickhouse.connectionUrl` when the chart creates the application Secret.
- **Argo CD.** Supply a stable `clickhouse.auth.password` before enabling the bundled instance.
  See [Argo CD and other GitOps tools](#argo-cd-and-other-gitops-tools).

**Qdrant is off by default.** `qdrant.enabled` defaults to `false`. A release that ran the bundled Qdrant without
setting the value loses its Qdrant StatefulSet and Service on upgrade, while its Secret and PVC stay, since both are
kept on uninstall. A Knowledge Base provider that first-run setup registered still points at the removed Service,
so its knowledge bases stop working until Qdrant is back. Set `qdrant.enabled=true` before upgrading to keep it, or
re-enable it later to reattach the kept PVC and Secret, or remove the `qdrant` provider under AI Admin ->
Knowledge Base. Turning it on later adds a Qdrant
StatefulSet, a Secret and a 25Gi PVC (`qdrant.persistence.size`, from the default StorageClass unless
`qdrant.persistence.storageClass` is set). First-run setup does not run on upgrade, so register the Knowledge Base
provider by hand with the URL and key the upgrade's NOTES print. **Argo CD and other `helm template` deployments:**
with Qdrant on, set `qdrant.auth.existingSecret` first, or every render generates a new Qdrant key and restarts
Qdrant with it, leaving the registered provider with a stale key.

A Helm upgrade keeps the Qdrant volumeClaimTemplate already on the StatefulSet, so its size stays when
`qdrant.persistence.size` differs. Setting `qdrant.persistence.storageClass` to a class other than the one
on the installed claim fails the render. `helm template` and Argo CD do not see the cluster, so they
render the chart values and the upgrade is rejected when those differ from the installed claim.

**The Bedrock subscription job now subscribes Cohere Embed v4.** Knowledge Base embedding uses `cohere.embed-v4:0`,
an AWS Marketplace model, and the agent's role cannot subscribe the account itself, so without the agreement every
document stays unindexed. `bedrockSubscription.models` now includes it and drops ids Bedrock no longer serves. Helm
replaces lists rather than merging them, so a release that sets its own `bedrockSubscription.models` must add
`cohere.embed-v4:0` (or the base id of whatever `firstRunSetup.embedding.modelId` names) itself. The job's log now ends
with a per-model summary and a WARNING for any model it could not subscribe.

**Network egress control is off by default and has one switch.** Enforcement is
the admin's Global toggle on Agent Policies → Network Egress. On startup the backend writes that
setting from `bootstrap.networkEgress.enabled` (default `false`) only when none is stored yet;
after that the toggle decides and the value is ignored. The chart no longer sets
`CCA_SANDBOX_NETWORK` on the agent. An install that inherited the old `true` default stops
enforcing the egress allowlist on this upgrade. To keep it on, either set
`bootstrap.networkEgress.enabled: true` before upgrading, or turn the Global toggle on after
upgrading (no redeploy needed). `duploAgent.networkEgress.enabled` is gone: set to anything but `false`, the render fails and names `bootstrap.networkEgress.enabled`, so move the value there.

**MongoDB's default provider is the self-hosted StatefulSet.** A release still on the Bitnami sub-chart moves on the next upgrade, with no value change. The move is a dump and restore onto a new volume, described in [Self-hosted MongoDB](#self-hosted-mongodb). To stay on Bitnami, set `mongodb.enabled=true` and `mongodb.selfHosted.enabled=false` before upgrading.

A release that stays on Bitnami moves its server image from `7.0.14-debian-12-r3-p1` to `8.0.34-debian-12-p1` on the same volume. The new server opens the existing data directory. Nothing is dumped or restored.

- **Rollout.** `mongodb.updateStrategy` is `RollingUpdate` with `maxUnavailable: 1` and no `maxSurge`. The data volume is ReadWriteOnce, so the old pod stops before the new one starts, and the backend loses MongoDB for that restart.
- **Feature compatibility version.** 8.0.34 opens data at feature compatibility version 7.0 and leaves it there. Data still at 6.0 makes it exit with code 62, so check first with `db.adminCommand({ getParameter: 1, featureCompatibilityVersion: 1 })` and raise a 6.0 release to 7.0 on its current chart before upgrading. A fresh Bitnami install runs `mongodb.initdbScripts.pin-fcv-7.0.js`, which sets 7.0 on the new volume.
- **Rollback.** Data at 7.0 opens on 7.0.14 again, so going back to 0.2.24.3 is the same image swap in reverse. Raising the feature compatibility version to 8.0 removes that path, so leave it at 7.0 until 8.0 is settled.
- **Architecture.** The Bitnami server image is linux/amd64 only, as the 7.0.14 image was. With `mongodbBackup.image` left empty, a Bitnami release's backup job uses the multi-arch `quay.io/duplocloud/mongodb:7.0.14-p1`.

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

## First-run setup

On a fresh install the chart seeds what a first ticket needs, so the admin can log in and create a ticket straight
away. A `post-install` hook Job (`<release>-first-run-setup`) calls the backend's admin API and creates:

- the bundled agent (at the backend's `AgentBaseUrl`);
- a Bedrock **LLM provider** named `bedrock`, with an IAM-role credential and an LLM scope. The backend assumes the
  role each ticket turn and hands the agent short-lived credentials;
- the models in `firstRunSetup.llm.models` (Sonnet 5.5, Sonnet 5, Opus 5.5, Sonnet 4.6, Haiku 4.5 by default), given
  the region's cross-region inference-profile prefix (`us.`, `eu.`, `apac.`, else `global.`). On Bedrock, setup first
  sends each model a one-token request as the LLM role and registers only those that answer, so a model AWS refuses
  in the account (for example "not available for this account") is left out and logged. A model AWS refuses only
  because the account's Anthropic use case details are missing (or were submitted in the last 15 minutes) is kept. The
  setup Job runs as the backend's service account, the identity the LLM role trusts;
- the System model mapping, with the first registered model as the default (with the default list, Sonnet 4.6 when
  AWS refuses the 5.x models);
- a starter `devops` skill and persona;
- a workspace named `firstRunSetup.workspaceName` (`devops`) with that persona. It has no cloud scope: add scopes
  under AI Admin when the agent should reach your cloud accounts;
- when `qdrant.enabled` (off by default), a Knowledge Base **vector-database provider** named `qdrant` that points at the
  bundled Qdrant, with its API key read from the Qdrant Secret. Setup creates no scope over it, so the key never
  reaches a ticket: each knowledge base gets its own read-only scope from the backend;
- on Bedrock with `qdrant.enabled`, the Knowledge Base's default **embedding model**: Cohere Embed v4 (1536
  dimensions) through the Bedrock region's inference profile (`us.` or `eu.`, else `global.`). An admin can create a
  knowledge base straight away. The agent runs embeddings with **its own** AWS identity, not the backend's Bedrock
  role: `duploAgent.serviceAccount.irsaRoleArn` needs `bedrock:InvokeModel` on the model. The backend checks the model
  through the agent before it saves it, so this step runs last and retries while the agent starts. If the agent still
  can't embed, the Job says what to grant and the rest of the seed stands. Setup leaves an existing model alone and
  never takes the default from one an admin chose.

Set at most one LLM provider (`bedrock`, `azureFoundry` or `gcpVertex`; more than one fails the render). With none,
setup skips the LLM provider, models and mapping, and logs it. Each provider signs in without a stored key.

| Value | Default | Meaning |
|---|---|---|
| `firstRunSetup.enabled` | `true` | Set `false` to skip setup. |
| `firstRunSetup.llm.bedrock.iamRoleArn` | `''` | AWS: role the backend assumes for Bedrock. Its trust must allow the backend's IRSA role. |
| `firstRunSetup.llm.bedrock.region` | `''` | Bedrock region; empty uses `config.infraRegion`. |
| `firstRunSetup.llm.azureFoundry.baseUrl` / `.clientId` | `''` | Azure: the Foundry Anthropic endpoint (`https://<resource>.services.ai.azure.com/anthropic`) and the client id of the managed identity the backend signs in as (AKS workload identity). |
| `firstRunSetup.llm.azureFoundry.accountId` / `.deployments` | `''` / `[]` | Azure: the Foundry account's ARM id and the Claude deployments (`{name, model, version, capacity}`) setup creates there first, best-effort. If the subscription can't deploy Anthropic models the Job says so and skips the LLM; the install still succeeds. |
| `firstRunSetup.llm.azureFoundry.organization.name` / `.industry` / `.country` | `''` | Azure: the organization that will use Claude. Azure requires it on every Anthropic deployment and asks for the real organization's values (country is a two-letter code such as `US`). Industry is one of `technology`, `finance`, `healthcare`, `education`, `retail`, `manufacturing`, `government`, `media` or `other`; Azure fails a deployment with any other value, so the Job maps free text to the closest one (`other` when nothing fits). Without the organization the Job says what to set. |
| `firstRunSetup.llm.gcpVertex.projectId` / `.region` / `.serviceAccount` | `''` / `global` / `''` | GCP: the Vertex project and region, and the service account the backend impersonates. Setup sends each model one tiny request and registers only those that answer (a network error or a spent run budget registers the rest unchecked); if none answers it skips the LLM, with instructions to enable Claude in Model Garden. |
| `firstRunSetup.llm.models` | `[]` | Models to register (`{id, displayName}`), default first. Empty: Bedrock Sonnet 5.5 / Sonnet 5 / Opus 5.5 / Sonnet 4.6 / Haiku 4.5 (only those that answer are registered); Vertex `claude-sonnet-5-5` / `claude-opus-5-5` / `claude-sonnet-5` / `claude-sonnet-4-6` / `claude-opus-4-8` / `claude-haiku-4-5@20251001` (only those that answer are registered); Azure the deployment names. |
| `firstRunSetup.workspaceName` | `devops` | Name of the starter workspace. |
| `firstRunSetup.embedding.enabled` | `true` | Register the default embedding model (Bedrock with `qdrant.enabled` only). |
| `firstRunSetup.embedding.modelId` / `.dimension` / `.displayName` | `''` / `1536` / `Cohere Embed v4` | The Bedrock embedding model to register. An empty `modelId` uses Cohere Embed v4 with the region's profile (`us.` / `eu.`, else `global.`). |
| `firstRunSetup.activeDeadlineSeconds` | `270` | Job deadline; the script stops 120 s before it. Keep it under Helm's `--timeout` (default 5m). |
| `firstRunSetup.ttlSecondsAfterFinished` | `86400` | How long the finished Job (and its log) is kept. |
| `firstRunSetup.resources`, `.nodeSelector`, `.tolerations` | see `values.yaml` | Scheduling for the Job's pod. |
| `secrets.authProvisioningToken` | `''` | Explicit provisioning token (must start with `dahp_`). Needed to run setup under `helm template` / Argo CD. |

How it authenticates: the chart generates a provisioning token (`dahp_…`) and keeps it in the chart-managed Secret.
The backend stores it at startup as an Administrator API token for the first `config.authSuperUsers` email, valid
for 24 hours. That user must already exist when the Job runs, which today means local login: the first
`config.authSuperUsers` email must be the local admin, with `Authentication__LocalAdminPassword` set. SSO-only
installs are not seeded (the Job logs "setup window closed"). An explicit `secrets.authProvisioningToken` wins over a
generated one. With `firstRunSetup.enabled=false` no token is generated.

When it runs:

- Only on a fresh `helm install`. An upgrade never generates a token and never runs the Job, so existing installs are
  left alone. The first upgrade after install also drops the token from the chart-managed Secret and the backend's
  environment, so it cannot come back as a new Administrator token later.
- The Job keeps to a time budget under its `activeDeadlineSeconds` (deadline minus 120 s, which also covers
  scheduling and the image pull), so a slow backend ends the setup early instead of failing the release. Helm waits
  for the hook only up to `--timeout` (default 5m), so the default deadline is 270 s, which leaves the script 150 s.
  If the backend takes longer than that to come up, raise `activeDeadlineSeconds` and install with a `--timeout`
  above it (Terraform's `helm_release` waits 900 s and sets 840).
- Under `helm template` / Argo CD the chart cannot see the cluster, so it generates no token and the Job does not
  render. Set `secrets.authProvisioningToken` to run it there. Argo runs `post-install` hooks on every sync; that is
  safe because the Job never changes a record that already exists, and after 24 hours the token is rejected and the
  Job exits. Unset `secrets.authProvisioningToken` after the first successful sync: while it stays set the backend
  keeps it in its environment, and a deleted token record would come back as a new 24-hour Administrator token on
  the next restart.
- The setup script exits 0 on every outcome it reaches, so a failed or partial seed does not fail the release. Read
  the Job's log for what it created or skipped: `kubectl logs -n <namespace> job/<release>-first-run-setup`. A pod
  that never starts within `activeDeadlineSeconds` (an image pull or scheduling stall) still fails the Job, and with it
  the post-install hook and the release.

## User provisioning from Okta or Microsoft Entra ID

The backend can create and update users from groups in Okta or Microsoft Entra ID (user provisioning, also called IdP
sync). Every few minutes it reads:

- the admin group, whose members become Administrators;
- every group whose name starts with the user group prefix. A group named `<prefix>DevOps` gives its members the
  permission set `DevOps`.

At each sync, users synced earlier who are no longer in any of these groups lose access, and admins who are no longer
in the admin group become regular users.

On a standalone install (`config.aiStudioIsMasterDisabled=true`), set it up in the portal: on the **Access Control**
page open the **Identity Providers** tab, choose **Set up** or **Edit** on Okta or Microsoft, turn on **User
provisioning**, enter the group names and choose **Save credentials**. No Helm change or restart is needed, and a change
applies from the next sync. Other installs have no such screen and use the values below.

- A permission set must already exist with the name a group maps to. Members of a group that maps to none are still
  created as users, but get no permission set from it.
- Check the group names before saving. A wrong value in either box removes access, at the next sync, from the users it
  no longer matches. If neither the admin group nor any group with the prefix is found, that is every user synced from
  that provider.
- Okta sync needs an API token and the Okta org's address, and works without Okta sign-in.
- Microsoft sync uses the sign-in app (client ID and secret) and reads the directory of the tenant set for sign-in, so
  enter the organization's tenant ID there. That also limits Microsoft sign-in to that organization.

### Helm values and the portal

| Value | Default | Meaning |
|---|---|---|
| `config.authIdpSyncOktaEnabled` / `config.authIdpSyncAzureAdEnabled` | `'false'` | Turns sync on. |
| `config.authIdpSyncOktaAdminGroupName` / `config.authIdpSyncAzureAdAdminGroupName` | `HelpDesk-Admin` | Admin group name. |
| `config.authIdpSyncOktaUserGroupPrefix` / `config.authIdpSyncAzureAdUserGroupPrefix` | `HelpDesk-UG-` | User group prefix. |
| `config.authIdpSyncOktaDomain` | `''` | The Okta org that groups are read from, for example `https://<org>.okta.com`. While Okta has not been saved in the portal, a blank value here means Okta sync does nothing; blank in the portal means "same as the sign-in domain". |
| `secrets.idpSyncOktaApiToken` | `''` | Okta API token for sync. With `secrets.existingSecret`, put it in that Secret as `Authentication__IdpSync__Okta__ApiToken`. |

Microsoft sync also uses the sign-in values `secrets.microsoftClientId`, `secrets.microsoftClientSecret` and
`secrets.microsoftTenantId`.

`config.authIdpSyncIntervalMinutes` (default `'5'`) is the time between syncs for both providers. It is set only in
Helm; the portal does not change it.

The backend reads the values in the table, and a provider's sign-in values, from Helm for as long as that provider has
not been saved in the portal. So an install that syncs through them keeps syncing after an upgrade, and the portal shows
them. Once a provider is saved in the portal, the backend uses what was saved there for sign-in and for sync, and later
Helm changes to that provider are ignored, a rotated `secrets.microsoftClientSecret` or a changed `secrets.oktaDomain`
included.

One exception: a provider that was saved in the portal **before** upgrading to a version with these settings has no
group names saved. It keeps following the two Helm group values until it is next saved in the portal, and the editor
shows those values. Until then, removing them from Helm applies the chart defaults and changing them applies the new
names, with the effect on access described above. To end the exception, open the provider after the upgrade and choose
**Save credentials** once.

**Use deployment settings** in the provider's editor forgets the credentials and the user provisioning settings saved
in the portal for that provider and returns them to the Helm values. The provider's sign-in on/off switch stays as it
is.

## Argo CD and other GitOps tools

Argo CD renders charts with `helm template` and applies the result itself. That works for this chart, with one
exception: values the chart generates and keeps across upgrades with Helm's `lookup` function. A client-side render
cannot read the cluster, so `lookup` returns nothing and every sync generates new random values.

Values generated this way include the application Secret (`<release>-helpdesk-secrets`), the chart-managed shared
Secret, the Langfuse secrets (`langfuse-secrets`, when `langfuse-stack.enabled=true`), the xterm and Qdrant secrets,
and the ClickHouse admin password. To deploy through Argo CD:

- Create the application Secret yourself and point `secrets.existingSecret` at it, instead of letting the chart
  generate one. Likewise set `qdrant.auth.existingSecret` if you set `qdrant.enabled=true`.
- If you enable Langfuse, pre-create `langfuse-secrets` with stable values before the first sync. Rotating its
  `encryptionKey` makes stored Langfuse data permanently unreadable.
- Set explicit passwords (for example `clickhouse.auth.password` and `mongodb.auth.rootPassword`) rather than relying
  on generated ones.
- Check the result after the first two syncs: if any chart-managed Secret changes between syncs, pin its values.
- First-run setup only runs with a token: set `secrets.authProvisioningToken` (it must start with `dahp_`) to seed
  a fresh install, or leave it empty to skip setup. See [First-run setup](#first-run-setup).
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

global:
  nodeSelector:               # every pod inherits this, including ClickHouse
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
- Filestore CSI Driver enabled on the cluster (`gcloud container clusters update <cluster> --update-addons=GcpFilestoreCsiDriver=ENABLED`)
- A Private Service Access connection on the cluster VPC — the chart defaults `filestore.storageClass.connectMode` to `PRIVATE_SERVICE_ACCESS`; without PSA set it to `DIRECT_PEERING`, otherwise the backend PVC stays Pending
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

filestore:
  enabled: true                     # chart creates the StorageClass (or PV for an existing instance)
  size: 100Gi                       # must meet the tier minimum (below)
  storageClass:
    tier: standard                  # standard = Basic HDD | premium = Basic SSD | zonal | regional | enterprise
    network: default                # cluster VPC (must have a Private Service Access connection)
    connectMode: PRIVATE_SERVICE_ACCESS   # default; DIRECT_PEERING to opt out
  # existingInstance:               # set ip to reuse an existing Filestore instance instead
  #   ip: 10.0.0.2
  #   shareName: vol1
  #   instanceName: duplo-ai-fs
  #   location: us-central1-a

nfs-server:
  enabled: false                    # mutually exclusive with filestore

backend:
  persistence:
    enabled: true
    accessModes: [ReadWriteMany]
    mountPath: /data/ai-helpdesk
  serviceAccount:
    annotations:
      iam.gke.io/gcp-service-account: duplo-ai@<GCP_PROJECT>.iam.gserviceaccount.com

mongodb:
  auth:
    rootUser: <DB_USERNAME>
    rootPassword: <DB_PASSWORD>
  useStatefulSet: true

global:
  nodeSelector:               # every pod inherits this, including ClickHouse
    kubernetes.io/os: linux

secrets:
  # jwtSharedSecret: <RANDOM_SECRET>  # optional — auto-generated and persisted across upgrades if omitted
  googleClientId: <GOOGLE_CLIENT_ID>
  googleClientSecret: <GOOGLE_CLIENT_SECRET>
```

The chart creates a Filestore StorageClass named `<namespace>-<fullname>-filestore` by default, so each release gets its own class with its own tier/network/connect mode (set `filestore.storageClass.name` to share one; a named class is created on install only, and skipped if a class with that name already exists outside this release). When `filestore.existingInstance.ip` is set it instead creates a static PV for that instance, bound to the backend PVC, and provisions nothing new. Installs fail early if the Filestore CSI driver is missing.

**Permissions.** A new Filestore share's root directory is owned by `root:root` (UID 0, GID 0) with mode `755` (`drwxr-xr-x`), so the non-root app user can't write to it. When `filestore.enabled=true`, the chart therefore sets `fsGroup: 1001` (`appuser`) on the backend and duplo-agent pods, along with `fsGroupChangePolicy: OnRootMismatch`, merged into `backend.podSecurityContext` / `duploAgent.podSecurityContext`. Without `OnRootMismatch`, kubelet recursively re-owns every file on the share on each pod start, which on a large share (hundreds of thousands of files) keeps new pods stuck in init for tens of minutes; with it, the chown runs only when the share root's ownership doesn't already match. Values you set there take precedence.

StorageClass parameters are immutable, so changing `filestore.storageClass.tier`, `network`, `connectMode` or `reservedIpRange` on an existing release fails the upgrade of the release-derived class. A named class (`filestore.storageClass.name`) is not rendered on upgrade, so the upgrade succeeds and leaves the class unchanged. Either way, to change them, provision a new volume (new release or new class name) and migrate the data.

**Minimum sizes** (`filestore.size`) — GCP rejects smaller requests and the PVC stays Pending; check the [Filestore tiers doc](https://cloud.google.com/filestore/docs/service-tiers) for your region:

| Tier (`storageClass.tier`) | Filestore tier | Minimum |
|---|---|---|
| `standard` | Basic HDD | 100GiB through the Filestore CSI driver on GKE 1.33+ (1TiB on older GKE and outside GKE) |
| `premium` | Basic SSD | 2.5TiB |
| `zonal` / `regional` / `enterprise` | Zonal / Regional / Enterprise | 1TiB (lower in some regions — see the tiers doc) |

**Cleanup.** Both the StorageClass and dynamically provisioned PVs use `reclaimPolicy: Retain`, so `helm uninstall` or deleting the PVC leaves the Filestore instance running — and billing. The StorageClass is also kept on uninstall (`helm.sh/resource-policy: keep`). Delete them once the data is no longer needed:
```bash
kubectl get pv | grep '<namespace>/'                      # CLAIM column is <namespace>/<pvc>; the PV's volumeHandle names the instance
kubectl delete pv <pv-name>
kubectl delete storageclass <namespace>-<fullname>-filestore   # skip if filestore.storageClass.name points at a shared class
gcloud filestore instances list --project <GCP_PROJECT>
gcloud filestore instances delete <instance-name> --location <zone-or-region> --project <GCP_PROJECT>
```

**Migrating from a pre-created `filestore-rwx` StorageClass.** Earlier versions of this README had you create `filestore-rwx` yourself and set `backend.persistence.storageClass: filestore-rwx` with `size: 1Ti`. To keep that existing volume, either leave the config as is (it still works), or switch to `filestore.enabled=true` with:
```yaml
filestore:
  enabled: true
  size: 1Ti                    # your current PVC size — PVCs can't shrink, so the 100Gi default fails the upgrade
  storageClass:
    name: filestore-rwx        # reuse the existing class; the chart won't recreate or modify it
backend:
  persistence:
    storageClass: ''           # must be cleared; it conflicts with filestore.enabled
```
The PVC's storage class and size must match what's already bound, since both are immutable.

---

### Azure (AKS)

**Prerequisites:**
- nginx Ingress Controller or Azure Application Gateway Ingress Controller (AGIC) installed
- Azure Files CSI Driver enabled (built-in on AKS >= 1.21)
- Azure Blob Storage container for object storage
- Azure Workload Identity or Pod Identity configured
- Linux nodes on Azure Linux 3 (`az aks nodepool add --os-sku AzureLinux`; `AzureLinux3` in ARM and Terraform),
  not Ubuntu. Ubuntu 24.04 nodes set
  `kernel.apparmor_restrict_unprivileged_userns=1`, which denies the agent's bwrap sandbox its user namespace,
  and every shell command a ticket runs fails with `bwrap: setting up uid map: Permission denied`. No pod
  setting lifts it, `privileged: true` included.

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
  podLabels:
    azure.workload.identity/use: "true"   # the AKS webhook injects the identity's token only into labelled pods

mongodb:
  auth:
    rootUser: <DB_USERNAME>
    rootPassword: <DB_PASSWORD>
  useStatefulSet: true

global:
  nodeSelector:               # every pod inherits this, including ClickHouse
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

**Option C — GCP Certificate Manager:** for the default global class, set `gateway.tls.certMap` to a certificate map. For `gke-l7-rilb` or another regional class, set `gateway.tls.certManagerCerts` to regional certificate name(s) instead; see
[Internal-only portal](#internal-only-portal-gke-l7-rilb) for how to create one.

> Regional load balancers (`gke-l7-rilb`, `gke-l7-regional-external-managed`) do not accept certificate maps. The
> chart fails the render if `gateway.tls.certMap` is set with a regional class, and if `gateway.tls.certManagerCerts`
> is set with a global class.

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
  # tls.certMap, tls.certManagerCerts (regional classes), tls.preSharedCerts, or tls.secretName:
  tls:
    secretName: duplo-ai-tls
    # certMap: duplo-ai-cert-map        # alternative: GCP Certificate Manager
  internal:
    enabled: true
    # className defaults to gke-l7-rilb (regional internal Application Load Balancer)
    # Optional: reserved internal static IP for the internal Gateway.
    # Create with: gcloud compute addresses create duplo-ai-internal-ip \
    #   --region=<REGION> --subnet=<SUBNET> --purpose=SHARED_LOADBALANCER_VIP
    # staticIpName: duplo-ai-internal-ip
```

> If `config.agentBaseUrl` (or anything else) calls the internal Gateway over `http://`, switch it to
> `https://` when you turn on `gateway.internal.tls` with the redirect: a 301 can turn a POST into a GET.

### Internal-only portal (`gke-l7-rilb`)

To serve the portal and every other route only inside the VPC, give the main Gateway the internal class:

```yaml
gateway:
  enabled: true
  className: gke-l7-rilb                 # regional internal Application Load Balancer
  # staticIpName: duplo-ai-portal-ip  # regional internal address in the cluster's region
  tls:
    certManagerCerts: duplo-ai-cert   # regional Certificate Manager certificate(s), comma-separated
    # secretName: duplo-ai-tls        # or a Kubernetes TLS Secret; certMap is global-only and fails here
    # Regional SSL policy, in the cluster's region:
    # gcloud compute ssl-policies create duplo-ai-ssl --profile=MODERN --min-tls-version=1.2 --region=<REGION>
    # sslPolicy: duplo-ai-ssl
```

A `gke-l7-rilb` Gateway, main or internal, always gets `allowGlobalAccess: true` in its `GCPGatewayPolicy`, to allow
clients from any Google Cloud region (or connected on-premises networks) to reach it. Other classes don't support the
field, so it is left out.

HTTP to HTTPS works the same as on the global class: port 80 answers every request with a 301 to the
same URL on HTTPS, and app traffic is served on 443 only.

Before you install:

- The VPC needs a proxy-only subnet in the cluster's region:
  `gcloud compute networks subnets create proxy-only --purpose=REGIONAL_MANAGED_PROXY --role=ACTIVE --region=<REGION> --network=<VPC> --range=<VPC_CIDR>`
- `config.authFrontendBaseUrl` must resolve to the Gateway's internal IP for every user, usually through a
  Cloud DNS private zone. The SSO callback goes through the same hostname, so users need VPC access (VPN,
  Interconnect) to sign in.
- The Certificate Manager certificate must be regional, in the cluster's region; a certificate map does not
  work on a regional load balancer. A Google-managed certificate validates through DNS authorization, which
  works for an internal load balancer. The same steps create the certificate for `gateway.internal.tls.certManagerCerts`:
  ```bash
  gcloud certificate-manager dns-authorizations create duplo-ai-dns --domain=duplo-ai.example.com --location=<REGION>
  # add the CNAME record it prints to your DNS zone, then:
  gcloud certificate-manager certificates create duplo-ai-cert --location=<REGION> \
    --domains=duplo-ai.example.com --dns-authorizations=duplo-ai-dns
  ```
  Let's Encrypt HTTP-01 cannot reach an internal load balancer; with `tls.secretName`, use DNS-01 or a private CA.
- The MS Teams and Slack bots receive calls from Microsoft and Slack over the internet, so they stop working
  behind an internal-only Gateway.

### Upgrading: Gateway behavior changes

- **Load balancer request logging is turned off.** GKE logs every request by default. The chart now renders a
  `GCPBackendPolicy` on each routed Service with logging off unless `gateway.logging.enabled=true`. Anyone who
  relies on those logs should set it to `true`. A `GCPBackendPolicy` you attach yourself to these Services now
  conflicts (GKE allows one per Service).
- **Backends get a 1900 s request timeout** (`gateway.timeoutSec`). GKE's 30 s default cut off the agent's command
  approvals (504). Set `gateway.timeoutSec=0` to keep GKE's default.
- **`gateway.tls.sslPolicy` now takes effect.** It used to be set as a `networking.gke.io/ssl-policy` annotation,
  which GKE ignores, so the policy was never applied. It is now applied with a `GCPGatewayPolicy`. A strict policy
  (for example `MODERN` with TLS 1.2+) can start rejecting older clients; check the policy before upgrading.
- **Internal (`gke-l7-rilb`) Gateways allow global access.** Their `GCPGatewayPolicy` now sets
  `allowGlobalAccess: true`, to allow clients from any Google Cloud region (or connected on-premises networks), not
  only the Gateway's region.
- **Internal Gateway port 80 redirects when `gateway.internal.tls.enabled=true`.** Port 80 used to answer 404 and now
  301-redirects to HTTPS. A client that POSTs to `http://` (such as an `http://` `config.agentBaseUrl`) can have its
  POST turned into a GET; switch it to `https://`.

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

# Bundled ClickHouse (on by default) also leaves its Secret and its data volume behind.
# Deleting the PVC permanently deletes the stored Audit Logs:
kubectl delete secret <RELEASE_NAME>-clickhouse-auth -n <NAMESPACE>
kubectl delete pvc data-<RELEASE_NAME>-clickhouse-0 -n <NAMESPACE>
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

### Upgrader bootstrap hook cleanup

`helm uninstall` leaves hook objects in place. The bootstrap Job goes after `upgrader.bootstrap.ttlSecondsAfterFinished`.
When the hook fails, Helm 3.19 and later delete its ServiceAccount, Role, RoleBinding and ConfigMap, and the hook binary
deletes its own ConfigMap and RoleBinding on every exit. Under an older Helm, a hook pod that never started leaves all
four, and the Role grants namespace-wide `secrets` and RBAC write until it is removed. Remove them with:

```bash
kubectl delete serviceaccount,role,rolebinding,configmap,job -n <NAMESPACE> \
  -l app.kubernetes.io/component=upgrader-bootstrap,app.kubernetes.io/instance=<RELEASE_NAME>
```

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
| `licensing.console` | `prod` | Selects the `licensing.consoles` block the backend and the installer both use. The chart ships only `prod`. A `dev` block comes from values the upgrader or an operator supplies |
| `licensing.consoles.prod.url` / `.urlRouteUrl` / `.channelsBaseUrl` / `.channelsBucket` / `.trustDevKey` | prod console, route, CDN, bucket, `false` | Console URL, signed-URL route, channels CDN, channels bucket, and whether the backend trusts that console's key |
| `installer.licenseServerUrl` / `.urlRouteUrl` / `.channelsBaseUrl` / `.channelsBucket` | `""` | Empty takes the selected console block's field. A key that is set overrides that one field. Setting only some still renders, with a NOTES warning naming the keys taken from the block, since all four must name the same console. While `installer.licenseServerUrl` names a console other than the block's, a `backend.extraEnv` `Licensing__TrustDevLicenseServer` gives the trust flag. Prefer `licensing.console` |
| `secrets.jwtSharedSecret` | `""` | JWT signing secret. Auto-generated and persisted across upgrades if left empty (not applicable with `secrets.existingSecret`) |
| `secrets.duploCloudPairingAudience` | `""` | Pairing audience shared by the backend (`DuploCloud__PairingAudience`) and the collector. Auto-generated once as `duplo-helpdesk-pairing:<namespace>:<32 random chars>` and reused on upgrade. Stored in the chart-managed `<fullname>-chart-managed-shared-secrets` Secret (kept on uninstall), so it works the same with `secrets.existingSecret`: nothing to add to your own Secret. An existing value is reused from `<fullname>-secrets` or from a `DuploCloud__PairingAudience` key already in `secrets.existingSecret` (checked first). Releases deployed by rendering and applying (no `lookup`, e.g. `helm template \| kubectl apply`) get a new random value on every render, which restarts the backend and collector each time: set this value to pin it |
| `secrets.hashingSalt` | `""` | General-purpose, deployment-scoped salt (HMAC key) the backend and the collector use to hash data so it can be correlated without being readable (`Hashing__Salt`; the collector gets it as `COLLECTOR_HMAC_KEY`, the key for `$hmacHash`). Its first use is pseudonymizing user emails in the audit analytics stream. Auto-generated once as 48 random alphanumeric characters and reused on upgrade. Stored in the chart-managed `<fullname>-chart-managed-shared-secrets` Secret (kept on uninstall), so it works the same with `secrets.existingSecret`: nothing to add to your own Secret. Losing or changing it changes every hash derived from it, so identities hashed before and after no longer match. Releases deployed by rendering and applying (no `lookup`, e.g. `helm template \| kubectl apply`) get a new salt on every render and restart the backend and collector each time: set this value to pin it |
| `secrets.authProvisioningToken` | `""` | Deploy-time Administrator API token (`dahp_…`, valid 24 h) used only by [first-run setup](#first-run-setup). Generated on a fresh install when `firstRunSetup.enabled`, and dropped on the first upgrade. Set it only to run setup under `helm template` / Argo CD, and unset it after the first sync |
| `config.authIdpSync*`, `secrets.idpSyncOktaApiToken` | see [User provisioning](#user-provisioning-from-okta-or-microsoft-entra-id) | User sync from Okta or Microsoft Entra ID groups. On a standalone install these are normally set in the portal instead, except `config.authIdpSyncIntervalMinutes`. |
| `firstRunSetup.*` | see [First-run setup](#first-run-setup) | Seeds the agent, Bedrock LLM provider, models, persona, a starter `devops` workspace and (with `qdrant.enabled`) the Qdrant Knowledge Base provider and, on Bedrock, a default embedding model on a fresh install |
| `qdrant.enabled` | `false` | Bundled Qdrant vector database for the Knowledge Base. When on, first-run setup registers it with its API key |
| `qdrant.auth.existingSecret` / `.existingSecretKey` | `""` / `api-key` | Your own Secret holding the Qdrant API key. Required under Argo CD, where the chart-generated key changes on every render |
| `qdrant.persistence.size` / `.storageClass` | `25Gi` / `""` | Qdrant's volume; empty storage class uses the cluster default |
| `qdrant.podSecurityContext` | uid/gid/fsGroup `65532`, `runAsNonRoot` | Fits the bundled hardened image, which runs as 65532; `fsGroup` lets it write a new (root-owned) volume. With your own `qdrant.image`, set the uid/gid it runs as |
| `mongodb.enabled` | `false` | Bitnami sub-chart, opt-in. Mutually exclusive with `mongodb.selfHosted.enabled` |
| `mongodb.image.tag` | `8.0.34-debian-12-p1` | Bitnami server image (`quay.io/duplocloud/mongodb`), linux/amd64 only |
| `mongodb.updateStrategy` | `RollingUpdate`, `maxUnavailable: 1` | One pod holds the ReadWriteOnce volume, so the old pod stops before the new one starts. No `maxSurge`, since `mongodb.useStatefulSet` renders this onto a StatefulSet, which refuses that field |
| `mongodb.initdbScripts` | `pin-fcv-7.0.js` | Runs once on an empty volume and sets feature compatibility version 7.0, so 0.2.24.3 (7.0.14) can still open the data |
| `mongodb.auth.rootPassword` | `""` | MongoDB root password. Required for the Bitnami sub-chart unless `mongodb.auth.existingSecret` is set. The self-hosted provider reuses the release's existing password (the Bitnami Secret, then its own) when this is empty, and generates one on a fresh install. A fresh install with `secrets.existingSecret` needs it set to the password in that Secret's `MongoDB__ConnectionString`, and the render fails without it |
| `mongodb.auth.existingSecret` | `""` | Existing Secret holding the MongoDB root password under the `mongodb-root-password` key. With the Bitnami sub-chart it replaces `mongodb.auth.rootPassword` and must exist before install: the chart reads it with `lookup`, so a render without cluster access (`helm template`, client-side `--dry-run`, Argo CD) fails unless `mongodb.auth.rootPassword` is also set to the same password |
| `mongodb.useStatefulSet` | `false` | Use StatefulSet instead of Deployment |
| `mongodb.persistence.size` | `8Gi` | MongoDB PVC size |
| `mongodb.persistence.resourcePolicy` | `"keep"` | PVC retention — `"keep"` preserves the volume on uninstall or provider switch; `""` deletes with the release |
| `mongodb.selfHosted.enabled` | `true` | Self-hosted mongod StatefulSet, the default provider, on the amd64-only hardened images by default (`mongodb.selfHosted.hardened: false` for the multi-arch image). Mutually exclusive with `mongodb.enabled=true`: to stay on Bitnami, set `mongodb.enabled=true` and this to `false`. A release on an external MongoDB (`secrets.mongoDbConnectionString`) sets this to `false`, and the render fails otherwise |
| `mongodb.selfHosted.migrateFromBitnami` | `true` | When the release still runs the Bitnami workload, the upgrade dumps it in a pre-upgrade hook and the bootstrap restores the dump before mongod serves. Needs `mongodb.persistence.enabled` on (the dump goes on the self-hosted data volume) and `mongodb.persistence.existingClaim` unset. `false` leaves the move to you |
| `mongodb.selfHosted.overwriteConflictingDatabaseOnMigrate` | `false` | When a second move finds a database already on the self-hosted data claim, the dump hook refuses. `true` overwrites that database and dumps the live Bitnami server. Clear it after the upgrade. Left set, the next upgrade after a rollback wipes the volume without asking again |
| `mongodb.selfHosted.hardened` | `true` | Run the self-hosted StatefulSet on the hardened MongoDB 8.0 images (`hardenedImage.*`) instead of `image.*`. Those images are linux/amd64 only, so the StatefulSet (and a backup on the tools image) requires amd64 nodes. Set to `false` for the upstream multi-arch image on a cluster with no amd64 capacity. A self-hosted install on the upstream image moves to the 8.0 image on its existing volume when this is on, and its pod then needs an amd64 node. That in-place switch is unrehearsed, so take a `mongodump` first |
| `mongodb.selfHosted.image.repository` | `quay.io/duplocloud/mongodb` | Self-hosted image repository (multi-arch, built from `docker.io/library/mongo`) |
| `mongodb.selfHosted.image.tag` | `"7.0.14-p1"` | Self-hosted image tag |
| `mongodb.selfHosted.image.toolsTag` | `""` | Tools image for the bootstrap and the backup; empty means the server image, which carries `mongosh` and the database tools |
| `mongodb.selfHosted.image.digest` / `toolsDigest` | `""` | Optional digest pins; when set they replace the tags |
| `mongodb.selfHosted.hardenedImage.repository` | `quay.io/duplocloud/dhi-mongodb` | Mirror of the Docker Hardened Images MongoDB tags, kept apart from the upstream and Bitnami mirrors so the source of a tag is clear from its name |
| `mongodb.selfHosted.hardenedImage.tag` | `8.0-debian13-e71410c07a58` | Hardened MongoDB 8.0 server image (bare `mongod`: no shell, no `mongosh`). The mirror's own tag for the pinned build, which never moves |
| `mongodb.selfHosted.hardenedImage.toolsTag` | `8.0-debian13-compat-a51179ea3527` | Its compat flavor (`mongosh`, database tools, bash), by the same kind of tag |
| `mongodb.selfHosted.hardenedImage.digest` / `toolsDigest` | the 8.0.38 builds | Digest pins for the two images. A digest replaces its tag when both are set, so a private mirror has to keep the same digests, or these two values have to be set to the mirror's. A mirror also needs `imagePullSecrets` for its registry |
| `mongodb.selfHosted.extraArgs` | `[]` | Extra `mongod` arguments |
| `clickhouse.enabled` | `true` | Deploy bundled ClickHouse and enable Audit Logs. Set to `false` to omit the bundled instance or to use an external audit store. Must be `true` when `langfuse-stack.enabled=true` |
| `clickhouse.auth.password` | `""` | ClickHouse admin password. Auto-generated and persisted across upgrades if left empty |
| `clickhouse.image.repository` | `quay.io/duplocloud/dhi-clickhouse-server` | Hardened ClickHouse server. The chart runs it itself. There is no Bitnami sub-chart |
| `clickhouse.image.tag` | `25.8.33-debian13-5e67aabd16d6` | The mirror's tag for the pinned build. It does not move |
| `clickhouse.image.digest` | `sha256:5e67aabd16d6d7b3c2ec681aa138b210b9cedb31c6132a6d89df422f8b8e6ffa` | Digest pin. When set, the pod pulls the digest and the tag is a label |
| `clickhouse.nodeSelector` | renders `global.nodeSelector` | Inherits `global.nodeSelector`. Set a map here only to override it. On a shared multi-tenant cluster the pod must be pinned, or it can land on another tenant's network-isolated nodes. A release pinned through the top-level `nodeSelector` alone fails to render with `clickhouse.enabled=true` until `global.nodeSelector` (or this key) is set |
| `clickhouse.resources` | 500m CPU, 1024Mi memory request | The old Bitnami `medium` preset. Langfuse shares this pod for trace storage |
| `clickhouse.persistence.storageClass` | `""` | StorageClass for a new ClickHouse claim. Empty uses `mongodb.persistence.storageClass` when this chart runs MongoDB (self-hosted or Bitnami), and otherwise the cluster's default StorageClass. An upgrade keeps the class on the installed claim. A different value here fails the render with the steps to recreate the StatefulSet |
| `clickhouse.persistence.useMongoStorageClass` | `true` | Lets a new ClickHouse claim take `mongodb.persistence.storageClass` when `clickhouse.persistence.storageClass` is empty. Set `false` so an empty ClickHouse class leaves the claim to the cluster's default StorageClass. Needed under `helm template` / Argo CD when the installed ClickHouse claim template has no class |
| `clickhouse.persistence.size` | `20Gi` | ClickHouse PVC size, mounted at `/var/lib/clickhouse`. The claim is `data-<release>-clickhouse-0`. Applies to a new claim only: an upgrade keeps the size of the installed claim template. A release name longer than 41 characters is shortened on the StatefulSet so the name stays within 52 characters, and the claim follows that name |
| `clickhouse.migrateFromBitnami` | `true` | After an upgrade from chart 0.2.x, copy the Audit Logs and Langfuse history from the Bitnami ClickHouse volume into this server. See the "Bitnami volume" upgrade note |
| `clickhouse.bitnamiClaim` | `""` | The Bitnami ClickHouse volume's claim. Empty: `data-<release>-clickhouse-shard0-0`, found by lookup. Set it for a claim with another name, or when rendering with `helm template` |
| `clickhouse` server config | low-memory files in the chart | `templates/clickhouse/configmap.yaml` adds one file under `config.d` and one under `users.d`. The image's `docker_related_config.xml` stays, and `users.d` stays writable so the entrypoint can write the user file. The same ConfigMap creates the `audit` and `langfuse` databases on first boot |
| `externalClickhouse.connectionUrl` | `""` | ADO.NET-style connection string for an external ClickHouse. Only read when `clickhouse.enabled=false` and `secrets.existingSecret` is unset |
| `externalClickhouse.existingSecret` | `""` | Secret holding the connection string instead, read the same way the bundled ClickHouse is, and this works regardless of `secrets.existingSecret` |
| `config.auditClickHouseTableName` | `audit_events` | Audit event table in ClickHouse (`Audit__ClickHouse__TableName`). The collector's `audit` source reads the same table |
| `config.auditClickHouseRetentionDays` | `"90"` | Audit event row TTL in ClickHouse |
| `config.auditIncludeGetRequests` | `true` | Also audit successful GET requests (`Audit__Http__IncludeGetRequests`). Writes and failed requests of any method are always audited. GET traffic is far higher than writes and shares the audit queue (10,000 events, oldest dropped when full, logged as a warning), so set it to `false` where that volume is a concern. The chart default is `true`; the backend's own default is `false`. The api-usage collector stream carries these events. A `backend.extraEnv` entry of the same name still wins |
| `busyboxImage.repository` | `quay.io/duplocloud/dhi-busybox` | Hardened busybox (Docker Hardened Images `busybox:1-debian13`, multi-arch, mirrored to Quay under a `dhi-` name, so the source of a tag is clear from its name) for the MongoDB waits and the Bedrock subscription job's shell. Runs as uid 65532, read-only root, no capabilities |
| `busyboxImage.tag` | `1-debian13` | busybox image tag |
| `busyboxImage.digest` | `""` | Optional digest pin; replaces the tag when set |
| `backend.waitForMongo.resources` | `10m/16Mi → 100m/32Mi` | CPU/memory for the backend's `wait-for-mongo` init container (in-cluster MongoDB only) |
| `mongodbBackup.enabled` | `true` | Chart-managed nightly `mongodump` CronJob |
| `mongodbBackup.image.registry` | `""` | Empty follows the provider. The self-hosted job uses its tools image. A Bitnami job uses `quay.io/duplocloud/mongodb:7.0.14-p1`. Set to pin a registry |
| `mongodbBackup.image.repository` | `""` | Empty follows the provider. Set to pin a repository |
| `mongodbBackup.image.tag` | `""` | Empty follows the provider. Set to pin a tag. See [MongoDB backup on arm64](#mongodb-backup-on-arm64--graviton-nodes) |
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
| `backend.activeStandby.enabled` | `false` | Run this install's backend as one half of an active/standby pair across two clusters. More than one backend pod in an install is lease-gated without this flag. See [Backend active/standby across two clusters](#backend-activestandby-across-two-clusters) |
| `config.cloudProvider` | `""` | Cloud provider for LLM model seeding — set `GCP` for Vertex AI model IDs |
| `config.googleCloudProject` | `""` | GCP project ID for Vertex AI calls. Required when `config.cloudProvider=GCP` |
| `gateway.enabled` | `false` | Enable Gateway API resources (Gateway + HTTPRoute) — GCP GKE only |
| `gateway.className` | `gke-l7-global-external-managed` | GKE GatewayClass. Override for regional: `gke-l7-regional-external-managed` |
| `gateway.staticIpName` | `""` | Reserved global static IP name for the external Gateway (`spec.addresses`, type `NamedAddress`) |
| `gateway.annotations` | `{}` | Annotations on the external Gateway (e.g. `networking.gke.io/certmap`) |
| `gateway.tls.certMap` | `""` | Certificate Manager cert map name (`networking.gke.io/certmap`); global classes only, fails with a regional class such as `gke-l7-rilb` |
| `gateway.tls.certManagerCerts` | `""` | Regional Certificate Manager certificate name(s) (`networking.gke.io/cert-manager-certs`); regional classes such as `gke-l7-rilb` only |
| `gateway.tls.preSharedCerts` | `""` | Google-managed SSL certificate name(s) (`networking.gke.io/pre-shared-certs`) |
| `gateway.tls.secretName` | `""` | Kubernetes TLS Secret name (required when certMap, certManagerCerts and preSharedCerts are all unset) |
| `gateway.tls.sslPolicy` | `""` | GCP SSL policy name, applied with a `GCPGatewayPolicy` targeting the external Gateway |
| `gateway.logging.enabled` | `false` | Log HTTP requests from both Gateways' load balancers to Cloud Logging. GKE logs every request by default, so the chart always renders a `GCPBackendPolicy` on each routed Service with logging set from this value (off by default). GKE allows one `GCPBackendPolicy` per Service, so it conflicts with any you attach yourself (Cloud Armor, IAP, timeouts). The same policy carries `gateway.timeoutSec` |
| `gateway.timeoutSec` | `1900` | Request timeout, in seconds, on each routed Service's load balancer backend (GKE's own default is 30). The agent's approval and ask_human callbacks are held open up to 1860 s, so a lower value fails approved commands with a 504. `0` leaves GKE's default |
| `gateway.logging.sampleRate` | `1000000` | Share of requests logged, in millionths (`1000000` = all, `100000` = 10%) |
| `gateway.internal.enabled` | `true` | Create internal Gateway + HTTPRoute for internal services |
| `gateway.internal.className` | `gke-l7-rilb` | GKE GatewayClass for the internal (VPC-internal) Gateway |
| `gateway.internal.staticIpName` | `""` | Reserved regional internal static IP name for the internal Gateway |
| `gateway.internal.hostname` | `""` | Optional hostname filter for the internal HTTPRoute |
| `gateway.internal.tls.enabled` | `false` | Add an HTTPS (443) listener to the internal Gateway |
| `gateway.internal.tls.certManagerCerts` | `""` | Regional Certificate Manager certificate name(s) (`networking.gke.io/cert-manager-certs`), in the cluster's region |
| `gateway.internal.tls.preSharedCerts` | `""` | Compute Engine SSL certificate name(s) (`networking.gke.io/pre-shared-certs`) |
| `gateway.internal.tls.secretName` | `""` | Kubernetes TLS Secret, used when neither of the above is set |
| `gateway.internal.tls.sslPolicy` | `""` | Regional GCP SSL policy, applied with a `GCPGatewayPolicy` targeting the internal Gateway. Used only when `gateway.internal.tls.enabled=true`; ignored otherwise |
| `backend.persistence.enabled` | `true` | Mount shared file storage into the backend |
| `backend.persistence.storageClass` | `""` | StorageClass for the backend PVC |
| `backend.persistence.size` | `10Gi` | Backend PVC size |
| `backend.persistence.mountPath` | `/data/ai-helpdesk` | Mount path inside the backend container |
| `backend.persistence.existingClaim` | `""` | Use a pre-existing PVC (skips PVC creation) |
| `filestore.enabled` | `false` | Use GCP Filestore for backend storage (mutually exclusive with `nfs-server.enabled`) |
| `filestore.size` | `100Gi` | Filestore PVC/PV size (used instead of `backend.persistence.size`); must meet the tier minimum (see GCP section) |
| `filestore.storageClass.create` | `true` | Create the Filestore StorageClass (skipped if one with the same name exists outside this release/namespace) |
| `filestore.storageClass.reclaimPolicy` | `Retain` | Instance survives PVC deletion / uninstall and keeps billing; see cleanup steps in the GCP section |
| `filestore.storageClass.name` | `""` | StorageClass name; defaults to `<namespace>-<fullname>-filestore`. Set to share a class across releases |
| `filestore.storageClass.tier` | `standard` | Filestore tier: `standard` = Basic HDD, `premium` = Basic SSD, `zonal`/`regional`/`enterprise` |
| `filestore.storageClass.network` | `default` | VPC network for provisioned instances |
| `filestore.storageClass.connectMode` | `PRIVATE_SERVICE_ACCESS` | Filestore connect mode (deliberate default; the driver's own default is direct peering). PSA requires a Private Service Access connection on the VPC — set `DIRECT_PEERING` otherwise |
| `filestore.storageClass.reservedIpRange` | `""` | PSA allocated range name to place instances in (optional) |
| `filestore.existingInstance.ip` | `""` | Existing Filestore IP; when set, the chart creates a static PV instead of provisioning |
| `filestore.existingInstance.shareName` / `instanceName` / `location` | `""` | Required alongside `existingInstance.ip` |
| `backend.serviceAccount.annotations` | `{}` | IRSA / Workload Identity / Pod Identity annotations |
| `xterm.hostname` | `""` | XTerm hostname (leave empty to disable) |
| `xterm.privileged` | `false` | Run the xterm container `privileged: true` instead of the default user-namespaced pod (uid 1001, no capabilities, no privilege escalation). Only for clusters that cannot run `hostUsers: false` pods; see [XTerm without privileged mode](#xterm-without-privileged-mode) |
| `xterm.proxy.image.tag` | `v1.0.3` | SSO proxy application image tag (1.0.0 or later, the first version that runs the proxy as three containers) |
| `xterm.proxy.nginxImage.tag` | `v1.0.3` | SSO proxy nginx image tag, the same version as `xterm.proxy.image.tag` |
| `xterm.service.targetPort` | `8080` | Port the SSO proxy container listens on; the xterm Service and GKE health check target it. The image fixes nginx on 8080, so keep the default. Replaces `xterm.proxy.port`, which now fails the render |
| `xterm.proxy.portalHost` | `""` | Portal URL for the proxy (CORS origin and token validation); defaults to `config.authFrontendBaseUrl`; must be a plain http(s) URL |
| `xterm.proxy.backendUrl` | `http://localhost:6060` | URL the proxy forwards authenticated requests to; must be a plain http(s) URL |
| `langfuse-stack.enabled` | `false` | Enable Langfuse (LLM observability) and its SSO auth proxy. Also the only switch for the backend's Langfuse Sessions search: it sets `Langfuse__ClickHouse__Enabled` and the connection string to the shared ClickHouse `langfuse` database. Note the key is `langfuse-stack`, not `langfuse` — the dependency is aliased because the upstream chart has its own top-level `langfuse:` key |
| `langfuse-stack.clickhouse.deploy` | `false` | Must stay `false`. Langfuse always uses the chart's shared ClickHouse instance (`clickhouse.enabled=true` required); `true` is **rejected at render time** because `langfuse-stack.clickhouse.host` is pinned to the shared Service and the Langfuse chart resolves `host` before `deploy` — a bundled instance would deploy but never be connected to |
| `langfuse-stack.clickhouse.database` | `langfuse` | Langfuse's database on the shared instance. The chart pre-creates it (Langfuse's migrations never `CREATE DATABASE`). The name must stay `langfuse` and must differ from Audit Logs' `audit` database |
| `langfuse-stack.langfuse.additionalEnv[].LANGFUSE_INIT_PROJECT_ID` | `default` | The project Langfuse seeds itself with on first start (it generates a cuid when unset). **Single source of truth** — the backend's `Langfuse__ClickHouse__ProjectId` is derived from this value, so the Sessions dashboard always queries the project Langfuse actually created. Change it and the backend follows automatically; the two cannot drift. A mismatch would not error, it would filter on a project holding no traces and render the dashboard empty |
| `langfuse-stack.langfuse.nextauth.url` | `""` | Canonical Langfuse URL. **Must** equal `https://<langfuseProxy.hostname>` — a mismatch breaks the OAuth callback and causes a login loop (enforced at render time) |
| `langfuseProxy.hostname` | `""` | Public hostname users reach Langfuse on, via the SSO proxy. Required when `langfuse-stack.enabled=true` |
| `langfuseProxy.portalHost` | `""` (falls back to `config.authFrontendBaseUrl`) | The site that issues the user's login token. The proxy validates every token against `<portalHost>/admin/GetUserRoleInfo`, and also uses it as the default CSP `frame-ancestors` (who may embed Langfuse in an iframe). **Must be set explicitly on an INTEGRATED install that logs in through the DuploCloud portal** (`config.aiStudioIsMasterDisabled: false`): set it to the portal URL, e.g. `https://portal.example.com`. Left empty there, the proxy checks the token against the DuploCloud AI URL, which did not issue it, and every Langfuse login fails with `403 No Permission to view this page`. Leave it empty for STANDALONE, or INTEGRATED with DuploCloud AI's own login URL (`aiStudioIsMasterDisabled: true`): the fallback is correct there. See [Langfuse login on an INTEGRATED install](#langfuse-login-on-an-integrated-install) |
| `langfuseProxy.exposePublicApi` | `false` | Expose Langfuse's `/api/public/*` (SDK ingestion **and** the key-authenticated read API) unauthenticated on the public hostname. Off by default: `duplo-agent` reaches langfuse-web's ClusterIP Service directly and needs nothing here. Enable only for a deliberate external integration |
| `langfuseProxy.image.tag` | `v1.0.4` | SSO proxy auth-app image tag (init renderer + `proxy-app`). Same three-container shape as `xterm.proxy`. Keep in lockstep with `langfuseProxy.nginxImage.tag` |
| `langfuseProxy.nginxImage.tag` | `v1.0.4` | SSO proxy nginx image tag. The Service keeps port 80 and targets 8080 |
| `langfuseProxy.service.targetPort` | `8080` | Port the nginx container listens on. The DHI image fixes nginx on 8080. An install that still carries `targetPort: 80` or probe `httpGet.port: 80` in stored values will keep failing probes after upgrade. Clear those overrides (or reset-then-reuse) when moving onto this chart |
| `langfuseProxy.resources` | `{}` | CPU and memory for the nginx container (`proxy`). An install that sized this for the old single Flask container should move those limits to `appResources` |
| `langfuseProxy.appResources` | `{}` | CPU and memory for the auth app container (`proxy-app`) |
| `langfuseProxy.initResources` | `{}` | CPU and memory for the `proxy-render` init container |
| `langfuseProxy.loginRedirectUrl` | `""` | Where unauthenticated browsers are sent for a token, including the trailing return-address parameter. Defaults to `<portalHost or config.authFrontendBaseUrl>/app/external-url-auth?redirectUrl=`: the portal form-POSTs the token it already holds, so there is no Google round-trip. The proxy hostname must be allow-listed there as an AI setting labelled `sso-proxy` |
| `langfuseProxy.workspaceId` | `""` | Set for a standalone Langfuse that belongs to one workspace: the portal then also checks that workspace's `sso-proxy` settings. Leave empty for the Langfuse bundled with DuploCloud AI (global settings only) |
| `langfuseProxy.backendUrl` | `""` | Override the upstream Langfuse URL (defaults to the bundled `<release>-langfuse-stack-web:3000`) |
| `langfuseProxy.sharedAccount.email` | `sso-shared@duplocloud.net` | Shared Langfuse account all authorised users are signed into. The default is a placeholder identity, not a mailbox. Langfuse cannot accept a proxy-asserted identity, so activity inside Langfuse is **not** attributable to individual users |
| `teamsBackend.enabled` | `false` | Enable Microsoft Teams Backend deployment |
| `teamsBackend.hostname` | `""` | Teams Backend hostname for ingress routing (e.g., `teams.example.com`) |
| `teamsBackend.image.tag` | `dev-0.1.5-54399a5` | Teams Backend container image tag |
| `teamsBackend.env.teamsPublicBaseUrl` | `""` | Public base URL of the Teams bot (e.g., `https://teams.example.com`) |
| `teamsBackend.envFromSecret.create` | `false` | Create Secret for Teams bot credentials |
| `teamsBackend.envFromSecret.data.MS_APP_ID` | `""` | Microsoft App ID from Azure Bot resource |
| `teamsBackend.envFromSecret.data.MS_APP_PASSWORD` | `""` | Microsoft App Password from Azure Bot resource |
| `teamsBackend.envFromSecret.data.MS_APP_TENANT_ID` | `""` | Microsoft Entra tenant ID |
| `duploAgent.dind.enabled` | `true` | Run a privileged Docker-in-Docker sidecar so the agent can execute `docker run`. Works with egress enforcement on, but the allowlist does not bound docker (see [Network egress allowlist](#network-egress-allowlist)) |
| `duploAgent.dind.egress.enabled` | `false` | Opt-in. Seal dind: per-ticket Docker API sockets and container egress through the same per-ticket allowlist as Bash, switched by the same Global toggle (off: any host, on any port; the per-ticket Docker API checks apply either way). `false` keeps the shared-daemon layout — one daemon every ticket drives directly, outside the allowlist. Needs an agent image that ships `/opt/cca-dind` |
| `duploAgent.dind.egress.apiMode` | `enforce` | `CCA_DIND_DOCKER_API_MODE`. `audit` forwards unlisted Docker API endpoints and fields with an `AUDIT` log line (isolation and escape checks still apply); use it for a first rollout. Anything but `audit`/`enforce` fails the render |
| `duploAgent.dind.egress.toolsResources` | requests `10m`/`16Mi`, limits `100m`/`64Mi` | Resources for the `cca-dind-tools` init container, which copies `/opt/cca-dind` from the agent image for the dind sidecar; set for namespaces whose `ResourceQuota` counts requests |
| `duploAgent.dind.image.repository` | `quay.io/duplocloud/docker` | DinD daemon image repository (multi-arch, built from `docker.io/library/docker`) |
| `duploAgent.dind.image.tag` | `29.9.3-dind-p3` | DinD daemon image tag (29.9.3-dind-p1 or newer for CVE-2024-41110) |
| `duploAgent.dind.resources` | `250m/512Mi → 2/4Gi` | CPU/memory for the dind sidecar |
| `duploAgent.dind.storage.sizeLimit` | `20Gi` | Node-local emptyDir size for `/var/lib/docker` |
| `bootstrap.networkEgress.enabled` | `false` | Initial value of the Global **Enforce network egress** toggle (see [Network egress allowlist](#network-egress-allowlist)). The backend writes it (`Bootstrap__NetworkEgress__Enabled`) into its settings at startup only when no value is stored; after that the toggle on Admin → Agent Policies → Network Egress decides, both ways, on the next message — no redeploy — and this value is ignored. Must be an unquoted `true`/`false`: anything else fails the render, since the backend would refuse to start on it |
| `duploAgent.networkEgress.allowedDomains` | `[]` | Extra hosts to allow, on top of the floor and the ticket's derived hosts. A domain covers its subdomains; CIDR ranges are not supported |
| `duploAgent.networkEgress.deniedDomains` | `[]` | Hosts to deny outright. Denials win over allows |
| `duploAgent.networkEgress.allowDefaults` | `false` | Break-glass: add the agent's popular-domain suggestions (cloud control planes, source forges, package indexes) to every ticket. Leave off and add what a deployment needs through the settings page's "Add Popular Domains" or `allowedDomains` |
| `duploAgent.networkEgress.deriveHosts` | `true` | Also allow hosts a ticket's own configuration binds it to (cluster API endpoint, MCP server URLs, the callback host) |
| `collector.enabled` | `true` | Analytics collector deployment + bootstrap ConfigMap. On by default: it needs no cloud identity, it exchanges the release's license token (`Licensing__Token`) with the control plane. Set `false` for an air-gapped or egress-restricted install |
| `collector.controlPlaneUrl` | `https://controlplane.prod-apps.duplocloud.net/` | Control plane base URL used by collector. Also rendered, without trailing slash, as the backend's `DuploCloud__Authority` |
| `collector.product.sources.enabled` | `true` | Render the bootstrap `products[].sources` block from `collector.product.sources.definitions` and omit the legacy `hints.storage` block. On by default, so the Mongo and Kubernetes sources start with no extra values. The collector image must support `sources`. Set `false` to fall back to the legacy `hints.storage` block (Mongo only, no Kubernetes collection) for a collector that predates it |
| `collector.product.sources.definitions` | the `portal` Mongo source and the `cluster` Kubernetes source | List of sources in the bootstrap config format, rendered as written when `collector.product.sources.enabled` (each entry has `name`, `kind` and `params`). The default is the `portal` Mongo source built from `HELPDESK_MONGO_CONNECTION_STRING` and `HELPDESK_TARGET_MONGO_DATABASE`, and a `cluster` `kubernetes` source (`access: in_cluster`, namespace `{{env.POD_NAMESPACE}}`). The name `cluster` is what the control plane's `k8s_state`, `k8s_usage` and `k8s_events` workloads require, so do not rename it. An override replaces the whole list and must still include the `portal` Mongo source, or portal collection stops, and the `cluster` source, or Kubernetes collection stops. Other new sources are added here, with no chart release. The `audit` ClickHouse source is not part of this list: the chart appends it itself (see the next row), so an override never needs it. The collector pod has `POD_NAMESPACE` set to its own namespace, so a `kubernetes` source can use `{{env.POD_NAMESPACE}}` as its namespace |
| `audit` source (rendered, not a value) | appended | When the audit ClickHouse is configured (the same condition as `Audit__ClickHouse__Enabled`) and `collector.product.sources.enabled`, the chart appends `{name: audit, kind: clickhouse, params: {connectionString: "{{env.HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING}}", table: <config.auditClickHouseTableName>}}` after `collector.product.sources.definitions`. It is rendered by the template, not a values default, because the chart upgrader replaces lists wholesale and a default would be lost. Absent when ClickHouse is not configured or in the legacy `hints` mode (`sources.enabled=false`). A definition named `audit` fails the render while the source is appended. The collector image must recognize `kind: clickhouse`, or its bootstrap validator rejects the source |
| `collector.product.sources.definitions` (`kind: kubernetes`) | validated | Checked at render time when `collector.product.sources.enabled`: `params.namespaces` must be a list with exactly one entry (more than one fails, since multiple namespaces are not currently supported), and with `access: in_cluster` that entry must be `{{env.POD_NAMESPACE}}` or the release namespace. Only lower-case `kind: kubernetes` is checked here; the collector rejects other spellings. Example RBAC to pair with it: `collector.rbac.namespaced.rules=[{apiGroups:[""],resources:[pods,events]}]` |
| `collector.rbac.namespaced.rules` | read grants for pods, events, PVCs, services, apps workloads, jobs, HPAs, ingresses, targetgroupbindings and `metrics.k8s.io` pods | Read rules granted to the collector's service account in the release namespace, as a Role and RoleBinding. Each entry takes `apiGroups`, `resources` and optional `resourceNames`. The chart fixes the verbs to `get`, `list`, `watch` and never reads them from values. Rendering fails on a `verbs` key or any other unknown key, on `secrets` (any case), and on any resource containing `*` or `/` (wildcards and subresources such as `pods/log`, `pods/exec`, `nodes/proxy`). Only top-level resources are grantable. These resources are what the collector's `kubernetes.get:v1` step is allowed to read, because RBAC is its only allowlist. The defaults cover what the `k8s_*` workloads read. Set `[]` to render no Role. Upgrader-managed installs: a direct-mode upgrade applies this chart as the upgrader's ServiceAccount, whose Role grants namespace-wide `roles`/`rolebindings` write only when the upgrader chart is opted in, either by the bootstrap hook when this release renders a namespaced Role or with an admin kubeconfig (`helm upgrade helpdesk-upgrader ... --reset-then-reuse-values --set rbac.namespaceScopeExtensions.subchartRbac=true`), and Kubernetes' RBAC escalation check refuses a Role granting a permission the upgrader's ServiceAccount does not itself hold (for example `metrics.k8s.io` `pods`). An admin adds such a grant through the upgrader chart's `rbac.extraRules`. Binding to the `default` ServiceAccount is refused. With `collector.serviceAccount.create=false`, set `collector.serviceAccount.name` when rules are set. Each rule needs non-empty `apiGroups` (`[""]` for the core group) and `resources`. See spec section 8 |
| `collector.rbac.cluster.enabled` | `true` | Gate for the cluster-scoped ClusterRole and ClusterRoleBinding (named `<fullname>-collector-<namespace>`). Rendered only when this is `true` and `collector.rbac.cluster.rules` is non-empty; rules alone render nothing cluster-scoped |
| `collector.rbac.cluster.rules` | `nodes` and `persistentvolumes` (core), `nodes` in `metrics.k8s.io` | Cluster-scoped read rules (for example `nodes`), same entry shape, fixed read-only verbs and refused resources as `collector.rbac.namespaced.rules`. A namespaced resource listed here (`pods`, `configmaps`, `events`, ...) becomes readable in every namespace of the cluster through the ClusterRoleBinding, so only cluster-scoped resources (`nodes`, `nodes` in `metrics.k8s.io`) belong here; namespaced reads go in `collector.rbac.namespaced.rules`. Set `[]` or `collector.rbac.cluster.enabled=false` to render no ClusterRole. The upgrader's ClusterRole grants `clusterroles`/`clusterrolebindings` only by name for its own and the NFS ones, so an upgrader-managed install cannot create this block: an admin applies it once (for example a one-off `helm upgrade` of the helpdesk release with an admin kubeconfig). See spec section 8 |
| `collector.extraVolumes` / `collector.extraVolumeMounts` | `[]` | Extra volumes and mounts for the collector container, for example a license token file from a Secret |
| `collector.product.auth.audience` | `""` | Leave empty. The collector reads the pairing audience from `HELPDESK_DUPLOCLOUD_PAIRING_AUDIENCE`. The legacy `AiHelpDeskV2-app` and empty are treated as unset |
| `analytics.deniedColumns` | `[Payload, AdditionalHeaders, QueryString]` | Columns of the `audit-api-usage` stream the backend never serves. Rendered into the backend ConfigMap as `Analytics__Streams__audit-api-usage__DeniedColumns__<n>` (config key `Analytics:Streams:audit-api-usage:DeniedColumns`, bound as a list by the .NET environment-variable provider). An override replaces the whole list; restart the backend to apply |
| `collector.product.name` | `AiHelpdeskV2` | Product identifier included in collector bootstrap |
| `collector.product.instance` | `""` | Product instance the collector reports as. Empty = generated once as `<namespace>-<release>-<8 hex>` and kept across upgrades in the chart-managed `<fullname>-chart-managed-shared-secrets` Secret (kept on uninstall). An explicit value wins and is the one stored. Changing it later makes the fleet dashboard see a second deployment (*Ambiguous*), so pin it rather than recompute it. Like the pairing audience, releases applied by rendering (no `lookup`, e.g. `helm template \| kubectl apply`) get a new value on every render: set it to pin
| `collector.product.features` | `[reporting, billing, extension_engagement, entity_graph, audit_api_usage, k8s_state, k8s_usage, k8s_events]` | Feature list rendered into bootstrap config. The control plane matches workloads on it, so an override must keep every entry whose workload you still want collected (for example the `k8s_*` ones for Kubernetes collection) |
| `collector.image.repository` | `quay.io/duplocloud/duplo-analytics-collector` | Collector image repository |
| `collector.image.tag` | `dev-a3804e359f93547935b223372e74fb93d6e4eb6d` | Collector image tag |
| `collector.initContainer.enabled` | `true` | Wait for the in-cluster MongoDB Service (TCP) before starting the collector, on `busyboxImage`. No wait for an external MongoDB |
| `collector.initContainer.maxAttempts` / `retryDelaySeconds` | `30` / `10` | Attempts and delay for that wait |
| `collector.serviceAccount.create` | `true` | Create dedicated ServiceAccount for collector |
| `collector.serviceAccount.irsaRoleArn` | `""` | Optional. IRSA IAM role ARN for the collector's cloud identity; rendered as the `eks.amazonaws.com/role-arn` annotation only when set. The license credential needs none |
| `collector.auth.enabled` / `collector.auth.credentials` | `true` / license + cloud | Credentials the collector exchanges with the control plane. The default license entry reads its token from `COLLECTOR_LICENSE_TOKEN_FILE`, which the chart points at `Licensing__Token` in the Secret the backend reads (`secrets.existingSecret` or `<fullname>-secrets`), mounted as a directory at `/var/run/secrets/duplo/license` so a rotated token needs no restart. The pod starts without that key but the collector refuses to start until it exists (a crash loop that clears once the key is written). A list value replaces the default: keep the license entry when overriding. Entries use the bootstrap config format and render as written; the list must be non-empty while `collector.auth.enabled` is `true`. A literal `token` is refused, since it would sit in plaintext in the ConfigMap: use `tokenFile`, or an env placeholder such as `{{env.NAME}}` whose variable is set in `collector.extraEnv` with `valueFrom.secretKeyRef`, never a plain `value`. `collector.auth.enabled=false` renders no `collector.auth` block, so the collector sends a single cloud credential, which a control plane that rejects cloud-only exchanges refuses. The cloud entry is skipped with a warning where there is no cloud identity |
| (collector env, no value) | | Two entries the chart always sets on the collector container, ahead of `collector.extraEnv` (which stays yours and can override them): `COLLECTOR_HMAC_KEY`, the `Hashing__Salt` key of `<fullname>-chart-managed-shared-secrets` (see `secrets.hashingSalt`), and, only when audit ClickHouse is configured (the same condition as `Audit__ClickHouse__Enabled`), `HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING`, read from the same Secret and key as the backend's `Audit__ClickHouse__ConnectionString` (the bundled `<release>-clickhouse-auth`, or `externalClickhouse.existingSecret` and its key; otherwise the application Secret, where the key is optional so a Secret without it still starts the pod). A bootstrap source references it as `{{env.HELPDESK_AUDIT_CLICKHOUSE_CONNECTION_STRING}}`. The collector also rolls when the bundled ClickHouse Secret changes, so in render-only pipelines (no `lookup`) pin `clickhouse.auth.password` to avoid a collector roll on every render |
| `bedrockSubscription.enabled` | `true` | Pre/post install and upgrade hook Job that accepts the Bedrock model agreements |
| `bedrockSubscription.models` | Claude models + `cohere.embed-v4:0` | Base Bedrock model ids (not `us.`/`global.` inference profiles) whose Marketplace agreement the job accepts. An agreement covers the whole account, so the workloads invoke these with `bedrock:InvokeModel` alone. `cohere.embed-v4:0` is the Knowledge Base embedding model. The job ends with a per-model summary and exits 0 even when a model fails, so one model never rolls back the release |
| `bedrockSubscription.image.repository` | `quay.io/duplocloud/dhi-awscli` | Hardened AWS CLI v2 (Docker Hardened Images `awscli:2-debian13`, multi-arch, mirrored to Quay under a `dhi-` name, so the source of a tag is clear from its name). The image has no shell; the job's script runs on busybox copied in from `busyboxImage`. The official AWS CLI image is ignored: `amazon/aws-cli`, the default before 0.2.25, or ECR Public's `aws-cli/aws-cli`, on any registry; see [Upgrade notes](#upgrade-notes) |
| `bedrockSubscription.image.tag` / `digest` | `2-debian13` / `""` | AWS CLI image tag, or a digest pin that replaces it |
| `upgrader.bootstrap.enabled` | `false` | Off unless set, so an install or upgrade does not create the hook Role and cannot fail on it. `true` runs a post-install and post-upgrade hook Job that installs the `helpdesk-upgrader` release beside this one when nothing manages it yet, with a namespace-scoped ServiceAccount, Role, RoleBinding and values ConfigMap of its own that helm removes once the hook succeeds. Right after installing it, the hook starts the upgrader's first run as a Job from its CronJob, so a fresh install does not wait for the schedule. The identity running `helm install` or `helm upgrade` must hold every rule of the hook Role, since Kubernetes refuses a Role granting more than its creator holds. On a cluster serving `monitoring.coreos.com` or `gateway.networking.k8s.io`, a namespace `admin` holds those rules only when the CRDs aggregate into `admin`, and otherwise helm cannot create the hook Role and the release fails. `helm template` and a GitOps render without cluster lookups always include the hook when this is `true`, because `lookup` is empty there. The binary skips an existing `helpdesk-upgrader` release by name, so that render is harmless to the release, and the namespace-wide Role is recreated on each sync. See [Upgrader bootstrap hook cleanup](#upgrader-bootstrap-hook-cleanup) for a hook that failed |
| `upgrader.bootstrap.mode` | `install-if-missing` | The only mode. Any other value fails the render |
| `upgrader.bootstrap.releaseName` | `helpdesk-upgrader` | Name of the upgrader release the hook installs |
| `upgrader.bootstrap.chartRef` / `bootstrapVersion` | `oci://quay.io/duplocloud/duplo-ai-upgrader-chart` / `1.0.1` | Upgrader chart the hook installs, and the version it installs, which also tags the hook image |
| `upgrader.bootstrap.chartDigest` | `""` | OCI sha256 of that chart. Empty installs by `bootstrapVersion` tag. When set, the hook installs `oci://...@sha256:...` and a mismatch fails with `BootstrapFailed` without an upgrader release. The release pipeline fills this when it cuts a `release/[version]` branch |
| `upgrader.bootstrap.image.repository` / `digest` / `pullPolicy` | `quay.io/duplocloud/duplo-ai-upgrader` / `""` / `IfNotPresent` | Hook image, tagged `bootstrapVersion` unless a digest pins it. A digest pins this hook image only. The upgrader chart is installed by `bootstrapVersion`, or by `chartDigest` when that is set. A mirror also sets `upgrader.bootstrap.values.image.repository`, so the upgrader the hook installs pulls from the mirror too |
| `upgrader.bootstrap.values` | `{}` | Upgrader chart values, merged over the ones the hook computes (this release's name, its nodeSelector and tolerations, and the RBAC flags for the Roles this release renders) |
| `upgrader.bootstrap.activeDeadlineSeconds` / `ttlSecondsAfterFinished` | `270` / `3600` | The hook Job fails at the deadline, under helm's default 5m timeout, so the deadline is the failure the release reports. `null` or `0` omits the bound. Kubernetes deletes the finished Job after the TTL |
| `upgrader.bootstrap.resources` | requests `50m` CPU, `128Mi`, limits `500m` CPU, `512Mi` | Hook container resources |
| `frontend.customConfig.enabled` | `false` | Serve custom UI branding config at `/custom-config/config.json` |
| `frontend.customConfig.config` | `{}` | Branding JSON, rendered verbatim (see [Custom UI Branding](#custom-ui-branding)) |
| `duploAgent.callbackBaseUrl` | `""` | Override `AGENT_CALLBACK_BASE_URL` on a **standalone** install (`config.aiStudioIsMasterDisabled=true`), e.g. `http://<release>-helpdesk-backend:60021` to keep the agent's callback in-cluster. Empty = `config.authFrontendBaseUrl`. **Warning:** the agent also passes this URL to skills as `DUPLO_HOST`, so it changes where skills send API calls too. The render fails on an integrated install (`aiStudioIsMasterDisabled=false`), where `DUPLO_HOST` must stay the portal (`config.duploMasterUrl`, which is then required), if the URL does not start with `http://` or `https://`, or if `duploAgent.extraEnv` also sets `AGENT_CALLBACK_BASE_URL`. A trailing `/` is stripped |
| `helpdeskMcp.enabled` | `true` | Run the DuploCloud AI MCP server. The agent also gets its in-cluster address as `EXTENSION_TOOLS_MCP_URL`, which gives it the tools of platform extensions. To use another address, set that variable in `duploAgent.extraEnv`; an empty value turns extension tools off |
| `duploAgent.apiAuth.enforce` | `false` | Inject `CCA_API_AUTH_TOKEN` into the agent so it **enforces** the bearer header (401 without it). The token itself is always minted; this only controls enforcement. Flip true once the backend is confirmed sending and every other agent caller has been audited. |
| `secrets.agentApiAuthToken` | `""` | Explicit shared bearer token. Empty = auto-generate on first mint and reuse across upgrades. The token is always minted; set this to bring your own value or to rotate. |
| `secrets.agentApiAuthTokenPrevious` | `""` | The token being replaced, during a rotation only (chart-managed Secret only — with `secrets.existingSecret` the previous token goes in your own Secret's `CCA_API_AUTH_TOKEN_PREVIOUS`). Both sides accept it on **inbound** requests and neither ever sends it, which is what stops a 401 while the backend and agent Deployments roll independently — mid-roll a pod holding the new token talks to a pod holding the old one, and a failed agent callback is a fail-closed deny on a human approval. Rotating takes **three** upgrades, not two: a rolled pod sends only its own current value, so going straight to (token=new, previous=old) still 401s when a rolled pod calls one that has not rolled yet. Every pod must accept the new value before any pod sends it — (1) `Previous=<new>, Token=<old>`, (2) `Previous=<old>, Token=<new>`, (3) `Previous=''` — letting both Deployments finish rolling between each step. |
| `global.nodeSelector` | `{}` | nodeSelector applied to **every** pod, including ClickHouse and the sub-charts (MongoDB, Langfuse web/worker/postgresql/redis/s3, nfs-server, and their optional pods). Recommended way to pin a release to a tenant's nodes. A sub-chart's own `nodeSelector` **replaces** it rather than merging. See [Pod Scheduling](#pod-scheduling--nodeselector--tolerations). ClickHouse does not deploy Keeper |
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

### Customizing pods: `extra*` values and customer-owned fields

Every workload this chart renders can be customized from your own values file, with no post-render patching.
Two kinds of value are involved, and the name tells you which.

**`extra*` values add to what the chart already renders.** The chart's own entries (its init containers,
volumes, mounts and environment) always render first and are never altered. Yours are appended after them,
so a chart upgrade can change the chart's entries without touching yours.

| Value | Appended to | Components |
|---|---|---|
| `extraInitContainers` | the pod's init containers | every Deployment and StatefulSet |
| `extraVolumes` | the pod's volumes | every Deployment and StatefulSet |
| `extraVolumeMounts` | the main application container's mounts | every Deployment and StatefulSet |
| `extraEnv` | the main container's environment | backend, duploAgent, helpdeskMcp, coreMcp, collector, langfuseProxy, qdrant, installer |

**Plain names are yours to set and replace the chart's default.** These are `priorityClassName`, `nodeSelector`,
`tolerations`, `affinity`, `podSecurityContext`, `securityContext` and `resources`.
xterm and ClickHouse set their security contexts in the chart and expose no `podSecurityContext` or
`securityContext` value. `priorityClassName` is empty by default (the pod gets the cluster's default priority). It
is also available on the `firstRunSetup`, `bedrockSubscription` and `mongodbBackup` Jobs, the ClickHouse Bitnami
import Job (it shares `clickhouse.priorityClassName`) and the `upgrader.bootstrap` hook Job. Set
`global.priorityClassName` to give every pod and Job the same class; a component's own `priorityClassName` wins
over it. For self-hosted MongoDB the extra values and `priorityClassName` live under `mongodb.selfHosted`, and
`priorityClassName` there also covers the Bitnami migration Job.

Everything is off by default: with none of these values set, the rendered manifests are identical to a chart
without them.

Where a component has its own values key, set the value there. For example, to trust an internal CA on the
frontend, which `global.customCA` does not cover, and run it at a mandatory priority class:

```yaml
frontend:
  priorityClassName: best-effort-tier
  extraVolumes:
    - name: corp-ca
      configMap:
        name: corp-ca
  extraVolumeMounts:
    - name: corp-ca
      mountPath: /etc/ssl/corp
      readOnly: true
```

`global.customCA` stays the supported way to trust an extra CA. It builds one combined bundle and sets the
right variable for each runtime. The `extra*` values are for anything it doesn't cover, such as another
component or another layout, and you take on the runtime-specific details there.

The init containers, volumes and mounts you add are not validated by the chart. Names must not collide with
the chart's own (for example `custom-ca-bundle`, `custom-ca-source`), and extras on a component are not applied to
its sidecars, only to the main container.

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
`Administrator` is let in (`langfuseProxy.allowedRoles`; a values file that still sets `ALLOWED_ROLES` under `langfuseProxy.extraEnv` should move it there; until it does the container gets two `ALLOWED_ROLES` entries and the `extraEnv` one wins, since it renders last). When `portalHost` is empty it falls back to `config.authFrontendBaseUrl`, the DuploCloud AI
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
default. `duploAgent.dind.egress.enabled` (opt-in, default `false`) seals it:

- An initContainer copies `/opt/cca-dind/` (the start script and a static `egress-helper`) out of
  the agent image into an `emptyDir` only dind mounts, and dind runs that start script instead of
  `dockerd` directly. dockerd runs in its own network namespace with only `lo`; every container's
  TCP and DNS go through the agent's egress proxy, which applies the ticket's own allow/deny lists
  (the same ones Bash gets). Pulls go through it too. The proxy follows the same Global toggle as
  Bash (Admin → Agent Policies → Network Egress, seeded from `bootstrap.networkEgress.enabled`):
  off, containers reach any host on any port; the per-ticket Docker API checks below apply either
  way, since they are tenant isolation rather than egress.
- The agent (`CCA_DIND_EGRESS=1`) runs `cca-dockerproxy`, which serves one checked Docker API
  socket per ticket under `/run/cca-docker`. Each turn gets `DOCKER_HOST` pointed at its own
  ticket's socket, so there is no container-wide `DOCKER_HOST`. A ticket sees only its own
  containers, networks and volumes, binds only its own dirs, and cannot run privileged containers,
  add devices or capabilities, or join host namespaces.
- `/run/egress` and `/run/cca-docker` are `emptyDir`s shared by both containers at the same
  paths; `/run/cca-dind-state` is agent-only, with `CCA_DIND_CTL_DIR` (control sockets, policy
  state) at `/run/cca-dind-state/ctl` under it. The paths are fixed — the start script expects
  them.

With `dind.egress.enabled=false` (the default) the chart renders the shared-daemon layout: one
daemon on `DOCKER_HOST=unix:///var/run/dind/docker.sock`, outside the allowlist, and `NOTES` warns
about it. Turn `dind.egress` on per deployment once the agent image ships `/opt/cca-dind`, starting
with `dind.egress.apiMode=audit`.

Requirements and caveats:

- **Privileged.** The `dind` sidecar runs `privileged: true`. The cluster's PodSecurity must permit
  privileged containers in the agent's namespace.
- **Agent image.** The `duplo-agent` image must ship the `docker` **client**, and for
  `dind.egress` also `/opt/cca-dind/`. An older
  image fails the `cca-dind-tools` init with a message saying so.
- **Classic `docker build`, `tag` and `push` only.** With `dind.egress` on, `cca-dockerproxy`
  allows classic builds, tags, pushes, `rmi` and ticket-scoped prunes, in `audit` as in `enforce`.
  BuildKit and `/build/prune` stay refused. Every build is forced `--pull --no-cache`, so a
  local-only `FROM` fails and nothing is reused from another ticket's cache. Build steps and
  pushes run outside any ticket network and are held to the floor + global allowlist (no
  workspace layer, no derived hosts). A ticket tags, pushes and removes only images it built.
  A push reaches any allowed registry host: the list bounds hosts, not accounts, so allow exact
  registry hosts (`<account>.dkr.ecr.<region>.amazonaws.com`) to narrow it. A registry on a port
  outside the agent's `CCA_DIND_EGRESS_PORTS` (default `443,80,6443`) is refused.
- **Rollout.** Start a deployment whose docker usage is not known yet on `dind.egress.apiMode=audit`,
  read the agent's `AUDIT`/`DENY` lines, then switch to `enforce`.
- **Storage.** `/var/lib/docker` is a node-local `emptyDir` (overlay2 cannot run on the EFS PVC) and
  is wiped on pod restart. Bind mounts (`docker run -v /data/tickets/…`) work because the sidecar
  mounts the same `efs` volume at the same paths as the agent container.
- **One daemon, per-ticket API.** All tickets share one dockerd. With `dind.egress` on, each
  ticket reaches it only through its own checked socket; with it off, every ticket's Bash drives
  the daemon directly, so `docker run -v /data/tickets:/x` reads other tickets' files and
  `docker ps`/`exec` reach their containers.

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
- **Docker works; with `dind.egress` on and egress enforced, the allowlist bounds it too.** The sandbox runs every Bash command in an
  *empty network namespace*, so a TCP `DOCKER_HOST` on the pod's `127.0.0.1` is unreachable from
  inside it. dind therefore listens on a unix socket in a shared `emptyDir`, which is reached
  through the filesystem, and the agent sets `allowAllUnixSockets` so the sandbox lets Bash open it.
  On Linux the sandbox cannot allow a single socket path, so this opens every unix socket visible
  to Bash. The daemon itself runs outside the sandbox: containers it starts, image pulls and
  pushes, and `RUN` steps in builds reach any host, and every ticket shares the one daemon and
  whatever it mounts — unless `dind.egress.enabled` (opt-in) seals the daemon, in which case
  containers, pulls and builds get the ticket's own allowlist whenever the Global toggle is on. With it off, the allowlist bounds the shell, not docker. Needs an
  agent image that sets `allowAllUnixSockets`; an older one fails every `docker` call with
  `permission denied while trying to connect to the Docker daemon socket`.
- **Seccomp must permit `pivot_root`, and `duploAgent.podSecurityContext` is empty on purpose.**
  `duploAgent.securityContext` sets `seccompProfile: type: Unconfined` explicitly, so a kubelet
  that defaults seccomp to `RuntimeDefault` does not break the Global toggle. Do **not** copy the
  backend's `seccompProfile: type: RuntimeDefault` onto the agent pod: that blocks `pivot_root`,
  and every sandboxed Bash command then fails before it runs with `bwrap: pivot_root: Operation
  not permitted`, which reads as a broken allowlist rather than a seccomp denial. `SYS_ADMIN` and
  `NET_ADMIN` are still required, and are already in `duploAgent.securityContext`.
- **AppArmor on GKE and AKS, and user namespaces on Ubuntu 24.04.** GKE and AKS nodes run AppArmor, and
  containerd's default profile denies the sandbox's mounts whatever capabilities the container holds: every
  Bash command a ticket runs fails with `bwrap: Failed to make / slave: Permission denied`. So
  `duploAgent.securityContext` sets `appArmorProfile.type: Unconfined` by default. It changes nothing on
  Amazon Linux 2023 and Bottlerocket EKS nodes, which don't run AppArmor. The field needs Kubernetes 1.30. An
  older cluster does not know the field, so there set `duploAgent.securityContext.appArmorProfile: null` and
  add `container.apparmor.security.beta.kubernetes.io/duplo-agent: unconfined` to `duploAgent.podAnnotations`
  instead. To keep the node's default profile on any cluster, set only
  `duploAgent.securityContext.appArmorProfile: null`. Separately, Ubuntu 24.04 nodes deny unprivileged
  user namespaces through `kernel.apparmor_restrict_unprivileged_userns=1` (`bwrap: setting up uid map:
  Permission denied`), which no pod setting lifts; run AKS on Azure Linux 3. See [Azure (AKS)](#azure-aks).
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

## XTerm without privileged mode

The xterm server runs every operator shell in bubblewrap, which creates a user namespace and mounts a fresh `/proc` for
the shell's PID namespace. The pod runs user-namespaced (`hostUsers: false`), so the kernel allows both without
privileges: the container runs as uid 1001 with all capabilities dropped and no privilege escalation, its ids map to an
unprivileged host range, and its `/proc` is unmasked (`procMount: Unmasked`, which Kubernetes only accepts for
user-namespaced pods). The seccomp profile is `Unconfined`, because `RuntimeDefault` refuses the user namespace.
`.github/workflows/xterm-sandbox.yml` runs the sandbox under each setting in kind.

Cluster requirements:

- Kubernetes 1.33 or newer, where `UserNamespacesSupport` and `ProcMountType` are on by default (GA and locked on
  from 1.36).
- containerd 2.0+ with runc 1.2+ (or CRI-O 1.25+), and Linux 6.3+ on the nodes, for idmapped mounts on tmpfs.
  EKS-optimized Amazon Linux 2023 AMIs for Kubernetes 1.33 and newer meet this (containerd 2.2, runc 1.3, kernel
  6.12 or 6.18); the AL2023 AMIs for 1.31 and 1.32 ship kernel 6.1 and do not.
- An xterm image that runs as uid 1001 and owns `/data` (the image's `USER xterm`).

Every install with a reported cluster version runs 1.34 or newer (108 installs on 2026-09-17: 40 on 1.34, 61 on
1.35, 7 on 1.36), so the default fits the fleet. On a cluster that cannot run user-namespaced pods, set
`xterm.privileged=true` to restore `privileged: true`.

## Self-hosted MongoDB

The Bitnami MongoDB sub-chart is opt-in. The chart-managed self-hosted StatefulSet is the default, and it runs the hardened MongoDB 8.0 images (Docker Hardened Images, mirrored to `quay.io/duplocloud/dhi-mongodb:8.0-debian13` and `:8.0-debian13-compat`, decisions in `docs/mongodb-hardened-base.md`). To select that default explicitly:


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
swaps the secret key when self-hosted is on. The self-hosted provider dumps from its tools
image, which requires amd64 nodes when `hardened` is on, unless `mongodbBackup.image` pins
another image.
The backup PVC (`<release>-mongodb-mongodump`) name is stable across a provider
switch and defaults to `helm.sh/resource-policy: keep`.

**Bitnami → self-hosted migration** (automatic on upgrade, non-destructive):

A release that still runs the Bitnami sub-chart moves on its next `helm upgrade` to a chart version with the
self-hosted default, with no value change:

1. A pre-upgrade hook creates the self-hosted StatefulSet's data claim (`data-[release]-mongodb-selfhosted-0`), and a
   hook Job (`[release]-helpdesk-mongodb-migrate-dump`) dumps the running Bitnami server onto it, at
   `helpdesk-migration/bitnami.archive.gz`. The Job runs with the self-hosted pod's scheduling, since on a
   `WaitForFirstConsumer` storage class its zone becomes the volume's zone.
2. The self-hosted StatefulSet starts on that claim. Its bootstrap creates the root user, restores the dump (excluding
   `admin`, `config` and `local`) and only then lets mongod serve, so the backend never connects to an empty database.
   It deletes the dump afterwards.
3. The root password carries over from the Bitnami Secret, and `<release>-mongodb` keeps the `mongodb-root-password`
   key, which tooling that manages the release reads before every run. A `<release>-mongodb` Service points at the self-hosted
   pod too, so a connection string kept in `secrets.existingSecret` still resolves.
4. The Bitnami data volume stays (`mongodb.persistence.resourcePolicy: keep`), so a rollback is the reverse flip.
   Delete it by hand once the new server is verified.

The dump never leaves the data volume, so a later upgrade renders the same StatefulSet whether or not the restore has
finished, and the backup volume and its CronJob play no part. Writes the backend makes
between the dump and its own restart are not carried over, so run the upgrade in a quiet window. A 7.0 dump restores
into 8.0, which starts at feature compatibility version 8.0, so there is nothing to raise afterwards.

What to plan for around the move:

- **Writes.** The dump is one `mongodump` of the live server with no write freeze, so a write that lands after it is not
  in the restore. The dump is a pre-upgrade hook, which Helm runs before it applies the upgrade's other changes, so
  `backend.replicaCount=0` on the move upgrade itself comes too late. For a window with no loss, first run an upgrade
  that stays on Bitnami (`mongodb.enabled=true`, `mongodb.selfHosted.enabled=false`) with `backend.replicaCount=0`,
  `backend.hpa.enabled=false` and `collector.replicaCount=0`, which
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
- **A shell on the server.** The hardened server image is bare `mongod`, with no shell and no `mongosh`, so
  `kubectl exec` into the MongoDB pod finds nothing to run. A runbook that needs `mongosh` or the database tools runs
  them from the tools image (`mongodb.selfHosted.hardenedImage.toolsTag`, which carries `mongosh`, bash and the tools)
  in a one-off pod that connects to the `<release>-mongodb-selfhosted` Service. The root credentials are in the Secret
  of the same name. The image runs as uid 999 and needs `HOME=/tmp`, since its root filesystem is read-only:

  ```shell
  PW=$(kubectl -n <ns> get secret <release>-mongodb-selfhosted -o jsonpath='{.data.MONGO_INITDB_ROOT_PASSWORD}' | base64 -d)
  kubectl -n <ns> run mongo-shell --rm -it --restart=Never --env=HOME=/tmp \
    --image=quay.io/duplocloud/dhi-mongodb:8.0-debian13-compat-a51179ea3527 \
    --overrides='{"spec":{"securityContext":{"runAsUser":999,"runAsGroup":999,"runAsNonRoot":true}}}' \
    --command -- mongosh "mongodb://<rootUser>:$PW@<release>-mongodb-selfhosted:27017/?authSource=admin"
  ```

The hook Job fails the upgrade, with Bitnami still serving and nothing moved, in two cases. Each one names the claim
to delete before the upgrade is run again:

- **Not enough room.** After the dump, the Job needs three times the archive's size free on the claim for the
  restore, and deletes the archive when it falls short. Delete the claim, raise `mongodb.persistence.size`, then rerun.
- **A second move after a rollback.** The claim still holds the earlier move's copy, and serving it would drop every
  write Bitnami took since. Delete the claim so the dump lands on an empty volume, then rerun. Or set
  `mongodb.selfHosted.overwriteConflictingDatabaseOnMigrate=true` to overwrite that database and dump the live Bitnami
  server, and clear the value after the upgrade. Left set, the next upgrade after a rollback wipes the volume without
  asking again.

The claim carries `helm.sh/resource-policy: keep` and an empty hook delete policy, so no Helm upgrade, rollback or
uninstall deletes it, and a later upgrade's hook creates it only when no claim of that name exists. A restore that is
interrupted part way restarts by itself. The marker file it left makes the next start clear the volume, all but the
dump, and restore again.

The kept Bitnami volume (`datadir-[release]-mongodb-0` for a StatefulSet install, `[release]-mongodb` for a
Deployment install) is removed with `kubectl delete pvc` once the rollback window has passed.

A release upgraded from a chart that wrote the dump onto the backup volume, while its pod has not restored that dump
yet, keeps mounting the backup volume (`mongodbBackup.enabled` stays required) and the
`duplocloud.net/mongodb-restore-pending` annotation until the pod is ready. Its restored dump is renamed
`*.restored-[time].gz` there, and nothing prunes it.

The move needs a cluster lookup, so `helm template | kubectl apply` and other client-side renders skip it: they
would start the self-hosted server empty, next to the kept Bitnami volume. Set `mongodb.selfHosted.migrateFromBitnami:
false` to move the data by hand instead (dump, flip, `mongorestore`, as `docs/mongodb-hardened-base.md` describes).

The `migrate` job in `.github/workflows/mongodb-install.yml` runs this move on kind, with a plain `helm upgrade`, on
every PR that touches the MongoDB templates.

**Credential rotation caveat** (self-hosted mode): `mongodb.auth.*` is
effectively write-once — the bootstrap init container creates the root user only
when `/data/db` is empty. Rotate by running `db.changeUserPassword()` on the
server first, then `helm upgrade` with the new value.


## Backend active/standby across two clusters

The backend can run as an active/standby pair: one install of this chart in each of two clusters, both using the
same MongoDB and the same file store. Exactly one backend serves at a time. The other starts nothing but a small
listener that answers health checks, and takes over when the active one stops. This is disaster recovery across
clusters, not scaling.

| Key | Default | Description |
|-----|---------|-------------|
| `backend.activeStandby.enabled` | `false` | Run this install's backend as one half of an active/standby pair. Needs a backend image that supports it |

Set it in **both** installs, with these also in place:

- **A MongoDB both clusters reach.** `mongodb.enabled=false`, `mongodb.selfHosted.enabled=false`, and the shared
  database in `secrets.mongoDbConnectionString` (or the `MongoDB__ConnectionString` key of `secrets.existingSecret`).
  An in-cluster MongoDB belongs to one cluster and cannot be shared; the render fails if one is enabled.
- **The same file store, version, secrets and public address** in both installs. The file store has to be one
  that both clusters mount; a store that exists in one region only does not qualify.
- **`firstRunSetup.enabled=false` in the second install.** The first-run hook calls this install's own backend,
  which is a standby there, so the hook would fail and with it the install. The shared database is already seeded
  by the first install.

### When the backend runs lease-gated

The chart sets `HighAvailability__Enabled=true` on the backend, so that only the pod holding the lease serves, in
two cases:

- `backend.activeStandby.enabled=true`, or
- this install can run more than one backend pod: `backend.replicaCount` above 1, or `backend.hpa.enabled=true`.

The second case needs no flag. Several backend pods on one database and one file store must not all serve, so the
chart gates them by itself. Extra replicas are standbys that take over when the active pod fails; they do not add
capacity, and an HPA only adds standbys.

### What changes

| | One pod, flag off | Flag on, one pod per install | More than one pod in the install |
|---|---|---|---|
| Backend env | unchanged | `HighAvailability__Enabled=true` | `HighAvailability__Enabled=true` |
| ALB health check and GKE `HealthCheckPolicy` path | `/healthz` | `/readyz` | `/readyz` |
| Pod readiness probe | `/healthz` | `/healthz` | `/readyz` |
| Pod liveness and startup probes | `/healthz` | `/healthz` | `/healthz` |
| Rollout `maxUnavailable` | `0` | `0` | `100%` |

Only the active backend answers 200 on `/readyz`; a standby answers 503 there and 200 on `/healthz`.

- **One pod per install.** Readiness stays on `/healthz`, so the standby in the second cluster is Ready and
  `helm upgrade --wait` and rollouts complete there. Which cluster users reach is decided by the load balancer in
  front of both clusters. The chart does not create it. Point its health check at
  **`https://<cluster address>/v1/aistudio/readyz`**. Through the ingress, plain `/readyz` reaches the frontend, not
  the backend, and would report both clusters healthy.
- **More than one pod in the install.** The Service has to send in-cluster calls to the active pod only, so
  readiness moves to `/readyz`. The standbys are then never Ready: the Deployment shows `1/2` for as long as it runs,
  and tools that wait for every replica (Argo CD health, `kubectl rollout status`) may report it as still progressing.
  A rollout replaces all backend pods at once, because new pods cannot become Ready while the old active one holds
  the lease.

Either way an upgrade makes the service unavailable for one backend start.

### Operating notes

- **Upgrade the standby cluster first, then the active one.** When the active backend stops for its upgrade, any
  standby may take the lease, including the one in the other cluster. If that one is still on the old version, the
  old version becomes active.
- **No preferred cluster.** Whichever backend takes the lease first is active, and it stays active until it stops.
  After a failover the active backend may be in a different region from the database's primary. Use the takeover
  route below to move it back.
- **`helm upgrade --wait` is a weaker check in these modes.** A standby is Ready (one pod per install), or the
  rollout is allowed to have every pod unavailable (several pods), so the wait returns before the new backend
  serves. Confirm with `/v1/aistudio/readyz` after an upgrade.
- **Other workloads run in both clusters.** The agents, the collector and the integration services are not
  lease-gated by this chart.

### Ordering a takeover from the standby

A standby takes over by itself when the active backend stops, or after about 30 seconds when it disappears. To move
the active role to the standby while the other backend is still running, order it on the standby pod. The route has
no credential check. It answers only direct callers on the pod's own loopback interface, which is what a
port-forward is, and refuses anything relayed by a proxy or an ingress:

```bash
kubectl port-forward deploy/<release>-backend 60021:60021 &
curl -s localhost:60021/v1/aistudio/ha/status            # who holds the lease
curl -s -X POST localhost:60021/v1/aistudio/ha/takeover  # 202: this backend now holds the lease
```

The standby waits about 25 seconds before it starts, so the previous active backend has stopped first; that one
exits when it sees it lost the lease and comes back as the standby. A second call answers 409. A 503 means the
write to the database was not confirmed: check `ha/status` to see who holds the lease. The route does not exist on the active backend.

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

To pin a release to one tenant's nodes, set **`global.nodeSelector`**. Helm sub-charts cannot read the parent's top-level `nodeSelector`, only `global`, so `global.nodeSelector` is the one key every pod inherits. That covers this chart's own pods, including ClickHouse, the MongoDB sub-chart, and the Langfuse sub-chart:

```yaml
global:
  nodeSelector:
    kubernetes.io/os: linux
    tenantname: duploservices-<tenant>
```

Sub-chart pods include each sub-chart's optional pods: MongoDB's arbiter, hidden member and backup
CronJob, and Langfuse's postgresql read replicas and backup CronJob, valkey replicas and minio
provisioning Job.

> ⚠️ **A sub-chart `nodeSelector` replaces `global.nodeSelector`. It does not add to it, and `clickhouse.nodeSelector` does the same.** Pods in this chart otherwise merge their selectors: per-component, then top-level, then `global`, with the more specific one winning on a shared key. For MongoDB, Langfuse, and ClickHouse the default *is* `global.nodeSelector`, and any explicit value, `{}` included, takes its place:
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
- `langfuse-stack.postgresql.passwordUpdateJob`, which has no `nodeSelector` setting at all; leave
  it disabled on a pinned release.

`clickhouse.keeper.enabled` fails the render whenever ClickHouse is enabled, pinned or not. This chart runs one ClickHouse server and does not deploy Keeper.

A `null` `global.nodeSelector` (`nodeSelector: ~`) means "nothing pinned", the same as `{}`.

A sub-chart `nodeSelector` given as a template string is checked the way the sub-chart renders it, against
that sub-chart's own values, so `{{ toYaml .Values.primary.extraNodeLabels }}`-style values work.

> ⚠️ **Tolerations are duplicated across sub-charts — keep them in sync.**
> Helm sub-charts do **not** inherit parent values, so `mongodb.tolerations`,
> `nfs-server.tolerations` and `clickhouse.tolerations` are separate lists from the top-level
> `tolerations`. The chart defaults keep them identical through a YAML anchor at the top of
> `values.yaml`, aliased on each sub-chart, so editing the default in one place updates everything.
>
> **If you override `tolerations` in your own values file**, the anchor does not span files
> — you must set the same list on `mongodb.tolerations`, `nfs-server.tolerations` and
> `clickhouse.tolerations` too (ClickHouse is on by default), or those pods will stay `Pending`
> on tainted nodes. A `helm install/upgrade` prints a loud **TOLERATION DRIFT DETECTED**
> warning (see `NOTES.txt`) whenever an override has diverged.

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
clickhouse:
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

The backup CronJob therefore has its **own** image, `mongodbBackup.image`. Left empty, a Bitnami release uses the multi-arch MongoDB Inc build (`quay.io/duplocloud/mongodb:7.0.14-p1`, linux/amd64 and linux/arm64). It ships `mongodump` and the CronJob overrides the image entrypoint.

In self-hosted mode the job runs the provider's tools image (same major version as the
server). On the hardened images that build is linux/amd64 only, like the server, and the job
carries the same amd64 node requirement. Setting any of `mongodbBackup.image.registry`,
`repository` or `tag` pins the job to that image instead, with the unset fields taken from the
multi-arch build:

```yaml
mongodbBackup:
  image:
    tag: 7.0.14   # quay.io/duplocloud/mongodb:7.0.14, on any architecture
```

To pin a Bitnami release's job back to the sub-chart image instead, unset the block:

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

---

## License

The files in this repository are licensed under the [Apache License 2.0](LICENSE). The DuploCloud container images the
chart deploys are not: they are licensed under the DuploCloud Terms of Service, which you accept in the DuploCloud
console when you get the license token the chart requires (published at
<https://duplocloud.com/legal/terms-of-service/>). Third-party charts and images keep their own licenses. See
[TERMS.md](TERMS.md), [NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for the full breakdown and [PRIVACY.md](PRIVACY.md)
for what the deployment sends to DuploCloud.
