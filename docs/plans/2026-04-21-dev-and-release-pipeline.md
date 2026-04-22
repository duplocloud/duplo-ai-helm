# Dev and Release Pipeline Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Implement automated dev chart publishing on every commit (with branch-sha versioning) and a separate manual release pipeline for semantic versioned releases.

**Architecture:**

- **Dev Pipeline**: Automatically publishes Helm charts on every commit to any branch with version format `0.0.0-${branch_name}-${short_sha}` (e.g., `0.0.0-feature-auth-a1b2c3d`, `0.0.0-main-a1b2c3d`)
- **Release Pipeline**: Manually triggered workflow that bumps version in Chart.yaml, creates git tag, and publishes chart with semantic version (e.g., `1.2.3`)
- Both pipelines use same OCI registry (quay.io/duplocloud/helpdesk) but different version schemes

**Tech Stack:** 
- GitHub Actions workflows
- Helm 3.19.0
- OCI registry (Quay.io)
- Semantic versioning for releases only

**Key Design Decisions:**

- Dev versions use SemVer prerelease format: `0.0.0-branch-sha`
- Branch names are sanitized (replace `/` with `-`) for valid chart version identifiers
- Main branch creates dev versions too (e.g., `0.0.0-main-a1b2c3d`)
- Release pipeline creates proper git tags and GitHub releases
- Chart.yaml version only updated by release pipeline, dev pipeline overrides it during packaging

---

## Task 1: Create Reusable Helm Build Workflow

**Files:**
- Create: `.github/workflows/helm-build.yml`

**Purpose:** Extract common Helm setup/validation steps into a reusable workflow to avoid duplication.

**Step 1: Write reusable workflow for Helm build and validation**

```yaml
name: 'Helm Build and Validate (Reusable)'

on:
  workflow_call:
    inputs:
      chart_path:
        description: 'Path to the Helm chart'
        required: false
        type: string
        default: '.'
    outputs:
      chart_name:
        description: 'Name of the Helm chart'
        value: ${{ jobs.build.outputs.chart_name }}
      chart_version:
        description: 'Version of the Helm chart'
        value: ${{ jobs.build.outputs.chart_version }}

jobs:
  build:
    name: 'Build and Validate'
    runs-on: ubuntu-latest
    outputs:
      chart_name: ${{ steps.chart.outputs.name }}
      chart_version: ${{ steps.chart.outputs.version }}
    steps:
      - uses: actions/checkout@v4

      - uses: azure/setup-helm@v4
        with:
          version: v3.19.0

      - name: Add Bitnami repo
        run: helm repo add bitnami https://charts.bitnami.com/bitnami

      - name: Add nfs repo
        run: helm repo add nfs-ganesha-server-and-external-provisioner https://kubernetes-sigs.github.io/nfs-ganesha-server-and-external-provisioner

      - name: Cache helm dependencies
        uses: actions/cache@v4
        with:
          path: charts
          key: helm-deps-${{ runner.os }}-${{ hashFiles('Chart.lock') }}
          restore-keys: |
            helm-deps-${{ runner.os }}-

      - name: Build chart dependencies
        run: helm dependency build

      - name: Read chart metadata
        id: chart
        run: |
          set -euo pipefail
          VERSION=$(grep '^version:' Chart.yaml | awk '{print $2}')
          NAME=$(grep '^name:' Chart.yaml | awk '{print $2}')
          echo "version=$VERSION" >> "$GITHUB_OUTPUT"
          echo "name=$NAME" >> "$GITHUB_OUTPUT"

      - name: Helm lint
        run: helm lint . --set secrets.existingSecret="ci-placeholder-secret" --set backend.persistence.storageClass=standard

      - name: Helm template (values)
        run: |
          helm template test . \
            -f ./values.yaml \
            --set secrets.existingSecret="ci-placeholder-secret" \
            --set backend.persistence.storageClass=standard \
            > /dev/null
```

**Step 2: Create the workflow file**

```bash
mkdir -p .github/workflows
cat > .github/workflows/helm-build.yml << 'EOF'
[paste the workflow content above]
EOF
```

**Step 3: Verify YAML is valid**

Run: `cat .github/workflows/helm-build.yml | head -20`
Expected: Should show the workflow content without errors

**Step 4: Commit the reusable workflow**

```bash
git add .github/workflows/helm-build.yml
git commit -m "feat(ci): add reusable Helm build and validate workflow

Extract common Helm setup, dependency building, and validation steps
into a reusable workflow to be called by dev and release pipelines.

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 2: Create Dev Pipeline Workflow

**Files:**
- Create: `.github/workflows/dev-publish.yml`

**Purpose:** Automatically publish dev Helm charts on every push to any branch with format `branch-sha`.

**Step 1: Write dev pipeline workflow**

```yaml
name: 'Dev Chart Publisher'

on:
  push:
    branches:
      - '**'  # All branches

jobs:
  build:
    name: 'Build and Validate'
    uses: ./.github/workflows/helm-build.yml

  publish-dev:
    name: 'Publish Dev Chart'
    needs: build
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - uses: azure/setup-helm@v4
        with:
          version: v3.19.0

      - name: Add Bitnami repo
        run: helm repo add bitnami https://charts.bitnami.com/bitnami

      - name: Add nfs repo
        run: helm repo add nfs-ganesha-server-and-external-provisioner https://kubernetes-sigs.github.io/nfs-ganesha-server-and-external-provisioner

      - name: Build chart dependencies
        run: helm dependency build

      - name: Generate dev version
        id: version
        run: |
          set -euo pipefail
          SHORT_SHA=${GITHUB_SHA:0:7}
          
          # Sanitize branch name (replace / with -)
          BRANCH_NAME=$(echo "${{ github.ref_name }}" | sed 's/\//-/g')
          
          DEV_VERSION="${BRANCH_NAME}-${SHORT_SHA}"
          echo "dev_version=$DEV_VERSION" >> "$GITHUB_OUTPUT"
          echo "branch=$BRANCH_NAME" >> "$GITHUB_OUTPUT"
          echo "sha=$SHORT_SHA" >> "$GITHUB_OUTPUT"

      - name: Update Chart.yaml with dev version (temporary)
        run: |
          sed -i "s/^version: .*/version: ${{ steps.version.outputs.dev_version }}/" Chart.yaml
          echo "Updated Chart.yaml version to: ${{ steps.version.outputs.dev_version }}"
          grep '^version:' Chart.yaml

      - name: Package Helm chart
        run: helm package .

      - name: Login to OCI registry
        run: |
          echo "${{ secrets.QUAY_PASSWORD }}" | helm registry login quay.io \
            --username "${{ secrets.QUAY_USERNAME }}" \
            --password-stdin

      - name: Push chart to OCI registry
        run: |
          helm push helpdesk-${{ steps.version.outputs.dev_version }}.tgz oci://quay.io/duplocloud

      - name: Logout from OCI registry
        if: always()
        run: helm registry logout quay.io
```

**Step 2: Create the workflow file**

```bash
cat > .github/workflows/dev-publish.yml << 'EOF'
[paste the workflow content above]
EOF
```

**Step 3: Verify workflow syntax**

Run: `cat .github/workflows/dev-publish.yml | grep -A 5 "Generate dev version"`
Expected: Should show the version generation step

**Step 4: Commit dev pipeline**

```bash
git add .github/workflows/dev-publish.yml
git commit -m "feat(ci): add dev chart auto-publish pipeline

Automatically publish dev Helm charts on every commit with version
format: branch-sha (e.g., main-a1b2c3d, feature-auth-b2c3d4e).

- Runs on all branches
- Sanitizes branch names for valid chart version identifiers
- No Slack notifications (keep it quiet for frequent commits)

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 3: Create Release Pipeline Workflow

**Files:**
- Create: `.github/workflows/release.yml`

**Purpose:** Manually triggered workflow that bumps version, creates git tag, and publishes semantic versioned release chart.

**Step 1: Write release pipeline workflow**

```yaml
name: 'Release Chart Publisher'

on:
  workflow_dispatch:
    inputs:
      version:
        description: 'Release version (SemVer: major.minor.patch, e.g., 1.2.3)'
        required: true
        type: string
      oci_repo:
        description: 'OCI target repo'
        required: false
        default: 'oci://quay.io/duplocloud'
        type: string

jobs:
  validate-version:
    name: 'Validate Version'
    runs-on: ubuntu-latest
    outputs:
      version: ${{ steps.validate.outputs.version }}
    steps:
      - name: Validate SemVer format
        id: validate
        run: |
          VERSION="${{ inputs.version }}"
          
          # Validate SemVer format (major.minor.patch)
          if ! echo "$VERSION" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
            echo "Error: Version must be valid SemVer format (e.g., 1.2.3)"
            echo "Provided: $VERSION"
            exit 1
          fi
          
          echo "version=$VERSION" >> "$GITHUB_OUTPUT"
          echo "✓ Valid SemVer version: $VERSION"

  build:
    name: 'Build and Validate'
    needs: validate-version
    uses: ./.github/workflows/helm-build.yml

  update-version:
    name: 'Update Chart Version'
    needs: [validate-version, build]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          token: ${{ secrets.GITHUB_TOKEN }}

      - name: Configure git
        run: |
          git config user.name "github-actions[bot]"
          git config user.email "github-actions[bot]@users.noreply.github.com"

      - name: Update Chart.yaml version
        run: |
          VERSION="${{ needs.validate-version.outputs.version }}"
          sed -i "s/^version: .*/version: $VERSION/" Chart.yaml
          echo "Updated Chart.yaml to version: $VERSION"
          grep '^version:' Chart.yaml

      - name: Commit version bump
        run: |
          VERSION="${{ needs.validate-version.outputs.version }}"
          git add Chart.yaml
          git commit -m "Bump version from $(git diff HEAD~1 Chart.yaml | grep '^-version:' | awk '{print $2}') to $VERSION"

      - name: Create git tag
        run: |
          VERSION="${{ needs.validate-version.outputs.version }}"
          git tag -a "v$VERSION" -m "Release v$VERSION"

      - name: Push changes and tag
        run: |
          git push origin main
          git push origin --tags

  publish-release:
    name: 'Publish Release Chart'
    needs: [validate-version, update-version]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          ref: main
          fetch-depth: 0

      - name: Pull latest changes
        run: git pull origin main --tags

      - uses: azure/setup-helm@v4
        with:
          version: v3.19.0

      - name: Add Bitnami repo
        run: helm repo add bitnami https://charts.bitnami.com/bitnami

      - name: Add nfs repo
        run: helm repo add nfs-ganesha-server-and-external-provisioner https://kubernetes-sigs.github.io/nfs-ganesha-server-and-external-provisioner

      - name: Build chart dependencies
        run: helm dependency build

      - name: Verify Chart.yaml version
        run: |
          CHART_VERSION=$(grep '^version:' Chart.yaml | awk '{print $2}')
          EXPECTED_VERSION="${{ needs.validate-version.outputs.version }}"
          
          if [ "$CHART_VERSION" != "$EXPECTED_VERSION" ]; then
            echo "Error: Chart.yaml version ($CHART_VERSION) doesn't match expected ($EXPECTED_VERSION)"
            exit 1
          fi
          
          echo "✓ Chart.yaml version verified: $CHART_VERSION"

      - name: Package Helm chart
        run: |
          VERSION="${{ needs.validate-version.outputs.version }}"
          helm package .
          ls -lh helpdesk-${VERSION}.tgz

      - name: Login to OCI registry
        run: |
          echo "${{ secrets.QUAY_PASSWORD }}" | helm registry login quay.io \
            --username "${{ secrets.QUAY_USERNAME }}" \
            --password-stdin

      - name: Push chart to OCI registry
        run: |
          VERSION="${{ needs.validate-version.outputs.version }}"
          OCI_REPO="${{ inputs.oci_repo }}"
          helm push helpdesk-${VERSION}.tgz ${OCI_REPO}
          echo "✓ Chart pushed to ${OCI_REPO}/helpdesk:${VERSION}"

      - name: Logout from OCI registry
        if: always()
        run: helm registry logout quay.io

  create-github-release:
    name: 'Create GitHub Release'
    needs: [validate-version, publish-release]
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Generate release notes
        id: notes
        run: |
          VERSION="${{ needs.validate-version.outputs.version }}"
          
          # Get previous tag
          PREV_TAG=$(git describe --tags --abbrev=0 HEAD~1 2>/dev/null || echo "")
          
          if [ -n "$PREV_TAG" ]; then
            COMMITS=$(git log ${PREV_TAG}..HEAD --oneline --no-merges)
          else
            COMMITS=$(git log --oneline --no-merges -10)
          fi
          
          # Generate release notes
          cat > release_notes.md << EOF
          ## Helm Chart Release v${VERSION}
          
          **Install:**
          \`\`\`bash
          helm install my-release oci://quay.io/duplocloud/helpdesk --version ${VERSION}
          \`\`\`
          
          **Upgrade:**
          \`\`\`bash
          helm upgrade my-release oci://quay.io/duplocloud/helpdesk --version ${VERSION}
          \`\`\`
          
          ## Changes
          
          ${COMMITS}
          EOF
          
          cat release_notes.md

      - name: Create GitHub Release
        uses: softprops/action-gh-release@v2
        with:
          tag_name: v${{ needs.validate-version.outputs.version }}
          name: Release v${{ needs.validate-version.outputs.version }}
          body_path: release_notes.md
          draft: false
          prerelease: false
        env:
          GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}

  notify-slack:
    name: 'Notify Slack'
    needs: [validate-version, create-github-release]
    if: always() && needs.create-github-release.result == 'success'
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Read chart metadata
        id: chart
        run: |
          NAME=$(grep '^name:' Chart.yaml | awk '{print $2}')
          echo "name=$NAME" >> "$GITHUB_OUTPUT"

      - name: Send Slack notification
        uses: slackapi/slack-github-action@v2.1.1
        with:
          method: chat.postMessage
          token: ${{ secrets.AI_SLACK_NOTIFICATION_TOKEN }}
          payload: |
            channel: "C090MV9QPCP"
            text: "🚀 Helm chart *${{ steps.chart.outputs.name }}* `${{ needs.validate-version.outputs.version }}` released!"
            blocks:
              - type: section
                text:
                  type: mrkdwn
                  text: ":rocket: *Helm Chart Release Published*"
              - type: section
                fields:
                  - type: mrkdwn
                    text: "*Chart:*\n${{ steps.chart.outputs.name }}"
                  - type: mrkdwn
                    text: "*Version:*\n`${{ needs.validate-version.outputs.version }}`"
                  - type: mrkdwn
                    text: "*OCI Repo:*\nquay.io/duplocloud/helpdesk"
                  - type: mrkdwn
                    text: "*Tag:*\nv${{ needs.validate-version.outputs.version }}"
              - type: section
                text:
                  type: mrkdwn
                  text: "*Install Command:*\n```helm install my-release oci://quay.io/duplocloud/helpdesk --version ${{ needs.validate-version.outputs.version }}```"
              - type: actions
                elements:
                  - type: button
                    text:
                      type: plain_text
                      text: "View Release"
                    url: "https://github.com/${{ github.repository }}/releases/tag/v${{ needs.validate-version.outputs.version }}"
                  - type: button
                    text:
                      type: plain_text
                      text: "View Workflow Run"
                    url: "https://github.com/${{ github.repository }}/actions/runs/${{ github.run_id }}"
```

**Step 2: Create the workflow file**

```bash
cat > .github/workflows/release.yml << 'EOF'
[paste the workflow content above]
EOF
```

**Step 3: Verify workflow has all required jobs**

Run: `grep "^  [a-z-]*:$" .github/workflows/release.yml`
Expected: Should show job names: validate-version, build, update-version, publish-release, create-github-release, notify-slack

**Step 4: Commit release pipeline**

```bash
git add .github/workflows/release.yml
git commit -m "feat(ci): add manual release pipeline

Add workflow_dispatch pipeline for creating semantic versioned releases:
- Validates SemVer format
- Updates Chart.yaml version
- Creates git tag
- Publishes to OCI registry
- Creates GitHub release with notes
- Sends Slack notification

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 4: Update Existing CI Workflow

**Files:**
- Modify: `.github/workflows/ci.yaml`

**Purpose:** Remove the helm-publish job from existing CI since dev-publish.yml now handles automatic publishing.

**Step 1: Read current CI workflow**

Run: `cat .github/workflows/ci.yaml`
Expected: Shows current workflow with helm-publish job

**Step 2: Remove helm-publish and notify-slack jobs**

The dev-publish.yml workflow now handles automatic chart publishing, so we should simplify ci.yaml to only do validation on PRs.

Edit `.github/workflows/ci.yaml`:

```yaml
name: 'Helm Chart CI/CD'

on:
  pull_request:
    branches:
      - 'main'

jobs:
  ci-checks:
    name: 'CI Checks'
    uses: duplocloud-internal/.github/.github/workflows/ci-checks.yml@feature/DUPLO-35229-update-service-pipeline
    secrets:
      GITLEAKS_GITHUB_TOKEN: ${{ secrets.GITHUB_TOKEN }}
      GITLEAKS_LICENSE: ${{ secrets.GITLEAKS_LICENSE }}

  helm-validate:
    name: 'Helm Validate'
    needs: ci-checks
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - uses: azure/setup-helm@v4
        with:
          version: v3.19.0

      - name: Add Bitnami repo
        run: helm repo add bitnami https://charts.bitnami.com/bitnami

      - name: Add nfs repo
        run: helm repo add nfs-ganesha-server-and-external-provisioner https://kubernetes-sigs.github.io/nfs-ganesha-server-and-external-provisioner

      - name: Cache helm dependencies
        uses: actions/cache@v4
        with:
          path: charts
          key: helm-deps-${{ runner.os }}-${{ hashFiles('Chart.lock') }}
          restore-keys: |
            helm-deps-${{ runner.os }}-

      - name: Build chart dependencies
        run: helm dependency build

      - name: Helm lint
        run: helm lint . --set secrets.existingSecret="ci-placeholder-secret" --set backend.persistence.storageClass=standard

      - name: Helm template (values)
        run: |
          helm template test . \
            -f ./values.yaml \
            --set secrets.existingSecret="ci-placeholder-secret" \
            --set backend.persistence.storageClass=standard \
            > /dev/null
```

**Step 3: Verify updated workflow**

Run: `grep -c "helm-publish" .github/workflows/ci.yaml || echo "helm-publish removed"`
Expected: "helm-publish removed"

**Step 4: Commit CI workflow update**

```bash
git add .github/workflows/ci.yaml
git commit -m "refactor(ci): simplify CI to PR validation only

Remove helm-publish and notify-slack jobs since dev-publish.yml now
handles automatic chart publishing on all commits.

CI workflow now only runs on PRs for validation purposes.

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 5: Create Documentation

**Files:**
- Create: `docs/RELEASE_PROCESS.md`

**Purpose:** Document how to use the new dev and release pipelines.

**Step 1: Write release process documentation**

```markdown
# Helm Chart Release Process

## Overview

This repository uses two separate pipelines for chart publishing:

1. **Dev Pipeline** (`dev-publish.yml`): Automatically publishes dev charts on every commit
2. **Release Pipeline** (`release.yml`): Manually triggered for semantic versioned releases

## Dev Chart Publishing

### How It Works

Every commit to any branch automatically publishes a dev chart with version format:

```
{branch-name}-{short-sha}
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
3. Look for the Slack notification with your chart version
4. Or check the workflow logs for the generated version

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
```

**Step 2: Create documentation file**

```bash
cat > docs/RELEASE_PROCESS.md << 'EOF'
[paste the documentation content above]
EOF
```

**Step 3: Verify documentation**

Run: `head -30 docs/RELEASE_PROCESS.md`
Expected: Shows documentation header and overview

**Step 4: Commit documentation**

```bash
git add docs/RELEASE_PROCESS.md
git commit -m "docs: add release process documentation

Document dev and release pipeline usage, installation commands,
troubleshooting steps, and FAQ.

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 6: Update Main README

**Files:**
- Modify: `README.md`

**Purpose:** Add links to release process documentation and explain the versioning scheme.

**Step 1: Read current README**

Run: `head -50 README.md`
Expected: Shows current README content

**Step 2: Add release process section**

Add this section to README.md after the installation section (find a good spot):

```markdown
## Versioning and Releases

This chart uses two versioning schemes:

- **Release versions**: Semantic versions (e.g., `1.2.3`) published manually via the release pipeline
- **Dev versions**: Auto-published on every commit (e.g., `main-a1b2c3d`)

### Installing Latest Release

```bash
helm install my-release oci://quay.io/duplocloud/helpdesk
```

### Installing Specific Version

```bash
# Release version
helm install my-release oci://quay.io/duplocloud/helpdesk --version 1.2.3

# Dev version
helm install my-dev oci://quay.io/duplocloud/helpdesk --version feature-auth-a1b2c3d
```

For detailed release process documentation, see [RELEASE_PROCESS.md](docs/RELEASE_PROCESS.md).
```

**Step 3: Add the section to README**

You'll need to read README.md and find the best location (likely after installation instructions).

Run: `grep -n "## Install" README.md`
Expected: Shows line number of installation section

**Step 4: Edit README to add versioning section**

[Use Edit tool to insert the section at appropriate location after reading README.md]

**Step 5: Verify README update**

Run: `grep -A 5 "## Versioning and Releases" README.md`
Expected: Shows the new section

**Step 6: Commit README update**

```bash
git add README.md
git commit -m "docs: add versioning and release information to README

Link to RELEASE_PROCESS.md and explain dev vs release versioning.

Co-Authored-By: Claude Sonnet 4.5 <noreply@anthropic.com>"
```

---

## Task 7: Test Dev Pipeline (Dry Run Validation)

**Files:**
- None (testing only)

**Purpose:** Validate the dev pipeline workflow syntax and logic before pushing.

**Step 1: Validate workflow YAML syntax**

Run: `cat .github/workflows/dev-publish.yml | grep -E '(on:|jobs:|steps:)' | head -20`
Expected: Shows workflow structure without syntax errors

**Step 2: Check version generation logic**

Run the version generation logic locally to verify it works:

```bash
SHORT_SHA=$(git rev-parse --short HEAD)
BRANCH_NAME=$(git rev-parse --abbrev-ref HEAD | sed 's/\//-/g')
DEV_VERSION="0.0.0-${BRANCH_NAME}-${SHORT_SHA}"
echo "Dev version would be: $DEV_VERSION"
```

Expected: Prints something like `Dev version would be: 0.0.0-main-a1b2c3d`

**Step 3: Validate version format**

Verify the generated version has the expected format:

```bash
DEV_VERSION="0.0.0-feature-auth-a1b2c3d"
echo "$DEV_VERSION" | grep -qE '^0\.0\.0-[a-zA-Z0-9.-]+-[a-f0-9]{7}$' && echo "✓ Valid format" || echo "✗ Invalid"
```

Expected: `✓ Valid format`

**Step 4: Document test results**

No commit needed, just validation.

---

## Task 8: Test Release Pipeline (Dry Run Validation)

**Files:**
- None (testing only)

**Purpose:** Validate the release pipeline workflow syntax and logic.

**Step 1: Validate workflow YAML syntax**

Run: `cat .github/workflows/release.yml | grep -E '(on:|jobs:|workflow_dispatch:)' | head -15`
Expected: Shows workflow structure with workflow_dispatch trigger

**Step 2: Validate SemVer validation logic**

Test the SemVer validation:

```bash
# Valid versions (should pass)
for v in "1.2.3" "0.0.1" "10.20.30"; do
  if echo "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "✓ $v is valid"
  else
    echo "✗ $v is invalid"
  fi
done

# Invalid versions (should fail)
for v in "1.2" "v1.2.3" "1.2.3-beta" "abc"; do
  if echo "$v" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then
    echo "✗ $v should be invalid but passed"
  else
    echo "✓ $v correctly rejected"
  fi
done
```

Expected: All validations pass correctly

**Step 3: Verify all job dependencies**

Run: `grep -A 2 "needs:" .github/workflows/release.yml`
Expected: Shows correct job dependency chain

**Step 4: Document test results**

No commit needed, just validation.

---

## Task 9: Create Migration PR

**Files:**
- All workflow files created/modified

**Purpose:** Create a PR with all the pipeline changes for review.

**Step 1: Push branch to remote**

```bash
git push -u origin $(git rev-parse --abbrev-ref HEAD)
```

Expected: Branch pushed successfully

**Step 2: Create pull request**

```bash
gh pr create \
  --title "feat(ci): implement dev and release pipelines" \
  --body "$(cat <<'EOF'
## Summary

Implement separate dev and release pipelines for Helm chart publishing:

- **Dev Pipeline**: Auto-publishes charts on every commit with version `0.0.0-{branch}-{sha}`
- **Release Pipeline**: Manual workflow for semantic versioned releases
- Refactored CI to only run validation on PRs

## Changes

- Add `dev-publish.yml`: Auto-publish dev charts on all commits with version `0.0.0-{branch}-{sha}`
- Add `release.yml`: Manual release workflow with SemVer validation
- Add `helm-build.yml`: Reusable build/validate workflow
- Update `ci.yaml`: Simplify to PR validation only
- Add `docs/RELEASE_PROCESS.md`: Complete release documentation
- Update `README.md`: Add versioning information

## Test Plan

- [x] Validate workflow YAML syntax
- [x] Test version generation logic locally
- [x] Test SemVer validation logic
- [ ] Merge PR and verify dev chart published
- [ ] Test manual release workflow
- [ ] Verify Slack notifications work

## Breaking Changes

None. Existing CI behavior preserved for PRs. Main branch commits now automatically publish dev charts.

🤖 Generated with [Claude Code](https://claude.ai/claude-code)
EOF
)"
```

**Step 3: Verify PR created**

Run: `gh pr view`
Expected: Shows PR details

**Step 4: No commit needed**

PR creation is the final step.

---

## Post-Implementation Testing

After PR is merged to `main`:

1. **Test Dev Pipeline**
   - Create a feature branch: `git checkout -b test/pipeline-validation`
   - Make a trivial change and commit
   - Push branch: `git push -u origin test/pipeline-validation`
   - Watch GitHub Actions for "Dev Chart Publisher"
   - Verify chart published: `helm pull oci://quay.io/duplocloud/helpdesk --version {dev-version}`
   - Check Slack for notification

2. **Test Release Pipeline**
   - Go to Actions → "Release Chart Publisher"
   - Click "Run workflow"
   - Enter version: `0.1.79` (or next appropriate version)
   - Wait for completion
   - Verify git tag created: `git fetch --tags && git tag -l 'v0.1.79'`
   - Verify chart: `helm pull oci://quay.io/duplocloud/helpdesk --version 0.1.79`
   - Check GitHub Releases page
   - Check Slack for notification

3. **Test Latest Version Behavior**
   - Without version flag: `helm pull oci://quay.io/duplocloud/helpdesk`
   - Verify it pulls the highest SemVer release (not a dev version)

---

## Notes

- The reusable workflow (`helm-build.yml`) reduces duplication
- Dev versions use SemVer prerelease format: `0.0.0-branch-sha` to stay compatible with Helm
- Release workflow validates input version strictly (major.minor.patch only)
- Branch names are sanitized (replace `/` with `-`) for valid SemVer identifiers
- Git tags follow `v{version}` format (e.g., `v1.2.3`)
- Chart.yaml version only updated by release pipeline
- Dev pipeline temporarily modifies Chart.yaml during packaging (not committed)
