# Third-party notices

This chart depends on the following third-party Helm charts. Each is distributed under its own license, which
applies to that chart; the files in `charts/` keep their upstream license metadata.

| Dependency (`Chart.yaml`) | Version | Upstream | License | DuploCloud changes |
|---|---|---|---|---|
| `mongodb` | `15.6.26-duplocloud.1` | [Bitnami MongoDB chart](https://github.com/bitnami/charts/tree/main/bitnami/mongodb) 15.6.26 | Apache-2.0 | `backup.cronjob` renders a `nodeSelector`; arbiter, hidden and backup pods inherit `global.nodeSelector` |
| `clickhouse` | `9.x.x` | [Bitnami ClickHouse chart](https://github.com/bitnami/charts/tree/main/bitnami/clickhouse) | Apache-2.0 | None |
| `nfs-server-provisioner` (alias `nfs-server`) | `1.8.0-duplocloud.1` | [kubernetes-sigs nfs-ganesha-server-and-external-provisioner](https://github.com/kubernetes-sigs/nfs-ganesha-server-and-external-provisioner) 1.8.0 | Apache-2.0 | `nodeSelector` inherits `global.nodeSelector` |
| `langfuse` (alias `langfuse-stack`) | `1.5.38-duplocloud.3` | [langfuse-k8s](https://github.com/langfuse/langfuse-k8s) 1.5.38 | MIT | Unused bundled ClickHouse dependency removed; pods inherit `global.nodeSelector` |

The patched charts are published to `oci://quay.io/duplocloud`. The full reasoning for each change is in the comments
on the matching dependency in [Chart.yaml](Chart.yaml).

The container images the chart deploys, including third-party images such as MongoDB, ClickHouse and Langfuse, are
licensed by their respective publishers.
