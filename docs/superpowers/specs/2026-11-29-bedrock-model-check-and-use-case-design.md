# Bedrock: check which Claude models answer, and submit Anthropic's use case form (AWS)

## Why

A new AWS account can be refused Claude models. In test account 349342608844 (2026-11-29), with no use case form,
Sonnet 5.5, Opus 5.5, Haiku 5.5 and Opus 4.8 were refused with "is not available for this account … contact AWS
Sales", while Sonnet 4.6 and Haiku 4.5 answered. Submitting the use case form and accepting the Sonnet 5.5
Marketplace agreement did not lift that refusal. First-run setup registers its models without checking them, so such
a portal comes up with a default model that never answers.

AWS documents the use case form as required: "For Anthropic models, you must complete the First Time Use (FTU) form
before invoking the model", once per account or once at the Organization's management account, through the console or
`PutUseCaseForModelAccess` ([model access](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html)).
Today the docs ask the customer to submit it by hand before deploying.

## Goals

1. First-run setup on Bedrock registers the Claude models that answer in the account, and makes the best one the
   default.
2. Cloud Setup submits the use case form for the customer when the account has none.

Non-goals: lifting AWS's own "not available for this account" block (only AWS can); Azure and GCP (unchanged).

Anti-goals: a portal whose default model is refused; a deploy that fails, or plans a change every time, because the
account already has a form; a website value AWS rejects.

## Part 1: model check and fallback (chart, duplo-ai-helm)

Approaches considered:

1. **boto3 in `setup.py` (picked).** The setup Job runs as the backend's service account, which may assume
   `BEDROCK_ROLE_ARN`; the duplo-agent image ships boto3. The check uses the same role the portal uses. Mirrors the
   Vertex check.
2. Hand-signed SigV4 with the standard library: no dependency, but ~100 lines of signing code to own.
3. Checks in the `bedrock-subscription` Job (AWS CLI): a different identity, and results would have to reach the setup
   Job through a ConfigMap.

Design:

- Default `firstRunSetup.llm.models` on Bedrock, in order: Sonnet 5.5, Sonnet 5, Opus 5.5, Sonnet 4.6, Haiku 4.5
  (inference-profile prefix as today). A list set in values still replaces it.
- Before the LLM provider is created, assume the Bedrock role and send each model one Converse call with
  `maxTokens: 1`.
  - Answers: keep it.
  - `AccessDeniedException`, `ResourceNotFoundException` or `ValidationException` (refused, Legacy, unknown id): drop
    it and log the model and AWS's message.
  - Anything else (throttling, timeouts, network, cannot assume the role): keep it and log that it is unchecked, so a
    passing error never drops a model for good.
- Register the kept models; the default is the first kept one. With the default list, if all three 5.x models are
  refused, Sonnet 4.6 is the default.
- None kept: skip the provider, models and mapping, as Vertex does, and log that AWS refuses Claude in this account
  and to contact AWS (Support or Sales) to enable it.
- boto3 missing from the image: skip the check, register the list unchecked, and log it.
- `bedrockSubscription.models`: Sonnet 5 stays (already listed). PR #22 drops Claude 3 Haiku and Sonnet 4.5.

## Part 2: use case form (duplo-ai-aws-terraform + Cloud Setup wizard)

Terraform (app root's helpdesk layer):

- Variables: `use_case_company_name`, `use_case_company_website` (validation: `^https://[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/?$`,
  for example `https://example.com`), `use_case_industry`, `use_case_description` (default: a description of DuploCloud
  AI's use), `use_case_intended_users` (default `"0"`, the value AWS accepted in the test; internal users).
- `aws_bedrock_use_case_for_model_access` (AWS provider >= 6.73), created only when the account has no form. AWS
  errors when a submitted form differs from an existing one, and the form can never be changed or deleted (`destroy`
  only drops it from state; confirmed in the test account). An empty company name skips the resource.
- How "has no form" is detected is left to the builder; check first how the data source behaves when there is no form
  (it may fail the plan). Fallbacks: the Cloud Setup backend calls `GetUseCaseForModelAccess` before planning and sets a
  `submit_use_case` variable.

Wizard (AWS Helpdesk step, after the Terraform release and a catalog regenerate, as Azure did in #33):

- Company name, Company website (pattern above), Industry: required, unless the account already has a form.
- The website check gets its own message, "Enter a URL like https://example.com", instead of the generic "This value
  is not in the expected format": add an optional `pattern_message` to field specs (`build_layers.py`, `catalog.ts`,
  `wizard-state.ts`).
- Use case description and intended users: advanced, prefilled.
- A hint says Anthropic requires these once per AWS account before its Claude models answer, and they go only to AWS.

### Who receives the details (both clouds)

The customer must be able to tell, on the step itself, that these details go to their cloud provider and not to
DuploCloud. Each field's tooltip says the same.

- AWS hint: "Anthropic requires these details once per AWS account before its Claude models answer in Amazon Bedrock.
  They are submitted to AWS from your account. They are not sent to DuploCloud."
- Azure hint (reworded from "They are sent only to Microsoft, with the model deployments."): "… They are sent to
  Microsoft with the model deployments in your subscription. They are not sent to DuploCloud."
- Docs: the AWS page's manual "Submit Anthropic's use case details" step becomes "Cloud Setup submits them for you
  (or submit them yourself)", with the same sentence; the Azure page gets the same "not sent to DuploCloud" sentence.

Left to the builder: whether Industry is free text or a select (AWS accepted "Technology"; the allowed values are not
documented).

## Testing

- Part 1: unit tests for the check (answers, refused, Legacy, throttled, boto3 missing, all refused). End to end: a
  chart install on an EKS cluster in the test account, expecting Sonnet 4.6 as the default with Sonnet 4.6 and Haiku
  4.5 registered, and the refusals logged.
- Part 2: plan and apply against the test account (has a form: the resource is skipped, no error, no diff). A clean
  account that fails with "use case details have not been submitted" is still needed to see the form unlock Claude.
