# Design: Slack Notification on Helm Publish

**Date:** 2026-04-11

## Goal

Send a Slack notification to `#duplo-ai-ops` (channel ID: `C090MV9QPCP`) whenever the Helm chart is successfully published to Quay via the `helm-publish` job.

## Trigger

- Only on successful `helm-publish` completion
- Not on PRs, not on failures (failures are out of scope for this feature)

## Approach

Use `slackapi/slack-github-action@v2` with a Block Kit message in a new `notify-slack` job.

### Why a new job instead of a step inside `helm-publish`

`helm-publish` uses a reusable workflow (`helm-helpdesk.yml`). Steps cannot be injected into reusable workflows from the caller. A separate `notify-slack` job with `needs: helm-publish` is the correct pattern.

## Pipeline DAG

```
ci-checks → helm-validate → helm-publish → notify-slack
```

## Message Contents

- Chart name
- Chart version (read from `Chart.yaml`)
- OCI repo target
- Commit SHA (linked to GitHub commit)
- Link to the GitHub Actions workflow run

## Secret

- GitHub secret name: `AI_SLACK_NOTIFICATION_TOKEN`
- Passed as `SLACK_BOT_TOKEN` env var to the action

## Channel

- Name: `#duplo-ai-ops`
- ID: `C090MV9QPCP`
