# Slack Publish Notification Implementation Plan

> **For Claude:** REQUIRED SUB-SKILL: Use superpowers:executing-plans to implement this plan task-by-task.

**Goal:** Add a `notify-slack` job to `.github/workflows/ci.yaml` that posts a Block Kit message to `#duplo-ai-ops` after a successful `helm-publish`.

**Architecture:** A new `notify-slack` job with `needs: helm-publish` checks out the repo to read the chart version from `Chart.yaml`, then uses `slackapi/slack-github-action@v2` to post a rich Block Kit message. The job only runs when `helm-publish` would have run (same branch conditions).

**Tech Stack:** GitHub Actions, `slackapi/slack-github-action@v2`, Slack Block Kit, `yq` (to parse chart version from YAML)

---

### Task 1: Add `notify-slack` job to ci.yaml

**Files:**
- Modify: `.github/workflows/ci.yaml`

**Step 1: Add the job**

Append the following job to `.github/workflows/ci.yaml` after the `helm-publish` job:

```yaml
  notify-slack:
    name: 'Notify Slack on Publish'
    needs: helm-publish
    if: |
      success() &&
      github.event_name != 'pull_request' &&
      (github.ref == 'refs/heads/main' || github.ref == 'refs/heads/brownfield-providerdb-add' || github.ref == 'refs/heads/feature/workspaces')
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - name: Read chart version
        id: chart
        run: |
          VERSION=$(grep '^version:' Chart.yaml | awk '{print $2}')
          NAME=$(grep '^name:' Chart.yaml | awk '{print $2}')
          echo "version=$VERSION" >> $GITHUB_OUTPUT
          echo "name=$NAME" >> $GITHUB_OUTPUT

      - name: Send Slack notification
        uses: slackapi/slack-github-action@v2
        with:
          method: chat.postMessage
          token: ${{ secrets.AI_SLACK_NOTIFICATION_TOKEN }}
          payload: |
            channel: "C090MV9QPCP"
            text: "Helm chart *${{ steps.chart.outputs.name }}* `${{ steps.chart.outputs.version }}` published to OCI"
            blocks:
              - type: section
                text:
                  type: mrkdwn
                  text: ":helm: *Helm Chart Published*"
              - type: section
                fields:
                  - type: mrkdwn
                    text: "*Chart:*\n${{ steps.chart.outputs.name }}"
                  - type: mrkdwn
                    text: "*Version:*\n`${{ steps.chart.outputs.version }}`"
                  - type: mrkdwn
                    text: "*OCI Repo:*\n${{ inputs.oci_repo || 'oci://quay.io/duplocloud' }}"
                  - type: mrkdwn
                    text: "*Commit:*\n<https://github.com/${{ github.repository }}/commit/${{ github.sha }}|${{ github.sha && github.sha[:7] || '' }}>"
              - type: actions
                elements:
                  - type: button
                    text:
                      type: plain_text
                      text: "View Workflow Run"
                    url: "https://github.com/${{ github.repository }}/actions/runs/${{ github.run_id }}"
```

**Step 2: Verify YAML is valid**

Run:
```bash
python3 -c "import yaml; yaml.safe_load(open('.github/workflows/ci.yaml'))" && echo "YAML valid"
```
Expected: `YAML valid`

**Step 3: Commit**

```bash
git add .github/workflows/ci.yaml
git commit -m "feat: add slack notification on helm chart publish"
```

**Step 4: Push**

```bash
git push
```
