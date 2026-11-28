# First-run setup on Azure and GCP

Ticket: [DUPLOAI-5822](https://app.clickup.com/t/8655600/DUPLOAI-5822). Follows
`2026-11-25-first-run-setup-design.md` (AWS, done: chart PR duplo-ai-helm#17, Terraform PR duplo-ai-aws-terraform#14
merged). Repos: `duplo-ai-helm` (this chart), `duplo-ai-azure-terraform`, `duplo-ai-gcp-terraform`.

## Intent

Same end state as AWS, on the other two clouds: a user deploys DuploCloud AI with the cloud's Terraform, logs in to
the new portal, and can immediately create a ticket in a workspace and have the agent answer it. The LLM is a real
**LLM Provider** record (visible and editable under AI Admin) that signs in without a stored key, the way the AWS one
uses an IAM role.

## Goals

- After `tofu apply` (platform, then app) on Azure or GCP, with no further steps, the admin logs in, sees the starter
  workspace, creates a ticket with a model already selected, and the agent answers through the cloud's own Claude
  offering (Azure AI Foundry / Vertex AI).
- The provider is keyless: Azure `azurefoundry` in `managedIdentity` mode, GCP `gcpvertex` in `workloadIdentity` mode.
- Everything else (token, Job, agent, mapping, persona, workspace, idempotency, never failing the release) is the AWS
  behaviour, unchanged.

## Non-goals

- Changing the backend. Both provider types and their keyless modes exist on backend `dev`
  (`LlmProviderContextService.BuildAzureFoundryAsync` / `BuildGcpVertexAsync`, `AzureStsHelper`, `GcpStsHelper`).
- Removing today's agent-level access: the Azure agent's static Foundry key (`azure_base_url` / `azure_api_key`) and
  the GCP agent's own GSA keep working as fallbacks.
- Upgrades of existing installs (as on AWS, setup runs on fresh installs only).
- Cloud scopes for the workspace (skipped, as on AWS).

## Anti-goals

- No long-lived key or secret created or stored to make the LLM work.
- A setup failure never fails the install (unchanged).

## Approaches (decided)

**Azure — the user chose: try C, fall back to A; and a new prospect must never get stuck.** Most prospects run
these Terraform repos through the console's cloud-deployment agent and never read the README, and a brand-new
subscription may not be allowed to deploy Anthropic models. Terraform cannot try a resource and carry on if it fails,
so creating the Claude deployments in Terraform would fail the whole apply on such a subscription. Decided split:
**Terraform creates what always succeeds; the setup Job creates the Claude deployments best-effort.**
- **C (first, as amended): Terraform creates the Foundry resource; the Job creates the Claude deployments.** An `AIServices` Cognitive
  Services account with a custom subdomain, plus one `GlobalStandard` deployment per Claude model (format
  `Anthropic`). Confirmed available through the API in `eastus2`, `westus3`, `swedencentral`. Unknown until tried:
  whether the subscription is allowed to deploy Anthropic models (Marketplace terms / offer eligibility).
- **A (fallback): the user brings the Foundry resource** (today's README prerequisite); Terraform takes its resource
  id and endpoint and only wires keyless access to it.
- In both, Terraform gives the backend a user-assigned managed identity (AKS workload identity) with a data-plane role
  on the Foundry account, and setup creates an `azurefoundry` provider with `{baseUrl, clientId}` (no secret →
  `managedIdentity`).
- Rejected: B, an `apiKey`-mode provider from the existing `azure_api_key` (stores a long-lived key in the backend).

**GCP — one sensible way:** a dedicated Vertex service account that the backend impersonates (mirrors the AWS LLM
role). The GCP Terraform already runs the backend as its own GSA through GKE workload identity, with impersonation
of listed service accounts (`backend_impersonate_service_accounts`), and already enables `aiplatform` and
`iamcredentials`. Reusing the agent's GSA as the impersonation target was considered and rejected: it couples the
LLM provider to the agent's identity and widens what the backend can act as.

## Design

### Chart (`duplo-ai-helm`)

**Values:** the `firstRunSetup.llm` block gains a provider choice. Exactly one provider block may be set; a render
`fail` if more than one is.

```yaml
firstRunSetup:
  llm:
    bedrock:      { iamRoleArn: '', region: '' }                 # unchanged
    azureFoundry: { baseUrl: '', clientId: '' }                  # new
    gcpVertex:    { projectId: '', region: 'global', serviceAccount: '' }   # new
    models: []    # empty → the provider's defaults below
```

- Provider defaults for `models` (each `{id, displayName}`; first is the default model):
  - bedrock: today's list (Sonnet 5.5, Opus 5.5, Haiku 4.5) with the region prefix.
  - gcpVertex: `claude-sonnet-4-6`, `claude-opus-4-8`, `claude-haiku-4-5@20251001` (the backend's own GCP seed list;
    all three answered in `ai-sandbox-gcp` on 2026-11-28; `claude-sonnet-5-5` / `claude-opus-5-5` returned 404 there).
  - azureFoundry: no defaults; the ids are **deployment names**, which only Terraform knows, so Terraform always
    passes `models`. Empty → LLM steps skipped and logged.
  - Builder's call (changes the existing values shape): today `models` has a non-empty default (the Bedrock list).
    It becomes empty with per-provider defaults in a helper, so a GCP/Azure install doesn't inherit Bedrock ids.
- **Backend pod labels:** new `backend.podLabels` (merged into the pod template's labels, like `podAnnotations`).
  Needed for AKS workload identity: `azure.workload.identity/use: "true"` on the pod plus the existing
  `backend.serviceAccount.annotations` `azure.workload.identity/client-id`. The README's Azure example (which today
  shows only the annotation) gains the label.
- Job env: `LLM_PROVIDER` (`bedrock|azurefoundry|gcpvertex|""`) plus that provider's fields, and `MODELS_JSON`.

**Script (`files/first-run-setup/setup.py`):** `ensure_llm_scope` becomes per provider. Same names as AWS
(provider named after the type, credential `default`, scope `<type>-default`), same find-else-create rules.
- `azurefoundry`: provider `{categoryId: llm, type: azurefoundry}`; credential `dataEx` `{baseUrl, clientId}`.
- `gcpvertex`: provider `{categoryId: llm, type: gcpvertex, accountId: <projectId>}` (the backend reads the project
  from the provider's `AccountId`, not `dataEx`); credential `dataEx` `{cloudRoleToAssume: <serviceAccount>,
  region}`.
- Models are registered with `providerType` = the provider type. Mapping, persona, workspace steps unchanged.
- **Azure deployments (new step, before the provider):** when `AZURE_FOUNDRY_DEPLOY` lists models, the Job gets an
  ARM token through AKS workload identity using only the standard library (read `AZURE_FEDERATED_TOKEN_FILE`,
  exchange it at `AZURE_AUTHORITY_HOST`/`<tenant>/oauth2/v2.0/token` for `https://management.azure.com/.default`) and
  PUTs each missing deployment on the account (`Microsoft.CognitiveServices/accounts/deployments`). Existing
  deployments are left alone. If Azure refuses (offer/Marketplace eligibility, quota), the Job logs one clear line —
  Anthropic models are not available to this subscription, what to do (enable them, or set `foundry.mode`), and the
  Azure error — and skips the LLM provider, models and mapping; agent, persona and workspace are still created and
  the install still succeeds. Only the deployments that exist become models. For this the Job runs as the backend's
  service account with the `azure.workload.identity/use` pod label (Azure only).
- **GCP preflight (new step, before the provider):** the Job sends one tiny Vertex request
  (`max_tokens: 1`) to the default model, as the Vertex SA (GKE metadata token for the backend GSA, then IAM
  Credentials `generateAccessToken` for the Vertex SA; standard library only; the Job runs as the backend's service
  account on GCP). If Claude is not enabled in Model Garden for the project, it logs one clear line (enable Claude
  in Vertex Model Garden for project X, then re-run) and skips the LLM steps rather than seed a provider that cannot
  work.
- Exact payload field names are checked against backend `dev` (`Provider`, `Credential`, `LlmModel` contracts) at
  implementation; the fake backend in `test_setup.py` gains a test per provider.

### Azure Terraform (`duplo-ai-azure-terraform`, `modules/helpdesk`, app root)

- **Backend identity:** `azurerm_user_assigned_identity` `<name>-helpdesk-backend`, an
  `azurerm_federated_identity_credential` (issuer = the AKS OIDC issuer URL from platform outputs, subject
  `system:serviceaccount:<namespace>:<backend service account>`, audience `api://AzureADTokenExchange`). Chart values:
  `backend.serviceAccount.annotations["azure.workload.identity/client-id"]` and
  `backend.podLabels["azure.workload.identity/use"] = "true"`.
- **Foundry, `helpdesk.values.foundry.mode`** (builder's call: nested under `helpdesk.values`, not a new top-level
  variable, because the console deployer checks the app root's top-level variables against a fixed contract —
  `duploai-agent-cloud-deployment` `docs/iac-contract.md`):
  - `create` (C, **the default**): `azurerm_cognitive_account` kind `AIServices`, custom subdomain, in
    `foundry.location` (default: the deployment region if it offers Claude, else `eastus2`). **No deployments in
    Terraform.** The wanted deployments (`foundry.models`, default `claude-sonnet-4-6`, the newest Opus the region
    lists, `claude-haiku-4-5`; format `Anthropic`, SKU `GlobalStandard`, named after the model) are passed to the
    chart, and the setup Job creates them (below).
  - `existing` (A): `foundry.resource_id`, `foundry.base_url`, `foundry.deployments` given by the user.
  - `none`: no provider seeded (today's behaviour; the agent's static key still works).
- **Roles** for the backend identity on the Foundry account: a data-plane role for the Anthropic
  `/anthropic/v1/messages` calls (`Cognitive Services User`, or `Azure AI User`; builder confirms the minimal one), and
  `Cognitive Services Contributor` so the Job can create deployments on that one account (scoped to the account only).
  In `existing` mode only the data-plane role, and the Job creates no deployments.
- **Chart values:** `firstRunSetup.llm.azureFoundry.{baseUrl: https://<subdomain>.services.ai.azure.com/anthropic,
  clientId}` and `firstRunSetup.llm.models` = the deployment names; `firstRunSetup.activeDeadlineSeconds: 840` (as
  AWS, under the 900 s `helm_release` timeout).
- Outputs: the identity client id, the Foundry endpoint and deployment names. Tests in `app/tests/modes.tftest.hcl`.

### GCP Terraform (`duplo-ai-gcp-terraform`, `modules/helpdesk`)

- **New SA** `<name>-llm-vertex` with `roles/aiplatform.user` on the project.
- **Impersonation:** the backend GSA gets `roles/iam.serviceAccountTokenCreator` on that SA (always, independent of
  the user's `backend_impersonate_service_accounts` list).
- **Chart values:** `firstRunSetup.llm.gcpVertex.{projectId, region: global, serviceAccount: <sa email>}`,
  `firstRunSetup.activeDeadlineSeconds: 840`. Models: chart defaults.
- Outputs: the SA email. Tests in `app/tests/modes.tftest.hcl`.

### Both Terraform repos, and the console

- Pin a dev chart version from this branch for the test; bump the default `chart_version` after the chart release
  (same order as AWS).
- **Release to the console (decided: in this ticket):** tag a release of `duplo-ai-azure-terraform`,
  `duplo-ai-gcp-terraform` (and `duplo-ai-aws-terraform`, which now also carries first-run setup) after their chart
  bumps merge, then bump the pins in `duploai-agent-cloud-deployment` (`iac.json`) in a PR there. New inputs live
  under `helpdesk.values`, so the console's IaC contract (fixed top-level variables) is unchanged.
- README: the new resources, outputs and the one-time prerequisites (Azure: subscription allowed to deploy Claude;
  GCP: Claude enabled in Vertex Model Garden).

## Testing (end to end, by the builder)

| | Azure | GCP |
|---|---|---|
| Account | subscription `DuploCloud-QA03` (any is allowed) | project `ai-sandbox-gcp` |
| Host | `ab-azure.duploqa01.com` (console env 202) | `ab-gcp.duploqa01.com` (console env 203) |
| DNS | zone `duploqa01.com` is Route53 in AWS test21: Terraform DNS mode `external`; the builder creates the records from the `dns_records` output | same |
| License | issued 2026-11-28, read from the console at use time, passed by env only | same |

Test as a **brand-new prospect**: Azure in a fresh resource group with no Foundry resource or Claude deployment
created beforehand; GCP in `ai-sandbox-gcp` (Claude already enabled there), plus one forced run of the "not enabled"
path to check its message. Azure TLS for the test: a Let's Encrypt certificate for `ab-azure.duploqa01.com` issued
with DNS-01 against the Route53 zone (test21, admin role), passed to Terraform by env only; its key stays in the
scratchpad only while the stack exists and is deleted at teardown. (The Azure Terraform requires a PFX or Key Vault
certificate up front, and so does the cloud-deployment agent; a prospect without one is stuck before this feature.
Out of scope here; worth its own ticket.)

Per cloud: platform then app; Job log shows every step created; log in; workspace listed; Add Ticket preselects the
default model; a ticket is answered; backend log shows `Built llm_provider block type=<azurefoundry|gcpvertex>
authMode=<managedIdentity|workloadIdentity>`; the cloud's audit log shows the backend identity's token use
(Azure sign-in logs / GCP `GenerateAccessToken` on the Vertex SA); re-run the Job → only "exists". Azure tries C
first; if the Claude deployment is refused, record the error and switch to A with a manually created Foundry
resource. Leave both stacks up for the user; destroy on their word (and delete the Route53 records).

## Already confirmed

- The chart's pinned backend (`dev-1.2.2-ce58c4df5`) and agent (`dev-0.1.2-bc70b97`) images include the
  `azurefoundry` / `gcpvertex` provider code.
- The console deployer passes Azure credentials (`ARM_*`) to the app root, so the `azurerm` provider works there.
- The AKS module already enables the OIDC issuer and workload identity.
- `az` (DuploCloud-QA03) and `gcloud` (`ai-sandbox-gcp`, ADC quota project set) are signed in.

## Risks and open items (builder settles, says what it chose)

- **Azure workload identity in the backend:** `AzureStsHelper` uses `ManagedIdentityCredential(clientId)`. It must
  pick up the AKS token exchange (`AZURE_FEDERATED_TOKEN_FILE`) to work. If it does not, that is a backend change
  (use `WorkloadIdentityCredential` when the env is present); report it rather than fall back to a secret.
- **Azure Claude deployment eligibility:** if `DuploCloud-QA03` refuses, that exercises the "not available" path,
  and the keyless provider is then proven in a subscription that allows it (or with a Foundry resource the user
  points to: A).
- **TLS** on both test stacks with external DNS: follow each repo's existing certificate path.
- **Model availability** moves fast: defaults are what answered on 2026-11-28.
- Chart PR #17 is not merged yet; this work branches from it (`DUPLOAI-5822-azure-gcp`) and is re-based onto `dev` by
  merging once #17 lands.
