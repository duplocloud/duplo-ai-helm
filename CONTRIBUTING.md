# Contributing

Thanks for your interest in the DuploCloud Helpdesk Helm chart.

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

## Bundled charts

`charts/` holds DuploCloud's patched copies of some upstream charts. Each patch is described next to its
dependency in `Chart.yaml`. Don't edit the `.tgz` files directly.
