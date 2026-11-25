# Security Policy

## Reporting a vulnerability

**Please do not open a public issue for security problems.**

Email **ai-reporting@duplocloud.net** with the details. Helpful things to include:

- The chart version (`helm list` shows it) and the values you set, with secrets removed
- The affected template, value or workflow
- Steps to reproduce, and what an attacker gains
- Any logs or output, with tokens, keys and customer identifiers redacted

Maintainers will acknowledge the report, work on the fix privately and coordinate disclosure with you before
anything is published.

## Scope

**In scope:** this Helm chart, meaning the templates, `values.yaml` defaults, scripts and GitHub Actions workflows in
this repository.

**Out of scope here:** vulnerabilities in the DuploCloud container images the chart deploys, or in the DuploCloud
platform itself. Report those to the same address, and say which image and tag you were running.
Vulnerabilities in the bundled third-party charts (see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)) belong
upstream, unless they come from DuploCloud's changes to those charts.

## Supported versions

Security fixes go into the latest release. Install it with
`helm upgrade --install <RELEASE_NAME> oci://quay.io/duplocloud/helpdesk --version <VERSION>`.
