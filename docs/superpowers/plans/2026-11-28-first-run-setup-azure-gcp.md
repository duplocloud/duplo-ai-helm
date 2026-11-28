# First-run setup on Azure and GCP — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A fresh Azure or GCP install from the cloud's Terraform seeds a keyless LLM provider (Azure Foundry / Vertex)
so the admin's first ticket is answered, and a subscription/project without Claude access never fails the install.

**Architecture:** The chart's first-run setup Job (stdlib Python, `files/first-run-setup/setup.py`) gains two
provider types, an Azure "create Claude deployments" step and a GCP "Vertex preflight" step, both best-effort and run
as the backend's service account to get cloud tokens through workload identity. Each cloud's Terraform creates the
identity, the Foundry account (Azure) or Vertex service account (GCP), and passes them to the chart.

**Tech Stack:** Helm 3 templates, Python 3 stdlib (`urllib`, `json`), bash template tests, OpenTofu (`azurerm`,
`google`), `tofu test` with mock providers.

**Spec:** `docs/superpowers/specs/2026-11-28-first-run-setup-azure-gcp-design.md`

## Global Constraints

- No long-lived key or secret is created or stored for the LLM; providers are `azurefoundry` (`managedIdentity`:
  `{baseUrl, clientId}`, no secret) and `gcpvertex` (`workloadIdentity`: no `secretKey`).
- A setup failure never fails the install; the script exits 0 on every outcome it reaches (unchanged).
- Records that exist are never changed (unchanged); Azure deployments that exist are left alone.
- New Terraform inputs live under `helpdesk.values` (console IaC contract: fixed top-level variables).
- Names: provider named after its type, credential `default`, scope `<type>-default` (as Bedrock).
- GCP default models: `claude-sonnet-4-6`, `claude-opus-4-8`, `claude-haiku-4-5@20251001`; region `global`.
- Azure Foundry: account kind `AIServices`; deployments format `Anthropic`, SKU `GlobalStandard`, named after the
  model; `baseUrl` = `https://<subdomain>.services.ai.azure.com/anthropic`.
- `firstRunSetup.activeDeadlineSeconds: 840` from both Terraform repos (900 s `helm_release` timeout).
- Python stays stdlib-only; the Job image stays `duploAgent.image`.

## Review Focus

1. Azure refuses a Claude deployment (offer not eligible / quota): the Job logs one clear line naming the cause and
   the fix, skips provider+models+mapping, still creates agent, persona, workspace. (Task 3 test
   `test_azure_deploy_refused_skips_llm`.)
2. Some Azure deployments succeed and one is refused: only the created ones become models. (Task 3
   `test_azure_partial_deployments`.)
3. Claude not enabled in Vertex Model Garden (rawPredict 404/403): clear message, no provider seeded. (Task 4
   `test_vertex_not_enabled_skips_llm`.)
4. The Job pod has no workload-identity token (label/annotation missing, token file absent / metadata server
   unreachable): logged as a failed step, not a crash, LLM skipped. (Task 3 `test_azure_no_federated_token`, Task 4
   `test_vertex_no_metadata`.)
5. More than one provider block set in values: render fails with a clear message. (Task 1 template test.)

---

### Task 1: Chart values, helpers, backend pod labels, Job identity

**Files:**
- Modify: `values.yaml` (`firstRunSetup.llm`, `backend.podLabels`), `templates/_helpers.tpl`
  (`firstRunSetup.provider`, `firstRunSetup.models`), `templates/backend/deployment.yaml` (pod labels),
  `templates/first-run-setup/job.yaml` (env, serviceAccount, labels), `scripts/test-templates.sh`, `README.md`

**Interfaces:**
- Produces Job env: `LLM_PROVIDER` (`bedrock|azurefoundry|gcpvertex|""`); bedrock: `BEDROCK_ROLE_ARN`,
  `BEDROCK_REGION` (unchanged); azure: `AZURE_FOUNDRY_BASE_URL`, `AZURE_FOUNDRY_CLIENT_ID`,
  `AZURE_FOUNDRY_ACCOUNT_ID` (ARM resource id, may be empty), `AZURE_FOUNDRY_DEPLOY` (JSON
  `[{name, model, version, capacity}]`, may be `[]`); gcp: `GCP_PROJECT_ID`, `GCP_REGION`, `GCP_SERVICE_ACCOUNT`;
  plus `MODELS_JSON` `[{modelId, displayName}]`.
- Values:
  ```yaml
  firstRunSetup.llm:
    bedrock: {iamRoleArn: '', region: ''}
    azureFoundry: {baseUrl: '', clientId: '', accountId: '', deployments: []}   # deployments: [{name, model, version, capacity}]
    gcpVertex: {projectId: '', region: global, serviceAccount: ''}
    models: []
  backend.podLabels: {}
  ```
- Helper `duplo-ai-helpdesk.firstRunSetup.provider` → `bedrock` if `bedrock.iamRoleArn`, `azurefoundry` if
  `azureFoundry.baseUrl`, `gcpvertex` if `gcpVertex.projectId`, else ``; `fail "firstRunSetup.llm: set only one of
  bedrock, azureFoundry, gcpVertex"` when more than one.
- `firstRunSetup.models` with `models` empty: bedrock → today's three (region-prefixed); gcpvertex → the three GCP
  defaults; azurefoundry → one per `azureFoundry.deployments[].name` (displayName from the model).
- Job: for `azurefoundry` and `gcpvertex` set `serviceAccountName: {{ include "duplo-ai-helpdesk.serviceAccountName" . }}`
  and `automountServiceAccountToken: true`; for `azurefoundry` add pod label `azure.workload.identity/use: "true"`.
  Bedrock keeps today's pod spec (no SA token).

- [ ] **Step 1: Write the failing template tests** in `scripts/test-templates.sh` (new section "first-run setup:
  providers"): azure values render `LLM_PROVIDER` `azurefoundry`, the four AZURE_ env, the backend SA name and the
  WI label on the Job pod; gcp values render `gcpvertex`, the GCP env, `MODELS_JSON` containing
  `claude-haiku-4-5@20251001`, the SA name, no WI label; bedrock render has no `serviceAccountName` on the Job;
  `backend.podLabels.azure\.workload\.identity/use=true` appears on the backend pod template; two provider blocks →
  render fails with the message above; `models` default no longer contains `anthropic.` ids for gcp.
- [ ] **Step 2: Run** `bash scripts/test-templates.sh` → the new assertions FAIL.
- [ ] **Step 3: Implement** the values, helpers, deployment labels and Job changes above.
- [ ] **Step 4: Run** `bash scripts/test-templates.sh` (all pass) and `helm lint .`.
- [ ] **Step 5: README** "First-run setup": provider table rows for `azureFoundry.*`, `gcpVertex.*`,
  `backend.podLabels`; the Azure workload-identity example gains the pod label. Commit
  `feat: first-run setup values for Azure Foundry and Vertex (DUPLOAI-5822)`.

### Task 2: Script — `azurefoundry` and `gcpvertex` providers

**Files:** Modify `files/first-run-setup/setup.py`, `files/first-run-setup/test_setup.py`

**Interfaces:**
- Consumes Task 1 env.
- Produces `ensure_llm_scope(api, provider_type: str, provider_fields: dict, cred_data: dict) -> str` (scope id),
  replacing the Bedrock-only signature; `run()` builds the args per `LLM_PROVIDER`:
  - bedrock: `{}`, `{region, iamRoleArn}`
  - azurefoundry: `{}`, `{baseUrl, clientId}`
  - gcpvertex: `{"accountId": GCP_PROJECT_ID}`, `{cloudRoleToAssume: GCP_SERVICE_ACCOUNT, region: GCP_REGION}`
- `ensure_models(..., provider_type)` sets `providerType` to the provider type.
- Payload field names verified against backend `origin/dev` (`Provider.cs` `accountId`, `Credential`, `LlmModel`).

- [ ] **Step 1: Failing tests** `test_azure_provider_seeds` (provider type `azurefoundry`, credential dataEx
  exactly `{baseUrl, clientId}`, scope `azurefoundry-default`, models `providerType == "azurefoundry"`) and
  `test_gcp_provider_seeds` (provider `accountId == "proj-1"`, dataEx `{cloudRoleToAssume, region: "global"}`,
  scope `gcpvertex-default`). Existing Bedrock tests keep passing unchanged (set `LLM_PROVIDER=bedrock` in setUp).
- [ ] **Step 2: Run** `python3 -m unittest files/first-run-setup/test_setup.py -v` → 2 FAIL.
- [ ] **Step 3: Implement** the generalised `ensure_llm_scope`/`ensure_models` and the dispatch in `run()`; an
  unset/empty `LLM_PROVIDER` logs the skip line as today.
- [ ] **Step 4: Run** the tests → all pass. Commit `feat: first-run setup seeds Azure Foundry and Vertex providers`.

### Task 3: Script — Azure Claude deployments (best-effort)

**Files:** Modify `files/first-run-setup/setup.py`, `files/first-run-setup/test_setup.py`

**Interfaces:**
- `azure_arm_token(env, http) -> str`: reads `AZURE_FEDERATED_TOKEN_FILE`, POSTs
  `client_assertion_type=urn:ietf:params:oauth:client-assertion-type:jwt-bearer`, `client_assertion=<file>`,
  `client_id=AZURE_CLIENT_ID`, `grant_type=client_credentials`, `scope=https://management.azure.com/.default` to
  `{AZURE_AUTHORITY_HOST}{AZURE_TENANT_ID}/oauth2/v2.0/token` (env injected by the AKS webhook).
- `ensure_azure_deployments(env, deployments: list, http) -> list[str]` (names that exist after the call): GET
  `{ARM_ENDPOINT}{AZURE_FOUNDRY_ACCOUNT_ID}/deployments?api-version=2024-10-01`; PUT each missing
  `/deployments/{name}` with `{"sku": {"name": "GlobalStandard", "capacity": c}, "properties": {"model":
  {"format": "Anthropic", "name": model, "version": version}}}`; a refused PUT is logged with Azure's error code and
  message and skipped. `ARM_ENDPOINT` defaults to `https://management.azure.com` (env override for tests).
- In `run()` for azurefoundry with a non-empty `AZURE_FOUNDRY_DEPLOY`: run this step first; the models passed on are
  only the deployments that exist; none → log the "not available" line below and skip provider/models/mapping.
- Exact copy of the "not available" line: `Anthropic models are not available to this Azure subscription
  (<code>: <message>). Enable Claude for the subscription in Azure AI Foundry, or set
  helpdesk.values.foundry.mode to "existing" or "none"; the LLM provider was not created.`
- `http` is an injectable `urllib`-based caller so tests point it at the fake server.

- [ ] **Step 1: Failing tests** (fake server gains `/token` and an ARM `deployments` route with modes
  `refuse_all`, `refuse:<name>`): `test_azure_creates_missing_deployments` (2 PUTs, existing one untouched, models =
  3 names), `test_azure_deploy_refused_skips_llm` (no Providers/Models/ModelMappings, workspace still created, log
  contains "Anthropic models are not available"), `test_azure_partial_deployments` (models = the 2 created),
  `test_azure_no_federated_token` (token file missing → step FAILED, LLM skipped, exit 0).
- [ ] **Step 2: Run** the tests → 4 FAIL.
- [ ] **Step 3: Implement** `azure_arm_token`, `ensure_azure_deployments`, the `run()` wiring.
- [ ] **Step 4: Run** all tests → pass. Commit `feat: first-run setup creates Azure Claude deployments best-effort`.

### Task 4: Script — Vertex preflight

**Files:** Modify `files/first-run-setup/setup.py`, `files/first-run-setup/test_setup.py`

**Interfaces:**
- `gcp_vertex_token(env, http) -> str`: GET
  `{GCE_METADATA_HOST or http://metadata.google.internal}/computeMetadata/v1/instance/service-accounts/default/token`
  (`Metadata-Flavor: Google`), then POST
  `{IAM_CREDENTIALS_ENDPOINT or https://iamcredentials.googleapis.com}/v1/projects/-/serviceAccounts/{GCP_SERVICE_ACCOUNT}:generateAccessToken`
  `{"scope": ["https://www.googleapis.com/auth/cloud-platform"]}`.
- `vertex_preflight(env, model_id, http) -> None` (raises on failure): POST
  `{VERTEX_ENDPOINT or https://aiplatform.googleapis.com}/v1/projects/{GCP_PROJECT_ID}/locations/{GCP_REGION}/publishers/anthropic/models/{model_id}:rawPredict`
  with `{"anthropic_version": "vertex-2023-10-16", "max_tokens": 1, "messages": [{"role": "user", "content": "ping"}]}`.
- In `run()` for gcpvertex: preflight the default (first) model before the provider; on 403/404 log `Claude is not
  enabled in Vertex AI Model Garden for project <id> (<status>: <message>). Enable the Anthropic Claude models
  there, then re-run first-run setup; the LLM provider was not created.` and skip the LLM steps.

- [ ] **Step 1: Failing tests** (fake gains metadata, generateAccessToken, rawPredict routes):
  `test_vertex_preflight_ok_seeds` (provider created), `test_vertex_not_enabled_skips_llm` (rawPredict 404 → no
  provider, message logged, workspace created), `test_vertex_no_metadata` (metadata unreachable → FAILED, LLM
  skipped, exit 0).
- [ ] **Step 2: Run** → 3 FAIL. **Step 3: Implement.** **Step 4: Run** all tests and
  `bash scripts/test-templates.sh` → pass.
- [ ] **Step 5: Commit** `feat: first-run setup checks Vertex access before seeding`; push the branch so CI publishes
  `0.2.25-DUPLOAI-5822-azure-gcp-<sha>`.

### Task 5: GCP Terraform (`duplo-ai-gcp-terraform`, branch `DUPLOAI-5822-first-run-setup` from `origin/main`)

**Files:** Modify `modules/helpdesk/workload_identity.tf` (or `locals.tf`), `modules/helpdesk/outputs.tf`,
`modules/helpdesk/templates/values.yml.tftpl`, `app/outputs.tf`, `app/tests/modes.tftest.hcl`, `README.md`

**Interfaces:**
- New `google_service_account.llm_vertex` (account_id `<name>-llm-vertex`, ≤30 chars, truncate like the existing
  GSAs), `roles/aiplatform.user` on the project, and a `roles/iam.serviceAccountTokenCreator` binding on it for the
  backend GSA (always, not via `backend_impersonate_service_accounts`).
- Values: `firstRunSetup: {activeDeadlineSeconds: 840, llm: {gcpVertex: {projectId, region: global,
  serviceAccount: <llm_vertex email>}}}`. Output `llm_vertex_service_account` (module and app).

- [ ] **Step 1: Failing test** run `first_run_setup_vertex`: rendered values' `firstRunSetup.llm.gcpVertex`
  equals the expected map, `activeDeadlineSeconds == 840`, the token-creator binding's member is the backend GSA.
- [ ] **Step 2: Run** `cd app && tofu init -backend=false && tofu test` → FAIL. **Step 3: Implement.**
  **Step 4:** all tests pass, `tofu fmt -check -recursive`. **Step 5:** README (the SA, output, Model Garden
  prerequisite). Commit.

### Task 6: Azure Terraform (`duplo-ai-azure-terraform`, branch `DUPLOAI-5822-first-run-setup` from `origin/main`)

**Files:** Modify `modules/helpdesk/main.tf`, `variables.tf`, `outputs.tf`, `helm.tf`, `templates/values.yml.tftpl`,
`app/main.tf` (pass the platform's `oidc_issuer_url`, resource group, location), `app/variables.tf`
(`helpdesk.values.foundry` validation), `app/outputs.tf`, `app/tests/modes.tftest.hcl`, `README.md`

**Interfaces:**
- `helpdesk.values.foundry = { mode = "create"|"existing"|"none" (default "create"), location = "" (default: the
  deployment region if in [eastus2, westus3, swedencentral], else eastus2), deployments = [{name, model, version,
  capacity}] (default sonnet-4-6 v1, opus-4-7 v1, haiku-4-5 v20251001, capacity per builder), resource_id = "",
  base_url = "" }`; `existing` requires `resource_id` and `base_url`.
- Always (mode ≠ none): `azurerm_user_assigned_identity` `<name>-helpdesk-backend`,
  `azurerm_federated_identity_credential` (issuer = AKS OIDC issuer, subject
  `system:serviceaccount:<ns>:<release>-backend` (set the chart SA name explicitly), audience
  `api://AzureADTokenExchange`), data-plane role on the account.
- `create`: `azurerm_cognitive_account` kind `AIServices`, `custom_subdomain_name` unique per deployment, plus
  `Cognitive Services Contributor` for the identity on that account only. No `azurerm_cognitive_deployment`.
- Values: `backend.serviceAccount.annotations."azure.workload.identity/client-id"`,
  `backend.podLabels."azure.workload.identity/use": "true"`, `firstRunSetup.activeDeadlineSeconds: 840`,
  `firstRunSetup.llm.azureFoundry: {baseUrl, clientId, accountId (create only), deployments (create only)}`, and for
  `existing` `firstRunSetup.llm.models` from the given deployment names.

- [ ] **Step 1: Failing tests:** `foundry_create` (account kind, no deployment resources, both roles, rendered
  values), `foundry_existing` (no account, data role on `resource_id`, models from deployments, no accountId),
  `foundry_none` (no identity, no `azureFoundry` values), `foundry_existing_requires_ids` (validation error).
- [ ] **Step 2: Run** `cd app && tofu init -backend=false && tofu test` → FAIL. **Step 3: Implement.**
  **Step 4:** all tests pass, `tofu fmt -check -recursive`. **Step 5:** README. Commit.

### Task 7: End to end — GCP (`ai-sandbox-gcp`, `ab-gcp.duploqa01.com`)

- [ ] Deploy platform then app (external DNS; create the `dns_records` output in the Route53 zone `duploqa01.com`,
  test21 admin), license read from console env 203 at use time and passed by env only, chart pinned to Task 4's dev
  version.
- [ ] Verify: Job log; login; workspace; Add Ticket preselects Sonnet 4.6; a ticket answered; backend log
  `Built llm_provider block type=gcpvertex authMode=workloadIdentity`; Cloud Audit Logs `GenerateAccessToken` on the
  Vertex SA by the backend GSA; Job re-run → only "exists".
- [ ] Forced "not enabled" path: re-run the Job with `GCP_PREFLIGHT_MODEL` pointing at an unavailable model
  (e.g. `claude-opus-5-5`) on a copy of the Job; check the message. (Add `GCP_PREFLIGHT_MODEL` override in Task 4 if
  needed, default = first model.)
- [ ] Fix anything found with a failing test first.

### Task 8: End to end — Azure (fresh resource group, `ab-azure.duploqa01.com`)

- [ ] Let's Encrypt certificate (DNS-01, Route53 `duploqa01.com`, test21 admin) for `ab-azure.duploqa01.com` and
  `ab-azure-xterm.duploqa01.com`; PFX in the scratchpad only; passed by env; deleted at teardown.
- [ ] Deploy platform then app with `foundry.mode = create` and no Foundry pre-created; DNS records from
  `dns_records` into Route53.
- [ ] Verify as on GCP with `type=azurefoundry authMode=managedIdentity`, plus the Job's deployment lines. If the
  subscription refuses Claude: confirm the clear message and a working install without an LLM, then report to the
  user with the Azure error before trying A.
- [ ] If the backend's `ManagedIdentityCredential` cannot use workload identity: stop and report (backend change).

### Task 9: PRs and release

- [ ] `dev:pr-review` then `dev:pr-lifecycle` for: chart (`DUPLOAI-5822-azure-gcp` → `dev`, after #17), GCP TF,
  Azure TF.
- [ ] After the chart release: PRs bumping the default `chart_version` in all three Terraform repos; after those
  merge, tag each repo's release (next semver) and open a PR in `duploai-agent-cloud-deployment` bumping the pins in
  `iac.json`. Merges are the user's.
