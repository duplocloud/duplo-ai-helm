"""First-run setup for a fresh DuploCloud AI install (DUPLOAI-5822).

Runs once, as the chart's post-install hook Job, on the bundled agent image (Python stdlib only). Using the
backend's provisioning token (a 24 h Administrator API token) it seeds what a first ticket needs, the same way the
DevKit's run.sh does:

  agent -> keyless LLM provider + credential + LLM scope -> models -> System model mapping
        -> devops skill + persona -> workspace

The LLM provider is the cloud's own: Bedrock (an IAM role the backend assumes), Azure Foundry (the backend's managed
identity; setup first creates the Claude deployments, best-effort) or Vertex AI (a service account the backend
impersonates; setup first checks Claude answers). When the cloud refuses Claude, the LLM steps are skipped with a
message saying why and what to do.

Every step finds its record by name (or endpoint) before creating it and never changes one that exists, so a
re-run (Argo CD runs post-install hooks on every sync) is a no-op. The one exception is a System mapping that no
LLM scope backs: the backend's own LlmModelSeeder can create that on a restart, and left alone it would make every
ticket fall back to the agent pod's identity, so its pairs are replaced with ours.

The Job must never fail the Helm release, so main() always returns 0 and logs what it could not do.
"""
import json
import os
import sys
import time
import urllib.error
import urllib.request

DATA = "/v1/aiservicedesk/admin/data/"
AGENT_NAME = "duplo-agent"
CREDENTIAL_NAME = "default"  # the LLM provider is named after its type, its scope "<type>-default"
MAPPING_NAME = "default models"
SKILL_NAME = "devops"
PERSONA_NAME = "devops"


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


def run(env, sleep, clock):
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

    agent_id = step("agent", ensure_agent, api, env["AGENT_URL"])
    llm = llm_config(env)
    if not llm:
        log("LLM: no provider given (firstRunSetup.llm: bedrock, azureFoundry or gcpVertex); "
            "skipping provider, models, mapping")
    elif agent_id:
        provider_type, provider_fields, cred_data = llm
        scope_id = step("LLM provider", ensure_llm_scope, api, provider_type, provider_fields, cred_data)
        models = json.loads(env.get("MODELS_JSON") or "[]")
        model_ids = step("models", ensure_models, api, models, agent_id, provider_type) if models else None
        if scope_id and model_ids:
            step("System model mapping", ensure_system_mapping, api, model_ids, agent_id, scope_id)
    with open(env["SKILL_MD_FILE"]) as f:
        skill_md = f.read()
    persona_id = step("persona", ensure_persona, api, skill_md)
    step("workspace", ensure_workspace, api, env.get("WORKSPACE_NAME") or "default", persona_id, agent_id)
    log("First-run setup finished%s" % (" with failures: " + ", ".join(failures) if failures else ""))


def main(env=None, sleep=time.sleep, clock=time.monotonic):
    env = os.environ if env is None else env
    try:
        run(env, sleep, clock)
    except Exception as e:  # noqa: BLE001 - never fail the Helm release
        log("First-run setup stopped: %s" % e)
    return 0


if __name__ == "__main__":
    sys.exit(main())
