# Registry Rename Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Publish the chart at `oci://quay.io/duplocloud/duplo-ai` and the seven helpdesk-named images under duplo-ai names, keep the old names receiving every tag through the deprecation window, and move every consumer to the new names for release 1.1.0 without renaming a single running resource.

**Architecture:** The chart keeps its name (`helpdesk`), so `helm push` keeps landing at the old path and CI copies the artifact by digest to the new path with crane. Images flip the other way: CI builds to the new name and copies every tag back to the old name, with cosign where the image is signed so signatures travel. One composite action in the org `.github` repo carries that copy logic for every internal producer, a one-off backfill script seeds the new repos with existing tags, and consumers change names only after their producers have published once.

**Tech Stack:** GitHub Actions (reusable workflows and a composite action), bash with stubbed-binary tests, crane v0.22.1, cosign v3.1.2 (via the org `install-cosign` action), Helm 3.22, Quay v1 tag API, OpenTofu for the Terraform modules, .NET for the release extension backend.

**Spec:** `docs/superpowers/specs/2026-12-10-registry-rename-design.md` in `duplocloud/duplo-ai-helm`.

## Global Constraints

- New names, verbatim from the spec: chart `oci://quay.io/duplocloud/duplo-ai`; images `quay.io/duplocloud/duplo-ai-ui`, `duplo-ai-mcp`, `duplo-ai-installer`, `duplo-ai-slack-backend`, `duplo-ai-teams-backend`, `duplo-ai-upgrader`; upgrader chart `oci://quay.io/duplocloud/duplo-ai-upgrader-chart`. Chart names inside `Chart.yaml` do not change (`helpdesk`, `helpdesk-upgrader`).
- The SSO proxy pin moves from tag `duplo-ai-sso-helpdesk-bd129c34d932302d39f12745b02fe99f4cb94c41` to `v1.0.3`, the release tag the chart's other SSO proxy pin already uses (values.yaml line 427). The branch that built the old tag no longer exists in `ai-sso-proxy`.
- Images: new name is primary, old name is the copy. Charts: old path is primary, new path is the copy. Every copy is verified by digest equality or the job fails.
- Signed images (anything built by the org `ci.yml`) are copied with `cosign copy --force`. Unsigned images (duplo-ui, installer, upgrader, rc and promote retags) and charts are copied with `crane copy`.
- Old image names keep receiving tags until 2027-06-30. Old chart paths have no end date.
- Backfill covers every active tag of each image repo except `cache-*` and `sha256-*`, and every chart version that is a release or an `rc.`/`hotfix` prerelease from 0.2.25 on.
- Crane pin: v0.22.1, sha256 amd64 `0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0`, arm64 `898c0cff975f898a33e8c4580bdafb0e7c02c7faa33374e946762f97c4ab7110` (from `duplo-ai-helm/.github/mongodb-images/install-crane.sh`).
- Commit messages are one line, prefixed `DUPLOAI-5745: `, no trailers. PR bodies start with `ClickUp: [DUPLOAI-5745](https://app.clickup.com/t/17twvjx4vvw)`. No ticket numbers in code except TODOs. PR base branches: `dev` for duplo-ai-helm, duplo-ai-helpdesk-mcp, ai-helpdesk-slack-backend and devkit; `master` for duplo-ui; `main` everywhere else.
- Nothing merges in Phase 2 until Task 1's grant check passes. Task 10 (chart values) merges only after Task 2's backfill has run and every Phase 2 producer has published once.

## Review Focus

- A floating tag such as `:main` or `:latest` that already exists at the destination with a different digest. Expected: the copy overwrites it and the digest check passes. Pinned in Task 3's test "overwrites a stale floating tag".
- A `tags` list with an empty entry (trailing comma) or no entries. Expected: empties are skipped, an all-empty list fails the step with a message, nothing is pushed. Pinned in Task 3.
- A Dependabot or pull-request build, which holds no registry credential. Expected: the copy step is skipped exactly like the sign step, not failed. Pinned in Task 3 (ci.yml `if:`) and checked by actionlint plus the workflow diff.
- Re-running the backfill after a partial run. Expected: tags whose destination digest already matches are skipped, nothing is deleted, the run finishes. Pinned in Task 2's test "second run copies nothing".
- A chart copy that lands but is not installable from the new path (repo private, grant missing). Expected: the release job fails after the old-path push with a message naming the new path, so the old-path release is intact and the failure is visible. Pinned in Task 9's test "helm pull failure fails the script".

---

## Phase 1: Prerequisites

### Task 1: Quay repositories and robot grants (Andy)

**Files:** none in git. Output is a message to Andy and a check script run locally.

**Interfaces:**
- Produces: eight public Quay repos under `quay.io/duplocloud` with write for the same robots the old repos have, plus write for the `duplo-ai-helm` and `ai-helpdesk-release-orchestrator` robots and the release extension's Quay scope on every new image repo.

- [ ] **Step 1: Send Andy the request**

Plain text, one line per ask, in this shape:

```
Please create these public Quay repos under quay.io/duplocloud: duplo-ai, duplo-ai-ui, duplo-ai-mcp, duplo-ai-installer, duplo-ai-slack-backend, duplo-ai-teams-backend, duplo-ai-upgrader, duplo-ai-upgrader-chart.
Please give each new repo the same robot write grants as its old counterpart (helpdesk, duplo-ai-helpdesk-ui, duplo-ai-helpdesk-mcp, helpdesk-installer, ai-helpdesk-slack-backend, ai-helpdesk-ms-teams-backend, duplo-helpdesk-upgrader, helpdesk-upgrader).
Please also give the robots used by duplo-ai-helm, ai-helpdesk-release-orchestrator and the release extension's Quay scope write on all six new image repos, since they retag release images by name.
Please set this description on each old image repo: "Deprecated. Published as quay.io/duplocloud/<new name> from release 1.1.0. Tags stop here on 2027-06-30."
Please set this description on helpdesk and helpdesk-upgrader: "Also published as oci://quay.io/duplocloud/<new path>. This path stays published."
```

- [ ] **Step 2: Check the grants once Andy confirms**

Run, logged in to Quay as the user:

```bash
for p in helpdesk:duplo-ai duplo-ai-helpdesk-ui:duplo-ai-ui duplo-ai-helpdesk-mcp:duplo-ai-mcp helpdesk-installer:duplo-ai-installer ai-helpdesk-slack-backend:duplo-ai-slack-backend ai-helpdesk-ms-teams-backend:duplo-ai-teams-backend duplo-helpdesk-upgrader:duplo-ai-upgrader helpdesk-upgrader:duplo-ai-upgrader-chart; do
  old=${p%%:*}; new=${p##*:}
  tag=$(curl -s "https://quay.io/api/v1/repository/duplocloud/$old/tag/?limit=1&onlyActiveTags=true" | jq -r '.tags[0].name')
  crane copy "quay.io/duplocloud/$old:$tag" "quay.io/duplocloud/$new:grant-probe" && crane delete "quay.io/duplocloud/$new:grant-probe" && echo "ok $new"
done
curl -s -o /dev/null -w '%{http_code}\n' https://quay.io/api/v1/repository/duplocloud/duplo-ai
```

Expected: eight `ok` lines and `200` (public). A `401` means the repo is private or missing. CI robots are checked by the first run of each Phase 2 workflow.

---

## Phase 2: Producers

### Task 2: Backfill script

**Files:**
- Create: `ai-release/scripts/backfill-registry-names.sh`
- Test: `ai-release/scripts/test/backfill-registry-names.test.sh`

**Interfaces:**
- Produces: `backfill-registry-names.sh [--dry-run] [--only <old-repo>]`. Exit 0 when every selected tag is at the destination with the source digest, 1 otherwise. Reads no env besides `PATH`. Pairs are a table inside the script, old name, new name, kind (`chart`, `image`, `signed-image`).

- [ ] **Step 1: Write the failing test**

Follow `scripts/test/aks-install.test.sh`: `W=$(mktemp -d)`, stubs in `$W/bin` for `crane`, `cosign` and `curl`, `PATH="$W/bin:$PATH"`, `check()` helper. The `curl` stub serves fixture JSON per repo and page from `$W/quay/<repo>/<page>.json` and honors `page=` in the URL. The `crane digest` stub reads `$W/digests/<ref>`; `crane copy` and `cosign copy` append to `$W/calls` and write the destination digest file. Cases:

```bash
check "charts: 0.2.25, 1.0.0 and 1.0.1-rc.1 copied, 1.0.0-dev-09e473a and 0.2.24 skipped" \
  "$(grep -c '^crane copy quay.io/duplocloud/helpdesk:' "$W/calls")" "3"
check "images: cache-main-amd64 and sha256-abc.sig excluded, main and 1.0.0 copied" \
  "$(grep -c '^crane copy quay.io/duplocloud/helpdesk-installer:' "$W/calls")" "2"
check "signed images use cosign copy --force" \
  "$(grep -c '^cosign copy --force quay.io/duplocloud/duplo-ai-helpdesk-ui:' "$W/calls")" "2"
check "pagination: page 2 tags are included" "$(grep -c ':page2tag$' "$W/calls")" "1"
check "second run copies nothing" "$(wc -l < "$W/calls2")" "0"
check "digest mismatch after copy exits 1" "$rc_mismatch" "1"
check "--dry-run copies nothing and lists the plan" "$(wc -l < "$W/calls3")" "0"
check "--only helpdesk-installer touches one repo" "$(cut -d' ' -f3 "$W/calls4" | cut -d: -f1 | sort -u)" "quay.io/duplocloud/helpdesk-installer"
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test/backfill-registry-names.test.sh`
Expected: FAIL, script not found.

- [ ] **Step 3: Implement the script**

Tag listing: `curl -fsS "https://quay.io/api/v1/repository/duplocloud/$repo/tag/?limit=100&page=$n&onlyActiveTags=true"`, loop while `.has_additional` is true. Selection: images drop `cache-*` and `sha256-*`; charts keep `^[0-9]+\.[0-9]+\.[0-9]+(-(rc|hotfix)[.0-9]*)?$` with the release part at or above 0.2.25 (`sort -V`). Per tag: `crane digest src`, skip when `crane digest dst` equals it, else copy (`cosign copy --force` for `signed-image`, `crane copy` otherwise), then re-read the destination digest and fail on mismatch. Print one line per tag: `copied`, `skipped`, or `MISMATCH`.

- [ ] **Step 4: Run the test to verify it passes**

Run: `bash scripts/test/backfill-registry-names.test.sh`
Expected: all PASS, exit 0.

- [ ] **Step 5: shellcheck and commit**

Run: `shellcheck scripts/backfill-registry-names.sh scripts/test/backfill-registry-names.test.sh`

```bash
git add scripts/backfill-registry-names.sh scripts/test/backfill-registry-names.test.sh
git commit -m "DUPLOAI-5745: Add the one-off backfill of existing tags to the duplo-ai registry names"
```

- [ ] **Step 6: Run it for real, after Task 1**

Run: `scripts/backfill-registry-names.sh --dry-run`, read the plan, then `scripts/backfill-registry-names.sh` logged in to Quay with write on the new repos. Then `scripts/backfill-registry-names.sh` again.
Expected: the second run prints only `skipped` lines and exits 0. Record the tag counts in the PR.

### Task 3: Shared copy action and the three org workflows

**Files:**
- Create: `.github/.github/actions/publish-also/action.yml` (in `duplocloud-internal/.github`)
- Create: `.github/.github/actions/publish-also/scripts/publish-also.sh`
- Test: `.github/.github/actions/publish-also/scripts/publish-also.test.sh`
- Modify: `.github/.github/workflows/ci.yml` (inputs block; `build-and-push` job after the attest step)
- Modify: `.github/.github/workflows/rc-workflow.yml` (inputs; after "Build and push RC Docker image")
- Modify: `.github/.github/workflows/promote-workflow.yml` (inputs; after "Tag RC manifest as production and latest")

**Interfaces:**
- Produces: composite action `duplocloud-internal/.github/.github/actions/publish-also@main` with inputs `source` (`<registry>/<name>`), `destination` (`<registry>/<name>`), `tags` (comma-separated tag names), `signed` (`'true'`/`'false'`, default `'false'`). Workflow input `also_publish_as` (string, default `''`, the destination `<name>` without registry) on `ci.yml`, `rc-workflow.yml`, `promote-workflow.yml`.
- Produces: `publish-also.sh SOURCE DESTINATION TAGS SIGNED`, exit 0 when every tag is at the destination with the source digest.

- [ ] **Step 1: Write the failing test**

Same stub pattern as Task 2 (`crane`, `cosign` stubs in a temp bin). Cases:

```bash
check "copies both tags with crane when unsigned" "$(grep -c '^crane copy ' "$W/calls")" "2"
check "uses cosign copy --force when signed" "$(grep -c '^cosign copy --force ' "$W/calls_signed")" "2"
check "signed: checks the .sig tag exists at the destination" "$(grep -c 'crane manifest quay.io/duplocloud/dst:sha256-.*\.sig' "$W/calls_signed")" "2"
check "overwrites a stale floating tag" "$(grep -c '^crane copy quay.io/duplocloud/src:main quay.io/duplocloud/dst:main' "$W/calls_stale")" "1"
check "skips a tag already at the source digest" "$(grep -c '^crane copy .*:pinned ' "$W/calls_stale")" "0"
check "trailing comma is skipped" "$(grep -c '^crane copy ' "$W/calls_trailing")" "1"
check "all-empty tags fails" "$rc_empty" "1"
check "digest mismatch fails" "$rc_mismatch" "1"
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash .github/actions/publish-also/scripts/publish-also.test.sh`
Expected: FAIL, script not found.

- [ ] **Step 3: Implement `publish-also.sh`**

Per tag: read `crane digest "$SRC:$tag"`; if `crane digest "$DST:$tag"` already equals it, print `skipped` and continue; copy with `cosign copy --force` or `crane copy`; re-read the destination digest and exit 1 on mismatch; when signed also require `crane manifest "$DST:sha256-${digest#sha256:}.sig"` to succeed. `::error::` lines for failures so they surface in the job.

- [ ] **Step 4: Run the test to verify it passes, shellcheck**

Run: `bash .github/actions/publish-also/scripts/publish-also.test.sh && shellcheck .github/actions/publish-also/scripts/*.sh`
Expected: all PASS.

- [ ] **Step 5: Write `action.yml`**

Composite. Steps: install crane (the pinned download and checksum from Global Constraints, selecting the asset by `uname -m`), `uses: duplocloud-internal/.github/.github/actions/install-cosign@main` with `if: inputs.signed == 'true'`, then `run: "${{ github.action_path }}/scripts/publish-also.sh" "$SOURCE" "$DESTINATION" "$TAGS" "$SIGNED"` with the inputs passed through `env:`.

- [ ] **Step 6: Wire `ci.yml`**

Add input `also_publish_as` (string, default `''`, description: second image name the pushed tags are copied to, with their signatures, during the registry rename window). In `build-and-push`, after the attest step and before the ai-release notify step, add a step `Publish also as ${{ inputs.also_publish_as }}` with `if: inputs.also_publish_as != '' && github.actor != 'dependabot[bot]'`, `uses: duplocloud-internal/.github/.github/actions/publish-also@main` (a reusable workflow runs in the caller's checkout, so the action is referenced by repo, not by path), `source: ${{ env.REGISTRY }}/${{ env.IMAGE_NAME }}`, `destination: ${{ env.REGISTRY }}/${{ inputs.also_publish_as }}`, `signed: 'true'`, and `tags` computed from `needs.tags.outputs.tags` by stripping everything up to the last `:` of each comma-separated ref (a one-line `run` step with `id: also-tags` before it).

- [ ] **Step 7: Wire `rc-workflow.yml` and `promote-workflow.yml`**

Both get the same input. rc: after "Build and push RC Docker image", the action with `tags: v${{ steps.rc-version.outputs.version }}`, `signed: 'false'`, same `if:` as the build step. promote: after "Tag RC manifest as production and latest", `tags: v${{ steps.release-version.outputs.version }},latest`, `signed: 'false'`, guarded by `inputs.skip_docker_steps != 'true'`.

- [ ] **Step 8: actionlint and commit**

Run: `actionlint .github/workflows/ci.yml .github/workflows/rc-workflow.yml .github/workflows/promote-workflow.yml`
Expected: no output.

```bash
git add .github/actions/publish-also .github/workflows/ci.yml .github/workflows/rc-workflow.yml .github/workflows/promote-workflow.yml
git commit -m "DUPLOAI-5745: Add a publish-also action and wire it into the shared ci, rc and promote workflows"
```

Open the PR to `main`. Merge before any of Tasks 5 to 7.

### Task 4: duplo-ui publishes `duplo-ai-ui`

**Files:**
- Modify: `duplo-ui/.github/workflows/ci-cd.yaml` (lines 88, 127, 168, 192 to 193, 221, 236 to 245)
- Modify: `duplo-ui/.github/workflows/image-smoke.yml:25`, `duplo-ui/.github/workflows/nightly-image-scan.yml:24,39,56`
- Rename: `duplo-ui/.scan/duplo-ai-helpdesk-ui/` to `duplo-ui/.scan/duplo-ai-ui/`

**Interfaces:**
- Consumes: the `publish-also` action from Task 3.
- Produces: `quay.io/duplocloud/duplo-ai-ui` with the same tag set as today (`<sha>`, `<sha>-linux-{amd64,arm64}`, `<branch>`, `<branch>-<short>`, `latest` on main), each copied to `quay.io/duplocloud/duplo-ai-helpdesk-ui`.

- [ ] **Step 1: Rename the scan directory and every image reference**

`git mv .scan/duplo-ai-helpdesk-ui .scan/duplo-ai-ui`. In the three workflows replace `quay.io/duplocloud/duplo-ai-helpdesk-ui` with `quay.io/duplocloud/duplo-ai-ui` and the short `image_name`/`image-name` values with `duplo-ai-ui`. The ai-release notify payload (`--arg image "$REPO"`) follows the `REPO` variable and needs no separate change.

- [ ] **Step 2: Add the copy step**

In `merge-manifests`, after "Inspect final manifest", add `Publish also as duplo-ai-helpdesk-ui` using the Task 3 action: `source: quay.io/duplocloud/duplo-ai-ui`, `destination: quay.io/duplocloud/duplo-ai-helpdesk-ui`, `signed: 'false'`, `tags:` the same list the `imagetools create` step built (`${{ github.sha }}`, the `channel` tags, `latest` on main). Emit that list from the create step via `$GITHUB_OUTPUT` (`id: tags`, `tags=<comma list>`) rather than recomputing it.

- [ ] **Step 3: Verify**

Run: `actionlint .github/workflows/ci-cd.yaml .github/workflows/image-smoke.yml .github/workflows/nightly-image-scan.yml && git grep -n 'duplo-ai-helpdesk-ui' -- .github .scan`
Expected: actionlint silent; the grep shows only the `destination:` line.

- [ ] **Step 4: Commit and open the PR to `master`**

```bash
git add -A .github .scan
git commit -m "DUPLOAI-5745: Publish the portal image as duplo-ai-ui and copy each tag to the old name"
```

After merge: `crane digest quay.io/duplocloud/duplo-ai-ui:master` equals `crane digest quay.io/duplocloud/duplo-ai-helpdesk-ui:master`.

### Task 5: duplo-ai-helpdesk-mcp publishes `duplo-ai-mcp`

**Files:**
- Modify: `duplo-ai-helpdesk-mcp/.github/workflows/ci-cd.yaml:37,60`, `rc.yaml:26`, `promote.yaml:26`, `image-smoke.yml:27`, `nightly-image-scan.yml:41`
- Rename: `.scan/duplo-ai-helpdesk-mcp/` to `.scan/duplo-ai-mcp/`

**Interfaces:**
- Consumes: `also_publish_as` on `ci.yml`, `rc-workflow.yml`, `promote-workflow.yml` (Task 3).

- [ ] **Step 1: Change names and add the input**

`image_name: 'duplocloud/duplo-ai-mcp'` in ci-cd, rc and promote, each with `also_publish_as: 'duplocloud/duplo-ai-helpdesk-mcp'`. `image_name: duplo-ai-mcp` in image-smoke; `duplocloud/duplo-ai-mcp` in nightly-image-scan. `git mv` the `.scan` directory.

- [ ] **Step 2: Verify and commit**

Run: `actionlint .github/workflows/*.y*ml && git grep -n 'duplo-ai-helpdesk-mcp' -- .github .scan`
Expected: only the three `also_publish_as` lines.

```bash
git add -A .github .scan
git commit -m "DUPLOAI-5745: Publish the MCP image as duplo-ai-mcp and copy each tag to the old name"
```

PR to `dev`. After the first dev build: `crane digest` of the newest `dev-*` tag matches between the two names and `crane manifest quay.io/duplocloud/duplo-ai-helpdesk-mcp:sha256-<digest>.sig` exists.

### Task 6: ai-helpdesk-slack-backend publishes `duplo-ai-slack-backend` and `duplo-ai-teams-backend`

**Files:**
- Modify: `ai-helpdesk-slack-backend/.github/workflows/ci-cd.yaml:37,60`, `rc.yaml:26`, `promote.yaml:26`, `image-smoke.yml:25,32`, `nightly-image-scan.yml:25,42,59,74`
- Rename: `.scan/ai-helpdesk-slack-backend/` to `.scan/duplo-ai-slack-backend/`, `.scan/ai-helpdesk-ms-teams-backend/` to `.scan/duplo-ai-teams-backend/`

- [ ] **Step 1: Change names and add the inputs**

Slack job: `image_name: 'duplocloud/duplo-ai-slack-backend'`, `also_publish_as: 'duplocloud/ai-helpdesk-slack-backend'`. Teams job: `image_name: 'duplocloud/duplo-ai-teams-backend'`, `also_publish_as: 'duplocloud/ai-helpdesk-ms-teams-backend'`. rc and promote (Slack only, as today) get the Slack pair. Teams release tags come from the release extension's retag (Task 8), not from rc or promote, so no Teams rc job is added.

- [ ] **Step 2: Verify and commit**

Run: `actionlint .github/workflows/*.y*ml && git grep -n -E 'ai-helpdesk-(slack|ms-teams)-backend' -- .github .scan`
Expected: only `also_publish_as` lines.

```bash
git add -A .github .scan
git commit -m "DUPLOAI-5745: Publish the Slack and Teams images under duplo-ai names and copy each tag to the old names"
```

PR to `dev`.

### Task 7: ai-release publishes `duplo-ai-installer`, `duplo-ai-upgrader` and the upgrader chart copy

**Files:**
- Modify: `ai-release/.github/workflows/build-installer-image.yaml` (lines 3, 29, 104 to 108)
- Modify: `ai-release/.github/workflows/build-upgrader-image.yaml` (lines 3 to 4, 42, 174 to 178, the "Package + push chart" step)
- Rename: `.scan/helpdesk-installer/` to `.scan/duplo-ai-installer/`, `.scan/duplo-helpdesk-upgrader/` to `.scan/duplo-ai-upgrader/`
- Modify: `scripts/test/installer-scaffold.test.sh:11`, `installer/Dockerfile:5`, `upgrader/Dockerfile:5`, `upgrader/README.md:8,15`, `README.md:62-63`, `CLAUDE.md:51,229`, `.scan/duplo-ai-upgrader/README.md:3`

**Interfaces:**
- Produces: `quay.io/duplocloud/duplo-ai-installer` and `duplo-ai-upgrader` with today's tag sets copied to the old names; `oci://quay.io/duplocloud/duplo-ai-upgrader-chart:<version>` as a digest copy of `helpdesk-upgrader:<version>`.

- [ ] **Step 1: Images**

`IMAGE:` to the new names. After each "Build and push" step add the Task 3 action with `source: ${{ env.IMAGE }}`, `destination: quay.io/duplocloud/helpdesk-installer` (or `duplo-helpdesk-upgrader`), `signed: 'false'`, `tags:` the tag names from `steps.tags.outputs.tags` (strip the `${IMAGE}:` prefixes in the step that builds `TAGS`, exposing a second output `names`). Scan jobs: `image-ref` to the new name, `image-name` to the new short name, `smoke-test: .scan/duplo-ai-upgrader/smoke-tools.sh`. `git mv` both `.scan` directories.

- [ ] **Step 2: Upgrader chart copy**

In "Package + push chart", after `helm push`, install crane (pinned, as in Global Constraints) and run `crane copy "quay.io/duplocloud/${NAME}:${CHARTVER}" "quay.io/duplocloud/duplo-ai-upgrader-chart:${CHARTVER}"`, then fail unless `crane digest` of both refs match. Update the header comment (lines 3 to 4).

- [ ] **Step 3: Tests and docs**

`installer-scaffold.test.sh` `IMAGE=quay.io/duplocloud/duplo-ai-installer`. The Dockerfile build comments, upgrader README, root README table and CLAUDE.md name the new images.

- [ ] **Step 4: Verify and commit**

Run: `actionlint .github/workflows/build-installer-image.yaml .github/workflows/build-upgrader-image.yaml && bash scripts/test/installer-scaffold.test.sh && git grep -n -E 'quay.io/duplocloud/(helpdesk-installer|duplo-helpdesk-upgrader)' -- .github .scan scripts/test installer upgrader/Dockerfile upgrader/README.md README.md CLAUDE.md`
Expected: actionlint silent, the test passes, the grep shows only `destination:` lines.

```bash
git add -A
git commit -m "DUPLOAI-5745: Publish the installer and upgrader images under duplo-ai names and copy the upgrader chart to its new path"
```

PR to `main`.

### Task 8: helpdesk-release-extension retags the new names and the old ones

**Files:**
- Modify: `backend/PipelineConfig.cs` (Services rows for duplo-ui, ai-helpdesk-slack-backend, duplo-ai-helpdesk-mcp: last column; `CompanionImages` image column; `DevKitTrackedTags["UI_TAG"]`)
- Modify: `backend/HelpdeskReleasePipeline.cs:811` (chart tag URL repo `duplocloud/duplo-ai`)
- Modify: `frontend/src/app/view/view-release-pipeline.component.ts:89,156`, `view-prod-pipeline.component.ts:97`, `view-pipeline.component.ts:50` (`oci://quay.io/duplocloud/duplo-ai:` and the companion key `duplo-ai-teams-backend`)
- Modify: `skills/provision-helpdesk-prod-pipeline/stage-retag-services.sh` (IMAGE_NAME_FOR lines 78, 81 to 83; companion line 43), `skills/provision-helpdesk-release-pipeline/stage-retag-services.sh` (113, 185, 188 to 189, 203), `skills/*/_image_values.py` (three copies: lines 63, 66 to 67, 74), `skills/provision-helpdesk-dev-pipeline/stage-discover.sh`, `stage-chart-update.sh` (two copies), `_deploy-common.sh`, `stage-merge-chart-devkit.sh`, `_resolve-release-tag.sh`

**Interfaces:**
- Produces: every retag writes the new name, and during the window also the old name. The old-name entries live in one function per retag script, `LEGACY_IMAGE_NAME_FOR`, with a comment naming the removal date 2027-06-30.

- [ ] **Step 1: Rename in the C# and TypeScript**

Services image column: `duplo-ai-ui`, `duplo-ai-slack-backend`, `duplo-ai-mcp`. CompanionImages: `("ai-helpdesk-slack-backend", "duplo-ai-teams-backend", "duplo-ai-teams-backend", "teamsBackend")`. `UI_TAG` maps to `duplo-ai-ui`. Chart URL and chartDetails strings use `duplo-ai`. COMPANION_REPO key `duplo-ai-teams-backend`.

- [ ] **Step 2: Rename in the hand-maintained shell and Python copies**

Each `IMAGE_NAME_FOR` and `_image_values.py` map gets the new names. Both `stage-retag-services.sh` files gain `LEGACY_IMAGE_NAME_FOR` returning the old name for the four renamed repos (and the Teams companion), and the retag_map builder appends one entry per legacy name with the same `srcTag`/`dstTag`. The comments that say "hand-maintained COPY" stay.

- [ ] **Step 3: Verify**

Run: `dotnet build backend/Duplo.Extension.HelpdeskDevPipeline.csproj -p:RunAnalyzers=false && shellcheck skills/*/stage-retag-services.sh && python3 -m py_compile skills/*/_image_values.py && npx -p typescript tsc --noEmit -p frontend/tsconfig.json`
Then: `git grep -n -E 'duplo-ai-helpdesk-ui|ai-helpdesk-ms-teams-backend|duplo-ai-helpdesk-mcp|quay.io/duplocloud/helpdesk([^-]|$)' -- backend frontend/src skills | grep -v LEGACY | grep -v '^\S*:\s*#' | grep -v '///'`
Expected: builds pass; the grep shows only the `LEGACY_IMAGE_NAME_FOR` bodies and the `ai-helpdesk-slack-backend` repo names (the GitHub repo is not renamed).

- [ ] **Step 4: Commit**

```bash
git add -A backend frontend/src skills
git commit -m "DUPLOAI-5745: Retag release images under the duplo-ai names and keep writing the old names through the window"
```

PR to `main`.

### Task 9: duplo-ai-helm copies every chart push to `duplo-ai`

**Files:**
- Create: `duplo-ai-helm/scripts/publish-chart-copy.sh`
- Test: `duplo-ai-helm/scripts/test-publish-chart-copy.sh`
- Modify: `.github/workflows/release.yml` ("Push chart to OCI registry" step, lines 149 to 153; release notes lines 185 to 195), `.github/workflows/dev-publish.yml` ("Push chart to OCI registry", lines 88 to 90; summary lines 95 to 105), `.github/workflows/helm-build.yml` (after the `./scripts/test-templates.sh` step, line 490)

**Interfaces:**
- Produces: `publish-chart-copy.sh <version>`: copies `quay.io/duplocloud/helpdesk:<version>` to `quay.io/duplocloud/duplo-ai:<version>`, verifies digests, then `helm pull oci://quay.io/duplocloud/duplo-ai --version <version>` into a temp dir. Exit 1 with a message naming the new path on any failure.

- [ ] **Step 1: Write the failing test**

Stubs for `crane` and `helm` in a temp bin. Cases:

```bash
check "copies helpdesk:<v> to duplo-ai:<v>" "$(grep -c '^crane copy quay.io/duplocloud/helpdesk:1.1.0 quay.io/duplocloud/duplo-ai:1.1.0$' "$W/calls")" "1"
check "pulls from the new path" "$(grep -c '^helm pull oci://quay.io/duplocloud/duplo-ai --version 1.1.0' "$W/calls")" "1"
check "digest mismatch fails" "$rc_mismatch" "1"
check "helm pull failure fails the script" "$rc_pull" "1"
check "failure message names the new path" "$(grep -c 'oci://quay.io/duplocloud/duplo-ai' "$W/err_pull")" "1"
```

- [ ] **Step 2: Run it to verify it fails**

Run: `bash scripts/test-publish-chart-copy.sh`
Expected: FAIL.

- [ ] **Step 3: Implement the script, wire the workflows**

In both workflows, after `helm push`: `./.github/mongodb-images/install-crane.sh` then `./scripts/publish-chart-copy.sh "$VERSION"` (dev: the `dev_version` output). Release notes and the dev summary show `oci://quay.io/duplocloud/duplo-ai` as the install path. helm-build.yml runs `./scripts/test-publish-chart-copy.sh` right after `test-templates.sh`.

- [ ] **Step 4: Verify and commit**

Run: `bash scripts/test-publish-chart-copy.sh && shellcheck scripts/publish-chart-copy.sh && actionlint .github/workflows/release.yml .github/workflows/dev-publish.yml .github/workflows/helm-build.yml`
Expected: PASS, silent.

```bash
git add scripts/publish-chart-copy.sh scripts/test-publish-chart-copy.sh .github/workflows
git commit -m "DUPLOAI-5745: Copy every published chart to oci://quay.io/duplocloud/duplo-ai and pull it back as proof"
```

PR to `dev`. After the first dev push: `helm pull oci://quay.io/duplocloud/duplo-ai --version <dev version>` works from a laptop.

---

## Phase 3: Consumers

### Task 10: Chart defaults, docs and the deprecation note (release 1.1.0)

**Files:**
- Modify: `duplo-ai-helm/values.yaml` lines 162, 575 to 576, 854, 905, 967, 1198, 1303, 1306
- Modify: `templates/upgrader-bootstrap/job.yaml:7`
- Modify: `scripts/test-templates.sh` lines 329, 2892, 2895, 2925, 2995
- Modify: `README.md` lines 4, 51, 121, 128, 131, 1110 to 1111; `SECURITY.md:30`; `docs/RELEASE_PROCESS.md` lines 36, 43, 85, 114, 122, 130, 156 plus a new section
- Modify: `Chart.yaml` version to `1.1.0` only if the release process has not already bumped it (the release workflow sets the version; follow `docs/RELEASE_PROCESS.md`)

**Interfaces:**
- Consumes: the backfilled tags from Task 2 (`duplo-ai-ui:1.0.0`, `duplo-ai-slack-backend:1.0.0`, `duplo-ai-teams-backend:1.0.0`, `duplo-ai-mcp:1.0.0`, `duplo-ai-installer:main-0f401169`, `duplo-ai-upgrader-chart:0.6.28`).

- [ ] **Step 1: Write the failing template assertions**

In `scripts/test-templates.sh`, change the five existing assertions to the new names, and add one for the SSO proxy pin:

```bash
# langfuse proxy follows the SSO proxy release tag, not a branch build
render=$(helm template test "$CHART_DIR" "${BASE_ARGS[@]}" --set langfuse.enabled=true --show-only templates/langfuse/proxy-deployment.yaml)
grep -q 'image: "quay.io/duplocloud/duplo-ai-sso-proxy:v1.0.3"' <<<"$render" && pass "langfuse proxy pins v1.0.3" || fail "langfuse proxy pin"
```

Use the actual template path for the langfuse proxy deployment (`git grep -l langfuseProxy templates/`).

- [ ] **Step 2: Run to verify they fail**

Run: `./scripts/test-templates.sh 2>&1 | grep -E 'FAIL|fail'`
Expected: the six changed assertions fail.

- [ ] **Step 3: Change the values and the bootstrap default**

New image repositories per Global Constraints; `langfuseProxy.image.tag: v1.0.3`; `upgrader.bootstrap.chartRef: oci://quay.io/duplocloud/duplo-ai-upgrader-chart`; `upgrader.bootstrap.image.repository: quay.io/duplocloud/duplo-ai-upgrader`; job.yaml default repository `quay.io/duplocloud/duplo-ai-upgrader`.

- [ ] **Step 4: Run to verify they pass, and that no old name renders**

Run: `./scripts/test-templates.sh && helm template test . --set secrets.existingSecret=x --set backend.persistence.storageClass=standard | grep -E 'quay.io/duplocloud/[a-z0-9-]*helpdesk' ; echo "exit $?"`
Expected: tests pass; the grep prints nothing and `exit 1`.

- [ ] **Step 5: Docs**

Every `oci://quay.io/duplocloud/helpdesk` in README, SECURITY and RELEASE_PROCESS becomes `oci://quay.io/duplocloud/duplo-ai`; the upgrader rows in the README values table show the new chart path and image. Add to `docs/RELEASE_PROCESS.md` a section `## Registry paths and the helpdesk-named repos` with: the old-to-new table from the spec, "images: tags stop at the old names on 2027-06-30, the repos stay readable", "charts: the old paths stay published, the new paths are the documented ones", "1.1.0 is the first release whose defaults use the new names; earlier versions are also readable from the new path", and the one-line reason the chart name did not change (resource names derive from it).

- [ ] **Step 6: Commit**

```bash
git add values.yaml templates/upgrader-bootstrap/job.yaml scripts/test-templates.sh README.md SECURITY.md docs/RELEASE_PROCESS.md
git commit -m "DUPLOAI-5745: Pin the duplo-ai image names and chart paths and document the old repos' deprecation"
```

PR to `dev`. Merge only after Task 2 Step 6 and Tasks 4 to 9 have each published once.

### Task 11: ai-release consumers: upgrader defaults, scripts, workflows, runbooks

**Files:**
- Modify: `upgrader/chart/values.yaml:9,32,112`; `upgrader/chart/Chart.yaml` (version bump per the repo's release flow)
- Modify: `upgrader/Dockerfile:74`; `upgrader/internal/bootstrap/bootstrap.go:46` and its test that asserts the default
- Modify: `scripts/install-upgrader.sh:92`, `scripts/install-helpdesk-with-upgrader.sh:14,24,44`, `scripts/resolve-channel-version.sh:23,89`, `scripts/run-deploy.sh:13`, `scripts/test-chart-contract.sh:29`, `scripts/backfill-topology-rbac.sh:25`
- Modify: `.github/workflows/deploy.yaml:44`, `compare-revisions.yaml:62`, `chart-contract.yaml:77`
- Modify: `scripts/test/installer-role-review.test.sh:81,167`
- Modify: `README.md:3`, `CLAUDE.md:3`, `docs/qa-overview.md:3`, `docs/runbooks/install-upgrader.md`, `docs/runbooks/qa-llm-defaults.md`, `docs/runbooks/test-chart-as-upgrader.md`, `docs/topology-reporting-reference.md:476`, `docs/upgrade-decision-matrix.md:119`, `upgrader/README.md:25,109`

**Interfaces:**
- Produces: upgrader chart defaults `image.repository: quay.io/duplocloud/duplo-ai-upgrader`, `chartOciUrl: oci://quay.io/duplocloud/duplo-ai`, `selfUpgrade.chartReleaseOciUrl: oci://quay.io/duplocloud/duplo-ai-upgrader-chart`. The first upgrader chart version carrying these is also published at the old `helpdesk-upgrader` path by Task 7's unchanged `helm push`, which is what moves field upgraders.

- [ ] **Step 1: Write the failing Go test change**

In `upgrader/internal/bootstrap/bootstrap_test.go`, add or change the assertion that the install args carry `oci://quay.io/duplocloud/duplo-ai-upgrader-chart` when `CHART_RELEASE_OCI_URL` is unset. Run `go test ./upgrader/internal/bootstrap/...` and confirm it fails.

- [ ] **Step 2: Change defaults, scripts, workflows**

The three values, the Dockerfile `CHART_OCI_URL`, `bootstrap.go`, and every script and workflow line listed above to the new paths. Test fixtures in `installer-role-review.test.sh` follow the script defaults.

- [ ] **Step 3: Verify**

Run: `go test ./upgrader/... && for t in scripts/test/installer-role-review.test.sh scripts/test/chart-resolver-winner-order.test.sh scripts/test/chart-prerelease-pattern.test.sh; do bash $t; done && helm template u upgrader/chart | grep -E 'duplo-ai-upgrader:|CHART_OCI_URL' -A1 && actionlint .github/workflows/deploy.yaml .github/workflows/compare-revisions.yaml .github/workflows/chart-contract.yaml`
Then: `git grep -n -E 'quay.io/duplocloud/(helpdesk|helpdesk-upgrader|duplo-helpdesk-upgrader|helpdesk-installer)([^a-z-]|$)' -- . ':!docs/plans' ':!docs/demo' ':!*_test.go' ':!.scan'`
Expected: tests pass, the rendered CronJob shows the new image and `oci://quay.io/duplocloud/duplo-ai`, the grep is empty, which also confirms no release channel file under `release-channels/channels/` pins a helpdesk-named image. Go test fixtures that spell old names as data may stay.

- [ ] **Step 4: Docs and commit**

Runbooks and READMEs name the new paths. Keep the "two similarly-named Quay repos" warning in `install-upgrader.md` with the new pair.

```bash
git add -A
git commit -m "DUPLOAI-5745: Point the upgrader, its scripts and runbooks at the duplo-ai chart paths and image"
```

PR to `main`. Its merge publishes the upgrader chart version that moves field upgraders.

### Task 12: Terraform modules pull chart `duplo-ai`

**Files (one PR each, identical shape):**
- Modify: `duplo-ai-aws-terraform/modules/helpdesk/helm.tf:117`, `README.md:45`
- Modify: `duplo-ai-azure-terraform/modules/helpdesk/helm.tf:77`, `README.md:68`
- Modify: `duplo-ai-gcp-terraform/modules/helpdesk/main.tf:4`, `README.md:88`

- [ ] **Step 1: Change `chart = "helpdesk"` to `chart = "duplo-ai"`; the README sentence says the chart is published as `oci://quay.io/duplocloud/duplo-ai`**

`repository = "oci://quay.io/duplocloud"` and the default `chart_version` stay (1.0.0 exists at the new path after Task 2).

- [ ] **Step 2: Verify**

Run, in each repo root: `tofu fmt -check -recursive && (cd app && tofu init -backend=false -input=false -lockfile=readonly && tofu validate && tofu test) && tflint --recursive --config "$PWD/.tflint.hcl"`
Expected: all pass. `modes.tftest.hcl` still asserts chart_version `1.0.0`.

- [ ] **Step 3: Commit, three PRs to `main`**

```bash
git commit -am "DUPLOAI-5745: Install the chart from oci://quay.io/duplocloud/duplo-ai"
```

### Task 13: devkit pulls the new image names

**Files:**
- Modify: `devkit/docker-compose.yml:113,283`, `scripts/check-image-arches.sh:31,33`, `tests/test-installer-wiring.sh:23,39-40,287`, `docs/architecture.md:13,19`

- [ ] **Step 1: Update the test first**

`tests/test-installer-wiring.sh` expects `quay.io/duplocloud/duplo-ai-installer:${INSTALLER_TAG:-...}` and the `"duplocloud/duplo-ai-installer:INSTALLER_TAG"` line in `check-image-arches.sh`. Run `bash tests/test-installer-wiring.sh` and confirm it fails.

- [ ] **Step 2: Change compose, the arch check and the architecture doc**

`image: quay.io/duplocloud/duplo-ai-installer:${INSTALLER_TAG:-main-0f401169}`, `image: quay.io/duplocloud/duplo-ai-ui:${UI_TAG}`, the two `IMAGES` entries, the two table rows. `.env.example` tags are unchanged.

- [ ] **Step 3: Verify and commit**

Run: `bash tests/test-installer-wiring.sh && docker compose config >/dev/null && git grep -n -E 'helpdesk-installer|duplo-ai-helpdesk-ui' -- . ':!docs/upgrading.md'`
Expected: pass, valid, empty.

```bash
git add -A
git commit -m "DUPLOAI-5745: Pull the installer and portal images under their duplo-ai names"
```

PR to `dev`.

### Task 14: Public docs and the ai-ops skills

**Files:**
- Modify: `duplocloud/docs` `getting-started/licensing.md:101`, `getting-started/installation/systems-integrator-installation-guide.md:39,42,183,186,506`
- Modify: `ai-ops/.claude/skills/helpdesk-install-skill/CLAUDE.md:240`, `modules/bedrock-subscription-job.md:98,182`, `modules/deploy-helm.md:116,126`, `modules/generate-values.md:83`, `tests/fixtures/helpdesk-chart-upgrader-bootstrap.yaml:10,15`, `helpdesk-upgrade-skill/modules/choose-run.md:133-134`

- [ ] **Step 1: Replace `oci://quay.io/duplocloud/helpdesk` with `oci://quay.io/duplocloud/duplo-ai` and the upgrader fixture's chart path and image with the new ones**

The `helpdesk-values-defaults.yaml` and `helpdesk-README.md` output filenames in the guide stay.

- [ ] **Step 2: Verify**

Run, in ai-ops: whatever `.claude/skills/helpdesk-install-skill/tests/` provides as a runner (`ls` it; run the script found). Then in both repos: `git grep -n 'quay.io/duplocloud/helpdesk'`
Expected: tests pass, grep empty.

- [ ] **Step 3: Commit, two PRs to `main`**

```bash
git commit -am "DUPLOAI-5745: Document the chart at oci://quay.io/duplocloud/duplo-ai"
```

---

## Phase 4: Cut-over

### Task 15: Upgrade proof, 1.1.0 release and the ticket

**Files:** none committed beyond a results note in the chart repo PR for Task 10. Working files in the scratchpad.

**Interfaces:**
- Consumes: a dev chart from Task 9 at the new path whose values carry Task 10, then the real 1.1.0 release.

- [ ] **Step 1: Install 1.0.0 from the old path on kind**

Use the install recipe `duplo-ai-helm/.github/workflows/xterm-sandbox.yml` already runs on kind (cluster, placeholder secret, storage class). Then:

```bash
helm install helpdesk oci://quay.io/duplocloud/helpdesk --version 1.0.0 -n helpdesk --create-namespace -f <values from the recipe>
kubectl -n helpdesk get deploy,sts,svc,secret,pvc -o name | sort > before.txt
kubectl -n helpdesk get pvc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.uid}{"\n"}{end}' | sort > before-pvc.txt
```

Write a marker document through the app's API (any create endpoint the recipe exercises).

- [ ] **Step 2: Upgrade from the new path**

```bash
helm upgrade helpdesk oci://quay.io/duplocloud/duplo-ai --version <1.1.0 or the Task 10 dev version> -n helpdesk -f <same values>
kubectl -n helpdesk get deploy,sts,svc,secret,pvc -o name | sort > after.txt
kubectl -n helpdesk get pvc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.metadata.uid}{"\n"}{end}' | sort > after-pvc.txt
diff before.txt after.txt && diff before-pvc.txt after-pvc.txt && helm history helpdesk -n helpdesk
```

Expected: both diffs empty, revision 2 with chart `helpdesk-<version>`, the marker document still readable, and `kubectl get pods -o jsonpath` shows only `quay.io/duplocloud/duplo-ai-*`, `backend`, and other non-helpdesk images.

- [ ] **Step 3: Repeat from 0.2.25**

Same steps with `--version 0.2.25`. Report the result separately in the ticket. A failure here that reproduces on `helm upgrade ... oci://quay.io/duplocloud/helpdesk --version 1.0.0` belongs to the 1.0.0 major, not to this change. Say which it is.

- [ ] **Step 4: Release 1.1.0**

Follow `docs/RELEASE_PROCESS.md` (dispatch `release.yml` from `main` with `1.1.0`, after `dev` is merged forward per the repo's flow). Confirm `helm pull oci://quay.io/duplocloud/duplo-ai --version 1.1.0` and `crane digest` equality with `helpdesk:1.1.0`.

- [ ] **Step 5: Close out**

Comment on the ticket with: the name table, the 2027-06-30 image date, the chart no-end-date decision, the backfill counts, the two upgrade proofs, and the PR URLs one per line. Move the ticket per the status rules once the PRs are merged and 1.1.0 is published.

---

## Dependencies

| Task | Needs merged | Needs run |
| --- | --- | --- |
| 2 run (Step 6) | | Task 1 |
| 3 | | |
| 4, 5, 6, 7 | 3 | Task 1 |
| 8 | | Task 1 (robot grants) |
| 9 | | Task 1 |
| 10 | 4, 5, 6, 7, 9, each published once | 2 Step 6 |
| 11, 12, 13, 14 | | 2 Step 6 |
| 15 | 10, 11 | |
