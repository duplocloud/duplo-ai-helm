# Bedrock Model Check and Use Case Form Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** On AWS, first-run setup registers only the Claude models that answer (best one default, Sonnet 4.6 fallback), and Cloud Setup submits Anthropic's use case form when the account has none.

**Architecture:** The chart's `setup.py` assumes the portal's Bedrock role with boto3 and sends each candidate a 1-token Converse call before registering models. The AWS Terraform gains `use_case_*` variables and an `aws_bedrock_use_case_for_model_access` resource gated by `bedrock_use_case_on_file`, which the Cloud Setup backend sets after reading the account's form. The wizard collects the details and says plainly they go to the cloud provider, not DuploCloud.

**Tech Stack:** Python 3 stdlib + boto3 (chart), Helm templates, OpenTofu 1.13 + hashicorp/aws 6.x, C# (.NET) backend, Angular/TypeScript wizard, GitBook Markdown.

**Spec:** `docs/superpowers/specs/2026-11-29-bedrock-model-check-and-use-case-design.md` (this repo).

## Global Constraints

- Repos and bases: duplo-ai-helm off `release/1.0.0` (branch `DUPLOAI-5822-bedrock-model-check`, worktree `/tmp/claude-1000/-home-aboutte-r-duplo-ai-helm/ce7f5b44-e017-4465-b2f4-216dbdfa449b/scratchpad/wt-check`); duplo-ai-aws-terraform (`~/r/duplo-ai-aws-terraform`, remote `duplocloud/terraform-aws-helpdesk`) off `main`; duploai-agent-cloud-deployment (`~/r/duploai-agent-cloud-deployment`) off `main`; docs (`~/r/docs`) off `main`. One PR per repo, branch `DUPLOAI-5822-bedrock-use-case`, reviewer `duplodavid`.
- Candidate order (Bedrock default `firstRunSetup.llm.models`): Sonnet 5.5, Sonnet 5, Opus 5.5, Sonnet 4.6, Haiku 4.5. Ids: `anthropic.claude-sonnet-5-5`, `anthropic.claude-sonnet-5`, `anthropic.claude-opus-5-5`, `anthropic.claude-sonnet-4-6`, `anthropic.claude-haiku-4-5-20251001-v1:0`; display names `Claude Sonnet 5.5`, `Claude Sonnet 5`, `Claude Opus 5.5`, `Claude Sonnet 4.6`, `Claude Haiku 4.5`. Prefixing unchanged.
- Refusal codes (drop the model): `AccessDeniedException`, `ResourceNotFoundException`, `ValidationException`. Any other error: keep the model, log it as unchecked.
- Website pattern (Terraform validation and wizard): `^https://[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/?$`. Wizard message: `Enter a URL like https://example.com`.
- `use_case_intended_users` default `"0"`. Form JSON keys: `companyName`, `companyWebsite`, `intendedUsers`, `industryOption`, `otherIndustryOption` (`""`), `useCases`.
- Copy: AWS hint "Anthropic requires these details once per AWS account before its Claude models answer in Amazon Bedrock. They are submitted to AWS from your account. They are not sent to DuploCloud. If your account already submitted them, Cloud Setup skips this." Azure hint's last sentence becomes "They are sent to Microsoft with the model deployments in your subscription. They are not sent to DuploCloud."
- Never print or commit credentials; AWS calls for testing use `scratchpad/bedrock/awsenv.sh`.
- Commit messages end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.

## Review Focus

- An account that already has a *different* form: apply must not fail. Pinned by Task 5 (`on_file=true` skips) and Task 3 (count 0).
- Cloud Setup's AWS identity lacks `bedrock:GetUseCaseForModelAccess`: treat as on file (do not submit) and log a warning, so the app apply never fails on the form. Pinned in Task 5.
- Setup Job cannot assume the Bedrock role (trust or IRSA missing): every model kept unchecked, setup continues. Pinned in Task 1.
- A Sonnet 5.5 refusal must not leave Sonnet 5.5 as the mapping default. Pinned in Task 1.
- A user-supplied `firstRunSetup.llm.models` list is checked the same way, in its own order. Pinned in Task 1.

---

### Task 1: Bedrock model check in first-run setup

**Files:**
- Modify: `files/first-run-setup/setup.py` (`llm_models`, `run`, `main`; new functions next to `vertex_preflight`)
- Test: `files/first-run-setup/test_setup.py`

**Interfaces:**
- Produces: `make_bedrock_converse(env) -> Callable[[str], None] | None` (None when boto3 is missing; raises when the role cannot be assumed); `check_bedrock_models(models, converse) -> list` (the kept models, order preserved; logs each result); `run(env, sleep, clock, bedrock_converse=make_bedrock_converse)`; `main(env=None, sleep=..., clock=..., bedrock_converse=make_bedrock_converse)`.
- Constant `BEDROCK_NOT_AVAILABLE = "AWS refuses every Claude model in firstRunSetup.llm.models in this account ({detail}). Ask AWS (Support or Sales) to enable Claude in Amazon Bedrock for this account, then re-run first-run setup; the LLM provider was not created."`

- [ ] **Step 1: Make the existing tests inject a converse.** In `SetupTest`, add `self.refuse = {}` (model id -> (code, message)) and `self.converse_calls = []`; a `fake_converse(model_id)` that records the id and raises `FakeClientError(code, message)` (a local class with `.response = {"Error": {"Code": ..., "Message": ...}}`) when the id is in `self.refuse`, or the exception instance itself when the value is an `Exception`. `run_main`/`run_logged` pass `bedrock_converse=lambda env: self.fake_converse` to `setup.main`.
- [ ] **Step 2: Write the failing tests**

```python
def test_bedrock_check_all_answer_keeps_order(self):
    self.run_logged()
    self.assertEqual(self.converse_calls, [m["modelId"] for m in MODELS])
    # registered in MODELS order, default is MODELS[0]

def test_bedrock_check_refused_default_falls_to_next(self):
    self.refuse = {"us.anthropic.claude-sonnet-5-5": ("AccessDeniedException", "anthropic.claude-sonnet-5-5 is not available for this account.")}
    out = self.run_logged()
    # Sonnet 5.5 not in Models; mapping default is MODELS[1]; out contains the model id and AWS's message

def test_bedrock_check_all_5x_refused_falls_back_to_sonnet_4_6(self):
    # MODELS_JSON = the five Global Constraints models with us. prefix; refuse the three 5.x
    # Models == [sonnet-4-6, haiku-4-5]; default sonnet-4-6

def test_bedrock_check_legacy_and_unknown_dropped(self):
    # ResourceNotFoundException and ValidationException both drop the model

def test_bedrock_check_transient_error_keeps_model(self):
    # ThrottlingException and a plain TimeoutError keep the model; log says "unchecked"

def test_bedrock_check_none_answer_skips_llm(self):
    # every model refused: Providers/Scopes/Models/ModelMappings empty, workspace still created,
    # log contains BEDROCK_NOT_AVAILABLE's text

def test_bedrock_check_without_boto3_registers_unchecked(self):
    # bedrock_converse=lambda env: None -> all MODELS registered, log says the check was skipped (boto3 missing)

def test_bedrock_check_cannot_assume_role_registers_unchecked(self):
    # bedrock_converse factory raises RuntimeError("AccessDenied: sts:AssumeRole") -> all registered, log names the error,
    # "Bedrock check" is not in the failures line
```

- [ ] **Step 3: Run to see them fail.** `python3 -m unittest files/first-run-setup/test_setup.py -v` → the new tests fail (unexpected keyword `bedrock_converse`).
- [ ] **Step 4: Implement.** `make_bedrock_converse`: `import boto3` inside a try (ImportError → None); `botocore.config.Config(connect_timeout=10, read_timeout=20, retries={"max_attempts": 2})`; `sts.assume_role(RoleArn=env["BEDROCK_ROLE_ARN"], RoleSessionName="first-run-setup")`; a `bedrock-runtime` client in `BEDROCK_REGION` with those credentials; the returned function calls `converse(modelId=..., messages=[{"role": "user", "content": [{"text": "ping"}]}], inferenceConfig={"maxTokens": 1})`. In `llm_models`, for `bedrock` with models: build the converse through the injected factory (factory exception → log, return models unchecked); None → log "Bedrock check skipped (boto3 missing); registering firstRunSetup.llm.models unchecked"; else `check_bedrock_models`, and an empty result logs `BEDROCK_NOT_AVAILABLE` (detail: each refused id and code) and returns None.
- [ ] **Step 5: Run the tests.** Same command → all pass, including the old ones.
- [ ] **Step 6: Commit** `DUPLOAI-5822: first-run setup checks which Bedrock Claude models answer`.

### Task 2: Chart defaults and docs for the new model list

**Files:**
- Modify: `templates/_helpers.tpl` (`duplo-ai-helpdesk.firstRunSetup.models`, Bedrock branch), `README.md` (`firstRunSetup.llm.models` row and the first-run setup section), `scripts/test-templates.sh` (default-models assertions), `values.yaml` comment on `firstRunSetup.llm.models` if it lists the defaults.

**Interfaces:**
- Consumes: Task 1's check (no template change needed for it; the Job's service account and env are unchanged).

- [ ] **Step 1: Update the assertion in `scripts/test-templates.sh`** that pins the Bedrock default `MODELS_JSON` to the five Global Constraints models in order, with the `us.` prefix for `us-west-2`.
- [ ] **Step 2: Run** `bash scripts/test-templates.sh` → that assertion fails.
- [ ] **Step 3: Change the Bedrock default list** in `_helpers.tpl` to the five models; update README (the default and one sentence: setup checks each model and registers those that answer, the first answering one is the default).
- [ ] **Step 4: Run** `helm lint . && bash scripts/test-templates.sh && python3 -m unittest files/first-run-setup/test_setup.py` → all pass.
- [ ] **Step 5: Commit** `DUPLOAI-5822: Bedrock default models Sonnet 5.5, Sonnet 5, Opus 5.5, Sonnet 4.6, Haiku 4.5`; push; PR to `release/1.0.0` with the spec and plan commits included.

### Task 3: Use case form in the AWS Terraform

**Files:**
- Create: `modules/helpdesk/bedrock_use_case.tf`, `app/tests/use_case.tftest.hcl`
- Modify: `modules/helpdesk/variables.tf`, `modules/helpdesk/versions.tf`, `modules/addons/versions.tf`, `app/versions.tf`, `app/variables.tf`, `app/main.tf` (pass the variables to `module "helpdesk"`), `app/.terraform.lock.hcl`, `README.md` (variables)

**Interfaces:**
- Produces (app root variables, read by the wizard catalog in Task 6): `use_case_company_name` (string, `""`), `use_case_company_website` (string, `""`, validation: `""` or the Global Constraints pattern, error "use_case_company_website must look like https://example.com"), `use_case_industry` (string, `""`), `use_case_description` (string, default "DuploCloud AI: an AI DevOps assistant for our own engineers. It works tickets about our cloud infrastructure: troubleshooting, summarizing issues, and generating infrastructure code and documentation."), `use_case_intended_users` (string, `"0"`), `bedrock_use_case_on_file` (bool, `false`, description "Set by Cloud Setup: the account already has Anthropic's use case form").
- Resource `aws_bedrock_use_case_for_model_access.this` with `count = var.use_case_company_name != "" && !var.bedrock_use_case_on_file ? 1 : 0` and `form_data = jsonencode({...})` with the Global Constraints keys.

- [ ] **Step 1: Provider.** `app/versions.tf` and `modules/helpdesk/versions.tf`: `version = ">= 6.73, < 7.0"`; `modules/addons/versions.tf`: `">= 5.0, < 7.0"` (platform root keeps `~> 5.0`). `cd app && tofu init -backend=false -upgrade` updates the lock file. Check `tofu validate` for 6.x deprecations (e.g. `data.aws_region.current.name` → `.region`) and fix them.
- [ ] **Step 2: Write `app/tests/use_case.tftest.hcl`** (reuse the mocks from `modes.tftest.hcl`): runs `submits_when_named_and_not_on_file` (count 1, form_data decodes to the six keys), `skips_when_on_file` (count 0), `skips_when_no_company` (count 0), `rejects_http_website` and `rejects_bare_domain` (`expect_failures = [var.use_case_company_website]`), `accepts_https_website`.
- [ ] **Step 3: Run** `cd app && tofu test` → new runs fail.
- [ ] **Step 4: Add the variables, resource and wiring; README rows.**
- [ ] **Step 5: Run** `tofu fmt -check -recursive && (cd app && tofu validate && tofu test) && (cd platform && tofu init -backend=false && tofu validate && tofu test) && tflint --recursive --config "$PWD/.tflint.hcl"` → pass.
- [ ] **Step 6: Live check against test account 349342608844** (it already has a form) in a scratch root holding a copy of the resource: `bedrock_use_case_on_file = true` → plan `No changes`; `false` with different form values → apply fails with the provider's "already exists with different form data" error (why Task 5 must set `on_file`). Record both outputs in the PR.
- [ ] **Step 7: Commit, PR to `main`.** After merge, tag the next minor (`v0.2.0`) with the user's OK.

### Task 4: `pattern_message` for wizard fields

**Files:**
- Modify: `extensions/cloud-deployment/scripts/build_layers.py` (`UI_FIELD_KEYS`, field output), `scripts/tests/test_build_layers.py`, `frontend/src/app/wizard/catalog.ts` (`Field.pattern_message?: string | null`), `frontend/src/app/wizard/wizard-state.ts` (`fieldError`), `frontend/src/app/wizard/wizard-state.spec.ts`

- [ ] **Step 1: Tests.** Python: a ui.yaml field with `pattern` and `pattern_message: Enter a URL like https://example.com` comes out with `"pattern_message"`; without it the key is `None`. TS: `fieldError` on a value failing the pattern returns the field's `pattern_message`, and `'This value is not in the expected format.'` when it has none.
- [ ] **Step 2: Run** `pytest scripts/tests` and the frontend spec runner (`npx ng test --watch=false --include=src/app/wizard/wizard-state.spec.ts` or the repo's script) → fail.
- [ ] **Step 3: Implement** (pass-through key; `return f.pattern_message || 'This value is not in the expected format.'`).
- [ ] **Step 4: Run** both suites → pass. **Step 5: Commit** `feat(wizard): per-field pattern message (DUPLOAI-5822)`.

### Task 5: Backend reads the account's use case form

**Files:**
- Create: `extensions/cloud-deployment/backend/Aws/BedrockReads.cs`, `tests/Duplo.Extension.CloudDeployment.Tests/Aws/BedrockReadsTests.cs`
- Modify: `backend/Runs/RunExecutor.cs` (`PrepareAsync`: AWS app root only), `backend/Core/TfVarsBuilder.cs` if the variable is set there

**Interfaces:**
- Produces: `BedrockReads.UseCaseOnFileAsync(credentials, region, HttpClient, CancellationToken) -> Task<UseCaseState>` with `enum UseCaseState { OnFile, None, Unknown }`; GET `https://bedrock.{region}.amazonaws.com/use-case-for-model-access` presigned with `SigV4.Presign` (service `bedrock`), as `IamReads` does. 200 → OnFile; 404 with `ResourceNotFoundException` → None; anything else → Unknown.
- tfvars: AWS app root gets `bedrock_use_case_on_file = state != None` (Unknown counts as on file). On Unknown the run log gets one line: "Could not read the account's Anthropic use case form (<status/code>); Cloud Setup will not submit it. Submit it in the Bedrock console if Claude is refused."

- [ ] **Step 1: Tests** for the status mapping (stub `HttpMessageHandler`: 200, 404 + `{"__type":"ResourceNotFoundException"}`, 403, timeout) and that the presigned URL targets the region's bedrock host with service `bedrock`.
- [ ] **Step 2: Run** `dotnet test tests/Duplo.Extension.CloudDeployment.Tests --filter BedrockReads` → fail.
- [ ] **Step 3: Implement**, and wire it into `PrepareAsync` for `root == "app" && cloud == "aws"`, using the run's credentials (`c.CredEnv`) and the deployment region.
- [ ] **Step 4: Run** the whole backend test project → pass. **Step 5: Commit** `feat(aws): read the account's Anthropic use case form before planning the app root (DUPLOAI-5822)`.

### Task 6: Wizard fields and wording (needs Task 3's release tag)

**Files:**
- Modify: `extensions/cloud-deployment/ui/aws/helpdesk.yaml`, `ui/azure/helpdesk.yaml` (hint and the three `description`s: add "They are not sent to DuploCloud."), `iac.json` (AWS pin to the new tag + commit), `backend/Resources/layers.aws.json` (regenerated with `build_layers.py --cloud aws` from the release tag, never a local checkout)

- [ ] **Step 1: AWS helpdesk.yaml.** `modes.create.hint` = the Global Constraints AWS copy. Basics: `use_case_company_name` (required, label "Company name"), `use_case_company_website` (required, label "Company website", `pattern` + `pattern_message` from Global Constraints), `use_case_industry` (required, label "Industry", description gives examples "Technology, Financial Services or Healthcare"). Advanced: `use_case_description` (label "How you'll use Claude", widget textarea). Hidden: `use_case_intended_users`, `bedrock_use_case_on_file`. Each basics description ends "Anthropic requires it once per AWS account; it is submitted to AWS, not to DuploCloud."
- [ ] **Step 2: Azure wording** per Global Constraints.
- [ ] **Step 3: Pin and regenerate**; `build_layers.py --report` shows no unlisted helpdesk variables.
- [ ] **Step 4: Run** `pytest scripts/tests`, the frontend tests, the backend tests, and `build.sh --native` → pass. **Step 5: Commit, PR to `main`.**

### Task 7: Docs

**Files:**
- Modify: `getting-started/installation/aws-installation.md` (Claude model access section: Cloud Setup submits the form from the Helpdesk step's Company name, Company website, Industry, skipped if already on file, "They are submitted to AWS from your account. They are not sent to DuploCloud."; the manual console steps stay as the alternative; the models line lists the five and says setup registers those that answer, falling back to Sonnet 4.6; Permissions row adds `bedrock:GetUseCaseForModelAccess` and `bedrock:PutUseCaseForModelAccess`), `getting-started/installation/azure-installation.md` (add "They are not sent to DuploCloud.")

- [ ] **Step 1: Edit; Step 2: commit, PR to `main`** (merge after the agent release ships).

### Task 8: End to end on the test account

- [ ] **Step 1:** Publish an RC chart from the Task 2 branch and load an agent build from Tasks 4–6 into a fresh DevKit (own ports, as in the #33 test), with the test account's keys as the AWS provider.
- [ ] **Step 2:** Deploy with `chart_version` set to the RC. Expect: the app plan shows the use case resource count 0 (account has a form) and no error; first-run setup log shows Sonnet 5.5, Sonnet 5, Opus 5.5 refused with AWS's message, Sonnet 4.6 and Haiku 4.5 answering; Helpdesk's System model mapping defaults to Sonnet 4.6; a ticket gets an answer.
- [ ] **Step 3:** Tear down the deployment and DevKit; report results in each PR.
