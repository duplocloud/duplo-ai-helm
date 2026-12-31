"""First-run setup for a fresh DuploCloud AI install (DUPLOAI-5822).

Runs once, as the chart's post-install hook Job, on the bundled agent image (Python stdlib, plus boto3 for the
Bedrock model check when the image has it). Using the
backend's provisioning token (a 24 h Administrator API token) it seeds what a first ticket needs, the same way the
DevKit's run.sh does:

  agent -> keyless LLM provider + credential + LLM scope -> models -> System model mapping
        -> devops skill + persona -> workspace
  (and first, when the chart bundles Qdrant: Qdrant vector-database provider + API-key credential;
   and last, on Bedrock with Qdrant: the Knowledge Base's default embedding model, Cohere Embed v4)

The LLM provider is the cloud's own: Bedrock (an IAM role the backend assumes; setup first checks which Claude
models answer and registers only those), Azure Foundry (the backend's managed
identity; setup first creates the Claude deployments, best-effort) or Vertex AI (a service account the backend
impersonates; setup first checks Claude answers). When the cloud refuses Claude, the LLM steps are skipped with a
message saying why and what to do.

When the chart runs its bundled Qdrant, setup registers it as the Knowledge Base's vector-database provider with the
API key from the Qdrant Secret, so an admin can create a knowledge base without copying the key out of the cluster.
It creates no scope over that provider: the scope would hand the master key to any ticket it is attached to, and
knowledge bases get their own read-only, per-collection scope from the backend instead. On Bedrock it also registers
the default embedding model, so a knowledge base can be created straight away. The agent runs embeddings with its own
AWS identity (duploAgent.serviceAccount.irsaRoleArn), not the backend's Bedrock role, and the backend embeds a probe
string through the agent before it saves the model, so this step runs last and waits for the agent to come up.


Every step finds its record by name (or endpoint) before creating it and never changes one that exists, so a
re-run (Argo CD runs post-install hooks on every sync) is a no-op. The one exception is a System mapping that no
LLM scope backs: the backend's own LlmModelSeeder can create that on a restart, and left alone it would make every
ticket fall back to the agent pod's identity, so its pairs are replaced with ours.

The Job must never fail the Helm release, so main() always returns 0 and logs what it could not do.
"""
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

DATA = "/v1/aiservicedesk/admin/data/"
AGENT_NAME = "duplo-agent"
CREDENTIAL_NAME = "default"  # the LLM provider is named after its type, its scope "<type>-default"
MAPPING_NAME = "default models"
SKILL_NAME = "devops"
PERSONA_NAME = "devops"
QDRANT_PROVIDER_NAME = "qdrant"
QDRANT_CATEGORY = "vectorDatabase"  # BuiltInProviderCategories.VectorDatabase; the KB backend checks it
DEFAULT_WORKSPACE = "devops"
EMBED_ATTEMPTS = 12  # the backend's agent probe, retried while the agent starts (EMBED_PAUSE apart)
EMBED_PAUSE = 10
EMBED_HELP = ("the agent could not embed with %s. The agent calls Bedrock with its own AWS identity: give "
              "duploAgent.serviceAccount.irsaRoleArn bedrock:InvokeModel on it (and enable the model in the agent's "
              "region), then register it under AI Admin > Knowledge Base > Models. Backend said: %s")


def log(msg):
    print(msg, flush=True)


class ApiError(Exception):
    def __init__(self, status, message):
        super().__init__("HTTP %s: %s" % (status, message))
        self.status = status


class Api:
    """Minimal client for the backend's admin data API. Retries connection errors and 5xx."""

    def __init__(self, base, token, sleep=time.sleep, attempts=5, clock=time.monotonic, deadline=None):
        self.base = base.rstrip("/")
        self.token = token
        self.sleep = sleep
        self.attempts = attempts
        self.clock = clock
        self.deadline = float("inf") if deadline is None else deadline

    def remaining(self):
        return self.deadline - self.clock()

    def _call(self, method, path, body=None):
        url = self.base + (path if path.startswith("/") else DATA + path)
        data = None if body is None else json.dumps(body).encode()
        for attempt in range(1, self.attempts + 1):
            if self.remaining() <= 0:
                raise ApiError(0, "run budget exhausted")
            req = urllib.request.Request(url, data=data, method=method)
            req.add_header("Authorization", "Bearer " + self.token)
            if data is not None:
                req.add_header("Content-Type", "application/json")
            try:
                with urllib.request.urlopen(req, timeout=max(1, min(30, self.remaining()))) as resp:
                    raw = resp.read()
                    try:
                        return json.loads(raw) if raw else {}
                    except ValueError:
                        return {}  # e.g. /healthz answers text/plain
            except urllib.error.HTTPError as e:
                raw = e.read()
                e.close()
                try:
                    detail = json.loads(raw)
                    message = " ".join(str(detail.get(k)) for k in ("message", "errors", "code") if detail.get(k))
                except ValueError:
                    message = raw.decode(errors="replace")[:500]
                if e.code < 500 or attempt == self.attempts:
                    raise ApiError(e.code, message or e.reason)
            except (urllib.error.URLError, OSError) as e:
                if attempt == self.attempts:
                    raise ApiError(0, str(e))
            pause = min(2 ** attempt, 30, self.remaining())
            if pause <= 0:
                raise ApiError(0, "run budget exhausted")
            self.sleep(pause)

    def list(self, collection):
        data = (self._call("GET", collection) or {}).get("data") or {}
        items = data.get("items", []) if isinstance(data, dict) else data
        return [i for i in (items or []) if i.get("isActive", True)]

    def create(self, collection, body):
        return (self._call("POST", collection, body) or {}).get("data") or {}

    def get(self, path):
        try:
            return (self._call("GET", path) or {}).get("data")
        except ApiError as e:
            if e.status == 404:
                return None
            raise

    def put(self, path, body):
        return self._call("PUT", path, body)

    def post(self, path):
        return self._call("POST", path)


def _by_name(items, name):
    return next((i for i in items if (i.get("name") or "").lower() == name.lower()), None)


def _found(kind, name, entity_id):
    log("  %s %r exists (%s), leaving it alone" % (kind, name, entity_id))
    return entity_id


def _made(kind, name, entity_id):
    log("  created %s %r (%s)" % (kind, name, entity_id))
    return entity_id


def ensure_agent(api, url):
    want = url.rstrip("/")
    agent = next((a for a in api.list("AIAgents") if (a.get("endpoint") or "").rstrip("/") == want), None)
    if agent:
        return _found("agent", agent.get("name"), agent["id"])
    created = api.create("AIAgents", {
        "name": AGENT_NAME,
        "endpoint": url,
        "endpointDetails": {"path": "api/sendMessage", "method": "POST", "httpHeaders": {}},
        "doesSupportStreaming": True,
        "vendor": "claude-code",
        "metaData": {"STREAMING_ENABLED": "true"},
    })
    return _made("agent", AGENT_NAME, created["id"])


def llm_config(env):
    """(provider type, extra provider fields, credential data) for LLM_PROVIDER; None when no provider is set."""
    kind = (env.get("LLM_PROVIDER") or "").strip()
    if not kind and (env.get("BEDROCK_ROLE_ARN") or "").strip():
        kind = "bedrock"  # a chart from before LLM_PROVIDER
    if kind == "bedrock" and (env.get("BEDROCK_ROLE_ARN") or "").strip():
        return "bedrock", {}, {"region": env.get("BEDROCK_REGION", "").strip(),
                               "iamRoleArn": env["BEDROCK_ROLE_ARN"].strip()}
    if kind == "azurefoundry":
        return "azurefoundry", {}, {"baseUrl": env.get("AZURE_FOUNDRY_BASE_URL", "").strip(),
                                    "clientId": env.get("AZURE_FOUNDRY_CLIENT_ID", "").strip()}
    if kind == "gcpvertex":
        # The backend reads the Vertex project from the provider's accountId, not from the credential.
        return "gcpvertex", {"accountId": env.get("GCP_PROJECT_ID", "").strip()}, {
            "cloudRoleToAssume": env.get("GCP_SERVICE_ACCOUNT", "").strip(),
            "region": (env.get("GCP_REGION") or "global").strip()}
    return None


def _http_json(method, url, headers=None, body=None, form=None, timeout=30):
    """One HTTP call to a cloud API: (status, parsed JSON body, {} when it is not JSON). No retries."""
    headers = dict(headers or {})
    data = None
    if form is not None:
        data = urllib.parse.urlencode(form).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=max(1, timeout)) as resp:
            status, raw = resp.status, resp.read()
    except urllib.error.HTTPError as e:
        status, raw = e.code, e.read()
        e.close()
    except (urllib.error.URLError, OSError) as e:  # DNS, refused, reset, timeout: status 0, so callers can retry
        return 0, {"error": {"code": "NetworkError", "message": str(getattr(e, "reason", e))}}
    try:
        return status, (json.loads(raw) if raw else {})
    except ValueError:
        return status, {}


def _cloud_error(data):
    """(code, message) from an Azure or Google error body."""
    err = data.get("error") if isinstance(data, dict) else None
    if isinstance(err, dict):
        return str(err.get("code") or err.get("status") or ""), str(err.get("message") or "")
    return "", str(data)[:300]


AZURE_ARM_API = "2025-12-01"  # the first GA version that accepts modelProviderData (Anthropic deployments)
AZURE_NEEDS_ORGANIZATION = (
    "Azure deploys Claude only with the organization that will use it ({code}: {message}). Enter your organization's "
    "name, industry and country on the Cloud Setup Helpdesk step (Terraform: helpdesk.values.organization_name, "
    "organization_industry, organization_country; chart: firstRunSetup.llm.azureFoundry.organization), then re-run "
    "first-run setup; the LLM provider was not created.")
AZURE_NOT_AVAILABLE = (
    "Anthropic models are not available to this Azure subscription ({code}: {message}). Enable Claude for the "
    'subscription in Azure AI Foundry, or set helpdesk.values.foundry.mode to "existing" or "none"; the LLM provider '
    "was not created.")
AZURE_DEPLOYMENT_FAILED = (
    "Azure accepted the Claude deployments and then failed them ({code}: {message}). Azure fails a Claude deployment "
    "most often when Anthropic won't register the organization sent with it (organization {name}, industry "
    "{industry}, country {country}); check those on the Cloud Setup Helpdesk step (country is a two-letter code such "
    "as US). Azure's reason is in the Foundry account's Activity log. Delete the failed deployments in Azure AI "
    "Foundry, then re-run first-run setup; the LLM provider was not created.")
AZURE_EXISTING_FAILED = (
    "Claude deployments on the Foundry account already exist and are Failed: {message}. First-run setup never changes "
    "existing deployments. Delete them in Azure AI Foundry, then re-run first-run setup; the LLM provider was not "
    "created.")
AZURE_STILL_PROVISIONING = (
    "Azure is still provisioning the Claude deployments ({code}: {message}). Re-run first-run setup once they show "
    "Succeeded in Azure AI Foundry; the LLM provider was not created.")


# The industries Azure accepts on a Claude deployment; any other value fails the deployment
# (AnthropicOrganizationCreationFailed) minutes after Azure accepts it.
AZURE_INDUSTRIES = ("technology", "finance", "healthcare", "education", "retail", "manufacturing", "government",
                    "media", "other")
# Free-text industries onto the accepted ones, checked in order (health before finance: "Health Insurance").
AZURE_INDUSTRY_PATTERNS = tuple((re.compile(p), industry) for p, industry in (
    (r"\bhealth|\bmedic|\bpharma|\bhospitals?\b|\bbiotech|\blife sciences?\b", "healthcare"),
    (r"\bfinanc|\bbank|\binsur|\bfintech", "finance"),
    (r"\bedtech|\beducat|\bschool|\buniversit", "education"),
    (r"\btech|\bsoftware|\bsaas|\bit\b|\btelecom", "technology"),
    (r"\bretail|\be-?commerce", "retail"),
    (r"\bmanufactur", "manufacturing"),
    (r"\bgovernment|\bpublic sector\b|\bdefen[cs]e\b", "government"),
    (r"\bmedia\b|\bentertain|\bpublish", "media"),
))


def azure_industry(value):
    """The industry to send Azure for a free-text one: itself when Azure accepts it, else the closest, else other."""
    text = " ".join((value or "").lower().split())
    if text in AZURE_INDUSTRIES:
        return text
    return next((industry for pattern, industry in AZURE_INDUSTRY_PATTERNS if pattern.search(text)), "other")


def azure_organization(env):
    """The organization Azure requires on a Claude deployment, from the env (industry as entered, country upper-cased)."""
    return {"organizationName": (env.get("AZURE_FOUNDRY_ORG_NAME") or "").strip(),
            "industry": (env.get("AZURE_FOUNDRY_ORG_INDUSTRY") or "").strip(),
            "countryCode": (env.get("AZURE_FOUNDRY_ORG_COUNTRY") or "").strip().upper()}



def azure_arm_token(env, api):
    """An Azure Resource Manager token for the pod's workload identity (the AKS webhook injects the env). Retries,
    within the run budget, while the identity's federated credential (created just before the install) propagates."""
    path = env.get("AZURE_FEDERATED_TOKEN_FILE") or ""
    if not path or not os.path.exists(path):
        raise RuntimeError("no workload identity token (AZURE_FEDERATED_TOKEN_FILE): is the pod labelled "
                           "azure.workload.identity/use and its service account annotated with the client id?")
    with open(path) as f:
        assertion = f.read().strip()
    authority = (env.get("AZURE_AUTHORITY_HOST") or "https://login.microsoftonline.com/").rstrip("/") + "/"
    while True:
        status, data = _http_json(
            "POST", "%s%s/oauth2/v2.0/token" % (authority, env.get("AZURE_TENANT_ID", "")), form={
                "client_assertion_type": "urn:ietf:params:oauth:client-assertion-type:jwt-bearer",
                "client_assertion": assertion,
                "client_id": env.get("AZURE_CLIENT_ID", ""),
                "grant_type": "client_credentials",
                "scope": "https://management.azure.com/.default",
            }, timeout=min(30, api.remaining()))
        # No matching federated credential yet (both codes are seen while one propagates), or a network blip.
        detail = str(data.get("error_description") or "")
        pending = status == 0 or "AADSTS700213" in detail or "AADSTS70021:" in detail
        if status != 200 and pending and api.remaining() > 30:
            log("  Azure: federated credential not active yet; retrying in 10 s")
            api.sleep(10)
            continue
        break
    if status != 200 or not data.get("access_token"):
        raise RuntimeError("Azure token exchange failed (HTTP %s): %s" % (
            status, data.get("error_description") or data.get("error") or data))
    return data["access_token"]


def _arm(api, method, url, headers, body=None):
    """An Azure Resource Manager call. Retries 403 AuthorizationFailed within the run budget: the backend identity's
    role assignments are created just before the install and take minutes to apply."""
    while True:
        status, data = _http_json(method, url, headers, body=body, timeout=min(30, api.remaining()))
        if status == 403 and _cloud_error(data)[0] == "AuthorizationFailed" and api.remaining() > 30:
            log("  Azure: no access yet (role assignment still propagating); retrying in 15 s")
            api.sleep(15)
            continue
        if status == 0 and api.remaining() > 30:
            log("  Azure: network error (%s); retrying in 5 s" % _cloud_error(data)[1])
            api.sleep(5)
            continue
        return status, data


def ensure_azure_deployments(env, deployments, api):
    """Create the missing Claude deployments on the Foundry account; never touch existing ones.

    Returns (names that are ready, (code, message) of the first refusal or None)."""
    token = azure_arm_token(env, api)
    headers = {"Authorization": "Bearer " + token}
    base = (env.get("ARM_ENDPOINT") or "https://management.azure.com").rstrip("/") + \
        env["AZURE_FOUNDRY_ACCOUNT_ID"].rstrip("/") + "/deployments"
    status, data = _arm(api, "GET", "%s?api-version=%s" % (base, AZURE_ARM_API), headers)
    if status != 200:
        raise RuntimeError("listing the Foundry deployments failed (HTTP %s): %s: %s" % ((status,) + _cloud_error(data)))
    existing = {d.get("name"): d for d in data.get("value") or []}
    # Azure requires the organization using an Anthropic model on every Claude deployment.
    org = azure_organization(env)
    if all(org.values()):
        industry = azure_industry(org["industry"])
        if industry != org["industry"].lower():
            log("  industry %r is not one Azure accepts (%s); sending %r"
                % (org["industry"], ", ".join(AZURE_INDUSTRIES), industry))
        org["industry"] = industry
    properties_extra = {"modelProviderData": org} if all(org.values()) else {}
    existing_failed = []  # "name (organization …, industry …, country …)" as each was created
    ready, pending, refusal = [], [], None
    for d in deployments:
        name = d["name"]
        if name in existing:
            state = ((existing[name].get("properties") or {}).get("provisioningState") or "")
            if state.lower() in ("failed", "canceled"):
                # Never touch an existing deployment; one that can't serve is not registered.
                log("  deployment %r exists but is %s; not registered (delete it and re-run setup)" % (name, state))
                sent = (existing[name].get("properties") or {}).get("modelProviderData") or {}
                existing_failed.append("%s (organization %s, industry %s, country %s)" % (
                    name, sent.get("organizationName") or "(none)", sent.get("industry") or "(none)",
                    sent.get("countryCode") or "(none)"))
                refusal = refusal or ("ExistingDeploymentFailed", "")
            elif state.lower() == "succeeded":
                log("  deployment %r exists, leaving it alone" % name)
                ready.append(name)
            else:
                log("  deployment %r exists and is %s; waiting for it" % (name, state or "provisioning"))
                pending.append(name)
            continue
        capacity = int(d.get("capacity") or 1)
        for _ in range(2):
            status, data = _arm(api, "PUT", "%s/%s?api-version=%s" % (base, urllib.parse.quote(name), AZURE_ARM_API),
                                headers, body={
                                    "sku": {"name": "GlobalStandard", "capacity": capacity},
                                    "properties": dict(properties_extra, model={
                                        "format": "Anthropic", "name": d["model"], "version": str(d["version"])}),
                                })
            # Less Claude quota than the requested capacity: retry once with what the subscription has left.
            available = re.search(r"only (\d+) quota units are available", _cloud_error(data)[1])
            if status in (200, 201) or _cloud_error(data)[0] != "InsufficientQuota" or not available \
                    or not 0 < int(available.group(1)) < capacity:
                break
            log("  deployment %r: only %s quota units available, deploying with that" % (name, available.group(1)))
            capacity = int(available.group(1))
        if status in (200, 201):
            log("  created deployment %r (%s %s, capacity %d)" % (name, d["model"], d["version"], capacity))
            pending.append(name)
        else:
            code, message = _cloud_error(data)
            refusal = refusal or (code or "HTTP %s" % status, message)
            log("  Azure refused deployment %r (%s: %s)" % (name, code or "HTTP %s" % status, message))
    # Deployments provision asynchronously; wait (within the run budget) until each settles.
    while pending and api.remaining() > 5:
        still = []
        for name in pending:
            status, data = _arm(api, "GET", "%s/%s?api-version=%s" % (base, urllib.parse.quote(name), AZURE_ARM_API),
                                headers)
            state = ((data.get("properties") or {}).get("provisioningState") or "").lower()
            if state == "succeeded":
                ready.append(name)
            elif state in ("failed", "canceled"):
                refusal = refusal or ("DeploymentFailed", "deployment %s ended %s" % (name, state))
                log("  deployment %r ended %s" % (name, state))
            else:
                still.append(name)
        pending = still
        if pending:
            api.sleep(5)
    for name in pending:
        log("  deployment %r is still provisioning; not registered (re-run setup once it is ready)" % name)
    if refusal and refusal[0] == "ExistingDeploymentFailed":
        refusal = (refusal[0], "; ".join(existing_failed))
    if pending and not refusal:
        refusal = ("StillProvisioning", "%s still provisioning" % ", ".join(pending))
    return [d["name"] for d in deployments if d["name"] in ready], refusal


VERTEX_NOT_ENABLED = (
    "Claude is not enabled in Vertex AI Model Garden for project {project} ({code}: {message}). Enable the Anthropic "
    "Claude models there, then re-run first-run setup; the LLM provider was not created.")
VERTEX_FORBIDDEN = (
    "Vertex AI refused Claude for project {project} ({code}: {message}). Either the Anthropic Claude models are not "
    "enabled in Vertex AI Model Garden (enable them there), or the Vertex service account's roles/aiplatform.user grant "
    "is not active; then re-run first-run setup. The LLM provider was not created.")
# GCP IAM grants made just before the install usually apply within a couple of minutes, but can take up to seven.
GCP_IAM_WAIT_SECONDS = 420


def _gcp_retry(api, started, status, what):
    """True (after sleeping) when a GCP 403 or network error should be retried: IAM may still be propagating."""
    if status not in (0, 403) or api.remaining() <= 30 or api.clock() - started >= GCP_IAM_WAIT_SECONDS:
        return False
    log("  GCP: %s (HTTP %s; IAM grants can take minutes to apply); retrying in 15 s" % (what, status))
    api.sleep(15)
    return True


def gcp_vertex_token(env, api, started):
    """A token for the Vertex service account: the pod's GKE workload identity, then IAM Credentials impersonation."""
    host = env.get("GCE_METADATA_HOST") or "metadata.google.internal"
    status, data = _http_json(
        "GET", "http://%s/computeMetadata/v1/instance/service-accounts/default/token" % host,
        {"Metadata-Flavor": "Google"}, timeout=min(30, api.remaining()))
    if status != 200 or not data.get("access_token"):
        raise RuntimeError("no GKE workload identity token from the metadata server (HTTP %s): is the Job's service "
                           "account bound to the backend's Google service account?" % status)
    iam = (env.get("IAM_CREDENTIALS_ENDPOINT") or "https://iamcredentials.googleapis.com").rstrip("/")
    while True:
        status, out = _http_json(
            "POST", "%s/v1/projects/-/serviceAccounts/%s:generateAccessToken" % (iam, env["GCP_SERVICE_ACCOUNT"]),
            {"Authorization": "Bearer " + data["access_token"]},
            body={"scope": ["https://www.googleapis.com/auth/cloud-platform"]}, timeout=min(30, api.remaining()))
        if status == 200 and out.get("accessToken"):
            return out["accessToken"]
        if not _gcp_retry(api, started, status, "cannot impersonate %s yet" % env["GCP_SERVICE_ACCOUNT"]):
            raise RuntimeError("impersonating %s failed (HTTP %s): %s: %s" % (
                (env["GCP_SERVICE_ACCOUNT"], status) + _cloud_error(out)))


def vertex_endpoint(env):
    """The Vertex AI API host: global, or the region's own host (e.g. us-east5-aiplatform.googleapis.com)."""
    if (env.get("VERTEX_ENDPOINT") or "").strip():
        return env["VERTEX_ENDPOINT"].strip().rstrip("/")
    region = (env.get("GCP_REGION") or "global").strip()
    return "https://aiplatform.googleapis.com" if region == "global" else "https://%s-aiplatform.googleapis.com" % region


class VertexCheckError(RuntimeError):
    """The check call itself failed (not a 404/403 refusal): other status, or network."""


def vertex_preflight(env, model_id, api, retry_403=True, token=None, started=None):
    """One tiny request to Claude on Vertex. Returns "ok" when it answers, else (code, message, text) of the refusal,
    text being the message template to log. retry_403=False makes a 403 or network error final at once (IAM has
    already propagated once another model answered). token/started: from the caller, who mints the token once."""
    if started is None:
        started = api.clock()
    if token is None:
        token = gcp_vertex_token(env, api, started)
    region = (env.get("GCP_REGION") or "global").strip()
    url = "%s/v1/projects/%s/locations/%s/publishers/anthropic/models/%s:rawPredict" % (
        vertex_endpoint(env), env["GCP_PROJECT_ID"], region, model_id)
    while True:
        status, data = _http_json("POST", url, {"Authorization": "Bearer " + token}, body={
            "anthropic_version": "vertex-2023-10-16", "max_tokens": 1,
            "messages": [{"role": "user", "content": "ping"}],
        }, timeout=min(30, api.remaining()))
        if status == 200:
            log("  Claude answers on Vertex (%s)" % model_id)
            return "ok"
        if not retry_403 or not _gcp_retry(api, started, status, "Vertex AI refused the check call"):
            break
    code, message = _cloud_error(data)
    if status == 404:
        return str(status), message or code, VERTEX_NOT_ENABLED
    if status == 403:
        return str(status), message or code, VERTEX_FORBIDDEN
    raise VertexCheckError("Vertex check failed (HTTP %s): %s: %s" % ((status, code, message)))


def check_vertex_models(env, models, api):
    """The models that answer (order kept), and the refusals as (modelId, code, message). A 404 or, once one model has
    answered, a 403 drops the model. Before any answer a 403 is retried (IAM may still be propagating) within one
    GCP_IAM_WAIT_SECONDS window shared by all models, so a first model that 403s for good uses that window up. Any
    other error, or too little run budget left, stops the checks and keeps the rest unchecked."""
    kept, refused = [], []
    started = api.clock()
    token = gcp_vertex_token(env, api, started)  # once; a failure here (bad service account binding) fails the step
    for i, m in enumerate(models):
        if api.remaining() < BEDROCK_CHECK_SECONDS:
            log("  run budget nearly spent; registering %s unchecked" % ", ".join(x["modelId"] for x in models[i:]))
            return kept + list(models[i:]), refused
        try:
            result = vertex_preflight(env, m["modelId"], api, retry_403=not kept, token=token, started=started)
        except VertexCheckError as e:
            log("  %s unchecked (%s); registering %s unchecked" % (
                m["modelId"], e, ", ".join(x["modelId"] for x in models[i:])))
            return kept + list(models[i:]), refused
        if result == "ok":
            kept.append(m)
        else:
            code, message, _ = result
            refused.append((m["modelId"], code, message))
            log("  %s refused: %s: %s" % (m["modelId"], code, message))
    return kept, refused


BEDROCK_NOT_AVAILABLE = (
    "AWS refuses every Claude model in firstRunSetup.llm.models in this account ({detail}). Ask AWS (Support or "
    "Sales) to enable Claude in Amazon Bedrock for this account, then re-run first-run setup; the LLM provider was "
    "not created.")
BEDROCK_USE_CASE_PENDING = (
    "  {model}: AWS has no Anthropic use case details for this account yet, or received them in the last 15 minutes "
    "({message}). Registering it unchecked; submit the details in the Amazon Bedrock console if Claude keeps refusing.")
# Bedrock error codes that mean "this model will not answer in this account": refused, Legacy, or an unknown id.
BEDROCK_REFUSALS = ("AccessDeniedException", "ResourceNotFoundException", "ValidationException")
# Seconds of run budget one check call may need (connect and read timeouts, one retry).
BEDROCK_CHECK_SECONDS = 45


def make_bedrock_converse(env):
    """A function that sends one model a 1-token Converse call as the portal's Bedrock role (raises on refusal).
    None when the image has no boto3; raises when the role cannot be assumed."""
    try:
        import boto3
        from botocore.config import Config
    except ImportError:
        return None
    config = Config(connect_timeout=5, read_timeout=15, retries={"mode": "standard", "total_max_attempts": 2})
    region = env["BEDROCK_REGION"]
    creds = boto3.client("sts", region_name=region, config=config).assume_role(
        RoleArn=env["BEDROCK_ROLE_ARN"], RoleSessionName="first-run-setup")["Credentials"]
    client = boto3.client(
        "bedrock-runtime", region_name=region, config=config, aws_access_key_id=creds["AccessKeyId"],
        aws_secret_access_key=creds["SecretAccessKey"], aws_session_token=creds["SessionToken"])

    def converse(model_id):
        client.converse(modelId=model_id, messages=[{"role": "user", "content": [{"text": "ping"}]}],
                        inferenceConfig={"maxTokens": 1})
    return converse


def check_bedrock_models(models, converse, remaining=lambda: float("inf")):
    """The models that answer (order kept), and the refusals as (modelId, code, message). A refusal drops the model;
    any other error keeps it unchecked, so a passing error never drops a model for good. A missing (or just
    submitted) use case form keeps the model too: AWS answers once the form is in. A network error, or too little run
    budget left, stops the checks and keeps the rest unchecked."""
    kept, refused = [], []
    for i, m in enumerate(models):
        if remaining() < BEDROCK_CHECK_SECONDS:
            log("  run budget nearly spent; registering %s unchecked" % ", ".join(x["modelId"] for x in models[i:]))
            return kept + list(models[i:]), refused
        try:
            converse(m["modelId"])
        except Exception as e:  # noqa: BLE001 - botocore's ClientError, or anything else (network, timeout)
            err = (getattr(e, "response", None) or {}).get("Error") or {}
            code = err.get("Code") or type(e).__name__
            message = err.get("Message") or str(e)
            if code == "AccessDeniedException" and "use case" in message.lower():
                log(BEDROCK_USE_CASE_PENDING.format(model=m["modelId"], message=message))
            elif code in BEDROCK_REFUSALS:
                refused.append((m["modelId"], code, message))
                log("  %s refused: %s: %s" % (m["modelId"], code, message))
                continue
            elif not err:
                log("  %s unchecked (%s: %s); Bedrock unreachable, registering %s unchecked" % (
                    m["modelId"], code, message, ", ".join(x["modelId"] for x in models[i:])))
                return kept + list(models[i:]), refused
            else:
                log("  %s unchecked (%s: %s); registering it anyway" % (m["modelId"], code, message))
        else:
            log("  %s answers" % m["modelId"])
        kept.append(m)
    return kept, refused


def bedrock_models(env, models, converse_factory, remaining=lambda: float("inf")):
    """The Bedrock models to register, or None (logged) when AWS refuses all of them."""
    try:
        converse = converse_factory(env)
    except Exception as e:  # noqa: BLE001 - cannot assume the role etc.: register unchecked
        log("  Bedrock check skipped (%s); registering firstRunSetup.llm.models unchecked" % e)
        return models
    if converse is None:
        log("  Bedrock check skipped (boto3 missing); registering firstRunSetup.llm.models unchecked")
        return models
    kept, refused = check_bedrock_models(models, converse, remaining)
    if not kept:
        log(BEDROCK_NOT_AVAILABLE.format(detail="; ".join("%s: %s" % (mid, code) for mid, code, _ in refused)))
        return None
    return kept


def llm_models(env, api, step, provider_type, models, bedrock_converse=make_bedrock_converse):
    """The models to register after the cloud's own pre-steps, or None to skip the LLM steps (logged)."""
    if provider_type == "azurefoundry":
        deploy = json.loads(env.get("AZURE_FOUNDRY_DEPLOY") or "[]")
        if deploy and (env.get("AZURE_FOUNDRY_ACCOUNT_ID") or "").strip():
            result = step("Azure Claude deployments", ensure_azure_deployments, env, deploy, api)
            if result is None:
                log("LLM: skipping provider, models, mapping (no Claude deployments)")
                return None
            names, refusal = result
            if not names:
                code, message = refusal or ("NoDeployment", "no Claude deployment became ready")
                text = {"InvalidModelProviderData": AZURE_NEEDS_ORGANIZATION,
                        "DeploymentFailed": AZURE_DEPLOYMENT_FAILED,
                        "ExistingDeploymentFailed": AZURE_EXISTING_FAILED,
                        "StillProvisioning": AZURE_STILL_PROVISIONING}.get(code, AZURE_NOT_AVAILABLE)
                org = azure_organization(env)
                log(text.format(code=code, message=message, name=org["organizationName"] or "(none)",
                                industry=azure_industry(org["industry"]) if org["industry"] else "(none)",
                                country=org["countryCode"] or "(none)"))
                return None
            matched = [m for m in models if m["modelId"] in names]
            if not matched:
                log("LLM: skipping provider, models, mapping (none of firstRunSetup.llm.models matches a ready "
                    "deployment: %s)" % ", ".join(names))
                return None
            return matched
    if provider_type == "bedrock" and models:
        log("Bedrock check:")
        return bedrock_models(env, models, bedrock_converse, api.remaining)
    if provider_type == "gcpvertex" and models:
        result = step("Vertex check", check_vertex_models, env, models, api)
        if result is None:
            log("LLM: skipping provider, models, mapping (Vertex check failed)")
            return None
        kept, refused = result
        if not kept:
            # 404 wins: Claude is not enabled at all, whatever else was refused.
            _, code, message = next((r for r in refused if r[1] == "404"), refused[0])
            text = VERTEX_NOT_ENABLED if any(r[1] == "404" for r in refused) else VERTEX_FORBIDDEN
            log(text.format(project=env["GCP_PROJECT_ID"], code=code, message=message))
            return None
        return kept
    return models


def ensure_llm_scope(api, provider_type, provider_fields, cred_data):
    name = provider_type
    provider = _by_name(api.list("Providers"), name)
    if provider:
        _found("LLM provider", name, provider["id"])
    else:
        provider = api.create("Providers", dict(provider_fields, name=name, categoryId="llm", type=provider_type))
        _made("LLM provider", name, provider["id"])
    pid = provider["id"]

    if api.get("Providers/%s/credentials/%s" % (pid, CREDENTIAL_NAME)):
        log("  credential %r exists on the LLM provider, leaving it alone" % CREDENTIAL_NAME)
    else:
        api.create("Providers/%s/credentials" % pid, {
            "name": CREDENTIAL_NAME,
            "dataEx": [{"key": k, "value": v, "type": "string"} for k, v in cred_data.items()],
        })
        log("  created credential %r (%s)" % (CREDENTIAL_NAME, ", ".join("%s=%s" % kv for kv in cred_data.items())))

    scope_name = "%s-default" % provider_type
    scope = _by_name(api.list("Scopes"), scope_name)
    if scope:
        return _found("LLM scope", scope_name, scope["id"])
    scope = api.create("Scopes", {"name": scope_name, "providerId": pid, "credentialName": CREDENTIAL_NAME})
    return _made("LLM scope", scope_name, scope["id"])


def ensure_models(api, models, agent_id, provider_type):
    existing = api.list("Models")
    ids = []
    for m in models:
        found = next((x for x in existing if x.get("modelId") == m["modelId"]
                      and (x.get("providerType") or "").lower() == provider_type), None)
        if found:
            ids.append(_found("model", m["modelId"], found["id"]))
            continue
        created = api.create("Models", {
            "modelId": m["modelId"],
            "displayName": m["displayName"],
            "providerType": provider_type,
            "agentIds": [agent_id],
            "enabled": True,
        })
        ids.append(_made("model", m["modelId"], created["id"]))
    return ids


def ensure_system_mapping(api, model_ids, agent_id, scope_id):
    pairs = [{"modelId": mid, "agentId": agent_id, "llmScopeId": scope_id} for mid in model_ids]
    mapping = next((m for m in api.list("ModelMappings") if str(m.get("scope")).lower() == "system"), None)
    if mapping is None:
        created = api.create("ModelMappings", {
            "name": MAPPING_NAME, "scope": "System", "models": pairs, "defaultModelId": model_ids[0],
        })
        return _made("System model mapping", MAPPING_NAME, created["id"])
    if any(p.get("llmScopeId") for p in (mapping.get("models") or [])):
        return _found("System model mapping", mapping.get("name"), mapping["id"])
    body = dict(mapping, models=pairs, defaultModelId=model_ids[0])
    api.put("ModelMappings/%s" % mapping["id"], body)
    log("  System model mapping %r had no LLM provider behind it; pointed it at the LLM scope" % mapping.get("name"))
    return mapping["id"]


def ensure_persona(api, skill_md):
    skill = _by_name(api.list("skills"), SKILL_NAME)
    if skill:
        _found("skill", SKILL_NAME, skill["id"])
    else:
        skill = api.create("skills", {
            "name": SKILL_NAME, "type": "Custom", "description": "Starter DevOps skill - edit me.",
            "skillMd": skill_md, "format": "SkillMd", "metaData": {},
        })
        _made("skill", SKILL_NAME, skill["id"])
    persona = _by_name(api.list("personas"), PERSONA_NAME)
    if persona:
        return _found("persona", PERSONA_NAME, persona["id"])
    persona = api.create("personas", {
        "name": PERSONA_NAME, "description": "Starter DevOps persona - edit me.",
        "avatarUrl": "card-account-details-outline", "skillIds": [skill["id"]], "metaData": {},
    })
    return _made("persona", PERSONA_NAME, persona["id"])


def ensure_workspace(api, name, persona_id, agent_id):
    ws = _by_name(api.list("Workspaces"), name)
    if ws:
        return _found("workspace", name, ws["id"])
    # A re-run leaves an existing workspace alone, so it is created only once the persona and the agent both exist,
    # and in one call that carries both (a separate attach could fail after the create).
    missing = [n for n, v in (("persona", persona_id), ("agent", agent_id)) if not v]
    if missing:
        raise RuntimeError("not created: no %s yet; a re-run of the setup creates it once both exist" % " or ".join(missing))
    ws = api.create("Workspaces", {"name": name, "personaIds": [persona_id], "agentIds": [agent_id]})
    _made("workspace", name, ws["id"])
    return ws["id"]


def ensure_qdrant_provider(api, url, api_key):
    # The backend reads the Qdrant URL from the provider's accountId and the key from any credential's DataEx entry
    # "apiKey" (QdrantConnectionResolver), and finds Qdrant providers by the exact, lowercase type "qdrant".
    # An admin may already have registered this Qdrant under another name, so match the endpoint, not the name.
    want = url.rstrip("/")
    providers = api.list("Providers")
    provider = next((p for p in providers
                     if (p.get("type") or "").lower() == "qdrant"
                     and (p.get("accountId") or "").rstrip("/") == want), None)
    if provider:
        _found("Qdrant provider", provider.get("name"), provider["id"])
    elif _by_name(providers, QDRANT_PROVIDER_NAME):
        # Some other record holds the name: never put the bundled key on a provider that points elsewhere.
        raise RuntimeError("a provider named %r exists but is not the bundled Qdrant (%s); register it under "
                           "AI Admin > Knowledge Base with another name" % (QDRANT_PROVIDER_NAME, url))
    else:
        provider = api.create("Providers", {
            "name": QDRANT_PROVIDER_NAME,
            "description": "Bundled Qdrant (Helm chart)",
            "type": "qdrant",
            "categoryId": QDRANT_CATEGORY,
            "accountId": url,
        })
        _made("Qdrant provider", QDRANT_PROVIDER_NAME, provider["id"])
    pid = provider["id"]
    # An existing provider may carry its key under another credential name; only a provider with no credentials
    # at all gets ours (a re-run after the credential create failed).
    if provider.get("credentials") or api.get("Providers/%s/credentials/%s" % (pid, CREDENTIAL_NAME)):
        log("  the Qdrant provider has a credential, leaving it alone")
        return pid
    api.create("Providers/%s/credentials" % pid, {
        "name": CREDENTIAL_NAME,
        "dataEx": [{"key": "apiKey", "value": api_key, "type": "secret", "isSensitive": True}],
    })
    log("  created credential %r (apiKey from the Qdrant Secret)" % CREDENTIAL_NAME)  # never log the key itself
    return pid


def qdrant_config(env):
    """(url, api key) for the bundled Qdrant. Raises when the key file is missing or empty."""
    url = env["QDRANT_URL"].strip()
    with open(env.get("QDRANT_API_KEY_FILE") or "") as f:
        key = f.read().strip()
    if not key:
        raise RuntimeError("the Qdrant API key file is empty")
    return url, key


def ensure_embedding_model(api, spec, sleep):
    """Register the Knowledge Base's embedding model unless one with that model id exists. Default only if none is."""
    models = api.list("EmbeddingModels")
    model_id = spec["modelId"]
    existing = next((m for m in models if m.get("modelId") == model_id), None)
    if existing:
        return _found("embedding model", model_id, existing["id"])
    body = {
        "modelId": model_id,
        "provider": spec.get("provider") or "bedrock",
        "dimension": int(spec["dimension"]),
        "displayName": spec.get("displayName") or model_id,
        "enabled": True,
        # Never take the default from a model an admin chose: the backend keeps a single default.
        "isDefault": not any(m.get("isDefault") for m in models),
    }
    for attempt in range(1, EMBED_ATTEMPTS + 1):
        try:
            created = api.create("EmbeddingModels", body)
            return _made("embedding model", model_id, created["id"])
        except ApiError as e:
            # A failed probe answers 400 "Could not validate embedding model"; anything else is not worth a retry.
            probe = e.status == 400 and "could not validate" in str(e).lower()
            if not probe:
                raise
            if attempt == EMBED_ATTEMPTS or api.remaining() <= EMBED_PAUSE + 5:
                raise RuntimeError(EMBED_HELP % (model_id, e))
            log("  the agent can't embed yet (attempt %d/%d); retrying in %ds" % (attempt, EMBED_ATTEMPTS, EMBED_PAUSE))
            sleep(EMBED_PAUSE)



def wait_healthy(api, sleep, timeout=300):
    deadline = api.clock() + timeout
    while True:
        try:
            api._call("GET", "/healthz")
            return True
        except ApiError:
            if api.clock() > deadline or api.remaining() <= 5:
                return False
            sleep(5)


def run(env, sleep, clock, bedrock_converse=make_bedrock_converse):
    with open(env["HD_TOKEN_FILE"]) as f:
        token = f.read().strip()
    # One budget for the whole run, under the Job's activeDeadlineSeconds: a Job killed at its deadline fails the
    # post-install hook, and with it the Helm release.
    budget = float(env.get("RUN_BUDGET_SECONDS") or 150)
    api = Api(env["HD_API_BASE"], token, sleep=sleep, clock=clock, deadline=clock() + budget)
    log("First-run setup against %s" % env["HD_API_BASE"])
    if not wait_healthy(api, sleep):
        log("backend never became healthy; nothing seeded")
        return
    try:
        api.list("AIAgents")
    except ApiError as e:
        if e.status in (401, 403):
            log("setup window closed (token rejected: %s); nothing seeded" % e)
            return
        raise

    failures = []

    def step(name, fn, *args):
        log("%s:" % name)
        try:
            return fn(*args)
        except Exception as e:  # noqa: BLE001 - one failed step must not stop the others
            failures.append(name)
            log("  FAILED %s: %s" % (name, e))
            return None

    # Qdrant first: it needs neither the agent nor the LLM, and the LLM steps can spend most of the run budget.
    if (env.get("QDRANT_URL") or "").strip():
        step("Qdrant provider", lambda: ensure_qdrant_provider(api, *qdrant_config(env)))
    else:
        log("Qdrant: not bundled (qdrant.enabled=false); skipping the vector-database provider")
    agent_id = step("agent", ensure_agent, api, env["AGENT_URL"])
    llm = llm_config(env)
    if not llm:
        log("LLM: no provider given (firstRunSetup.llm: bedrock, azureFoundry or gcpVertex); "
            "skipping provider, models, mapping")
    elif agent_id:
        provider_type, provider_fields, cred_data = llm
        models = llm_models(env, api, step, provider_type, json.loads(env.get("MODELS_JSON") or "[]"),
                            bedrock_converse)
        if models == []:
            log("LLM: skipping provider, models, mapping (no models: set firstRunSetup.llm.models)")
        elif models is not None:
            scope_id = step("LLM provider", ensure_llm_scope, api, provider_type, provider_fields, cred_data)
            model_ids = step("models", ensure_models, api, models, agent_id, provider_type)
            if scope_id and model_ids:
                step("System model mapping", ensure_system_mapping, api, model_ids, agent_id, scope_id)
    with open(env["SKILL_MD_FILE"]) as f:
        skill_md = f.read()
    persona_id = step("persona", ensure_persona, api, skill_md)
    step("workspace", ensure_workspace, api, env.get("WORKSPACE_NAME") or DEFAULT_WORKSPACE, persona_id, agent_id)
    # Last: the backend probes the model through the agent, and the agent may still be starting.
    embed = json.loads(env.get("EMBEDDING_MODEL_JSON") or "null")
    if embed:
        step("embedding model", ensure_embedding_model, api, embed, sleep)
    else:
        log("Embedding model: none to register (needs Bedrock and the bundled Qdrant; firstRunSetup.embedding)")
    log("First-run setup finished%s" % (" with failures: " + ", ".join(failures) if failures else ""))


def main(env=None, sleep=time.sleep, clock=time.monotonic, bedrock_converse=make_bedrock_converse):
    env = os.environ if env is None else env
    try:
        run(env, sleep, clock, bedrock_converse)
    except Exception as e:  # noqa: BLE001 - never fail the Helm release
        log("First-run setup stopped: %s" % e)
    return 0


if __name__ == "__main__":
    sys.exit(main())
