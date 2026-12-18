# Contributing

Thanks for your interest in the DuploCloud AI Helm chart.

## Issues

Bug reports and feature requests are welcome as GitHub issues. Please include the chart version, the values you
set (with secrets removed), and what you expected to happen. Report security problems privately as described in
[SECURITY.md](SECURITY.md).

## Pull requests

1. Fork the repository and branch from `main`.
2. Keep each pull request to one change, and explain why it is needed.
3. Run the checks below before you open it.
4. A maintainer reviews every pull request. CI on pull requests from forks runs after a maintainer approves it.

## Local checks

```bash
helm dependency build .
helm lint .
bash scripts/test-templates.sh          # template assertions
python3 scripts/check-embedded-config.py
yamllint -c .yamllint.yml .
```

Changes to `values.yaml` should keep the README's [Key Values Reference](README.md#key-values-reference) in sync.

## Chart conventions

These keep customer customization safe across upgrades. Maintainers and coding agents should follow them.

- **`extra*` values are the customer's.** `extraEnv`, `extraVolumes`, `extraVolumeMounts` and `extraInitContainers`
  are appended after everything the chart renders itself. The chart never writes its own entries into them, and
  nothing generated or defaulted by the chart (including the upgrader's config overrides and CI) may set them.
  If the chart needs a volume, init container, mount or variable, add it in the template, ahead of the customer's
  entries, as `global.customCA` does.
- **Plain-named pod fields are the customer's too.** `priorityClassName`, `nodeSelector`, `tolerations`,
  `affinity`, `podSecurityContext` and `securityContext` replace the chart's default. Don't add chart logic that
  rewrites them. Where the chart must contribute to one (the `fsGroup` the Filestore needs, for example), the
  customer's value wins.
- **Every workload gets the same hooks.** A new Deployment or StatefulSet template ships with `priorityClassName`,
  `extraInitContainers`, `extraVolumes` and `extraVolumeMounts` in its values block and template, and a case in
  `scripts/test-templates.sh`. A new Job or CronJob ships with `priorityClassName`.
- **No customer-specific logic in the chart.** The chart serves many customers. A request for one customer's
  setup is met by making the hook available, not by embedding that setup in a template or a `global.*` switch.
- **Defaults render nothing.** With the new values unset, `helm template` output must match the base branch.

## Bundled charts

`charts/` holds DuploCloud's patched copies of some upstream charts. Each patch is described next to its
dependency in `Chart.yaml`. Don't edit the `.tgz` files directly.
