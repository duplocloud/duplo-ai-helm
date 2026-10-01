# Self-hosted MongoDB on the hardened base

The chart's opt-in self-hosted MongoDB (`mongodb.selfHosted.enabled=true`, `templates/mongodb/`) runs Docker
Hardened Images' MongoDB 8.0. `mongodb.selfHosted.hardened=false` falls back to the multi-arch upstream
`mongo:7.0.14` mirror it started on. The default provider, the vendored Bitnami sub-chart, is unchanged. This file
records the decisions that live in the chart.

**Sync rule:** code wins. Image tags: `values.yaml` (`mongodb.selfHosted.image`, `mongodb.selfHosted.hardenedImage`).
Names the rest of the chart depends on: `templates/_helpers.tpl` (`mongodb.selfHostedFullname`,
`mongodb.selfHostedImage`, `mongodb.selfHostedToolsImage`, `mongodb.amd64Affinity`).

## Decisions

| ID | Chosen | Rejected | Why |
|---|---|---|---|
| D-path | The hardened image goes on the self-hosted StatefulSet path, keeping its names (`<release>-mongodb-selfhosted`), Secret keys (`MONGO_INITDB_ROOT_*`), uid 999, `/data/db` layout and volume claim template | Chart-owned templates under the Bitnami names, adopting Bitnami volumes in place (the first cut of this change) | The self-hosted path already exists, is opt-in, and has a documented switch from Bitnami (dump, flip, restore) that leaves the Bitnami volume intact for rollback. The Bitnami sub-chart cannot take the hardened image: it depends on Bitnami's entrypoint scripts, which a bare `mongod` image does not have |
| D-arch | The hardened tags are the default and add a required `kubernetes.io/arch In [amd64]` to the StatefulSet's node affinity, merged into every user-supplied required term; `hardened=false` falls back to the multi-arch upstream mirror, which is not a hardened base | The multi-arch mirror as the default, with amd64 releases opting in (the first cut of this change, reversed 2026-09-23) | A1.4 asks for a hardened base that is not a standard distribution image, and the base decision of 2026-09-08 puts upstream-consumed images including MongoDB on the hardened build. The fallback is Ubuntu and cannot satisfy it, so a multi-arch default leaves every install non-compliant to protect a configuration that does not work anyway: four of the thirteen images this chart deploys, the backend among them, have no arm64 build, so an arm64-only cluster cannot run the chart at all. The affinity turns a wrong-architecture pull into a pod that stays Pending with a clear reason. DHI publishes MongoDB for linux/amd64 only (8.0 and 8.3, runtime, compat and dev, checked 2026-09-17); MongoDB Inc publishes no Debian arm64 build for any version, which is why no hardened arm64 image exists to take |
| D-image | `quay.io/duplocloud/dhi-mongodb:8.0-debian13` (server) and `:8.0-debian13-compat` (tools), mirrors of the DHI tags, under `hardenedImage` with optional digest pins; its own repository, and the pull policy is shared with `image` | Pull `dhi.io` from the cluster | `dhi.io` needs credentials on every node; the chart already consumes a Quay mirror. 8.0 is the supported direct upgrade from 7.0; DHI publishes no 7.x |
| D-bootstrap | An init container on the tools image starts `mongod` on loopback, creates the root user from the Secret and stops it, when the data directory holds no database (`WiredTiger`, `storage.bson`, `journal` or `local.0`). It runs for both image sets; the upstream image is its own tools image | Vendor the official image's entrypoint script; skip when the directory is non-empty | The hardened runtime has no entrypoint script to read `MONGO_INITDB_ROOT_*`. The official entrypoint does the same with the same test. A volume root can hold `lost+found`, so "non-empty" would skip the user on a fresh block volume. On a volume that already holds a database nothing is touched. The root credentials are only in the bootstrap's environment, not the server's |
| D-probes | TCP probes on 27017 (startup 30x10s, liveness, readiness), for both image sets | `mongosh` exec probes, authenticated readiness | The hardened runtime image has no `mongosh` to exec and no shell. The server container only starts after the bootstrap has finished, so an open port means the root user exists |
| D-backup | The backup CronJob keeps `mongodbBackup.image` (the multi-arch `7.0.14` mongodump) in both modes; `mongodbBackup.image: null` puts it on the self-hosted tools image, with the amd64 requirement when `hardened` is on | The hardened tools image as the backup default | The backup pod can land on any node and the hardened tools image has no arm64 build. CI proves backup and restore on the hardened tools image. **Open after D-arch was reversed:** with the server hardened by default, this leaves the CronJob on an unhardened image by default, which A1.4 covers too. The fix has to be scoped to the self-hosted provider rather than taken as a chart-wide default, since `mongodbBackup.image: null` reaches Bitnami installs as well, the default provider, where the job falls back to `mongodb.image` (`7.0.14-debian-12-r3`), the amd64-only tag that stops backups once the pod lands on an arm64 node. Deliberately not bundled here |
| D-posture | `readOnlyRootFilesystem`, no privilege escalation, all capabilities dropped, `RuntimeDefault` seccomp, `/tmp` as an emptyDir, on the bootstrap and the server | | `mongod` writes only its data directory and its unix socket under `/tmp`; the bootstrap adds its fork log there |
| D-uid | 999, as the self-hosted path already ran | 1001, the rest of the helpdesk pods | The hardened image and the upstream image share uid 999 |

The backend's and the collector's MongoDB waits are not part of this change; they run the same images as on `dev`.

## Upgrade path

- **From Bitnami (amd64):** dump through the backup CronJob, `helm upgrade` with `mongodb.enabled=false`,
  `mongodb.selfHosted.enabled=true` and `mongodb.selfHosted.hardened=true`, then `mongorestore` the dump from the tools
  image excluding `admin`, `config` and `local`. The restore lands on a fresh 8.0 server, which starts at feature
  compatibility version 8.0 (measured: the Bitnami 7.0.14 server reports 7.0, the hardened 8.0.32 server 8.0 before
  and after the restore), so there is no version to raise. The Bitnami data volume stays (`resource-policy: keep`)
  until it is deleted by hand, so a rollback is the reverse flip.
  This is the path for existing installs; there is no in-place 7.0 to 8.0 step for the Bitnami provider.
- **From the self-hosted upstream image:** on amd64, turning `hardened` on reuses the same StatefulSet volume, so 8.0
  starts on 7.0 files, which MongoDB supports while the feature compatibility version is 7.0; that is where
  `db.adminCommand({setFeatureCompatibilityVersion: "8.0", confirm: true})` is a real step. It is not rehearsed; the
  self-hosted path is used on Graviton, where the hardened image cannot run. Take a dump first.

## Evidence and gaps

- **Rehearsed on kind** (`.github/workflows/mongodb-install.yml`, every PR that touches these templates):
  - `install`, for the chart default and for `hardened=true`: fresh install, root authentication, unauthenticated
    access refused, restart with the bootstrap skipping, a backup through the CronJob (on the tools image for the
    hardened set) and a restore of that dump into a scratch database with the marker document read back, uid 999 and
    read-only root filesystems.
  - `migrate`: a release on the Bitnami provider with a marker document, a dump through the backup CronJob,
    `helm upgrade` to the hardened self-hosted StatefulSet, the Bitnami data volume still present with its keep policy
    and the Bitnami deployment gone, the restore of the Bitnami 7.0 dump into the hardened 8.0 server with the marker
    read back, and the feature compatibility version read (7.0 on Bitnami, 8.0 on the hardened server) and confirmed
    with `setFeatureCompatibilityVersion`.
- **Not rehearsed:** the in-place switch of a self-hosted upstream volume to the hardened image, and the bootstrap's
  data check on EFS or block volumes, which is argued above, not measured.

## Needs outside this repo

- `quay.io/duplocloud/dhi-mongodb` must exist and carry mirrors of `dhi.io/mongodb:8.0-debian13` and `:8.0-debian13-compat` before an install
  turns `hardened` on; the kind proof pulls `dhi.io` directly with a pull secret. The defaults need nothing new.
- The nightly scan (`nightly-image-scan.yml`) follows `mongodb.image.tag` for the Bitnami provider; a job for the
  hardened tags comes once the mirror exists.
