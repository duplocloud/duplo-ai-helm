# Langfuse + SSO Auth Proxy Component — Design

## Overview

Adds Langfuse (open-source LLM observability) to the chart as an optional component,
always fronted by a first-party SSO auth proxy that authenticates users against
helpdesk-backend. A single flag, `langfuse-stack.enabled`, deploys both.

## Background

Langfuse has no mechanism for trusting an upstream reverse proxy's identity headers.
Grafana solves this with `[auth.proxy] header_name = X-WEBAUTH-USER`, which is how the
`duplocloud/sso-proxy` fronting Grafana signs users in transparently. Langfuse's
self-hosting docs list only two options: its own email/password login, or a full OIDC
handshake where Langfuse is the OAuth *client* delegating to a standards-compliant
issuer. The DuploCloud portal does not expose OIDC issuer endpoints
(`/.well-known/openid-configuration` returns 404), so it cannot be used as that issuer.

The approach adopted here — the one Langfuse maintainers recommend for this situation —
is to provision a single shared account via headless initialisation, disable public
sign-up, and have the proxy sign every authorised user into that account. Access
control lives entirely at the proxy; Langfuse only ever sees the one account.

## Goals

- Deploy Langfuse and its datastores from the upstream chart, off by default.
- Gate all access behind helpdesk-backend authentication (Google OIDC).
- Users reach the Langfuse dashboard without seeing a second login screen.
- Secrets auto-generate on first install and survive upgrades.

## Non-Goals

- **Per-user attribution inside Langfuse.** Everyone shares one account. Accepted, and
  identical to the existing Grafana proxy setup, but it means Langfuse's own audit trail
  cannot distinguish users. The real access decision is recorded at the proxy.
- Making the DuploCloud portal an OIDC provider. That would remove the need for a shared
  account entirely and is the correct long-term fix, but it is a backend feature project
  in its own right.

## Design

```
Browser → ALB → langfuse-proxy (nginx + Flask)
                  │  auth_request → helpdesk-backend /admin/GetUserRoleInfo
                  └─ authenticated → langfuse-web:3000
```

1. Unauthenticated request → nginx `auth_request` fails → 302 to helpdesk-backend's
   Google login, with `redirect_uri` pointing back at the proxy's bridge page.
2. After Google auth, helpdesk-backend mints a JWT and redirects to the bridge page with
   the token in the **URL fragment** (never sent to a server).
3. The bridge page's JS reads the fragment, POSTs the token to `/duplo_auth/login` to
   establish the proxy session, fetches the shared credentials from the auth-gated
   `/duplo_auth/creds`, performs Langfuse's NextAuth credentials login, then navigates
   to the originally requested page.

## Configuration structure

| Key | Purpose |
|---|---|
| `langfuse-stack.*` | Upstream chart values (aliased dependency) |
| `langfuseProxy.*` | First-party proxy: hostname, image, shared account |

The dependency is aliased to `langfuse-stack` because the upstream chart has its own
top-level `langfuse:` key; without the alias every setting would read
`langfuse.langfuse.*`. **The alias must remain lowercase** — Helm feeds it into the
subchart's resource names, and an uppercase letter produces names the Kubernetes API
rejects (RFC 1123). `alias: langfuseStack` renders `…-langfuseStack-web-pdb`, which
fails on apply.

`langfuseProxy` is a sibling key rather than nested under `langfuse-stack` because
everything under that key is passed verbatim to the upstream subchart.

## Secrets

Subchart values are plain data — Helm never runs the template engine over `values.yaml`.
A `{{ randAlphaNum 32 }}` written there reaches the pod as that literal string, silently,
with no error. So the chart's usual `lookup | randAlphaNum` generation cannot be applied
to Langfuse's secrets directly.

Instead, `templates/langfuse-proxy/langfuse-secrets.yaml` (a real template, where
generation works) creates a Secret named **`langfuse-secrets`**, and `values.yaml` holds
only static `secretKeyRef` / `existingSecret` pointers to it.

That name is a fixed literal, not `<release>-langfuse-secrets`, because the pointer in
`values.yaml` cannot interpolate `.Release.Name`. This deviates from the chart's
`<release>-<component>` convention and means **two releases in the same namespace would
collide** on it. Safe as deployed (one release per namespace, Secrets are
namespace-scoped) but worth knowing.

All values are `lookup`-guarded so upgrades reuse them. Regenerating `encryptionKey`
would make already-encrypted data permanently unreadable.

`creds.json` is generated in that same template rather than the proxy's own Secret, so it
shares the single `$sharedPassword` variable. Generating it in a second template would
call `randAlphaNum` again and mint a *different* password on first install — Langfuse
would be seeded with one value and the proxy would authenticate with another.

## Validation

`validateRequired` fails the render when `langfuse-stack.enabled=true` and:

- `langfuseProxy.hostname` is unset;
- `langfuse-stack.langfuse.nextauth.url` is unset;
- those two point at different hosts — `NEXTAUTH_URL` must match the host users actually
  arrive on, or the OAuth callback breaks and users loop through login endlessly. This
  cannot be auto-wired for the same reason secrets can't (subchart values aren't
  templated), so it is checked instead;
- the shared-account email disagrees with `LANGFUSE_INIT_USER_EMAIL`. The two are bound
  by a YAML anchor in `values.yaml`, but a `-f` override replaces values outright and
  does not carry the anchor across.

## Two nginx behaviours worth preserving

Both were found by debugging the manual deployment; the templates encode them
deliberately and removing either reintroduces a real bug.

- `default_type text/html;` on the bridge location. nginx derives Content-Type from the
  *request* URI's extension, not the aliased file's; `/duplo_auth/bridge` has none, so it
  falls back to `application/octet-stream` and the browser downloads the page instead of
  running it.
- `/duplo_auth/creds` is served via `alias` (a static file), **not** `return`. `return`
  executes in nginx's rewrite phase, which runs *before* `auth_request` — using it makes
  the shared password readable with no authentication at all.

## Files

Created: `templates/langfuse-proxy/{deployment,service,configmap,secret,langfuse-secrets}.yaml`

Modified: `Chart.yaml`, `values.yaml`, `templates/_helpers.tpl`, `templates/ingress.yaml`,
`templates/gateway/httproute.yaml`, `README.md`

## Testing

- `helm lint` and `helm template` with the CI flags, default (disabled) → zero Langfuse
  objects; existing behaviour unchanged.
- Enabled → 73 objects; proxy Deployment/Service/ConfigMap/Secrets plus the subchart's
  web/worker/postgres/clickhouse/redis/s3.
- Every rendered resource name matches RFC 1123 (guards the alias-casing trap).
- Each validation case above fails with its intended message.
- Size guard: 509,841 bytes packaged → 679,788 estimated vs 838,860 budget (81% of
  budget; measured 2026-09-09 after the trimmed Langfuse chart below). History: 519,721
  → 692,961 before PR #68's Audit Logs ClickHouse sub-chart; 606,406 → 808,541 (96%)
  at the shared-ClickHouse pivot on 2026-09-08, which is what triggered I6.

## Notes

- **Chart size — resolved 2026-09-09 (PR #58 finding I6).** The Langfuse dependency is
  the largest single addition to this chart, and at the shared-ClickHouse pivot the
  release Secret estimate hit 96% of budget. The waste was upstream's own bundled
  `clickhouse` subchart (with its nested `zookeeper`, ~790 KB unpacked) that this chart
  never renders — `langfuse-stack.clickhouse.deploy` is rejected at render time. Simply
  deleting it from the committed tgz would not stick: `helm dependency build` (run by
  CI and both publish workflows) re-downloads every dependency from its declared
  repository and would restore the full upstream. So the fix is a republished chart:
  upstream `langfuse-1.5.38` with only the `clickhouse` dependency removed from its
  `Chart.yaml` (values and templates byte-identical), versioned `1.5.38-duplocloud.1`
  and pushed as an OCI artifact to `oci://quay.io/duplocloud/langfuse` — the same
  repo that hosts the mirrored application image, under a different tag. `Chart.yaml`
  now depends on that instead of `https://langfuse.github.io/langfuse-k8s`. Packaged
  size dropped 605,426 → 509,841 bytes (81% of budget). The chart's own `name` was
  deliberately left as `langfuse`: the vendored `langfuse.fullname` helper derives
  every resource name from `.Chart.Name`, so renaming it would have renamed
  `helpdesk-langfuse-stack-*` and broken every guard and the nginx upstream.
  **Cost:** bumping to a newer upstream Langfuse chart is no longer a one-line version
  change — re-extract the new upstream tgz, drop the `clickhouse` dependency from its
  `Chart.yaml` and `charts/`, remove `Chart.lock`, bump to `<upstream>-duplocloud.1`,
  `helm package`, `helm push … oci://quay.io/duplocloud`, then update `Chart.yaml`
  here and run `helm dependency update`.
  **Trap, hit twice now:** `helm dependency update` also re-downloads
  `charts/mongodb-15.6.26.tgz`, which carries a local patch (commit `48b072b`,
  `backup.cronjob.nodeSelector`). After any dependency update, restore it with
  `git checkout HEAD -- charts/mongodb-15.6.26.tgz` before committing. (That the
  publish workflows' own `helm dependency build` discards the same patch is a separate,
  pre-existing problem and needs its own ticket.)
- **Bitnami legacy images — all mirrored to quay.io (2026-09-09).** The
  upstream Langfuse chart itself already pins `bitnamilegacy/{postgresql,valkey,minio}`
  (Bitnami moved its free-tier images to this archived namespace in Aug 2025 after the
  original `bitnami/*` repos went empty), and the shared ClickHouse sub-chart needed
  the same `bitnamilegacy/clickhouse` override (see `clickhouse.image.repository`'s
  history) since it defaults to the now-empty `bitnami/clickhouse`. `bitnamilegacy/`
  no longer receives security updates, so this was never meant to be permanent.
  2026-09-09: mirrored `clickhouse`, `postgresql`, `valkey`, `minio`, and both
  application images `langfuse` and `langfuse-worker` (multi-arch, digest-verified
  against source with `docker buildx imagetools`) to
  `quay.io/duplocloud/langfuse-{clickhouse,postgresql,valkey,minio,worker}` and
  `quay.io/duplocloud/langfuse` — same pattern as the existing
  `quay.io/duplocloud/mongodb` mirror. All six now point there in `values.yaml`, and
  the enabled-render CI step asserts on the three image references most likely to
  drift. The Bitnami sub-charts pulled in a newer template-side
  check (`global.security.allowInsecureImages`) that refuses to render an
  unrecognized image repository; only the top-level `clickhouse` sub-chart has this
  check (postgresql/valkey/minio are older-pinned versions inside the vendored
  Langfuse chart and don't), so it's set scoped to `clickhouse.global.security...`,
  not as a chart-wide `global:` key. The `quay.io/duplocloud/langfuse` push initially
  failed with `invalid_token: authorization failed` — a per-repository write grant that
  the other five (created together) had and this one (created earlier, separately)
  lacked; Quay permissions are per-repo, not inherited from org membership. Fixed on
  the registry side the same day. `pullPolicy: IfNotPresent` (tags are exact versions)
  additionally keeps pod restarts from re-pulling at all.

## Addendum (2026-08-11): iframe embedding, and a real production incident

### iframe embedding support (undocumented at time of writing)

`langfuseProxy.embedding` (see `values.yaml`, `templates/langfuse-proxy/configmap.yaml`)
strips Langfuse's `X-Frame-Options` and `Content-Security-Policy: frame-ancestors 'none'`
headers and re-emits Langfuse's own CSP with only `frame-ancestors` narrowed to a single
trusted origin (`langfuseProxy.embedding.frameAncestors`, defaulting to
`langfuseProxy.portalHost` then `config.authFrontendBaseUrl`). This lets the helpdesk UI
embed Langfuse in an iframe (Observability → LangFuse) without disabling Langfuse's other
CSP protections. `validateRequired` fails the render if embedding is enabled with no
resolvable origin. This was implemented alongside the rest of the component but never
added to this doc — recorded here for anyone diffing the design against the code.

### Production incident: bundled datastores landed on the wrong tenant's nodes

The first real deployment of this component (a DuploCloud tenant on a shared multi-tenant
EKS cluster) hit a debugging cycle this design missed entirely: **node scheduling**.

This chart pins its own native pods (backend, mongodb, ...) to a tenant's dedicated nodes
via the top-level `nodeSelector` — set per-release by the deploying tooling, not a chart
default (the chart can't know the tenant name). `templates/langfuse-proxy/deployment.yaml`
already merges `langfuseProxy.nodeSelector` with that top-level value, so the proxy pod
was fine from the first install. But the `langfuse-stack` dependency's own pods — Langfuse
web/worker themselves, and the four bundled Bitnami subcharts (postgresql, clickhouse +
its zookeeper, redis, s3) — all default to `nodeSelector: {}` with **no** equivalent
merge. None of the Bitnami subcharts support the `global.nodeSelector` convention either
(checked directly against the vendored chart sources), so there was no way to wire this
through generically.

On the shared cluster, that let those six sub-components schedule onto **other tenants'
nodes**. DuploCloud network-isolates tenants from each other at the node/security-group
level, so those pods came up unable to reach cluster DNS or even their own siblings —
surfacing as unexplained `CrashLoopBackOff` / `P1001` / `getaddrinfo ENOTFOUND` errors with
no obvious cause, only resolved by manually tracing each Service hostname and pod's node
placement.

**Fix applied:** `templates/_helpers.tpl`'s `validateRequired` now fails the render (with
an actionable message naming every offending key) when the top-level `nodeSelector` is
non-empty (i.e. this release *is* tenant-pinned) and any of the six langfuse-stack
component `nodeSelector` fields are left empty. This can't be a default — the tenant
nodeSelector value is only known at deploy time — so the chart fails loudly instead of
letting the gap surface as a mysterious runtime connectivity failure. `values.yaml` gained
matching comments at each of the six `nodeSelector: {}` sites pointing back to this check.

Deploying tooling that renders a customer values file for this chart (e.g. this repo's
`ai-ops` skill automation) should be updated to always emit these six overrides — set to
the same value as the top-level `nodeSelector` — whenever `langfuse-stack.enabled=true` and
a tenant nodeSelector is in use, so operators hit the validation error at most once.

## Addendum (2026-09-02): Langfuse now shares the Audit Logs feature's ClickHouse instance

`main` gained a top-level `clickhouse:` sub-chart (Bitnami ClickHouse 9.4.4) when the Audit
Logs search feature (#68) merged — a second, independent ClickHouse deployment, separate
from Langfuse's own bundled one described above. Rather than run two ClickHouse instances
(and, per the "Production incident" section above, potentially two ZooKeeper ensembles) in
one release, Langfuse's `langfuse-stack.clickhouse` now defaults to pointing at that shared
instance (`deploy: false`) instead of bundling its own. **Zero coordination services run at
all in the result** — the shared instance is also single-node with no Keeper/ZooKeeper of
its own, so this isn't "ZooKeeper replaced by Keeper," it's neither.

This was validated live, end to end, before landing here — real ClickHouse/Langfuse chart
version compatibility research, two real bugs found and fixed along the way (a broken
`docker.io/bitnami/clickhouse` image reference, and `initdbScripts` silently never executing
in this Bitnami image), and a confirmed working trace round-trip through the shared
instance. The full research notes from that session (not part of this repo) go into more
depth on the compatibility checks and the exact live debugging sequence, if useful context
for review — ask the author for a copy rather than looking for a path in this repo.

Two things worth knowing if this is ever revisited:

- **`clickhouse.enabled` must be set explicitly wherever `langfuse-stack.enabled` is** — the
  two flags are independent, and unlike before this change, `clickhouse.enabled` itself now
  defaults to `false` (opt-in, changed post-review on #68). `validateRequired` fails the
  render if `langfuse-stack.clickhouse.deploy=false` (the default) is combined with
  `clickhouse.enabled=false` — exactly the state that produced a live crash-loop on
  `lang-test` before this check existed.
- **Future Langfuse chart upgrade risk:** the external-ClickHouse field interface
  (`host`/`httpPort`/`nativePort`/`database`/`auth.*`/`migration.*`) is stable across the
  `1.5.x` line and the newer `2.x` line (checked directly against both), but
  `clickhouse.clusterEnabled` (top-level in `1.5.x`) silently renames to nested
  `clickhouse.cluster.enabled` in `2.x`. A future upgrade to Langfuse `2.x` must migrate that
  value explicitly — it will not carry over on its own, and its absence would silently
  reintroduce `ON CLUSTER` DDL against a server with no such cluster defined. (Also worth
  noting: `2.x` dropped Bitnami postgres/s3 in favor of different upstream projects with
  incompatible field schemas from what this chart's `langfuse-secrets.yaml` wiring already
  assumes — a reason to stay on `1.5.x` for now, unrelated to ClickHouse.)
