# PR #58 (`feature/DUPLOAI-2641`) — Summary of Langfuse Work

## Overview

PR #58 adds the Langfuse observability component (tracing + SSO auth proxy) to this chart, and
along the way pivots Langfuse's ClickHouse backend to share the instance added by the Audit Logs
search feature (PR #68) rather than bundling a separate one. This doc is the changelog/summary of
the whole PR — what shipped, in what order, and what bugs were found and fixed. It complements,
and deliberately doesn't duplicate,
[`2026-08-09-langfuse-component-design.md`](2026-08-09-langfuse-component-design.md), which covers
the component's architecture, configuration surface, and validation design — read that first for
the *what/why* of the design; this doc is the *what actually happened* across the PR's history.

## Timeline, grounded in the actual commit log

Commits below are `main..feature/DUPLOAI-2641` as of this PR, grouped by phase. A few commits in
this branch's history came along via merges of unrelated work (`#64` bedrock-hook fix, `#59`
frontend custom branding, `#55` model subscription, `#68` Audit Logs ClickHouse itself) rather than
being Langfuse-specific — called out below where relevant, not itemized further since they're their
own PRs.

1. **Initial chart** (`9c601b6`, `0bb46f2`, `e2147c0`) — the Langfuse + SSO auth-proxy component
   itself: `langfuse-stack` (aliased Langfuse subchart), `langfuseProxy` (the SSO bridge), secrets,
   validation. See the design doc for the full shape.
2. **Live bug fixes found during rollout**:
   - `5fa06d3` / `49d5d85` — wire up (then revert) `LOGIN_REDIRECT_URL`/`FRAME_ANCESTORS` env vars
     on the proxy.
   - `a6526c9` — bump the default proxy image to fix iframe embedding.
   - `917d610` — fix `s3.auth.rootUserSecretKey` (was breaking trace ingestion).
   - `594659a` — restrict the SSO proxy to the `Administrator` role by default.
   - `970b2b1` / `076f211` — a JWT-shared-secret fix that turned out to be the wrong diagnosis for a
     `Google login ArgumentNullException`, added then reverted. The real cause
     (`aiStudioIsMasterDisabled` not settable independently of login mode) was a values/install-flow
     gap, not a chart bug — see `STATUS.md` §13 in the external notes below.
   - `03e7d2c` — escape nginx vars in comments so `envsubst` doesn't mangle them.
3. **`duplo-agent` wiring** (`8323d70`) — connects the agent's own Langfuse env vars
   (`LANGFUSE_HOST`/`LANGFUSE_PUBLIC_KEY`/`LANGFUSE_SECRET_KEY`) so traces flow from actual agent
   turns, not just human UI sessions through the proxy.
4. **Code-review pass** (`fe05e5e`, plus one follow-up in `19f14ea`/`03e7d2c`) — ten findings fixed:
   an S3 key mismatch, a MongoDB chart regression, an XSS gap in `bridge.html`, an nginx
   `Connection`-header bug, an unencoded `redirect_uri`, hardcoded release-name fragility, a
   trailing-slash validation gap, a stale comment, a resource-policy adoption gotcha, and
   ZooKeeper over-provisioning (3 replicas → 1).
5. **The shared-ClickHouse pivot** — see the dedicated section below. Commits: `7aafa1d`
   (`startdbScripts` fix, contributed upstream into PR #68 itself), `df7a40d` (post-review defaults
   fix on `#68`), `f32ad0e` (the actual pivot: point `langfuse-stack.clickhouse` at the shared
   instance instead of bundling one).
6. **Housekeeping**: `f9ee3db` bumps the chart to `0.2.21`. Worth a note for whoever does the
   eventual release-version bump: `main` is independently at `0.3.0` post-`#68`, so this branch's
   version needs reconciling at merge time, not just carried forward as-is.

## The shared-ClickHouse decision — test/debug narrative

The design doc's [2026-09-02 addendum](2026-08-09-langfuse-component-design.md#addendum-2026-09-02-langfuse-now-shares-the-audit-logs-features-clickhouse-instance)
already covers the *what and why* at a design level (linked above — not repeated here). What that
addendum explicitly defers is the test/debug detail, which lived only in external session notes
until now:

- **Two real bugs found and fixed** while validating the shared instance live on tenant
  `lang-test`:
  - The Bitnami ClickHouse image had moved off `docker.io/bitnami/clickhouse` (Bitnami's free-tier
    registry restructuring; the repo has zero tags). First worked around live with a
    `bitnamilegacy/clickhouse` override (Bitnami's archived namespace, no security updates), then
    fixed properly in review (`d43f5c0`, `08c6483`): the image is mirrored to
    `quay.io/duplocloud/langfuse-clickhouse`, as are the Langfuse app images and the other Bitnami
    datastores — `bitnamilegacy` no longer appears anywhere on the Langfuse path. Details in the
    design doc's "Bitnami legacy images" note.
  - `initdbScripts` silently never ran the Audit Logs database-creation script — root-caused to (a)
    the Bitnami image only auto-executing `.sh` files, not raw `.sql`, and (b) a fragile
    first-boot-only detection that didn't fire reliably even after fixing the format. Fixed by
    switching to `startdbScripts` (runs on every container start, safe because the script is
    idempotent — `CREATE DATABASE IF NOT EXISTS`). This fix was contributed directly to PR #68's
    branch as commit `7aafa1d`, ahead of this PR's own pivot commit, since Audit Logs needed it too.
- **Version-compatibility check**: confirmed the external-ClickHouse field interface
  (`host`/`httpPort`/`nativePort`/`database`/`auth.*`) is stable between the shared instance's
  ClickHouse server version and what Langfuse's chart expects — no schema drift blocking the
  shared-instance approach.
- **End-to-end verification**: a real agent trace was confirmed to land in the shared ClickHouse
  instance via direct query, round-tripping through both Langfuse and the Audit Logs feature against
  the same backend with zero coordination services (no ZooKeeper, no Keeper) running at all.

## Known gaps / follow-ups

Pulled from the external session notes' open-items list — none of these block this PR, but they're
worth tracking:

- The `Administrator`-only proxy role restriction (`594659a`) hasn't been negative-tested (i.e.
  confirming a non-Administrator user is actually denied, not just that an Administrator succeeds).
  That check is enforced by the Flask app inside the `duplo-ai-sso-proxy` image, not by this chart,
  so it can only be verified against a live tenant — deferred out of this PR (review finding I14).
- **Shared-account blast radius — accepted, recorded here so the deferral is a decision, not an
  omission (I14).** Every authorized user is signed into ONE Langfuse account, which is the org
  owner of the `duplo` org. Consequences: (1) any authorized user sees every trace, and nothing
  inside Langfuse is attributable to a person — the proxy logs client IPs, not identities (and the
  login endpoint has `access_log off` to keep the bearer token out of logs), so the helpdesk
  backend's own login flow is the only place a user identity is recorded;
  (2) any authorized user can mint or read project API keys, including the agent's pair, and those
  keys work against `/api/public/*` wherever that surface is reachable (off by default at the
  Ingress, see `langfuseProxy.exposePublicApi`); (3) `/duplo_auth/creds` hands the plaintext shared
  password to any authorized browser session, so any Administrator can log in by another route and
  **change it** (through whichever password-change/reset path the Langfuse deployment has enabled),
  desyncing it from `langfuse-secrets` and locking everyone else out with no automatic recovery —
  `LANGFUSE_INIT_*` only applies on first start; recovery is a manual reset back to the Secret's value. This is the price of not having an OIDC issuer
  in the DuploCloud portal (design doc Non-Goals); the `Administrator`-only restriction above is the
  single control that bounds who "any authorized user" is.
- Debug-only image pin overrides used during live testing on `test21-values.yaml` should be dropped
  once no longer needed for troubleshooting.
- Orphaned ClickHouse/ZooKeeper PVCs on `lang-test` (`data-helpdesk-langfuse-stack-clickhouse-shard0-0`,
  `data-helpdesk-zookeeper-0`) from before the shared-instance migration were never cleaned up —
  Kubernetes PVCs outlive the StatefulSets/pods that created them.
- The `clusterEnabled` → `cluster.enabled` rename risk on a future Langfuse `2.x` upgrade (see the
  design doc addendum) — not urgent while this chart pins `1.5.x`, but will need explicit handling
  whenever that upgrade happens.
- `aiStudioIsMasterDisabled` isn't independently settable from login topology in the current
  install flow — worked around via values for this PR's own rollout, but it's a real gap in
  `helpdesk-install-skill` that should eventually be fixed there, not chart-side.

## Where to find more detail

The full session-by-session debugging notes — the live reproduction of the ClickHouse bugs, the
exact runbooks used, the code-review findings in full, and the four-config-trap analysis that
blocked Langfuse logins during early rollout — live in local, non-repo session notes (not checked
into any git repository). If you need that level of detail for a review or an incident, ask the
author for a copy rather than looking for a path in this repo, matching how the design doc's own
addendum already handles this.
