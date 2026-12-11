# Registry rename: drop "helpdesk" from the chart path and image names

Ticket: DUPLOAI-5745.

This repository copies every published chart from `oci://quay.io/duplocloud/helpdesk` to `oci://quay.io/duplocloud/duplo-ai` and pulls it back. The chart name in `Chart.yaml` stays `helpdesk`, so an upgrade does not rename a workload. The copy is `scripts/publish-chart-copy.sh`, recorded in the [chart copy](../plans/2026-12-10-registry-rename.md).

Image builds, the one-off copy of existing tags, and the `values.yaml` pins are separate changes. Publishing the chart fails when a pin names a tag an unauthenticated pull cannot fetch, so a pin waits until that pull succeeds.

## Intent

The product is DuploCloud AI, and a registry path a customer types should match that. An upgrade keeps every running workload and volume, and a pinned install of an older release keeps resolving.

## Goals

- The chart installs from `oci://quay.io/duplocloud/duplo-ai`.
- The images the chart pins, and the upgrader image and chart, use names without "helpdesk" from release 1.1.0.
- Every old Quay repository keeps serving pinned installs through the end date below.
- An upgrade from a pre-rename release to 1.1.0 keeps every Deployment, Service, Secret, and PVC, including the data in them.

## Non-goals

- Renaming the Helm release (`helpdesk`), the namespace, any Kubernetes resource, the MongoDB database name, or the channels bucket.
- Renaming the `backend` and `backend-core` images. Those names have no "helpdesk" in them.
- Deleting old Quay repositories. The end date is when publishing to the old image names stops.
- The stale repositories `duplo-ai-helpdesk`, `duplo-ai-helpdesk-core`, `duplo-ai-helpdesk-backend`, `duplo-ai-helpdesk-backend-core`, and `duplo-ai-helpdesk-devkit`. A deprecation description is the only change they get.

## Constraints

Quay has no redirects. An old name that stops receiving tags breaks a pinned install.

`helm push` writes a chart to a repository whose name matches the chart name, so this chart pushes to `oci://quay.io/duplocloud/helpdesk`. The new path is a copy. The copy relies on pull, install, and upgrade accepting a chart whose name differs from the repository path. The publish job pulls the copy back, and a failed pull fails the job.

Resource names come from `duplo-ai-helpdesk.name` and `duplo-ai-helpdesk.fullname` in `templates/_helpers.tpl`. Both default to `.Chart.Name` unless `nameOverride` or `fullnameOverride` is set. Renaming the chart renames workloads on upgrade for any install that left the override unset.

The upgrader defaults its chart URL to `oci://quay.io/duplocloud/helpdesk` and self-upgrades from `oci://quay.io/duplocloud/helpdesk-upgrader`. A self-upgrade uses `helm upgrade --reset-then-reuse-values`, so new chart defaults apply and an install-time override of the URL is what persists. One upgrader chart release with the new defaults, published on the old upgrader chart path, moves installs that left the URL unset. An install that set the URL keeps the old path, and that path keeps receiving tags.

New Quay repositories need write grants before a publish job can push. That is an admin action on the Quay org, not a code change. `retag-release.yml` in this repository pushes image tags, so its registry credential needs write on each new image repository.

The Teams image is produced by the same build as the Slack image. Teams release tags are cut by `retag-release.yml`, so Teams does not need its own release-candidate or promote job.

The langfuse proxy pin in `values.yaml` is `duplo-ai-sso-proxy` at a `duplo-ai-sso-helpdesk` branch tag. The chart's other SSO proxy pin is the release tag `v1.0.3`. The langfuse proxy pin moves to `v1.0.3`. This change does not edit `values.yaml`.

`values.yaml` pins release tags, including `1.0.0` for the UI, Slack, and Teams images. A new repository that only receives builds made after it exists does not hold those tags. The upgrader lists tags on the repository it points at and picks a match for the channel, so a chart path that starts at 1.1.0 cannot satisfy a channel constrained below that, or a rollback to the version an install came from. After the new repositories exist, a one-off copy carries existing release tags and chart versions from 0.2.25 on, which is what makes those pins and rollbacks resolve. Image tags named `cache-*` or `sha256-*` are left out of that copy.

## Approaches

**A. Rename the chart to `duplo-ai` and default `nameOverride: helpdesk`.** The chart pushes to the new path on its own. Resource names survive only while the override stays set. A values file that clears it renames workloads on upgrade.

**B. Keep the chart named `helpdesk` and publish a second path.** Release publishing keeps pushing to the old path, then copies the artifact by digest to `oci://quay.io/duplocloud/duplo-ai`. The chart metadata does not change, so an upgrade cannot rename a resource. `helm ls` shows `helpdesk-<version>` in the chart column, and the `helm.sh/chart` label keeps the chart name.

**C. Stop publishing the old names at one release.** Quay has no redirects, so a pinned install breaks.

B is the choice. The requirement is that an upgrade renames nothing, and B makes a rename impossible rather than guarding against one. Approach A is the change that would end publishing on the old chart paths.

## Names

| Today | From 1.1.0 | Kind |
| --- | --- | --- |
| `oci://quay.io/duplocloud/helpdesk` | `oci://quay.io/duplocloud/duplo-ai` | chart, name stays `helpdesk` |
| `quay.io/duplocloud/duplo-ai-helpdesk-ui` | `quay.io/duplocloud/duplo-ai-ui` | image, frontend |
| `quay.io/duplocloud/duplo-ai-helpdesk-mcp` | `quay.io/duplocloud/duplo-ai-mcp` | image, MCP server |
| `quay.io/duplocloud/helpdesk-installer` | `quay.io/duplocloud/duplo-ai-installer` | image, installer |
| `quay.io/duplocloud/ai-helpdesk-slack-backend` | `quay.io/duplocloud/duplo-ai-slack-backend` | image |
| `quay.io/duplocloud/ai-helpdesk-ms-teams-backend` | `quay.io/duplocloud/duplo-ai-teams-backend` | image |
| `quay.io/duplocloud/duplo-helpdesk-upgrader` | `quay.io/duplocloud/duplo-ai-upgrader` | image, upgrader |
| `oci://quay.io/duplocloud/helpdesk-upgrader` | `oci://quay.io/duplocloud/duplo-ai-upgrader-chart` | chart, name stays `helpdesk-upgrader` |
| `duplo-ai-sso-proxy:duplo-ai-sso-helpdesk-[sha]` | `duplo-ai-sso-proxy:v1.0.3` | tag only, repository unchanged |

The image and the upgrader chart cannot share one repository name, which is why the chart path has the `-chart` suffix.

Release 1.1.0 is the release whose `values.yaml` pins the new image names. A release cut before that pin carries the old image names. Once the chart copy is running, that release is readable from both paths.

## Publishing

Images publish to the new name, and every tag just pushed is copied by digest to the old name. The new name is primary so release-candidate builds, promotion, and retag operate on it. Charts publish to the old path, and the copy lands on the new path, because `helm push` cannot target `duplo-ai` while the chart name is `helpdesk`. Both `release.yml` and `dev-publish.yml` copy, so a dev chart can be pulled from the new path.

Signed images are copied with `cosign copy --force`, which moves the image together with its `.sig` and `.att` tags and keeps the digest. The MCP, Slack, and Teams images are signed. The UI image, the installer, the upgrader, and release-candidate and promote retags are unsigned, and charts are unsigned. Those copies use `crane copy`. `cosign verify` applies to the signed images. Unsigned images and charts have no signature for it to check.

Image copies and the one-off tag copy overwrite a destination tag whose digest differs, including a floating tag. An empty tag entry is skipped. The step fails when the tag list is empty after that skip. A rerun leaves a tag alone when the destination digest already matches, and it deletes nothing. A build with no registry credential skips the copy. The chart script in this repository always copies, and it does not use those skips.

Every copy requires the destination digest to equal the source digest. The job fails on a mismatch.

Old image names keep receiving every tag until 2027-06-30. After that date publishing to the old image names stops and the repositories stay readable. Deleting them is a separate decision. The window covers two quarters of Terraform updates and several self-upgrade cycles. One upgrader release on the old upgrader chart path moves field installs, so the date is for operators who pinned a name.

The two chart paths have no end date. Chart releases keep landing at `helpdesk` and `helpdesk-upgrader` after 2027-06-30 for as long as the chart names stay. The deprecation note says the old chart paths stay published and the new paths are the documented ones.

## Who pins the new names

In this repository the pin is `values.yaml` for the frontend, MCP, Slack, Teams, installer, and upgrader bootstrap chart and image, the langfuse proxy tag, and the paths in the README, `docs/RELEASE_PROCESS.md`, and `SECURITY.md`. `helm-build.yml` pulls from both paths.

`duplo-ai-aws-terraform`, `duplo-ai-azure-terraform`, and `duplo-ai-gcp-terraform` set `chart` to `duplo-ai`. `repository` stays `oci://quay.io/duplocloud`.

`devkit` and `duplocloud/docs` (the systems-integrator guide and licensing) use the same chart path and image names.

The upgrader's default chart URL, self-upgrade URL, and image follow the table above. Release retagging writes the new name and the old name through the window. Each image's nightly scan switches to the new name in the change that starts publishing that image.

## Order

1. Create the new Quay repositories, public, with write for the same publishers as the old repositories, and write for the credential `retag-release.yml` uses. Put a deprecation description on each old image repository naming the new name and the 2027-06-30 stop date. On the two old chart repositories, name the new path and record that the old path stays published. Copy one throwaway tag into each new repository and delete it before any producer change merges. Without the grant, that image's publish fails.
2. Run the one-off tag copy.
3. Producers publish the new name and copy every tag to the old name, with `crane digest` matching between the two names for the newest tag of each pair.
4. Consumers pin the new names after an unauthenticated pull of the pinned tag succeeds. `helm template` of this chart then renders no `quay.io/duplocloud/*helpdesk*` image repository, and `helm install` from the new path succeeds.
5. Release chart 1.1.0 and run the upgrade check. Write the deprecation note into `docs/RELEASE_PROCESS.md`.

## Upgrade check

On kind, with Helm 3.22 (the version the upgrader image pins):

1. `helm install helpdesk oci://quay.io/duplocloud/helpdesk --version 1.0.0`. Record `kubectl get deploy,sts,svc,secret,pvc -o name` and every PVC UID. Write a marker document through the app.
2. `helm upgrade helpdesk oci://quay.io/duplocloud/duplo-ai --version 1.1.0`.
3. The same listing. Names match, PVC UIDs match, the marker document is present, and `helm history` shows revision 2 with chart `helpdesk-1.1.0`.

The same check from 0.2.25 crosses the 1.0.0 release, so a failure there belongs to that release. Run it and report it separately from the 1.0.0 check.

## Verification

For each signed image pair, `crane digest` matches on the newest tag and on every copied tag, and `cosign verify` passes against the new name. For each unsigned image pair and each chart pair, `crane digest` matches on those tags.

After the pins, `helm template` renders no helpdesk image repository. The release name and the resource names stay. `terraform validate` passes in the three module repositories. `helm-build.yml` installs from the new path.
