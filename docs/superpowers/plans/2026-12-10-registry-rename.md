# Chart copy onto oci://quay.io/duplocloud/duplo-ai

The naming decision is in the [registry rename design](../specs/2026-12-10-registry-rename-design.md). This file records the copy this repository runs.

## What the publish jobs do

After `helm push` to `oci://quay.io/duplocloud/helpdesk`, `release.yml` and `dev-publish.yml` install crane with `.github/mongodb-images/install-crane.sh` and run `scripts/publish-chart-copy.sh` with the version just pushed.

The chart name stays `helpdesk`, so `helm push` cannot target `duplo-ai`. The script copies `quay.io/duplocloud/helpdesk:<version>` to `quay.io/duplocloud/duplo-ai:<version>` with `crane copy`, requires the two digests to match, and runs `helm pull oci://quay.io/duplocloud/duplo-ai --version <version>`.

crane logs in with docker. `helm registry login` writes Helm's own config, which crane does not read.

The release notes and the dev summary print the new path as the install command.

## Failure

A failed copy, a digest mismatch, or a failed pull exits 1, and the message names `oci://quay.io/duplocloud/duplo-ai`. The push to `helpdesk` has already succeeded, so that path stays installable and the job fails.

## Scope

The script copies charts only. Charts are unsigned, so the copy is `crane copy`. Signed images are copied with `cosign copy --force`, which also moves the `.sig` and `.att` tags, and `cosign verify` applies to those images. The UI image, the installer, the upgrader, and release-candidate and promote retags are unsigned and use `crane copy`. The image copy is not this script.

The script does not change `values.yaml`.

## Test

`scripts/test-publish-chart-copy.sh` stubs `crane` and `helm`. It checks the copy ref, the pull from the new path, a digest mismatch, a failed pull, and that the failure message names the new path. `helm-build.yml` runs it.
