# Registry rename: drop "helpdesk" from the chart path and image names

Ticket: DUPLOAI-5745. Follow-up to DUPLOAI-4950 (product renamed to DuploCloud AI) and DUPLOAI-5744 (GitHub repos renamed).

## Intent

The product is DuploCloud AI, the GitHub repos already say `duplo-ai`, and the chart and images are about to be visible in public repos. Everything a customer types or sees in a registry path should stop saying "helpdesk". Nothing a customer already runs may break or be renamed by it.

## Goals

- The chart is installable from `oci://quay.io/duplocloud/duplo-ai`.
- The five images the chart's `values.yaml` pins, plus the upgrader's image and chart, have names without "helpdesk", and every consumer pins the new names from release 1.1.0 on.
- Every old Quay repo keeps working for pinned installs and old releases, and the deprecation is written down with an end date.
- An upgrade from a pre-rename release to 1.1.0 keeps every Deployment, Service, Secret and PVC, and the data in them.

## Non-goals

- Renaming the Helm release (`helpdesk`), the namespace, any Kubernetes resource, the MongoDB database name, or the channels bucket. Those are not registry names and renaming them touches data.
- Renaming the `backend` and `backend-core` images. They already have no "helpdesk" in them.
- Deleting old Quay repos. This ticket sets the end date for publishing to them, not for their existence.
- The stale repos `duplo-ai-helpdesk`, `duplo-ai-helpdesk-core`, `duplo-ai-helpdesk-backend`, `duplo-ai-helpdesk-backend-core` and `duplo-ai-helpdesk-devkit`. Nothing publishes to them (last pushes August to October 2026). They get a deprecation description in Quay and are otherwise left alone.
- The console marketplace. It does not reference the chart path or any image name (verified by grep of the console repo).

## Anti-goals

- Any resource rename on `helm upgrade`. A renamed PVC is lost data.
- Any pinned install, Terraform module or in-cluster upgrader that stops resolving its chart or image because a name moved.
- A rename that lands in the chart before every image it pins exists under the new name.

## Constraints that shaped the design

- **Quay has no redirects**, so old names must keep receiving releases for a while.
- **`helm push` is strict**: the OCI repo basename must equal the chart name (`pkg/registry/client.go`, strict mode on by default). So a chart named `helpdesk` can only be pushed to `.../helpdesk`.
- **`helm pull` / `install` / `upgrade` do not check the chart name against the path.** Verified in Helm `main` and in `v3.22.0`, the version the upgrader image pins. Pull validates media types, digests and tag-equals-version only. So an artifact copied to another repo path installs normally.
- **Resource names derive from the chart name** through the `helpdesk.name` / `helpdesk.fullname` helpers (`default .Chart.Name .Values.nameOverride`). Any chart rename changes them unless `nameOverride` is defaulted.
- **The in-cluster upgrader bakes the chart path in** (`chartOciUrl`, default `oci://quay.io/duplocloud/helpdesk`) and self-upgrades from `chartReleaseOciUrl` (default `oci://quay.io/duplocloud/helpdesk-upgrader`). Both are chart defaults. `install-upgrader.sh` does not set either. The self-upgrade runs `helm upgrade --reset-then-reuse-values`, so new chart defaults apply and only install-time overrides persist. Consequence: one upgrader chart version with the new defaults, published to the **old** upgrader chart path, moves every field upgrader to the new paths on its next self-upgrade. An install that set `chartOciUrl` explicitly keeps the old path, which keeps working through the deprecation window.
- **Quay robot permissions are per repo.** New repos need the same robot grants as the old ones before any CI change can push. That is an org-admin action, not a code change.
- **The Teams image is built from the Slack backend repo** (`ai-helpdesk-slack-backend/.github/workflows/ci-cd.yaml` builds both). Its rc and promote workflows only handle the Slack image today.
- **The SSO proxy problem is a tag, not a repo.** The image is already `duplo-ai-sso-proxy`. The chart pins tag `duplo-ai-sso-helpdesk-<sha>`, which is the `<branch>-<sha>` scheme on a branch of that name that no longer exists. The chart's other SSO proxy pin is the release tag `v1.0.3`.
- **Release channels** (`ai-release/release-channels/channels/*.yaml`) carry image `repository:` pins, but none of them name a helpdesk image today (verified by grep). They need no change for this ticket, only a check at cut-over.
- `crane` is already the copy tool in this org: `duplo-ai-helm/.github/mongodb-images/install-crane.sh` (pinned, checksummed) and `org/.github/.github/workflows/mirror-dhi-images.yml` (copy, then verify the destination digest equals the source digest).
- **Images are signed.** The shared `ci.yml` signs every image with cosign keyless and attaches SLSA provenance, and `scan-image/scripts/verify-signature.sh` in the org `.github` verifies them. `crane copy` moves the manifest only, not the `.sig` and `.att` tags. Charts are not signed.
- **The chart's `values.yaml` pins release tags, not shas** (`1.0.0` for the UI, Slack and Teams images). A new-name repo that only receives builds made after its producer PR never holds those tags. The upgrader's `resolve-chart-version.sh` lists the tags of whatever repo it points at and picks the highest match for the channel, so a new chart path that holds only 1.1.0 and later resolves nothing for a channel constrained below it, and nothing for a rollback.
- **The release extension dispatches `retag-release.yml` in `duplo-ai-helm`** with that repo's Quay secret, so the chart repo's robot needs write on every new image repo, not only on the new chart repos.

## Approaches considered

**A. Rename the chart to `duplo-ai` and default `nameOverride: helpdesk`.** The chart pushes natively to the new path. Resource names survive through the override. The old path gets a second package with the name swapped back. Cleaner end state, since the chart's own metadata changes too. Costs: a chart change on the upgrade path that only the override protects, and a value a customer values file could in principle clear. The ticket names this as one of its two acceptable options.

**B. Keep the chart named `helpdesk` and change only the OCI path.** Release CI keeps pushing to the old path, then copies the artifact by digest to `oci://quay.io/duplocloud/duplo-ai`. The chart does not change at all, so no upgrade can rename a resource. Cost is cosmetic: `helm ls` shows `helpdesk-1.1.0` in the chart column and the `helm.sh/chart` label keeps the old name. The ticket names this as the other acceptable option.

**C. Hard flip at one release, nothing published to the old names.** Ruled out by the ticket: Quay has no redirects and pinned installs would break.

**Picked: B**, with the internal chart rename (A) left as an optional follow-up once old releases have aged out. Reason: the ticket's hard requirement is that nothing gets renamed on upgrade. B makes that impossible rather than guarded against, and the only risk in B (Helm rejecting a chart whose name differs from its path) was checked against the source and is not there.

## Decisions

### Names

| Today | From 1.1.0 | Kind |
| --- | --- | --- |
| `oci://quay.io/duplocloud/helpdesk` | `oci://quay.io/duplocloud/duplo-ai` | chart (name stays `helpdesk`) |
| `quay.io/duplocloud/duplo-ai-helpdesk-ui` | `quay.io/duplocloud/duplo-ai-ui` | image, frontend |
| `quay.io/duplocloud/duplo-ai-helpdesk-mcp` | `quay.io/duplocloud/duplo-ai-mcp` | image, MCP server |
| `quay.io/duplocloud/helpdesk-installer` | `quay.io/duplocloud/duplo-ai-installer` | image, installer |
| `quay.io/duplocloud/ai-helpdesk-slack-backend` | `quay.io/duplocloud/duplo-ai-slack-backend` | image |
| `quay.io/duplocloud/ai-helpdesk-ms-teams-backend` | `quay.io/duplocloud/duplo-ai-teams-backend` | image |
| `quay.io/duplocloud/duplo-helpdesk-upgrader` | `quay.io/duplocloud/duplo-ai-upgrader` | image, upgrader engine |
| `oci://quay.io/duplocloud/helpdesk-upgrader` | `oci://quay.io/duplocloud/duplo-ai-upgrader-chart` | chart (name stays `helpdesk-upgrader`) |
| `duplo-ai-sso-proxy:duplo-ai-sso-helpdesk-<sha>` | `duplo-ai-sso-proxy:v1.0.3` | tag only, repo unchanged |

The first six are the ticket's own examples. The two upgrader names are my call: the ticket's list stops at the chart's `values.yaml`, but its audit line covers every `quay.io/duplocloud/*helpdesk*` repo, and the upgrader is the one consumer that would otherwise force a second migration later. The image and the chart cannot share one repo name, hence the `-chart` suffix.

### Cut-over release: 1.1.0

The ticket is tagged 1.1.0 and the chart is at 1.0.0 with 1.0.1 release candidates in flight. 1.1.0 is the first release whose `values.yaml` pins the new image names. Releases before it keep the old image names in their values even where they are also readable from the new chart path (see the backfill below). 1.0.1 may ship before or after the chart repo's producer PR, either is fine: if after, it simply appears at both paths with old-name images inside, which is the same thing the backfill does for 1.0.0.

### Dual publishing and the deprecation window

- **Images:** from the first producer PR on, CI publishes each image to the **new** name and copies every tag it pushed to the **old** name by digest. New is primary so that rc, promote and the release extension operate on the new names. Old is the copy.
- **Charts:** `helm push` to the **old** path (forced by strict mode), then copy by digest to the **new** path. Old is primary, new is the copy. Both `release.yml` and `dev-publish.yml` do this, so dev charts are testable from the new path before 1.1.0.
- **Image copies carry their signatures.** The image copy step uses `cosign copy`, which moves the image together with its `.sig` and `.att` tags and preserves the digest, so a verifier pointed at the old name during the window sees the same signed artifact. Chart copies use `crane copy`, since charts are unsigned.
- Every copy is verified the way `mirror-dhi-images.yml` does it: the destination digest must equal the source digest, or the job fails.
- **Backfill (one-off, phase 2, my call).** After the Quay repos exist, a script copies every existing release tag of each image (semver tags and their signatures, by `cosign copy`) and every chart version from 0.2.25 onward (by `crane copy`) to the new names, verifying digests. Reason: 1.1.0 must be able to pin `duplo-ai-ui:1.0.0` and friends without waiting on five teams to cut a release through rc and promote, and field upgraders that move to the new chart path must still resolve channel constraints below 1.1.0 and roll back to the version they came from. Copies within one registry are blob mounts, so the full history is cheap.
- **Window:** old names keep receiving every tag until **2027-06-30**. After that date publishing to the old **image** names stops and the repos stay readable. Deleting them is a separate decision. Six months is my call: it covers two quarters of customer Terraform updates and gives every field upgrader many self-upgrade cycles. One upgrader release on the old upgrader chart path is enough to move them (see constraints), so the window is for humans, not for the cron.
- **The two charts have no end date.** Strict `helm push` keeps the old chart paths as the primary push target for as long as the charts keep their names, so chart releases keep landing at `helpdesk` and `helpdesk-upgrader` past the window as a side effect. The deprecation note says so: the old chart paths stay published and supported, the new paths are the documented ones. Ending that needs the chart rename (approach A), which is a later ticket if anyone wants it. Decided with the ticket owner.

### Where the copy step lives

One shell step, same shape everywhere: install `crane` (reuse `install-crane.sh` by copying it, or the inline install from `mirror-dhi-images.yml`), then for each tag pushed, `crane copy src dst` and compare digests. Repos that use the shared `duplocloud-internal/.github` `ci.yml` / `cd.yml` (MCP, Slack and Teams) get an optional input on the shared workflow naming the second repo. Repos with their own build workflows (duplo-ui, ai-release) add the step directly. The chart repo adds it after each `helm push`.

### Consumers that change in 1.1.0

- `duplo-ai-helm`: `values.yaml` image repositories for frontend, helpdeskMcp, slackBackend, teamsBackend, installer, upgrader bootstrap `chartRef` and image; the langfuseProxy tag; README, RELEASE_PROCESS.md and SECURITY.md paths; `helm-build.yml`'s pull test runs against both paths.
- `duplo-ai-aws-terraform`, `duplo-ai-azure-terraform`, `duplo-ai-gcp-terraform`: `chart = "helpdesk"` becomes `chart = "duplo-ai"`; `repository` stays `oci://quay.io/duplocloud`.
- `ai-release`: upgrader `values.yaml` defaults (`image.repository`, `chartOciUrl`, `selfUpgrade.chartReleaseOciUrl`), upgrader `Dockerfile` `CHART_OCI_URL`, `install-upgrader.sh` `OCI_URL`, `install-helpdesk-with-upgrader.sh` default, `deploy.yaml` / `compare-revisions.yaml` / `chart-contract` `CHART_OCI_URL`, `build-installer-image.yaml` and `build-upgrader-image.yaml` `IMAGE`, upgrader README and CLAUDE.md. `resolve-chart-version.sh` already accepts any Quay repo.
- `devkit`: `docker-compose.yml` installer and UI images, `.env.example` tags, README.
- `helpdesk-release-extension`: `PipelineConfig.cs` repo-to-image map and `ChartOciRegistry` consumers; retag steps retag both names during the window.
- Nightly scans: `image-scans` holds no helpdesk-named image (its matrix was checked), so it does not change. Each producer repo's own `nightly-image-scan.yml` and `image-smoke.yml` switch to the new name, and its `.scan/<image-name>/` policy directory is renamed, in that repo's producer PR. The ticket's follow-up task 17twvjx4vmh is DUPLOAI-5744, the image-scans repo itself, already closed.
- `duplocloud/docs` (systems-integrator guide, licensing.md) and the `ai-ops` install skill: chart path.
- Release channels: no change today. The cut-over check greps `release-channels/channels/*.yaml` for old names.

### Order of work

Andy's split, producers before consumers, so that no consumer can pin a name that does not exist yet.

1. **Quay (org admin, not a PR).** Create the eight new repos, public, with the same robot write grants as their old counterparts, plus write for the chart repo's robot on every new image repo (the release extension retags through it). Add a description on each old image repo: deprecated, new name, publishing stops 2027-06-30. On the two old chart repos: the new path, and that this path stays published. Nothing else can start until this is done, and a missing grant on one repo fails that image's release from its producer PR onward, so the grants are checked with a `crane` push of a throwaway tag before any producer PR merges. Owner: Andy Boutte.
1b. **Backfill (one-off script, run once after step 1).** Copy existing release tags and chart versions to the new names as described above.
2. **Producers, one PR per repo, independent:** org `.github` shared workflow input, `duplo-ui`, `duplo-ai-helpdesk-mcp`, `ai-helpdesk-slack-backend` (Slack and Teams, including rc and promote for Teams), `ai-release` (installer image, upgrader image, upgrader chart), `duplo-ai-helm` (chart copy in `release.yml` and `dev-publish.yml`), `helpdesk-release-extension`. Done when `crane digest` of the newest tag matches between old and new name for every pair.
3. **Consumers, one PR per repo, after their producers are merged and have published once:** `duplo-ai-helm` values and docs, the three Terraform repos, `devkit`, `ai-release` defaults and scripts, `duplocloud/docs`, `ai-ops`. Done when `helm template` of the chart renders no `quay.io/duplocloud/*helpdesk*` image and `helm install` from the new path succeeds in `helm-build.yml`.
4. **Cut-over:** release chart 1.1.0, run the upgrade proof below, write the deprecation note into RELEASE_PROCESS.md and the ticket.

### Upgrade proof

On kind, with the Helm version the upgrader pins (3.22):

1. `helm install helpdesk oci://quay.io/duplocloud/helpdesk --version 1.0.0` (the newest pre-rename release). Record `kubectl get deploy,sts,svc,secret,pvc -o name` and every PVC UID. Write a marker document through the app.
2. `helm upgrade helpdesk oci://quay.io/duplocloud/duplo-ai --version 1.1.0`.
3. Same listing. Names identical, PVC UIDs identical, marker document present, `helm history` shows revision 2 with chart `helpdesk-1.1.0`.

The ticket asks for the same proof from 0.2.25. 0.2.25 to 1.1.0 crosses the 1.0.0 major, so a failure there belongs to 1.0.0, not to this change. Run it as well, and report it separately.

## Open

- **Target date for 1.1.0**, if there is one. The producer PRs in five other repos have to be merged and have published once before the chart PR can pin the new names.

## What's left to the builder

- Exact crane install and copy step text per repo, following `mirror-dhi-images.yml`.
- Whether the shared `ci.yml` / `cd.yml` input is cleaner than a second job in each caller. Either is fine as long as the digest check is kept.
- The SSO proxy pin moves to `v1.0.3`, the release tag the chart's other SSO proxy pin already uses, rather than a `main-<sha>` tag. The `duplo-ai-sso-helpdesk` branch that built the old tag is gone from `ai-sso-proxy` (its commit is not on the remote), so there is nothing to compare against. Settled during planning.
- Teams release tags come from the release extension's retag stage, not from rc or promote, so no Teams rc job is needed. Settled during planning.
- The wording of the deprecation descriptions in Quay and the RELEASE_PROCESS.md section.

## Verification summary

- Phase 2: for each image pair and each chart pair, `crane digest old:tag == crane digest new:tag` for the newest tag and for every backfilled tag, and `cosign verify` passes against the new image name. CI fails on mismatch.
- Phase 3: `helm template . | grep -E 'quay.io/duplocloud/[a-z0-9-]*helpdesk'` returns nothing but the release and resource names; `terraform validate` in the three module repos; `helm-build.yml` installs from the new path.
- Phase 4: the upgrade proof above, from 1.0.0 and from 0.2.25.
