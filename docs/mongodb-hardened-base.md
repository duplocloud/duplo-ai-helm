# Self-hosted MongoDB on the hardened base

The chart's self-hosted MongoDB (`mongodb.selfHosted.enabled=true`, `templates/mongodb/`) is the default provider
(DUPLOAI-4525) and runs Docker Hardened Images' MongoDB 8.0. `mongodb.selfHosted.hardened=false` falls back to the
multi-arch upstream `mongo:7.0.14` mirror it started on. The vendored Bitnami sub-chart stays selectable
(`mongodb.enabled=true`, `mongodb.selfHosted.enabled=false`), and a release still on it moves to the self-hosted
provider on its next upgrade. This file records the decisions that live in the chart.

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
| D-backup | The self-hosted backup CronJob runs the provider's tools image, with the amd64 requirement when `hardened` is on. Bitnami keeps the multi-arch upstream mongodump, now `8.0.40-p1`. A `mongodbBackup.image` field set pins either (DUPLOAI-4789) | The multi-arch `7.0.14` mongodump as the default in both modes | With the server hardened by default, that default left the CronJob on an unhardened image the customer scans flag. The hardened server already needs amd64 nodes, so a backup with the same requirement adds no new placement limit. The default is scoped by provider because Bitnami's own `mongodb.image` (`8.0.40-debian-12-p1`) is amd64 only and has no anchor for the backup pod, which would stop backups once the pod lands on an arm64 node. CI proves backup and restore on the hardened tools image |
| D-posture | `readOnlyRootFilesystem`, no privilege escalation, all capabilities dropped, `RuntimeDefault` seccomp, `/tmp` as an emptyDir, on the bootstrap and the server | | `mongod` writes only its data directory and its unix socket under `/tmp`; the bootstrap adds its fork log there |
| D-uid | 999, as the self-hosted path already ran | 1001, the rest of the helpdesk pods | The hardened image and the upstream image share uid 999 |
| D-default | The self-hosted provider on the hardened images is the chart default (DUPLOAI-4525, for 0.2.25) | Keeping Bitnami as the default with the hardened path opt-in | A customer's Wiz scan of 0.2.23 found 26 critical rows in the Bitnami 7.0.14 image (built 2024-09-04), all fixed in newer OS packages that Bitnami no longer ships for free. An opt-in leaves every install on that image. The backend's (MongoDB.Driver 3.5) and the collector's (3.1) drivers are fully compatible with 8.0, and neither writes the `undefined` BSON type whose matching 8.0 changed |
| D-migrate | Chart hooks move the data on the upgrade: a pre-upgrade hook creates the self-hosted data claim, a pre-upgrade Job dumps the running Bitnami server onto it, and the self-hosted bootstrap restores it into the same volume before mongod serves, then deletes it | A post-upgrade restore Job, a stage in the ai-release upgrader, a manual step, or the dump on the backup volume mounted into the StatefulSet until the restore | The hooks work for every install path that runs `helm upgrade` against the cluster (the upgrader, Flux, devkit, by hand). An upgrader stage covers its own installs only. Restoring in the bootstrap rather than a post-upgrade Job means the backend never connects to an empty server, which it would otherwise seed before the restore. The move is decided by a `lookup` of the Bitnami workload, so it happens once. With the dump on the data volume, every later render is the same StatefulSet, so nothing waits on a further upgrade to release the backup volume, which a ReadWriteOnce mount would hold away from the backup CronJob. The claim is a hook with `resource-policy: keep` and an empty delete policy (Helm reads an empty policy as set, so its before-hook-creation default never applies), and renders only when no claim of that name exists. A marker file makes an interrupted bootstrap start over from the dump instead of serving a partial restore, and the bootstrap refuses to initialize a volume holding anything other than a MongoDB data directory and the dump |
| D-password | The self-hosted root password is `mongodb.auth.rootPassword`, else the release's existing password (the Bitnami Secret, then the self-hosted one), else a generated one; `<release>-mongodb` keeps a `mongodb-root-password` key | Requiring `rootPassword` as before | The restored data, the root user and the backend must agree with the password the release already has, and the ai-release upgrader reads `<release>-mongodb`'s `mongodb-root-password` before every run. Rendering that Secret under the Bitnami name lets Helm update it in place instead of deleting it with the sub-chart |

The backend's and the collector's MongoDB waits are not part of this change; they run the same images as on `dev`.

## Upgrade path

- **From Bitnami (amd64), automatic:** the first `helm upgrade` to a chart with the self-hosted default dumps the running
  Bitnami server in a pre-upgrade hook, starts the hardened server on a new volume, and restores the dump in the
  bootstrap before mongod serves (D-migrate). The restore lands on a fresh 8.0 server, which starts at feature
  compatibility version 8.0 (measured: the Bitnami 7.0.14 server reports 7.0, the hardened 8.0.32 server 8.0 before and
  after the restore), so there is no version to raise. The Bitnami data volume stays (`resource-policy: keep`) until it
  is deleted by hand, so a rollback is the reverse flip. Writes made between the dump and the backend's restart are not
  carried over. The hooks need a data volume of their own (`mongodb.persistence.enabled` on,
  `mongodb.persistence.existingClaim` unset), and the render fails with the fix when either is missing. The dump Job
  fails the upgrade, with Bitnami still serving, when the claim lacks three times the archive's size free or already
  holds a database. `mongodb.selfHosted.overwriteConflictingDatabaseOnMigrate=true` overwrites that database and dumps
  the live Bitnami server. Clear it after the upgrade.
- **From Bitnami, by hand:** with `mongodb.selfHosted.migrateFromBitnami=false`, or a client-side render, dump through
  the backup CronJob, `helm upgrade`, then `mongorestore` the dump from the tools image excluding `admin`, `config` and
  `local`.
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
  - `migrate`: a release on the Bitnami provider with a marker document, then a plain `helm upgrade` to the chart
    defaults with no password: the hook's dump and the bootstrap's restore, the password carried over into both
    Secrets, the Bitnami data volume still present with its keep policy and the Bitnami deployment gone, the marker read
    back from the hardened 8.0 server, the feature compatibility version read (7.0 on Bitnami, 8.0 on the hardened
    server) and confirmed with `setFeatureCompatibilityVersion`, the hook claim kept and adopted by the StatefulSet with
    no migration mount, a second upgrade on the same claim that leaves the data alone, and after the reverse flip a
    second move refused in its hook with Bitnami still serving, then the same move with
    `mongodb.selfHosted.overwriteConflictingDatabaseOnMigrate=true`.
- **Not rehearsed:** the in-place switch of a self-hosted upstream volume to the hardened image, and the bootstrap's
  data check on EFS or block volumes, which is argued above, not measured. The automatic move is rehearsed on a small
  database only. The dump hook and the restore both run inside Helm's timeout (5 minutes unless `--timeout` raises
  it): the hook always, and the restore when the upgrade runs with `--wait`. The restore runs in the bootstrap init
  container, which no probe covers, so nothing else limits it. A large database needs both measured before it ships to
  that install.
- **Not handled by the chart:** the restore skips `admin`, so users other than root are not carried over. Nothing
  freezes writes during the dump. The README's migration section says what to do about each. The three-times room
  check is a ratio, not a measurement of each install's WiredTiger footprint.

## Needs outside this repo

- `quay.io/duplocloud/dhi-mongodb` carries the mirrors of `dhi.io/mongodb:8.0-debian13` and `:8.0-debian13-compat` that
  the default pins by digest (8.0.40, built 2026-12-19). The mirror workflow (`.github`, `mirror-dhi-images.yml`) also
  tags every build `<tag>-<first 12 hex of its digest>`, before a refresh moves the floating tag, so a refresh no longer
  deletes a pinned build. `values.yaml` names that tag beside each digest. The kind proof installs those Quay mirrors.
- DuploCloud's scheduled image scan runs outside this repository. It reads the hardened server and tools tags and the
  backup image's tag from `values.yaml` on `main`, so it follows the released chart.
