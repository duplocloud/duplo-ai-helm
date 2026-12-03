"""Tests for setup.py against an in-process fake of the backend's admin data API.

Run: python3 -m unittest files/first-run-setup/test_setup.py -v
"""
import contextlib
import copy
import io
import json
import os
import sys
import tempfile
import threading
import unittest
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import setup  # noqa: E402

PREFIX = "/v1/aiservicedesk/admin/data/"
ROLE = "arn:aws:iam::123456789012:role/llm"
MODELS = [
    {"modelId": "us.anthropic.claude-sonnet-5-5", "displayName": "Claude Sonnet 5.5"},
    {"modelId": "us.anthropic.claude-opus-5-5", "displayName": "Claude Opus 5.5"},
    {"modelId": "us.anthropic.claude-haiku-4-5-20251001-v1:0", "displayName": "Claude Haiku 4.5"},
]


FIVE = [
    {"modelId": "us.anthropic.claude-sonnet-5-5", "displayName": "Claude Sonnet 5.5"},
    {"modelId": "us.anthropic.claude-sonnet-5", "displayName": "Claude Sonnet 5"},
    {"modelId": "us.anthropic.claude-opus-5-5", "displayName": "Claude Opus 5.5"},
    {"modelId": "us.anthropic.claude-sonnet-4-6", "displayName": "Claude Sonnet 4.6"},
    {"modelId": "us.anthropic.claude-haiku-4-5-20251001-v1:0", "displayName": "Claude Haiku 4.5"},
]


class FakeClientError(Exception):
    """Shaped like botocore's ClientError: .response["Error"] has Code and Message."""

    def __init__(self, code, message):
        super().__init__("%s: %s" % (code, message))
        self.response = {"Error": {"Code": code, "Message": message}}



class FakeBackend:
    """Collections keyed by lowercase name, names lowercased on create, like the real backend."""

    def __init__(self):
        self.data = {}
        self.calls = []  # (method, path)
        self.reject = False
        self.fail_5xx = False
        self.fail_create = set()  # lowercase collection names whose create answers 400
        # Azure: the Foundry account's deployments by name, and the names whose create Azure refuses ("*" = all).
        self.az_deployments = {}
        self.az_refuse = set()
        self.az_tokens = []  # client assertions the token endpoint received
        self.az_quota = {}  # deployment name -> quota units available (absent = unlimited)
        self.az_fic_pending = 0  # token exchanges that fail first (federated credential still propagating)
        self.az_forbidden = 0  # Azure calls that answer 403 AuthorizationFailed first (role assignment propagating)
        # Azure accepts a Claude deployment with any industry, then fails it (AnthropicOrganizationCreationFailed)
        # unless the industry is one Anthropic knows.
        self.az_industries = {"technology", "finance", "healthcare", "education", "retail", "manufacturing",
                              "government", "media", "other"}
        # GCP: Vertex models that answer 404 (not enabled in Model Garden), and the rawPredict bodies received.
        self.vertex_missing = set()
        self.vertex_calls = []
        self.token_calls = 0
        self.vertex_forbidden_models = set()  # models that always answer 403
        self.vertex_drop_models = set()  # models whose call is cut off without an answer (network error)
        self.az_fic_code = "AADSTS700213"  # the AADSTS code a pending federated credential answers with
        self.gcp_iam_forbidden = 0  # generateAccessToken calls that answer 403 first (token creator propagating)
        self.vertex_forbidden = 0  # rawPredict calls that answer 403 first (aiplatform.user propagating)
        self.embed_probe_fail = 0  # EmbeddingModels creates whose agent probe fails first (agent not up, no Bedrock)

    def coll(self, name):
        return self.data.setdefault(name.lower(), {})

    def seed(self, collection, entity):
        entity = dict(entity)
        entity.setdefault("id", uuid.uuid4().hex)
        entity.setdefault("isActive", True)
        self.coll(collection)[entity["id"]] = entity
        return entity

    def items(self, collection):
        return list(self.coll(collection).values())

    def writes(self):
        return [c for c in self.calls if c[0] in ("POST", "PUT", "PATCH", "DELETE")]


def make_handler(fake):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def _send(self, status, body=None):
            raw = b"" if body is None else json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def _body(self):
            n = int(self.headers.get("Content-Length") or 0)
            return json.loads(self.rfile.read(n) or b"{}")

        def _route(self, method):
            path = self.path.split("?", 1)[0]
            fake.calls.append((method, path))
            if path == "/healthz":
                # The real backend answers text/plain "Healthy", not JSON.
                raw = b"Healthy"
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
                return
            if path.endswith("/oauth2/v2.0/token") and method == "POST":
                n = int(self.headers.get("Content-Length") or 0)
                form = dict(x.split("=", 1) for x in self.rfile.read(n).decode().split("&"))
                fake.az_tokens.append(form)
                if fake.az_fic_pending > 0:
                    fake.az_fic_pending -= 1
                    return self._send(400, {"error": "invalid_client", "error_description":
                                            fake.az_fic_code + ": No matching federated identity record found"})
                return self._send(200, {"access_token": "arm-token", "expires_in": 3600})
            if "/providers/Microsoft.CognitiveServices/accounts/" in path:
                if self.headers.get("Authorization") != "Bearer arm-token":
                    return self._send(401, {"error": {"code": "Unauthorized", "message": "no"}})
                if fake.az_forbidden > 0:
                    fake.az_forbidden -= 1
                    return self._send(403, {"error": {"code": "AuthorizationFailed", "message": "no access yet"}})
                tail = path.split("/deployments", 1)[1] if "/deployments" in path else None
                if method == "GET" and tail in ("", "/"):
                    return self._send(200, {"value": list(fake.az_deployments.values())})
                name = (tail or "").strip("/")
                if method == "PUT" and name:
                    if "*" in fake.az_refuse or name in fake.az_refuse:
                        return self._send(400, {"error": {"code": "MarketplacePurchaseEligibilityFailed",
                                                          "message": "offer not eligible"}})
                    body = self._body()
                    version = (self.path.split("api-version=", 1) + [""])[1].split("&")[0]
                    # Older API versions drop modelProviderData, so Azure reports it missing.
                    if not body["properties"].get("modelProviderData") or version < "2025-12-01":
                        return self._send(400, {"error": {"code": "InvalidModelProviderData", "message":
                                                          "ModelProviderData is required for Anthropic model deployments "
                                                          "but was not provided. Please provide all required fields: "
                                                          "industry, organizationName, and countryCode."}})
                    avail = fake.az_quota.get(name)
                    if avail is not None and body["sku"]["capacity"] > avail:
                        return self._send(400, {"error": {"code": "InsufficientQuota", "message":
                                                          "Not enough quota is available to create this deployment. The "
                                                          "deployment requires %d quota units, but only %d quota units are "
                                                          "available in Tokens Per Minute (thousands) - claude." % (
                                                              body["sku"]["capacity"], avail)}})
                    industry = body["properties"]["modelProviderData"].get("industry", "")
                    state = "Succeeded" if industry.lower() in fake.az_industries else "Failed"
                    d = {"name": name, "sku": body["sku"], "properties": dict(body["properties"],
                                                                             provisioningState=state)}
                    fake.az_deployments[name] = d
                    return self._send(201, d)
                if method == "GET" and name:
                    d = fake.az_deployments.get(name)
                    return self._send(200, d) if d else self._send(404, {"error": {"code": "NotFound", "message": "no"}})
                return self._send(404, {"error": {"code": "NoRoute", "message": path}})
            if path == "/computeMetadata/v1/instance/service-accounts/default/token":
                if self.headers.get("Metadata-Flavor") != "Google":
                    return self._send(403, {"error": "missing Metadata-Flavor"})
                return self._send(200, {"access_token": "gke-token", "expires_in": 3600})
            if path.endswith(":generateAccessToken") and method == "POST":
                fake.token_calls += 1
                if self.headers.get("Authorization") != "Bearer gke-token":
                    return self._send(401, {"error": {"code": 401, "message": "no", "status": "UNAUTHENTICATED"}})
                self._body()
                if fake.gcp_iam_forbidden > 0:
                    fake.gcp_iam_forbidden -= 1
                    return self._send(403, {"error": {"code": 403, "status": "PERMISSION_DENIED", "message":
                                                      "Permission 'iam.serviceAccounts.getAccessToken' denied"}})
                return self._send(200, {"accessToken": "vertex-token", "expireTime": "2099-01-01T00:00:00Z"})
            if path.endswith(":rawPredict") and method == "POST":
                if self.headers.get("Authorization") != "Bearer vertex-token":
                    return self._send(401, {"error": {"code": 401, "message": "no", "status": "UNAUTHENTICATED"}})
                model = path.rsplit("/", 1)[1].split(":")[0]
                fake.vertex_calls.append((path, self._body()))
                if fake.vertex_forbidden > 0:
                    fake.vertex_forbidden -= 1
                    return self._send(403, {"error": {"code": 403, "status": "PERMISSION_DENIED", "message":
                                                      "Permission 'aiplatform.endpoints.predict' denied"}})
                if model in fake.vertex_drop_models:
                    self.close_connection = True
                    return self.connection.close()
                if model in fake.vertex_forbidden_models:
                    return self._send(403, {"error": {"code": 403, "status": "PERMISSION_DENIED", "message":
                                                      "Permission 'aiplatform.endpoints.predict' denied"}})
                if model in fake.vertex_missing:
                    return self._send(404, {"error": {"code": 404, "status": "NOT_FOUND", "message":
                                                      "Publisher model %s was not found" % model}})
                return self._send(200, {"content": [{"type": "text", "text": "p"}]})
            if fake.fail_5xx:
                return self._send(503, {"message": "degraded"})
            if fake.reject or self.headers.get("Authorization") != "Bearer dahp_test":
                return self._send(401, {"message": "unauthorized"})
            if not path.startswith(PREFIX):
                return self._send(404, {"message": "not found"})
            parts = path[len(PREFIX):].split("/")
            coll = parts[0]
            if method == "GET" and len(parts) == 1:
                return self._send(200, {"data": {"items": fake.items(coll)}})
            if method == "POST" and len(parts) == 1 and coll.lower() == "embeddingmodels" and fake.embed_probe_fail > 0:
                # The backend embeds a probe string through the agent before it saves the model.
                fake.embed_probe_fail -= 1
                body = self._body()
                return self._send(400, {"message": "Could not validate embedding model '%s': Embedding provider "
                                                   "call failed." % body.get("modelId")})
            if method == "POST" and len(parts) == 1:
                if coll.lower() in fake.fail_create:
                    return self._send(400, {"message": "rejected"})
                body = self._body()
                if "name" in body:
                    body["name"] = body["name"].lower()
                    if any(e.get("name") == body["name"] for e in fake.items(coll)):
                        return self._send(400, {"message": "name must be unique"})
                return self._send(201, {"data": fake.seed(coll, body)})
            entity = fake.coll(coll).get(parts[1]) if len(parts) > 1 else None
            if entity is None:
                return self._send(404, {"message": "not found"})
            if method == "GET" and len(parts) == 2:
                return self._send(200, {"data": entity})
            if method == "PUT" and len(parts) == 2:
                body = self._body()
                body["id"] = entity["id"]
                fake.coll(coll)[entity["id"]] = body
                return self._send(200, {"data": body})
            if coll.lower() == "providers" and len(parts) >= 3 and parts[2] == "credentials":
                creds = entity.setdefault("credentials", [])
                if method == "GET" and len(parts) == 4:
                    found = next((c for c in creds if c["name"].lower() == parts[3].lower()), None)
                    return self._send(200, {"data": found}) if found else self._send(404, {"message": "no"})
                if method == "POST" and len(parts) == 3:
                    body = self._body()
                    if any(c["name"].lower() == body["name"].lower() for c in creds):
                        return self._send(409, {"message": "exists"})
                    creds.append(body)
                    return self._send(201, {"data": body})
            if coll.lower() == "workspaces" and method == "POST" and len(parts) == 4 and parts[2] == "agents":
                entity.setdefault("agentIds", []).append(parts[3])
                return self._send(200)
            return self._send(404, {"message": "no route"})

        def do_GET(self):
            self._route("GET")

        def do_POST(self):
            self._route("POST")

        def do_PUT(self):
            self._route("PUT")

    return Handler


class SetupTest(unittest.TestCase):
    def setUp(self):
        self.fake = FakeBackend()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), make_handler(self.fake))
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.tmp = tempfile.TemporaryDirectory()
        token = os.path.join(self.tmp.name, "token")
        with open(token, "w") as f:
            f.write("dahp_test\n")
        skill = os.path.join(self.tmp.name, "skill.md")
        with open(skill, "w") as f:
            f.write("---\nname: devops\n---\nStarter skill.\n")
        self.env = {
            "HD_API_BASE": "http://127.0.0.1:%d" % self.server.server_address[1],
            "HD_TOKEN_FILE": token,
            "AGENT_URL": "http://test-helpdesk-duplo-agent:8000",
            "WORKSPACE_NAME": "devops",
            "LLM_PROVIDER": "bedrock",
            "BEDROCK_ROLE_ARN": ROLE,
            "BEDROCK_REGION": "us-west-2",
            "MODELS_JSON": json.dumps(MODELS),
            "SKILL_MD_FILE": skill,
        }
        # Bedrock check: model id -> (code, message) or an Exception instance to raise for it.
        self.refuse = {}
        self.converse_calls = []
        self.converse_factory = lambda env: self.fake_converse

    def fake_converse(self, model_id):
        self.converse_calls.append(model_id)
        r = self.refuse.get(model_id)
        if isinstance(r, Exception):
            raise r
        if r:
            raise FakeClientError(*r)

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.tmp.cleanup()

    def run_main(self):
        return setup.main(env=self.env, sleep=lambda s: None, bedrock_converse=self.converse_factory)

    def test_fresh_install_seeds_everything(self):
        self.assertEqual(self.run_main(), 0)
        f = self.fake

        agents = f.items("AIAgents")
        self.assertEqual(len(agents), 1)
        self.assertEqual(agents[0]["endpoint"], self.env["AGENT_URL"])
        self.assertEqual(agents[0]["endpointDetails"]["path"], "api/sendMessage")
        self.assertTrue(agents[0]["doesSupportStreaming"])

        providers = f.items("Providers")
        self.assertEqual(len(providers), 1)
        self.assertEqual((providers[0]["categoryId"], providers[0]["type"]), ("llm", "bedrock"))
        cred = providers[0]["credentials"][0]
        self.assertEqual(cred["name"], "default")
        self.assertEqual({d["key"]: d["value"] for d in cred["dataEx"]},
                         {"region": "us-west-2", "iamRoleArn": ROLE})

        scopes = f.items("Scopes")
        self.assertEqual(len(scopes), 1)
        self.assertEqual((scopes[0]["providerId"], scopes[0]["credentialName"]), (providers[0]["id"], "default"))

        models = f.items("Models")
        self.assertEqual(sorted(m["modelId"] for m in models), sorted(m["modelId"] for m in MODELS))
        self.assertTrue(all(m["providerType"] == "bedrock" and m["agentIds"] == [agents[0]["id"]] for m in models))

        mappings = f.items("ModelMappings")
        self.assertEqual(len(mappings), 1)
        self.assertEqual(mappings[0]["scope"], "System")
        self.assertEqual(len(mappings[0]["models"]), 3)
        self.assertTrue(all(p["llmScopeId"] == scopes[0]["id"] and p["agentId"] == agents[0]["id"]
                            for p in mappings[0]["models"]))
        sonnet = next(m for m in models if m["modelId"] == MODELS[0]["modelId"])
        self.assertEqual(mappings[0]["defaultModelId"], sonnet["id"])

        skills = f.items("skills")
        personas = f.items("personas")
        self.assertEqual([s["name"] for s in skills], ["devops"])
        self.assertEqual([p["name"] for p in personas], ["devops"])
        self.assertEqual(personas[0]["skillIds"], [skills[0]["id"]])

        workspaces = f.items("Workspaces")
        self.assertEqual([w["name"] for w in workspaces], ["devops"])
        self.assertEqual(workspaces[0]["personaIds"], [personas[0]["id"]])
        self.assertEqual(workspaces[0]["agentIds"], [agents[0]["id"]])

    def test_rerun_changes_nothing(self):
        self.run_main()
        before = copy.deepcopy(self.fake.data)
        self.fake.calls.clear()
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.fake.writes(), [])
        self.assertEqual(self.fake.data, before)

    def test_replaces_seeder_mapping(self):
        # The backend's LlmModelSeeder: models without a providerType, a System mapping with no LLM scope.
        agent = self.fake.seed("AIAgents", {"name": "duplo-agent", "endpoint": self.env["AGENT_URL"]})
        seeded = self.fake.seed("Models", {"modelId": MODELS[0]["modelId"], "agentIds": [agent["id"]]})
        mapping = self.fake.seed("ModelMappings", {
            "name": "default models", "scope": "System",
            "models": [{"modelId": seeded["id"], "agentId": agent["id"]}], "defaultModelId": seeded["id"]})
        self.assertEqual(self.run_main(), 0)
        mappings = self.fake.items("ModelMappings")
        self.assertEqual([m["id"] for m in mappings], [mapping["id"]])
        scope_id = self.fake.items("Scopes")[0]["id"]
        ours = {m["id"] for m in self.fake.items("Models") if m.get("providerType") == "bedrock"}
        self.assertEqual({p["modelId"] for p in mappings[0]["models"]}, ours)
        self.assertTrue(all(p["llmScopeId"] == scope_id for p in mappings[0]["models"]))
        self.assertIn(mappings[0]["defaultModelId"], ours)

    def test_keeps_admin_mapping(self):
        agent = self.fake.seed("AIAgents", {"name": "custom", "endpoint": self.env["AGENT_URL"]})
        mapping = self.fake.seed("ModelMappings", {
            "name": "mine", "scope": "System",
            "models": [{"modelId": "m1", "agentId": agent["id"], "llmScopeId": "s1"}], "defaultModelId": "m1"})
        before = copy.deepcopy(mapping)
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.fake.items("ModelMappings"), [before])
        self.assertNotIn(("PUT", PREFIX + "ModelMappings/" + mapping["id"]), self.fake.calls)

    def test_workspace_created_with_agent_in_one_call(self):
        # A separate attach call could fail after the create, and a re-run skips an existing workspace, so the
        # workspace would be left without the agent. The create carries the agent instead.
        self.assertEqual(self.run_main(), 0)
        self.assertEqual([c for c in self.fake.calls if "/agents/" in c[1]], [])
        ws = self.fake.items("Workspaces")[0]
        self.assertEqual(ws["agentIds"], [self.fake.items("AIAgents")[0]["id"]])

    def test_no_workspace_until_persona_exists(self):
        # A workspace made without its persona would stay that way (a re-run leaves an existing one alone), so it
        # waits for a run where the persona and the agent both exist.
        self.fake.fail_create = {"personas"}
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.fake.items("Workspaces"), [])
        self.fake.fail_create = set()
        self.assertEqual(self.run_main(), 0)
        ws = self.fake.items("Workspaces")
        self.assertEqual(len(ws), 1)
        self.assertEqual(ws[0]["personaIds"], [self.fake.items("personas")[0]["id"]])
        self.assertEqual(ws[0]["agentIds"], [self.fake.items("AIAgents")[0]["id"]])

    def test_no_workspace_until_agent_exists(self):
        self.fake.fail_create = {"aiagents"}
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.fake.items("Workspaces"), [])

    def test_keeps_existing_workspace(self):
        # An admin's own workspace of the same name, without the agent: left as it is.
        ws = self.fake.seed("Workspaces", {"name": "devops", "personaIds": [], "agentIds": []})
        before = copy.deepcopy(ws)
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.fake.items("Workspaces"), [before])

    def test_token_rejected_exits_zero(self):
        self.fake.reject = True
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(self.fake.writes(), [])

    def test_stops_within_budget(self):
        # A backend that is up but answers 5xx must not run the Job past its deadline (that fails the Helm hook).
        self.fake.fail_5xx = True
        self.env["RUN_BUDGET_SECONDS"] = "20"
        clock = {"now": 0.0}

        def fake_sleep(seconds):
            clock["now"] += seconds

        self.assertEqual(setup.main(env=self.env, sleep=fake_sleep, clock=lambda: clock["now"],
                                    bedrock_converse=self.converse_factory), 0)
        self.assertLessEqual(clock["now"], 20)

    def use_azure(self):
        self.env["LLM_PROVIDER"] = "azurefoundry"
        self.env["AZURE_FOUNDRY_BASE_URL"] = "https://acme.services.ai.azure.com/anthropic"
        self.env["AZURE_FOUNDRY_CLIENT_ID"] = "cid-1"
        self.env["AZURE_FOUNDRY_ACCOUNT_ID"] = ""
        self.env["AZURE_FOUNDRY_DEPLOY"] = "[]"
        self.env["MODELS_JSON"] = json.dumps([{"modelId": "claude-sonnet-4-6", "displayName": "claude-sonnet-4-6"}])

    def use_gcp(self):
        self.env["LLM_PROVIDER"] = "gcpvertex"
        self.env["GCP_PROJECT_ID"] = "proj-1"
        self.env["GCP_REGION"] = "global"
        self.env["GCP_SERVICE_ACCOUNT"] = "llm@proj-1.iam.gserviceaccount.com"
        base = self.env["HD_API_BASE"]
        self.env["GCE_METADATA_HOST"] = base.split("://", 1)[1]
        self.env["IAM_CREDENTIALS_ENDPOINT"] = base
        self.env["VERTEX_ENDPOINT"] = base
        self.env["MODELS_JSON"] = json.dumps([{"modelId": "claude-sonnet-4-6", "displayName": "Claude Sonnet 4.6"}])

    ACCOUNT = "/subscriptions/s/resourceGroups/rg/providers/Microsoft.CognitiveServices/accounts/acme"
    DEPLOY = [{"name": n, "model": n, "version": v, "capacity": 1} for n, v in
              (("claude-sonnet-4-6", "1"), ("claude-opus-4-7", "1"), ("claude-haiku-4-5", "20251001"))]

    def use_azure_deploy(self):
        self.use_azure()
        token = os.path.join(self.tmp.name, "azure-token")
        with open(token, "w") as f:
            f.write("federated-jwt")
        self.env.update({
            "AZURE_FOUNDRY_ACCOUNT_ID": self.ACCOUNT,
            "AZURE_FOUNDRY_DEPLOY": json.dumps(self.DEPLOY),
            "MODELS_JSON": json.dumps([{"modelId": d["name"], "displayName": d["name"]} for d in self.DEPLOY]),
            "AZURE_FEDERATED_TOKEN_FILE": token,
            "AZURE_CLIENT_ID": "cid-1",
            "AZURE_TENANT_ID": "tenant-1",
            "AZURE_AUTHORITY_HOST": self.env["HD_API_BASE"] + "/",
            "ARM_ENDPOINT": self.env["HD_API_BASE"],
            "AZURE_FOUNDRY_ORG_NAME": "Contoso",
            "AZURE_FOUNDRY_ORG_INDUSTRY": "Technology",
            "AZURE_FOUNDRY_ORG_COUNTRY": "US",
        })

    def run_logged(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(self.run_main(), 0)
        return out.getvalue()

    def test_azure_creates_missing_deployments(self):
        self.use_azure_deploy()
        self.fake.az_deployments["claude-haiku-4-5"] = {"name": "claude-haiku-4-5", "properties": {
            "provisioningState": "Succeeded", "model": {"format": "Anthropic", "name": "claude-haiku-4-5"}}}
        self.run_logged()
        puts = [c for c in self.fake.calls if c[0] == "PUT" and "/deployments/" in c[1]]
        self.assertEqual(sorted(c[1].rsplit("/", 1)[1] for c in puts), ["claude-opus-4-7", "claude-sonnet-4-6"])
        sonnet = self.fake.az_deployments["claude-sonnet-4-6"]
        self.assertEqual(sonnet["sku"], {"name": "GlobalStandard", "capacity": 1})
        self.assertEqual(sonnet["properties"]["model"], {"format": "Anthropic", "name": "claude-sonnet-4-6", "version": "1"})
        self.assertEqual(sonnet["properties"]["modelProviderData"],
                         {"organizationName": "Contoso", "industry": "technology", "countryCode": "US"})
        self.assertEqual(self.fake.az_tokens[0]["client_assertion"], "federated-jwt")
        self.assertEqual(sorted(m["modelId"] for m in self.fake.items("Models")),
                         ["claude-haiku-4-5", "claude-opus-4-7", "claude-sonnet-4-6"])

    def test_azure_waits_for_role_propagation(self):
        # Azure role assignments take minutes to apply; a 403 right after install is not a refusal.
        self.use_azure_deploy()
        self.fake.az_forbidden = 3
        out = self.run_logged()
        self.assertNotIn("not available", out)
        self.assertEqual(sorted(m["modelId"] for m in self.fake.items("Models")),
                         ["claude-haiku-4-5", "claude-opus-4-7", "claude-sonnet-4-6"])

    def test_azure_waits_for_federated_credential(self):
        self.use_azure_deploy()
        self.fake.az_fic_pending = 2
        out = self.run_logged()
        self.assertNotIn("FAILED", out)
        self.assertEqual(len(self.fake.items("Models")), 3)

    def test_azure_deploy_refused_skips_llm(self):
        self.use_azure_deploy()
        self.fake.az_refuse = {"*"}
        out = self.run_logged()
        for coll in ("Providers", "Scopes", "Models", "ModelMappings"):
            self.assertEqual(self.fake.items(coll), [], coll)
        self.assertEqual(len(self.fake.items("Workspaces")), 1)
        self.assertIn("Anthropic models are not available to this Azure subscription "
                      "(MarketplacePurchaseEligibilityFailed: offer not eligible)", out)
        self.assertIn('set helpdesk.values.foundry.mode to "existing" or "none"', out)

    def test_azure_without_organization_says_what_to_set(self):
        # Azure deploys Claude only with the organization using it; without it the Job names the input to set.
        self.use_azure_deploy()
        for k in ("AZURE_FOUNDRY_ORG_NAME", "AZURE_FOUNDRY_ORG_INDUSTRY", "AZURE_FOUNDRY_ORG_COUNTRY"):
            self.env[k] = ""
        out = self.run_logged()
        self.assertEqual(self.fake.items("Providers"), [])
        self.assertIn("Azure deploys Claude only with the organization that will use it", out)
        self.assertIn("Cloud Setup Helpdesk step", out)
        self.assertIn("helpdesk.values.organization_name", out)
        self.assertNotIn("not available to this Azure subscription", out)

    def test_azure_industry_sent_as_one_azure_accepts(self):
        # Azure fails a Claude deployment whose industry Anthropic doesn't know; the wizard's field is free text.
        for given, sent in (("Financial Services", "finance"), ("  HEALTHCARE ", "healthcare"),
                            ("Information Technology", "technology"), ("duploqa02", "other"), ("Law", "other"),
                            ("Hospitality", "other"), ("Mediation services", "other"), ("IT-Services", "technology"),
                            ("Item sales", "other"), ("EdTech", "education"), ("Biotech", "healthcare"),
                            ("Public Sector", "government"), ("Telecom", "technology"), ("E-Commerce", "retail")):
            with self.subTest(given=given):
                self.assertEqual(setup.azure_industry(given), sent)

    def test_azure_unknown_industry_deploys_as_other(self):
        self.use_azure_deploy()
        self.env["AZURE_FOUNDRY_ORG_INDUSTRY"] = "duploqa02"
        out = self.run_logged()
        self.assertEqual(self.fake.az_deployments["claude-sonnet-4-6"]["properties"]["modelProviderData"]["industry"],
                         "other")
        self.assertIn("industry 'duploqa02' is not one Azure accepts", out)
        self.assertEqual(len(self.fake.items("Models")), 3)

    def test_azure_failed_deployments_name_the_organization(self):
        # A deployment Azure accepts and then fails is not "Claude unavailable": say what was sent and what to do.
        self.use_azure_deploy()
        self.fake.az_industries = set()
        out = self.run_logged()
        self.assertEqual(self.fake.items("Providers"), [])
        self.assertNotIn("not available to this Azure subscription", out)
        self.assertIn("Azure accepted the Claude deployments and then failed them", out)
        self.assertIn("organization Contoso, industry technology, country US", out)
        self.assertIn("Delete the failed deployments", out)

    def test_azure_existing_failed_deployments_name_what_they_were_sent(self):
        # A re-run after a failed install: the deployments exist and are Failed with the values sent back then.
        self.use_azure_deploy()
        for d in self.DEPLOY:
            self.fake.az_deployments[d["name"]] = {"name": d["name"], "properties": {
                "provisioningState": "Failed", "model": {"format": "Anthropic", "name": d["model"]},
                "modelProviderData": {"organizationName": "qa", "industry": "duploqa02", "countryCode": "IN"}}}
        out = self.run_logged()
        self.assertEqual(self.fake.items("Providers"), [])
        self.assertNotIn("PUT", [c[0] for c in self.fake.calls if "/deployments/" in c[1]])
        self.assertIn("already exist and are Failed", out)
        self.assertIn("claude-sonnet-4-6 (organization qa, industry duploqa02, country IN)", out)
        self.assertIn("Delete them in Azure AI Foundry", out)
        self.assertNotIn("industry technology", out)

    def test_azure_fits_capacity_to_quota(self):
        # A subscription with less Claude quota than the default capacity still gets a working deployment.
        self.use_azure_deploy()
        self.env["AZURE_FOUNDRY_DEPLOY"] = json.dumps([{"name": "claude-sonnet-4-6", "model": "claude-sonnet-4-6",
                                                        "version": "1", "capacity": 80}])
        self.env["MODELS_JSON"] = json.dumps([{"modelId": "claude-sonnet-4-6", "displayName": "claude-sonnet-4-6"}])
        self.fake.az_quota = {"claude-sonnet-4-6": 30}
        self.run_logged()
        self.assertEqual(self.fake.az_deployments["claude-sonnet-4-6"]["sku"]["capacity"], 30)
        self.assertEqual([m["modelId"] for m in self.fake.items("Models")], ["claude-sonnet-4-6"])

    def test_azure_partial_deployments(self):
        self.use_azure_deploy()
        self.fake.az_refuse = {"claude-opus-4-7"}
        self.run_logged()
        self.assertEqual(sorted(m["modelId"] for m in self.fake.items("Models")),
                         ["claude-haiku-4-5", "claude-sonnet-4-6"])
        mapping = self.fake.items("ModelMappings")[0]
        sonnet = next(m for m in self.fake.items("Models") if m["modelId"] == "claude-sonnet-4-6")
        self.assertEqual(mapping["defaultModelId"], sonnet["id"])

    def test_azure_no_federated_token(self):
        self.use_azure_deploy()
        os.remove(self.env["AZURE_FEDERATED_TOKEN_FILE"])
        out = self.run_logged()
        self.assertIn("FAILED Azure Claude deployments", out)
        self.assertEqual(self.fake.items("Providers"), [])
        self.assertEqual(len(self.fake.items("Workspaces")), 1)

    def test_vertex_preflight_ok_seeds(self):
        self.use_gcp()
        self.run_logged()
        self.assertEqual(len(self.fake.vertex_calls), 1)
        path, body = self.fake.vertex_calls[0]
        self.assertEqual(path, "/v1/projects/proj-1/locations/global/publishers/anthropic/models/claude-sonnet-4-6:rawPredict")
        self.assertEqual(body["max_tokens"], 1)
        self.assertEqual(body["anthropic_version"], "vertex-2023-10-16")
        self.assertEqual(len(self.fake.items("Providers")), 1)

    def test_vertex_not_enabled_skips_llm(self):
        self.use_gcp()
        self.fake.vertex_missing = {"claude-sonnet-4-6"}
        out = self.run_logged()
        for coll in ("Providers", "Scopes", "Models", "ModelMappings"):
            self.assertEqual(self.fake.items(coll), [], coll)
        self.assertEqual(len(self.fake.items("Workspaces")), 1)
        self.assertIn("Claude is not enabled in Vertex AI Model Garden for project proj-1 (404: Publisher model "
                      "claude-sonnet-4-6 was not found). Enable the Anthropic Claude models there, then re-run "
                      "first-run setup; the LLM provider was not created.", out)

    VERTEX_SIX = ["claude-sonnet-5-5", "claude-opus-5-5", "claude-sonnet-5", "claude-sonnet-4-6", "claude-opus-4-8",
                  "claude-haiku-4-5@20251001"]

    def use_vertex_six(self):
        self.use_gcp()
        self.env["MODELS_JSON"] = json.dumps([{"modelId": m, "displayName": m} for m in self.VERTEX_SIX])

    def test_vertex_registers_only_models_that_answer(self):
        self.use_vertex_six()
        self.fake.vertex_missing = set(self.VERTEX_SIX) - {"claude-sonnet-4-6"}
        self.run_logged()
        self.assertEqual([m["modelId"] for m in self.fake.items("Models")], ["claude-sonnet-4-6"])
        self.assertEqual(self.system_mapping(), (["claude-sonnet-4-6"], "claude-sonnet-4-6"))

    def test_vertex_all_answer_keeps_order(self):
        self.use_vertex_six()
        self.run_logged()
        self.assertEqual([m["modelId"] for m in self.fake.items("Models")], self.VERTEX_SIX)
        self.assertEqual(self.system_mapping(), (self.VERTEX_SIX, self.VERTEX_SIX[0]))

    def test_vertex_none_answer_skips_llm(self):
        self.use_vertex_six()
        self.fake.vertex_missing = set(self.VERTEX_SIX)
        out = self.run_logged()
        for coll in ("Providers", "Scopes", "Models", "ModelMappings"):
            self.assertEqual(self.fake.items(coll), [], coll)
        self.assertIn("Claude is not enabled in Vertex AI Model Garden", out)

    def test_vertex_403_retried_until_first_answer(self):
        self.use_vertex_six()
        self.env["MODELS_JSON"] = json.dumps([{"modelId": m, "displayName": m} for m in self.VERTEX_SIX[:2]])
        self.fake.vertex_forbidden = 2
        self.fake.vertex_forbidden_models = {self.VERTEX_SIX[1]}
        _, slept = self.run_clocked(720)
        self.assertEqual([m["modelId"] for m in self.fake.items("Models")], [self.VERTEX_SIX[0]])
        self.assertEqual(slept, 30)  # two 15 s retries, both on the first model
        self.assertEqual(len(self.fake.vertex_calls), 4)

    def test_vertex_network_error_keeps_rest_unchecked(self):
        self.use_vertex_six()
        self.fake.vertex_drop_models = {self.VERTEX_SIX[1]}
        out = self.run_logged()
        self.assertIn("unchecked", out)
        self.assertEqual([m["modelId"] for m in self.fake.items("Models")], self.VERTEX_SIX)

    def test_vertex_all_403_names_both_causes(self):
        self.use_vertex_six()
        self.fake.vertex_forbidden_models = set(self.VERTEX_SIX)
        out, _ = self.run_clocked(3000)
        self.assertEqual(self.fake.items("Models"), [])
        self.assertIn("Vertex AI refused Claude", out)

    def test_vertex_404_wins_over_403_in_the_message(self):
        self.use_vertex_six()
        self.fake.vertex_missing = {self.VERTEX_SIX[0]}
        self.fake.vertex_forbidden_models = set(self.VERTEX_SIX[1:])
        out, _ = self.run_clocked(3000)
        self.assertEqual(self.fake.items("Models"), [])
        self.assertIn("Claude is not enabled in Vertex AI Model Garden", out)

    def test_vertex_spent_budget_registers_unchecked(self):
        self.use_vertex_six()
        self.fake.vertex_missing = set(self.VERTEX_SIX)
        out, _ = self.run_clocked(40)
        self.assertIn("run budget nearly spent", out)
        self.assertEqual(self.fake.vertex_calls, [])

    def test_vertex_mints_the_token_once(self):
        self.use_vertex_six()
        self.run_logged()
        self.assertEqual(self.fake.token_calls, 1)
        self.assertEqual(len(self.fake.vertex_calls), 6)

    def run_clocked(self, budget):
        """main() with a fake clock that advances only on sleep; returns (log, seconds slept)."""
        self.env["RUN_BUDGET_SECONDS"] = str(budget)
        clock = {"now": 0.0}

        def fake_sleep(seconds):
            clock["now"] += seconds

        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(setup.main(env=self.env, sleep=fake_sleep, clock=lambda: clock["now"],
                                    bedrock_converse=self.converse_factory), 0)
        return out.getvalue(), clock["now"]

    def test_vertex_waits_for_token_creator_grant(self):
        # GCP IAM grants made just before the install take minutes to apply; a 403 then is not a refusal.
        self.use_gcp()
        self.fake.gcp_iam_forbidden = 3
        out, _ = self.run_clocked(720)
        self.assertNotIn("FAILED", out)
        self.assertEqual(len(self.fake.items("Providers")), 1)

    def test_vertex_waits_for_aiplatform_grant(self):
        self.use_gcp()
        self.fake.vertex_forbidden = 3
        out, _ = self.run_clocked(720)
        self.assertNotIn("not enabled", out)
        self.assertEqual(len(self.fake.items("Providers")), 1)

    def test_vertex_persistent_403_names_both_causes(self):
        # A 403 that never clears is either Model Garden or the grant: say both, and stop within the budget.
        self.use_gcp()
        self.fake.vertex_forbidden = 10 ** 6
        out, slept = self.run_clocked(720)
        self.assertEqual(self.fake.items("Providers"), [])
        self.assertEqual(len(self.fake.items("Workspaces")), 1)
        self.assertIn("Vertex AI refused Claude for project proj-1", out)
        self.assertIn("Model Garden", out)
        self.assertIn("roles/aiplatform.user", out)
        self.assertLessEqual(slept, 720)

    def test_vertex_regional_endpoint(self):
        self.assertEqual(setup.vertex_endpoint({"GCP_REGION": "global"}), "https://aiplatform.googleapis.com")
        self.assertEqual(setup.vertex_endpoint({}), "https://aiplatform.googleapis.com")
        self.assertEqual(setup.vertex_endpoint({"GCP_REGION": "us-east5"}), "https://us-east5-aiplatform.googleapis.com")
        self.assertEqual(setup.vertex_endpoint({"GCP_REGION": "us-east5", "VERTEX_ENDPOINT": "http://x/"}), "http://x")

    def test_azure_waits_for_federated_credential_no_record(self):
        # A federated credential that hasn't propagated can also answer AADSTS70021.
        self.use_azure_deploy()
        self.fake.az_fic_code = "AADSTS70021"
        self.fake.az_fic_pending = 2
        out = self.run_logged()
        self.assertNotIn("FAILED", out)
        self.assertEqual(len(self.fake.items("Models")), 3)

    def test_azure_failed_existing_deployment_not_registered(self):
        self.use_azure_deploy()
        self.fake.az_deployments["claude-haiku-4-5"] = {"name": "claude-haiku-4-5", "properties": {
            "provisioningState": "Failed", "model": {"format": "Anthropic", "name": "claude-haiku-4-5"}}}
        out = self.run_logged()
        self.assertIn("deployment 'claude-haiku-4-5' exists but is Failed", out)
        self.assertEqual(sorted(m["modelId"] for m in self.fake.items("Models")),
                         ["claude-opus-4-7", "claude-sonnet-4-6"])

    def test_azure_still_provisioning_has_its_own_message(self):
        self.use_azure_deploy()
        for d in self.DEPLOY:
            self.fake.az_deployments[d["name"]] = {"name": d["name"], "properties": {
                "provisioningState": "Creating", "model": {"format": "Anthropic", "name": d["model"]}}}
        out, _ = self.run_clocked(60)
        self.assertIn("still provisioning", out)
        self.assertNotIn("not available to this Azure subscription", out)
        self.assertIn("Re-run first-run setup once", out)
        self.assertEqual(self.fake.items("Providers"), [])

    def test_azure_no_models_skips_llm(self):
        self.use_azure()
        self.env["MODELS_JSON"] = "[]"
        out = self.run_logged()
        self.assertIn("LLM: skipping provider, models, mapping (no models", out)
        for coll in ("Providers", "Scopes", "Models", "ModelMappings"):
            self.assertEqual(self.fake.items(coll), [], coll)
        self.assertEqual(len(self.fake.items("Workspaces")), 1)

    def test_network_error_is_a_status_not_an_exception(self):
        status, data = setup._http_json("GET", "http://127.0.0.1:1/x", {}, timeout=2)
        self.assertEqual(status, 0)
        self.assertEqual(setup._cloud_error(data)[0], "NetworkError")

    def test_vertex_no_metadata(self):
        self.use_gcp()
        self.env["GCE_METADATA_HOST"] = "127.0.0.1:1"
        out = self.run_logged()
        self.assertIn("FAILED Vertex check", out)
        self.assertEqual(self.fake.items("Providers"), [])
        self.assertEqual(len(self.fake.items("Workspaces")), 1)

    def test_azure_provider_seeds(self):
        self.use_azure()
        self.assertEqual(self.run_main(), 0)
        provider = self.fake.items("Providers")[0]
        self.assertEqual((provider["categoryId"], provider["type"], provider["name"]), ("llm", "azurefoundry", "azurefoundry"))
        cred = provider["credentials"][0]
        self.assertEqual({d["key"]: d["value"] for d in cred["dataEx"]},
                         {"baseUrl": "https://acme.services.ai.azure.com/anthropic", "clientId": "cid-1"})
        scope = self.fake.items("Scopes")[0]
        self.assertEqual(scope["name"], "azurefoundry-default")
        models = self.fake.items("Models")
        self.assertEqual([(m["modelId"], m["providerType"]) for m in models], [("claude-sonnet-4-6", "azurefoundry")])
        self.assertEqual(self.fake.items("ModelMappings")[0]["models"][0]["llmScopeId"], scope["id"])

    def test_gcp_provider_seeds(self):
        self.use_gcp()
        self.assertEqual(self.run_main(), 0)
        provider = self.fake.items("Providers")[0]
        self.assertEqual((provider["type"], provider["name"], provider["accountId"]), ("gcpvertex", "gcpvertex", "proj-1"))
        cred = provider["credentials"][0]
        self.assertEqual({d["key"]: d["value"] for d in cred["dataEx"]},
                         {"cloudRoleToAssume": "llm@proj-1.iam.gserviceaccount.com", "region": "global"})
        self.assertEqual(self.fake.items("Scopes")[0]["name"], "gcpvertex-default")
        self.assertEqual([m["providerType"] for m in self.fake.items("Models")], ["gcpvertex"])

    def test_no_role_skips_llm(self):
        self.env["BEDROCK_ROLE_ARN"] = ""
        self.assertEqual(self.run_main(), 0)
        self.assertEqual(len(self.fake.items("AIAgents")), 1)
        self.assertEqual(len(self.fake.items("personas")), 1)
        self.assertEqual(len(self.fake.items("Workspaces")), 1)
        for coll in ("Providers", "Scopes", "Models", "ModelMappings"):
            self.assertEqual(self.fake.items(coll), [], coll)

    def system_mapping(self):
        mappings = self.fake.items("ModelMappings")
        self.assertEqual(len(mappings), 1)
        by_id = {m["id"]: m["modelId"] for m in self.fake.items("Models")}
        return [by_id[p["modelId"]] for p in mappings[0]["models"]], by_id[mappings[0]["defaultModelId"]]

    def test_bedrock_check_all_answer_keeps_order(self):
        self.run_logged()
        self.assertEqual(self.converse_calls, [m["modelId"] for m in MODELS])
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))

    def test_bedrock_check_refused_default_falls_to_next(self):
        self.refuse = {MODELS[0]["modelId"]: (
            "AccessDeniedException", "anthropic.claude-sonnet-5-5 is not available for this account.")}
        out = self.run_logged()
        self.assertNotIn(MODELS[0]["modelId"], [m["modelId"] for m in self.fake.items("Models")])
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS[1:]], MODELS[1]["modelId"]))
        self.assertIn(MODELS[0]["modelId"], out)
        self.assertIn("is not available for this account", out)

    def test_bedrock_check_all_5x_refused_falls_back_to_sonnet_4_6(self):
        self.env["MODELS_JSON"] = json.dumps(FIVE)
        self.refuse = {m["modelId"]: ("AccessDeniedException", "not available for this account")
                       for m in FIVE[:3]}
        self.run_logged()
        self.assertEqual(self.system_mapping(),
                         ([m["modelId"] for m in FIVE[3:]], "us.anthropic.claude-sonnet-4-6"))

    def test_bedrock_check_user_list_checked_in_its_own_order(self):
        self.env["MODELS_JSON"] = json.dumps([FIVE[4], FIVE[3]])
        self.run_logged()
        self.assertEqual(self.converse_calls, [FIVE[4]["modelId"], FIVE[3]["modelId"]])
        self.assertEqual(self.system_mapping()[1], FIVE[4]["modelId"])

    def test_bedrock_check_legacy_and_unknown_dropped(self):
        self.refuse = {MODELS[0]["modelId"]: ("ResourceNotFoundException", "This model version is Legacy."),
                       MODELS[1]["modelId"]: ("ValidationException", "The provided model identifier is invalid.")}
        self.run_logged()
        self.assertEqual(self.system_mapping(), ([MODELS[2]["modelId"]], MODELS[2]["modelId"]))

    def test_bedrock_check_transient_error_keeps_model(self):
        self.refuse = {MODELS[0]["modelId"]: ("ThrottlingException", "Too many requests"),
                       MODELS[1]["modelId"]: TimeoutError("read timed out")}
        out = self.run_logged()
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))
        self.assertIn("unchecked", out)

    def test_bedrock_check_none_answer_skips_llm(self):
        self.refuse = {m["modelId"]: ("AccessDeniedException", "not available for this account") for m in MODELS}
        out = self.run_logged()
        for coll in ("Providers", "Scopes", "Models", "ModelMappings"):
            self.assertEqual(self.fake.items(coll), [], coll)
        self.assertEqual(len(self.fake.items("Workspaces")), 1)
        self.assertIn("Ask AWS (Support or Sales) to enable Claude in Amazon Bedrock", out)

    def test_bedrock_check_use_case_not_submitted_keeps_models_and_says_so(self):
        msg = ("Model use case details have not been submitted for this account. Fill out the Anthropic use case "
               "details form before using the model. If you have already filled out the form, try again in 15 minutes.")
        self.refuse = {m["modelId"]: ("AccessDeniedException", msg) for m in MODELS}
        out = self.run_logged()
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))
        self.assertIn("use case details", out)
        self.assertNotIn("Ask AWS (Support or Sales)", out)

    def test_bedrock_check_network_error_stops_checking(self):
        self.refuse = {MODELS[0]["modelId"]: TimeoutError("connect timed out")}
        out = self.run_logged()
        self.assertEqual(self.converse_calls, [MODELS[0]["modelId"]])
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))
        self.assertIn("unchecked", out)

    def test_bedrock_check_respects_run_budget(self):
        self.env["RUN_BUDGET_SECONDS"] = "40"
        out = self.run_logged()
        self.assertEqual(self.converse_calls, [])
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))
        self.assertIn("run budget", out)

    def test_bedrock_check_without_boto3_registers_unchecked(self):
        self.converse_factory = lambda env: None
        out = self.run_logged()
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))
        self.assertIn("boto3 missing", out)

    def test_bedrock_check_cannot_assume_role_registers_unchecked(self):
        def factory(env):
            raise RuntimeError("AccessDenied: sts:AssumeRole")
        self.converse_factory = factory
        out = self.run_logged()
        self.assertEqual(self.system_mapping(), ([m["modelId"] for m in MODELS], MODELS[0]["modelId"]))
        self.assertIn("sts:AssumeRole", out)
        self.assertIn("First-run setup finished\n", out)

    # -- Qdrant (bundled vector database) ------------------------------------------------------------------------

    QDRANT_URL = "http://test-helpdesk-qdrant.ns.svc:6333"
    QDRANT_KEY = "qdrant-master-key-123"

    def with_qdrant(self, key=QDRANT_KEY):
        path = os.path.join(self.tmp.name, "qdrant-api-key")
        if key is not None:
            with open(path, "w") as f:
                f.write(key + "\n")
        self.env.update(QDRANT_URL=self.QDRANT_URL, QDRANT_API_KEY_FILE=path)

    def run_quiet(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(self.run_main(), 0)
        return out.getvalue()

    def qdrant_providers(self):
        return [p for p in self.fake.items("Providers") if p.get("type") == "qdrant"]

    def test_registers_bundled_qdrant_with_its_key(self):
        self.with_qdrant()
        log = self.run_quiet()
        [q] = self.qdrant_providers()
        self.assertEqual((q["name"], q["categoryId"], q["accountId"]), ("qdrant", "vectorDatabase", self.QDRANT_URL))
        [cred] = q["credentials"]
        self.assertEqual(cred["dataEx"], [{"key": "apiKey", "value": self.QDRANT_KEY, "type": "secret",
                                           "isSensitive": True}])
        # No scope over the Qdrant provider: it would hand the master key to tickets.
        self.assertFalse([s for s in self.fake.items("Scopes") if s["providerId"] == q["id"]])
        self.assertNotIn(self.QDRANT_KEY, log)
        self.assertIn("finished\n", log)

    def test_qdrant_rerun_changes_nothing(self):
        self.with_qdrant()
        self.run_quiet()
        before = copy.deepcopy(self.fake.data)
        self.fake.calls.clear()
        self.run_quiet()
        self.assertEqual(self.fake.writes(), [])
        self.assertEqual(self.fake.data, before)

    def test_no_qdrant_when_not_bundled(self):
        log = self.run_quiet()
        self.assertEqual(self.qdrant_providers(), [])
        self.assertIn("Qdrant: not bundled", log)

    def test_keeps_admin_registered_qdrant(self):
        # An admin registered this Qdrant under another name and credential: matched by endpoint, left alone.
        self.fake.seed("Providers", {"name": "kb-store", "type": "qdrant", "categoryId": "vectorDatabase",
                                     "accountId": self.QDRANT_URL + "/",
                                     "credentials": [{"name": "admin", "dataEx": [{"key": "apiKey", "value": "k"}]}]})
        self.with_qdrant()
        self.run_quiet()
        [q] = self.qdrant_providers()
        self.assertEqual(q["name"], "kb-store")
        self.assertEqual([c["name"] for c in q["credentials"]], ["admin"])

    def test_never_puts_the_key_on_another_provider_named_qdrant(self):
        # An external Qdrant an admin named "qdrant": the bundled key must not land on it.
        other = self.fake.seed("Providers", {"name": "qdrant", "type": "qdrant", "categoryId": "vectorDatabase",
                                             "accountId": "https://qdrant.example.com:6333"})
        self.with_qdrant()
        log = self.run_quiet()
        self.assertEqual([p["id"] for p in self.qdrant_providers()], [other["id"]])
        self.assertNotIn("credentials", self.fake.coll("Providers")[other["id"]])
        self.assertIn("with failures: Qdrant provider", log)

    def test_qdrant_adds_missing_credential_on_rerun(self):
        # A first run whose credential create failed left the provider without one.
        self.fake.seed("Providers", {"name": "qdrant", "type": "qdrant", "categoryId": "vectorDatabase",
                                     "accountId": self.QDRANT_URL})
        self.with_qdrant()
        self.run_quiet()
        [q] = self.qdrant_providers()
        self.assertEqual([d["value"] for d in q["credentials"][0]["dataEx"]], [self.QDRANT_KEY])

    def test_unreadable_qdrant_key_fails_only_that_step(self):
        self.with_qdrant(key=None)
        log = self.run_quiet()
        self.assertEqual(self.qdrant_providers(), [])
        self.assertEqual([w["name"] for w in self.fake.items("Workspaces")], ["devops"])
        self.assertIn("with failures: Qdrant provider", log)

    def test_empty_qdrant_key_is_not_registered(self):
        self.with_qdrant(key="")
        log = self.run_quiet()
        self.assertEqual(self.qdrant_providers(), [])
        self.assertIn("Qdrant API key file is empty", log)

    # -- Embedding model (Knowledge Base, AWS turnkey) ---------------------------------------------------------------

    EMBED = {"modelId": "us.cohere.embed-v4:0", "dimension": 1536, "displayName": "Cohere Embed v4"}

    def with_embedding(self):
        self.with_qdrant()
        self.env["EMBEDDING_MODEL_JSON"] = json.dumps(self.EMBED)

    def test_workspace_defaults_to_devops(self):
        del self.env["WORKSPACE_NAME"]
        self.run_quiet()
        self.assertEqual([w["name"] for w in self.fake.items("Workspaces")], ["devops"])

    def test_registers_default_embedding_model(self):
        self.with_embedding()
        log = self.run_quiet()
        [m] = self.fake.items("EmbeddingModels")
        self.assertEqual((m["modelId"], m["provider"], m["dimension"], m["displayName"], m["enabled"], m["isDefault"]),
                         ("us.cohere.embed-v4:0", "bedrock", 1536, "Cohere Embed v4", True, True))
        self.assertIn("finished\n", log)

    def test_embedding_rerun_changes_nothing(self):
        self.with_embedding()
        self.run_quiet()
        before = copy.deepcopy(self.fake.data)
        self.fake.calls.clear()
        self.run_quiet()
        self.assertEqual(self.fake.writes(), [])
        self.assertEqual(self.fake.data, before)

    def test_no_embedding_model_without_config(self):
        self.with_qdrant()
        log = self.run_quiet()
        self.assertEqual(self.fake.items("EmbeddingModels"), [])
        self.assertIn("Embedding model: none to register", log)

    def test_keeps_admin_default_embedding_model(self):
        admin = self.fake.seed("EmbeddingModels", {"modelId": "amazon.titan-embed-text-v2:0", "provider": "bedrock",
                                                   "dimension": 1024, "enabled": True, "isDefault": True})
        self.with_embedding()
        self.run_quiet()
        ours = next(m for m in self.fake.items("EmbeddingModels") if m["id"] != admin["id"])
        self.assertFalse(ours["isDefault"])
        self.assertTrue(self.fake.coll("EmbeddingModels")[admin["id"]]["isDefault"])

    def test_keeps_existing_model_with_same_id(self):
        self.fake.seed("EmbeddingModels", {"modelId": "us.cohere.embed-v4:0", "provider": "bedrock",
                                           "dimension": 1536, "enabled": False, "isDefault": False})
        self.with_embedding()
        self.fake.calls.clear()
        self.run_quiet()
        self.assertFalse([c for c in self.fake.writes() if "EmbeddingModels" in c[1]])
        self.assertEqual(len(self.fake.items("EmbeddingModels")), 1)

    def test_embedding_waits_for_the_agent(self):
        # The backend probes the model through the agent, which may still be starting.
        self.with_embedding()
        self.fake.embed_probe_fail = 3
        log = self.run_quiet()
        self.assertEqual(len(self.fake.items("EmbeddingModels")), 1)
        self.assertIn("finished\n", log)

    def test_embedding_probe_keeps_failing_says_what_to_fix(self):
        self.with_embedding()
        self.fake.embed_probe_fail = 1000
        log = self.run_quiet()
        self.assertEqual(self.fake.items("EmbeddingModels"), [])
        self.assertIn("duploAgent.serviceAccount.irsaRoleArn", log)
        self.assertIn("with failures: embedding model", log)
        self.assertEqual([w["name"] for w in self.fake.items("Workspaces")], ["devops"])
        posts = [c for c in self.fake.calls if c == ("POST", PREFIX + "EmbeddingModels")]
        self.assertLessEqual(len(posts), setup.EMBED_ATTEMPTS)


if __name__ == "__main__":
    unittest.main()
