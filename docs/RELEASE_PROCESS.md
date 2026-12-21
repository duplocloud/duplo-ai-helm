# Helm Chart Release Process

> This document is for the chart's maintainers at DuploCloud. To install the chart, see the [README](../README.md).

## Overview

This repository uses two separate pipelines for chart publishing:

1. **Dev Pipeline** (`dev-publish.yml`): Automatically publishes dev charts on every commit
2. **Release Pipeline** (`release.yml`): Manually triggered for semantic versioned releases

## Dev Chart Publishing

### How It Works

Every commit to any branch automatically publishes a dev chart versioned as a SemVer
prerelease of the current `Chart.yaml` version:

```
{chart-version}-{branch-name}
```

**Examples (with `Chart.yaml` version `0.2.18`):**
- Commit to `main`: `0.2.18-main`
- Commit to `feature/auth`: `0.2.18-feature-auth`
- Commit to `bugfix/fix-login`: `0.2.18-bugfix-fix-login`

Re-pushing the same branch republishes the same version (latest-on-branch), so the dev
chart always tracks the branch tip.

### Using Dev Charts

Install a specific dev version:

```bash
helm install my-dev-release oci://quay.io/duplocloud/duplo-ai \
  --version 0.2.18-feature-auth
```

List all available dev versions:

```bash
helm search repo oci://quay.io/duplocloud/duplo-ai --versions
```

### Finding Your Dev Chart Version

1. Push your commit to GitHub
2. Check the GitHub Actions run for "Dev Chart Publisher"
3. Check the workflow logs for the generated version

## Release Publishing

### Prerequisites

- You must have write access to the repository
- The `main` branch must be in a releasable state (all tests passing)

### Release Steps

1. **Navigate to Actions**
   - Go to the repository on GitHub
   - Click "Actions" tab
   - Select "Release Chart Publisher" workflow

2. **Trigger Release**
   - Click "Run workflow"
   - Select branch: `main`
   - Enter version (SemVer format, e.g., `1.2.3`)
   - Click "Run workflow"

3. **Wait for Completion**
   The workflow will:
   - Validate SemVer format
   - Update `Chart.yaml` version
   - Commit and push version bump
   - Create git tag (`v1.2.3`)
   - Build and publish chart to OCI registry
   - Create GitHub release with notes

4. **Verify Release**
   - Check GitHub Releases page for new release
   - Verify chart in registry:
     ```bash
     helm pull oci://quay.io/duplocloud/duplo-ai --version 1.2.3
     ```

### Version Numbering Guidelines

Follow [Semantic Versioning](https://semver.org/):

- **Major version** (X.0.0): Breaking changes, incompatible API changes
- **Minor version** (0.X.0): New features, backward-compatible
- **Patch version** (0.0.X): Backward-compatible bug fixes

### Release Checklist

Before triggering a release:

- [ ] All tests passing on `main`
- [ ] All PRs merged for this release
- [ ] Breaking changes documented
- [ ] Migration guide ready (if needed)
- [ ] Version number follows SemVer
- [ ] No dev chart testing in progress that would be disrupted

## Chart Installation

### Latest Release

Install the latest release version (highest SemVer):

```bash
helm install my-release oci://quay.io/duplocloud/duplo-ai
```

### Specific Release

Install a specific release version:

```bash
helm install my-release oci://quay.io/duplocloud/duplo-ai --version 1.2.3
```

### Dev Version

Install a specific dev version:

```bash
helm install my-dev oci://quay.io/duplocloud/duplo-ai --version 0.2.18-feature-auth
```

## Registry paths and the helpdesk-named repos

Images and charts moved to Quay names without "helpdesk".

| Old | New |
| --- | --- |
| `quay.io/duplocloud/duplo-ai-helpdesk-ui` | `quay.io/duplocloud/duplo-ai-ui` |
| `quay.io/duplocloud/duplo-ai-helpdesk-mcp` | `quay.io/duplocloud/duplo-ai-mcp` |
| `quay.io/duplocloud/helpdesk-installer` | `quay.io/duplocloud/duplo-ai-installer` |
| `quay.io/duplocloud/ai-helpdesk-slack-backend` | `quay.io/duplocloud/duplo-ai-slack-backend` |
| `quay.io/duplocloud/ai-helpdesk-ms-teams-backend` | `quay.io/duplocloud/duplo-ai-teams-backend` |
| `quay.io/duplocloud/duplo-helpdesk-upgrader` | `quay.io/duplocloud/duplo-ai-upgrader` |
| `oci://quay.io/duplocloud/helpdesk` | `oci://quay.io/duplocloud/duplo-ai` |
| `oci://quay.io/duplocloud/helpdesk-upgrader` | `oci://quay.io/duplocloud/duplo-ai-upgrader-chart` |

- Images: tags stop at the old names on 2027-06-30. The repos stay readable.
- Charts: the old paths stay published. The new paths are the documented ones.
- 1.1.0 is the first release whose defaults use the new names. Earlier versions are also readable from the new path.
- The chart name in `Chart.yaml` stays `helpdesk` because resource names derive from it.

## Troubleshooting

### Dev Chart Not Published

1. Check GitHub Actions for "Dev Chart Publisher" workflow
2. Verify workflow completed successfully
3. Check workflow logs for errors
4. Ensure secrets are configured: `QUAY_USERNAME`, `QUAY_PASSWORD`

### Release Failed

1. Check GitHub Actions for "Release Chart Publisher" workflow
2. Common issues:
   - Invalid SemVer format (must be `X.Y.Z`)
   - Git tag already exists (version already released)
   - Permission issues (need write access)
   - Chart validation failed (fix Chart.yaml issues)

### Chart Not Found in Registry

Wait 1-2 minutes after workflow completes for registry indexing. Then try:

```bash
helm search repo oci://quay.io/duplocloud/duplo-ai --versions | head -20
```

## FAQ

**Q: Does dev chart publishing modify Chart.yaml?**
A: No, it only modifies the version during packaging. Chart.yaml remains unchanged.

**Q: Can I delete dev charts?**
A: Yes, but they don't hurt anything. Consider keeping recent ones for testing.

**Q: What happens if I release the same version twice?**
A: The workflow will fail because the git tag already exists.

**Q: Can I rollback a release?**
A: You can delete the GitHub release and git tag, but the chart stays in the registry. Better to release a new version with the fix.

**Q: How do I know what version to release?**
A: Check `Chart.yaml` for current version, then bump according to SemVer rules based on your changes.
