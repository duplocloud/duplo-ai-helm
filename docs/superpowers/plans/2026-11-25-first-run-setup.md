# First-run Setup (AWS) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A fresh Terraform install on AWS comes up with an agent, a Bedrock LLM Provider (IAM role), models, a
System model mapping, a `devops` persona and a `default` workspace, so the admin can create a ticket immediately.

**Architecture:** The chart generates a `dahp_` provisioning token on fresh installs only. A `post-install` hook Job
runs a stdlib-only Python script on the bundled agent image, which uses that token to seed the backend through
`v1/aiservicedesk/admin/data/*`, finding each record by name before creating it. Terraform adds an IAM role the
backend assumes for Bedrock and passes its ARN to the chart.

**Tech Stack:** Helm 3 templates, Python 3.11 stdlib (`urllib`, `json`, `unittest`), OpenTofu/Terraform AWS
provider.

**Spec:** `docs/superpowers/specs/2026-11-25-first-run-setup-design.md`

## Global Constraints

- Chart branch `DUPLOAI-5822-first-run-setup` from `origin/dev` in `~/r/duplo-ai-helm`; Terraform branch of the
  same name from `origin/main` in `~/r/duplo-ai-aws-terraform`.
- Token format: `dahp_` + 48 random alphanumerics. An explicit `secrets.authProvisioningToken` wins.
- Token generated only when: no explicit value, AND no key already in the managed Secret, AND `.Release.IsInstall`,
  AND the chart can see the cluster (`lookup "v1" "Namespace" "" "kube-system"` is non-empty). Otherwise the key
  is the stored value or absent.
- Job: hook `post-install` only; never fails the release (script exits 0 on every outcome, logs each failure);
  `activeDeadlineSeconds` 600 (Terraform `helm_release` timeout is 900).
- Every create is "find by name (case-insensitive; the backend lowercases names), else create". Never update an
  existing record, except the System mapping case in Task 2.
- No credential, token or license is written to a repo or to local disk.
- Agent endpoint = the backend's `AgentBaseUrl` expression from `templates/configmap.yaml:19` (so the backend sends
  the agent auth token to it).
- Default models (base ids, prefixed by region family): `anthropic.claude-sonnet-5-5` (default),
  `anthropic.claude-opus-5-5`, `anthropic.claude-haiku-4-5-20251001-v1:0`. Prefix: `us-*`→`us.`, `eu-*`→`eu.`,
  `ap-*`→`apac.`, anything else→`global.`.
- LLM role permissions (Bedrock, `Resource: *`): `InvokeModel`, `InvokeModelWithResponseStream`, `Converse`,
  `ConverseStream`, `GetFoundationModel`, `GetFoundationModelAvailability`, `ListInferenceProfiles`,
  `GetInferenceProfile`, `CreateInferenceProfile`, `Rerank`, `ApplyGuardrail`, `GetGuardrail`, `ListGuardrails`.
  Trust: `sts:AssumeRole` from the backend IRSA role ARN only. No ExternalId condition.

## Backend API facts (backend `origin/dev` ce58c4df5, verified)

- Create → 201 `{data:{id,...}}`. List → `{data:{items:[...]}}`. Error → 400 `{message, errors, code?}`.
- `POST AIAgents` `{name, endpoint, endpointDetails:{path:"api/sendMessage",method:"POST",httpHeaders:{}},
  doesSupportStreaming:true, vendor:"claude-code", metaData:{STREAMING_ENABLED:"true"}}`.
- `POST Providers` `{name, categoryId:"llm", type:"bedrock"}`; `POST Providers/{id}/credentials`
  `{name:"default", dataEx:[{key:"region",value,type:"string"},{key:"iamRoleArn",value,type:"string"}]}`
  (ExternalId auto-generated); `GET Providers/{id}/credentials/{name}` to check it exists (409 on duplicate create).
- `POST Scopes` `{name, providerId, credentialName:"default"}` (LLM scope; cannot go in a workspace).
- `POST Models` `{modelId, displayName, providerType:"bedrock", agentIds:[agentId], enabled:true}`;
  `(modelId, providerType)` unique — `LlmModelSeeder` may hold the same `modelId` with `providerType` null, so match
  on both.
- `POST ModelMappings` `{name:"default models", scope:"System", models:[{modelId:<LlmModel id>, agentId,
  llmScopeId}], defaultModelId:<LlmModel id>}`. Only one active System mapping; `PUT ModelMappings/{id}` with the
  full body to change it. Pair model's `providerType` must equal the provider's `type`.
- `POST skills` `{name:"devops", type:"Custom", format:"SkillMd", skillMd, description, metaData:{}}`;
  `POST personas` `{name:"devops", description, avatarUrl:"card-account-details-outline", skillIds, metaData:{}}`.
- `POST Workspaces` `{name, personaIds:[...]}` — no scopes needed. `POST Workspaces/{id}/agents/{agentId}` (harmless,
  keep for parity).
- Permission sets: Administrators are refused by the group-membership endpoint ("already has full access"), so the
  superuser needs none. Not seeded; Task 5 confirms the admin sees the workspace.

## Review Focus

1. Backend restarts after the agent is registered, so `LlmModelSeeder` creates "default models" (providerType null,
   no scope) before the Job reaches the mapping step — the Job must replace those pairs with its own, else tickets
   use the agent's pod role silently. Test in Task 2.
2. Job re-run against a seeded install (Argo sync, manual re-run) — must change nothing and exit 0. Test in Task 2.
3. Token expired or user missing (401/403 on first call) — log "setup window closed", exit 0. Test in Task 2.
4. `iamRoleArn` empty (non-AWS or Terraform without the role) — seed agent, persona, workspace; skip provider, models,
   mapping with a log line. Test in Task 2.
5. Upgrade of an existing release / `helm template` render — no token key, no Job. Test in Task 1 and Task 3.

---

### Task 1: Provisioning token in the chart-managed Secret

**Files:**
- Modify: `templates/_helpers.tpl` (add helper next to `collectorInstance`, ~line 1558)
- Modify: `templates/chart-managed-shared-secrets.yaml`
- Modify: `templates/backend/deployment.yaml:146-151` (add env after `Hashing__Salt`)
- Test: `scripts/test-templates.sh`

**Interfaces:**
- Produces: helper `duplo-ai-helpdesk.provisioningToken` (string, may be empty); managed Secret key
  `Authentication__ProvisioningToken` present only when the helper is non-empty. Task 3 reads that key.

- [ ] **Step 1: Write failing template tests** in `scripts/test-templates.sh`, following its `render`/`pass`/`fail`
  style:
  - `helm template` (no cluster, so `IsInstall` true but `lookup` empty): managed Secret has **no**
    `Authentication__ProvisioningToken` key, backend Deployment has **no** env `Authentication__ProvisioningToken`
    from `secretKeyRef`.
  - `--set secrets.authProvisioningToken=dahp_test123`: managed Secret key equals base64 of `dahp_test123`; backend
    env `Authentication__ProvisioningToken` reads `secretKeyRef` key `Authentication__ProvisioningToken` of the
    managed Secret.
- [ ] **Step 2:** Run `./scripts/test-templates.sh` — expect the new cases FAIL.
- [ ] **Step 3: Implement** `duplo-ai-helpdesk.provisioningToken`: explicit value → it; else stored value via
  `managedSecretValue` lookup; else if `.Release.IsInstall` and `lookup "v1" "Namespace" "" "kube-system"` → 
  `printf "dahp_%s" (randAlphaNum 48)`; else empty. Call it once in `chart-managed-shared-secrets.yaml` (only emit
  the key when non-empty) and gate the backend env entry on the same key existing (use a `$token` computed once per
  template; the deployment template must not mint a second fresh value — render the env when the explicit value is
  set or when the lookup/install condition holds, reading the value only from the Secret).
- [ ] **Step 4:** Run `./scripts/test-templates.sh` and `helm lint . --set secrets.existingSecret=x
  --set backend.persistence.storageClass=standard` — expect PASS.
- [ ] **Step 5:** Commit `feat: generate a provisioning token on fresh installs (DUPLOAI-5822)`.

### Task 2: Setup script

**Files:**
- Create: `files/first-run-setup/setup.py`
- Create: `files/first-run-setup/test_setup.py`
- Modify: `.helmignore` (exclude `files/first-run-setup/test_*.py`)

**Interfaces:**
- Consumes env: `HD_API_BASE` (e.g. `http://<fullname>-backend:60021`), `HD_TOKEN_FILE`, `AGENT_URL`,
  `WORKSPACE_NAME`, `BEDROCK_ROLE_ARN` (may be empty), `BEDROCK_REGION`, `MODELS_JSON`
  (`[{"modelId": "...", "displayName": "..."}]`, first is default), `SKILL_MD_FILE`.
- Produces: `main() -> int` (always 0); functions, each taking `api: Api`:
  `ensure_agent(api, url) -> str`, `ensure_llm_scope(api, role_arn, region) -> str`,
  `ensure_models(api, models, agent_id) -> list[str]`,
  `ensure_system_mapping(api, model_ids, agent_id, scope_id) -> str`,
  `ensure_persona(api, skill_md) -> str`, `ensure_workspace(api, name, persona_id, agent_id) -> str`;
  class `Api(base: str, token: str)` with `list(collection, **filters) -> list[dict]`,
  `create(collection, body) -> dict`, `get(path) -> dict | None` (None on 404), `put(path, body)`, `post(path)`;
  raises `ApiError(status, message)`; retries connection errors and 5xx 5 times with backoff.

- [ ] **Step 1: Write failing tests** (`unittest`, an in-process fake backend on `http.server` holding collections in
  dicts and lowercasing names like the real one):
  - `test_fresh_install_seeds_everything`: after `main()`, fake has 1 agent with `endpoint == AGENT_URL`, 1 llm
    provider `type bedrock` with credential `default` holding `region`/`iamRoleArn`, 1 scope, 3 models
    `providerType bedrock`, 1 System mapping whose every pair has `llmScopeId == scope id` and `defaultModelId` is the
    sonnet model's id, skill + persona `devops`, workspace `default` with that persona.
  - `test_rerun_changes_nothing`: run `main()` twice; second run issues no POST/PUT.
  - `test_replaces_seeder_mapping`: fake starts with a System mapping "default models" whose pairs have no
    `llmScopeId` and models `providerType` null; after `main()` the same mapping id holds only our pairs with scope.
  - `test_keeps_admin_mapping`: fake starts with a System mapping whose pairs already have an `llmScopeId`; untouched.
  - `test_token_rejected_exits_zero`: fake returns 401 for everything; `main()` returns 0 and makes no POST.
  - `test_no_role_skips_llm`: `BEDROCK_ROLE_ARN=""`; agent, persona, workspace created; no provider/models/mapping.
- [ ] **Step 2:** Run `python3 -m unittest files/first-run-setup/test_setup.py -v` — expect FAIL (no module).
- [ ] **Step 3: Implement** `setup.py`: wait for `GET /healthz` (up to 5 min), then the steps in spec order. Each
  step wrapped so a failure logs `FAILED <step>: <message>` and skips steps that depend on it. A 401/403 on the
  first admin call logs `setup window closed (token rejected)` and returns 0. Skill text: the DevKit
  `register-persona.sh` placeholder with "dev kit" wording changed to "first-run setup".
- [ ] **Step 4:** Run the unittest command — expect all PASS.
- [ ] **Step 5:** Commit `feat: first-run setup script (DUPLOAI-5822)`.

### Task 3: Hook Job, values and docs

**Files:**
- Create: `templates/first-run-setup/configmap.yaml` (`.Files.Get` of `setup.py` and the skill text)
- Create: `templates/first-run-setup/job.yaml`
- Modify: `values.yaml` (new `firstRunSetup` block, documented in the style around it)
- Modify: `templates/_helpers.tpl` (helper `duplo-ai-helpdesk.firstRunSetup.models` → JSON for `MODELS_JSON`)
- Modify: `README.md` (section "First-run setup": what it seeds, fresh-install only, Argo needs an explicit
  `secrets.authProvisioningToken`)
- Test: `scripts/test-templates.sh`

**Interfaces:**
- Consumes: managed Secret key `Authentication__ProvisioningToken` (Task 1); `setup.py` env contract (Task 2).
- Produces values: `firstRunSetup.enabled` (true), `.workspaceName` (`default`), `.llm.bedrock.iamRoleArn` (`''`),
  `.llm.bedrock.region` (`''` → `config.infraRegion`), `.llm.models` (list of `{id, displayName}` base ids, default
  per Global Constraints), `.activeDeadlineSeconds` (600), `.resources`, `.nodeSelector`, `.tolerations`.

- [ ] **Step 1: Write failing template tests:**
  - plain `helm template`: no `first-run-setup` Job rendered (no token).
  - `--set secrets.authProvisioningToken=dahp_x --set firstRunSetup.llm.bedrock.iamRoleArn=arn:aws:iam::1:role/r
    --set config.infraRegion=eu-west-1`: Job rendered with annotation `"helm.sh/hook": post-install`, image =
    `duploAgent.image`, env `BEDROCK_ROLE_ARN` = the ARN, `MODELS_JSON` contains
    `eu.anthropic.claude-sonnet-5-5` first, `AGENT_URL` = the configmap `AgentBaseUrl` value, token from
    `secretKeyRef` of the managed Secret.
  - `--set firstRunSetup.enabled=false` with a token: no Job.
- [ ] **Step 2:** Run tests — expect FAIL.
- [ ] **Step 3: Implement** the ConfigMap and Job: render both only when `firstRunSetup.enabled` and a token is
  present (explicit, or the Task 1 install condition). Copy pod conventions from
  `templates/bedrock-subscription/job.yaml` (hook-delete-policy `before-hook-creation`, helper security context,
  nodeSelector/tolerations/imagePullSecrets). `restartPolicy: Never`, `backoffLimit: 0`; ConfigMap hook-weight `-5`,
  Job `5`. Mount the script read-only; run `python3 /setup/setup.py`.
- [ ] **Step 4:** Run `./scripts/test-templates.sh`, `helm lint` as in Task 1, and the repo's yamllint
  (`yamllint -c .yamllint.yml values.yaml`) — expect PASS.
- [ ] **Step 5:** Commit `feat: first-run setup hook Job (DUPLOAI-5822)`; push the branch so CI publishes chart
  `0.2.25-DUPLOAI-5822-first-run-setup`; confirm the "Dev Chart Publisher" run succeeds
  (`gh run list --branch DUPLOAI-5822-first-run-setup`).

### Task 4: Terraform LLM role and wiring (`~/r/duplo-ai-aws-terraform`)

**Files:**
- Modify: `modules/helpdesk/main.tf` (new `aws_iam_role.helpdesk_llm_bedrock` + policy + attachment; widen
  `aws_iam_policy.helpdesk_agent_bedrock` to the Global Constraints action list via a shared `local`)
- Modify: `modules/helpdesk/templates/values.yml.tftpl` and its `templatefile` call in `modules/helpdesk/helm.tf`
  (`firstRunSetup.llm.bedrock.iamRoleArn`, `.region`)
- Modify: `modules/helpdesk/outputs.tf`, `app/outputs.tf` (`llm_bedrock_role_arn`)
- Test: `app/tests/modes.tftest.hcl`

**Interfaces:**
- Consumes: chart values from Task 3.
- Produces: output `llm_bedrock_role_arn`.

- [ ] **Step 1: Write a failing tftest** in `app/tests/modes.tftest.hcl` (follow the file's existing mocking style):
  a `command = plan` run asserting the LLM role's trust policy principal is the backend role ARN and the rendered
  values contain `firstRunSetup` with that role ARN.
- [ ] **Step 2:** Run `cd app && tofu init -backend=false && tofu test` — expect the new run FAIL.
- [ ] **Step 3: Implement** per Global Constraints; region = the deployment region already passed to the module.
- [ ] **Step 4:** Run `tofu fmt -check -recursive`, `tofu validate` in both roots, `tofu test` in `app`, and
  `tflint` per `.tflint.hcl` — expect PASS.
- [ ] **Step 5:** Commit `feat: Bedrock LLM role for first-run setup (DUPLOAI-5822)`.

### Task 5: End-to-end test in test21

- [ ] **Step 1: Deploy.** test21 admin role, us-west-2. tfvars in the scratchpad (no secrets): deployment
  `ab-bootstrap`, host `ab-bootstrap.test21-apps.duplocloud.net`, xterm host
  `ab-bootstrap-xterm.test21-apps.duplocloud.net`, `account_id` 805863115079, state bucket
  `duplo-helpdesk-tfstate-805863115079` keys `deployments/ab-bootstrap/{platform,app}.tfstate`, dns `route53` zone
  `test21-apps.duplocloud.net`, helpdesk `login_method local`, `local_admin_email` the license email,
  `chart_version 0.2.25-DUPLOAI-5822-first-run-setup`. Secrets (license, generated admin password) via
  `TF_VAR_secrets` in the same process only. Apply `platform`, then `app`.
- [ ] **Step 2: Job.** `kubectl logs job/<fullname>-first-run-setup` shows every step created, no `FAILED`.
- [ ] **Step 3: UI.** Log in at the portal as the admin (password read from the cluster Secret at use time); the
  `default` workspace is listed; Add Ticket shows the LLM list with sonnet 5.5 default; create a ticket asking the
  agent a simple question; the agent replies.
- [ ] **Step 4: Path proof.** Backend log has `Built llm_provider block type=bedrock authMode=iamRole`; CloudTrail in
  test21 shows `AssumeRole` of `ab-bootstrap-helpdesk-llm-bedrock-role` by the backend role.
- [ ] **Step 5: Idempotency.** Re-create the Job from its manifest; log shows only "exists" lines.
- [ ] **Step 6:** If the admin did not see the workspace in Step 3, add the permission-set step to `setup.py`
  (with a test) and repeat. Record findings (including whether the UI lets you edit a scope-less workspace) on the
  spec's open items. Leave the stack up; destroy on the user's word.
