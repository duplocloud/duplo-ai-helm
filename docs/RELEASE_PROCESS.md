# Helm Chart Release Process

## Overview

This repository uses two separate pipelines for chart publishing:

1. **Dev Pipeline** (`dev-publish.yml`): Automatically publishes dev charts on every commit
2. **Release Pipeline** (`release.yml`): Manually triggered for semantic versioned releases

## Dev Chart Publishing

### How It Works

Every commit to any branch automatically publishes a dev chart with version format:

```
0.0.0-{branch-name}-{short-sha}
```

**Examples:**
- Commit to `main`: `0.0.0-main-a1b2c3d`
- Commit to `feature/auth`: `0.0.0-feature-auth-b2c3d4e`
- Commit to `bugfix/fix-login`: `0.0.0-bugfix-fix-login-c3d4e5f`

### Using Dev Charts

Install a specific dev version:

```bash
helm install my-dev-release oci://quay.io/duplocloud/helpdesk \
  --version 0.0.0-feature-auth-a1b2c3d
```

List all available dev versions:

```bash
helm search repo oci://quay.io/duplocloud/helpdesk --versions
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
   - Send Slack notification

4. **Verify Release**
   - Check GitHub Releases page for new release
   - Verify chart in registry:
     ```bash
     helm pull oci://quay.io/duplocloud/helpdesk --version 1.2.3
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
helm install my-release oci://quay.io/duplocloud/helpdesk
```

### Specific Release

Install a specific release version:

```bash
helm install my-release oci://quay.io/duplocloud/helpdesk --version 1.2.3
```

### Dev Version

Install a specific dev version:

```bash
helm install my-dev oci://quay.io/duplocloud/helpdesk --version 0.0.0-feature-auth-a1b2c3d
```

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
helm search repo oci://quay.io/duplocloud/helpdesk --versions | head -20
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
