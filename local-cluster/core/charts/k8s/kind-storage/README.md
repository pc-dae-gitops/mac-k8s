# kind-storage

**Classification:** Internal
**Document Status:** Draft v0.1
**Review Status:** Unreviewed AI output

Applies the kind cluster's storage classes, `files/storageclasses.yaml`, and sets local-path-provisioner's path for
each class in `local-path-storage/local-path-config`, with `files/kind-storage.sh`, from inside the cluster. It's the
same script `bin/kind-cluster.sh` runs, so `setup.sh --kind` and the cluster agree, and a merge is enough to change a
running cluster. See the repository README's [Kind storage classes](../../../../../README.md#kind-storage-classes).

`core-k8s` deploys it, `local-cluster/core/charts/k8s/release.yaml`. It renders nothing unless `kindCluster` is
`true`. It renders, in `local-path-storage`:

- a Job, named after the checksum of the script, the storage classes and the image, so it runs again when they change
- a CronJob, every 15 minutes, `schedule`, for local-path classes and volumes added since
- a ServiceAccount that can read, create and patch storage classes, list persistent volumes, and read and patch only
  `local-path-config`

| Value | Default | Description |
| --- | --- | --- |
| `kindCluster` | `false` | Renders the chart when `true` |
| `namespace` | `local-path-storage` | local-path-provisioner's namespace |
| `schedule` | `*/15 * * * *` | The CronJob's schedule |
| `image.repository`, `image.tag` | `alpine/k8s`, `1.37.4` | An image with kubectl, jq and bash, from `mirrorRegistry` when set |

Tests: `bin/ci-core-charts.sh` checks how it renders, `bin/test/kind-storage-test.sh` runs the script as its
ServiceAccount against a real API server, and `bin/test/kind-cluster-test.sh` runs it from `kind-cluster.sh`.

## AI generation disclosure

| Field | Value |
| --- | --- |
| AI Involvement | Drafted |
| AI Model | Claude Opus 5.5 (claude-opus-5-5) |
| AI Platform | Claude Code, GitHub Actions Claude agent |
| Human Accountable | To be named by the reviewer who approves the pull request |
| Date of Generation | 28 December 2026 |
| Document Status and Review Status | Draft v0.1, Unreviewed AI output |
| Classification | Internal |
| Intended Audience and Distribution Scope | Maintainers of pc-dae-gitops/mac-k8s and its configuration repositories |
| Personal Data | No |
| Known Limitations | Tested against envtest's API server and with stub commands, not on a running kind cluster; the image is pulled from Docker Hub unless a mirror is set |

## Input document register

| Ref | Title | Type | Author/Source | Date | Classification | How Used |
| --- | --- | --- | --- | --- | --- | --- |
| IDR-001 | kind: apply the storage classes and local-path paths from the cluster, not only from setup.sh, pc-dae-gitops/mac-k8s#172 | GitHub issue | Claude agent, pc-dae-gitops/aws-eks-voters | 28 December 2026 | Internal | The requirement |
| IDR-002 | `bin/kind-cluster.sh`, `resources/kind-storageclass.yaml`, `local-cluster/core/charts` | Source code | pc-dae-gitops/mac-k8s | 28 December 2026 | Internal | The script's logic and the chart conventions |
| IDR-003 | The cluster k8s-paul-carlton-pauls-macbook-air, `kubectl get sc`, `local-path-config` | Cluster state | Read-only kubectl | 28 December 2026 | Internal | Confirmed the missing class and paths |
| IDR-004 | alpine/k8s tags, https://hub.docker.com/r/alpine/k8s | Web page | Docker Hub | 28 December 2026 | Public | Chose the image tag and checked arm64 support |
| IDR-005 | Kubernetes, Helm and Flux knowledge | AI Training Data / General Knowledge | Claude | 28 December 2026 | Public | RBAC, Job and HelmRelease design |
