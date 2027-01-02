> **Confidentiality:** Internal
> **Document Status:** DRAFT - REVIEWED BY AI

# Global Configuration

This directory contains the mac-k8s configuration for Kubernetes clusters and Kubernetes utilties.



## Observability apps

Apps are described in `local-cluster/apps/inputs/apps.yaml` in the cluster repository, the ResourceSet in `local-cluster/resourcesets/apps.yaml` deploys them, see the comments in both. An app's `releases` deploy charts from its `source` repository, a `sourcePath` deploys manifests, and `infra` deploys its infrastructure, see App infrastructure. An app with none of them deploys the manifests at `apps/<app>` in its source repository. `mac-k8s-template/local-cluster/apps/inputs/apps.yaml` has examples for the charts in the [observability](https://github.com/pc-dae/observability) repository:

| App | Namespace | Chart |
| --- | --- | --- |
| `otel` | `otel` | `otel/node/otel-node`, `otel/cluster/otel-cluster` and `otel/gateway/otel-gateway` |
| `victoria-metrics` | `victoria-metrics` | `victoria-metrics/victoria-metrics`, with an ingress at `victoria-metrics.<dnsSuffix>` |
| `loki` | `loki` | `loki/loki`, with an ingress at `loki.<dnsSuffix>`, Loki has no UI so `/` redirects to `/services` |
| `grafana` | `grafana` | `grafana/grafana`, with an ingress at `grafana.<dnsSuffix>` |
| `splunk` | `splunk` | `splunk/splunk-enterprise`, with ingresses at `splunk.<dnsSuffix>` and `splunk-hec.<dnsSuffix>` |
| `nr-agent` | `newrelic` | `newrelic/nr-agent`, the New Relic Kubernetes agent |
| `nr-otel` | `nr-otel` | `newrelic/nr-otel`, New Relic's Kubernetes OpenTelemetry collectors |

Add them to `local-cluster/apps/inputs/apps.yaml` in the cluster repository, then run `deploy-apps.sh`, which writes each app's `secrets` to Vault. The examples' `sourceSecret` is `observability-git-token`, so each app needs its own copy of the observability repository token template at `resources/secrets/apps/<app>/observability-git-token.json`; `secrets.sh` loads it into Vault.

`setup.sh` and `deploy-apps.sh` write the apps' Vault policies and roles from your checkouts, so they first fetch from `origin` and fail when the cluster repository is behind `origin/GITHUB_MGMT_BRANCH`, or has uncommitted changes to an `apps/inputs/apps.yaml`, or the mac-k8s checkout they run from is behind its `origin/main` (`MAC_K8S_BRANCH`). The message names the commits each is missing: pull them, or commit and push the `apps.yaml` change, and run the script again. Use `--allow-stale` to run from the checkouts as they are, e.g. offline. When a fetch fails, they warn and carry on. `deploy-apps.sh` prints the paths and capabilities each app's policy grants, without secret values.

### App deploy scripts

When an app needs a deployment step that neither Flux nor its `infra` can do, give it a pre-deploy or post-deploy script in `apps.yaml`. `deploy-apps.sh` runs `preScript` before it configures the app, i.e. before the app's image pull secret, `proxy-config` and `custom-ca` ConfigMaps, Vault secrets, policy and role, and `postScript` after them:

```yaml
- name: grafana
  namespace: grafana
  deploy:
    preScript: bin/apps/grafana-pre.sh
    postScript: bin/apps/grafana-post.sh
```

- Each is a path relative to the cluster repository's top level folder, to an executable file tracked by git. `deploy-apps.sh` checks every app's scripts before it configures any app, and stops if one is an absolute path, has a `..` segment, resolves outside the repository, e.g. through a symbolic link, is missing, untracked or not executable, or if `deploy` has any other setting.
- It runs each with `bash`, from the top level folder, with its own environment, so the same Vault session, root token included, and kubeconfig, and with `appName`, `nameSpace`, `CLUSTER_TYPE`, `CLUSTER_NAME`, `VAULT_KV_MOUNT`, `VAULT_SECRETS_PREFIX`, `VAULT_AUTH_MOUNT` and `VAULT_POLICY_PREFIX` exported.
- It prints `Run pre-deploy script for <app>: <path>, git blob <hash>` before it runs one, and never the environment. A script that exits non-zero stops `deploy-apps.sh` with an error naming the app and script, so the apps after it aren't configured.
- `deploy-apps.sh --skip-hooks` doesn't check or run them.
- The apps ResourceSet ignores `deploy`, it renders nothing for it.

A script runs on the operator's machine with Vault's root token, so treat a pull request that adds or changes one, or the `deploy` settings, with the same care as a change to `deploy-apps.sh` itself.

### App secrets

Each of an app's `secrets` gets an ExternalSecret, named after the secret name's lowercased basename, in the app's namespace. Its value says where the Vault secret comes from:

| Value | Vault path | Written by | The app's Vault policy | ExternalSecret |
| --- | --- | --- | --- | --- |
| The secret's keys, e.g. `password: ${MY_PASSWORD}` | `<vaultSecretsPrefix>apps/<app>/<name>` | `deploy-apps.sh`, from your environment | read | yes |
| `{ external: true }` | `<name>`, verbatim, without `vaultSecretsPrefix` | whoever owns that path, e.g. another app's PushSecret | read | yes |
| `{ pushed: true }` | `<vaultSecretsPrefix>apps/<app>/<name>` | the app's own PushSecret | `create`, `update` and `read` on that path's `data` and `metadata` only | no, its Secret is the PushSecret's source |

For example, the grafana chart's PushSecret writes the Claude agent's Grafana Viewer token, and the Claude agent apps read it:

```yaml
      - name: grafana
        namespace: grafana
        secrets:
          # Written to Vault by the grafana chart's PushSecret, not by deploy-apps.sh
          claude-grafana-viewer-token: { pushed: true }
      - name: claude-example
        namespace: claude-example
        secrets:
          apps/grafana/claude-grafana-viewer-token: { external: true }
```

A pushed secret's PushSecret must use the namespace's `vault` SecretStore, write to `apps/<app>/<name>`, with the cluster's `vaultSecretsPrefix` in front when it has one, and keep `deletionPolicy: None`, the default, as the policy grants no `delete`. An `{ external: true }` path is used verbatim, so on a cluster with a `vaultSecretsPrefix`, include the prefix in the secret name. The names may only contain letters, digits, `.`, `_`, `-` and `/`, with no `.` or `..` segments, and a secret can't be both external and pushed. When `VAULT_POLICY` is set, `deploy-apps.sh` writes no app policies, so the shared policy must grant these paths. Run `deploy-apps.sh` after adding a marker, so the app's policy is written.

### App infrastructure

An app's `infra` deploys its infrastructure, e.g. `Terraform` objects applied by tofu-controller, on an EKS cluster or a kind cluster, see [tofu-controller on a kind cluster](#tofu-controller-on-a-kind-cluster), from the app's source repository and branch, so the infrastructure and the app use the same branch:

```yaml
      - name: voters
        namespace: voters
        source:
          sourceGitHubOrg: pc-dae-voters
          sourceGitHubRepo: voters
          sourceBranch: main
          sourcePath: deploy/eks
        infra:
          path: infra/aws/flux
          dependsOn:
            - core-eks
        secrets:
          tf-vars:
            db_password: ${VOTERS_PGPASSWORD}
```

The ResourceSet creates the `<app>` GitRepository in `flux-system`, which the `Terraform` objects' `sourceRef` uses, and the `<app>-infra` Kustomization, which applies the manifests at `infra.path`, with `postBuild` substitution of `appName`, `nameSpace`, `sourceBranch`, and the `cluster-config` and `tf-config` ConfigMaps' settings. The repository must be public. The app's `tf-vars` secret is readable by the `flux-system` SecretStore, at `apps/<app>/tf-vars`, so the manifests can have an ExternalSecret for the `Terraform` objects' `varsFrom`. An app can be made of only `infra`, with no `releases` or `sourcePath`, e.g. New Relic dashboards and alerts that are Terraform. It then gets only the `<app>-infra` Kustomization, not an `app-<app>` one for `apps/<app>`, so its source repository needn't have that directory:

```yaml
      - name: newrelic
        namespace: newrelic
        source:
          sourceGitHubOrg: pc-dae
          sourceGitHubRepo: observability
          sourceBranch: main
        infra:
          path: newrelic/flux
          dependsOn:
            - tofu-controller
        secrets:
          tf-vars:
            api_key: ${NEWRELIC_API_KEY}
```

Removing the app or its `infra` doesn't delete the `<app>-infra` Kustomization, as pruning its `Terraform` objects destroys the infrastructure, suspend it and delete the `Terraform` objects, then delete it.

#### tofu-controller on a kind cluster

EKS clusters deploy tofu-controller from their core, `local-cluster/core/charts/eks`. Other clusters, e.g. a kind cluster, deploy it with the `tofu-controller` Kustomization, which `setup.sh` writes to the cluster repository's `local-cluster/flux/tofu-controller.yaml`, from `resources/tofu-controller-deploy.yaml`, when the cluster needs it:

- the cluster's `apps/inputs/apps.yaml` has an app with `infra`, e.g. New Relic's dashboards and alerts, whose `infra.dependsOn` is `tofu-controller`. Run `setup.sh` after adding the first such app, so tofu-controller is deployed, until then its `<app>-infra` Kustomization waits for `tofu-controller`
- `setup.sh --target <type>`, whose tofu-controller creates the target cluster, see [EKS](#eks)
- `TOFU_CONTROLLER=true`, or `setup.sh --tofu-controller`, e.g. for `Terraform` objects that aren't an app's `infra`

The runner pods run in `flux-system` with tofu-controller's default Kubernetes backend, which keeps the state in a secret there. They have no AWS credentials, so a kind cluster's apps' `infra` must only need its own variables, e.g. New Relic's provider uses the API key in the app's `tf-vars` secret. With none of these, `setup.sh` removes `tofu-controller.yaml`, so Flux uninstalls tofu-controller, unless the cluster still has `Terraform` objects, as without tofu-controller nothing would destroy their resources when they are deleted. It then keeps it and prints a warning: delete the `Terraform` objects, suspending the Kustomizations that apply them, e.g. `<app>-infra`, wait for tofu-controller to destroy their resources and run `setup.sh` again. Check tofu-controller is running with:

```bash
flux get kustomization tofu-controller
kubectl get crd terraforms.infra.contrib.fluxcd.io
kubectl get terraforms.infra.contrib.fluxcd.io -A
```

### Corporate environments

The app releases get the same corporate environment settings as the core addons, see `local-cluster/core/charts/lib/addon-lib`. The `local-cluster/templates/helm-release` HelmRelease passes `cluster-config`'s `mirrorRegistry`, `imagePullSecretName`, `proxy` and `certs` to every release as `global.corp` values. `deploy-apps.sh` creates the image pull secret and the `proxy-config` and `custom-ca` ConfigMaps in each app namespace, as `setup.sh` does for the core addon namespaces. Run it again after changing `proxy.yaml` or `root-ca.crt`. The observability charts use the settings as described in the observability repository's [obs-lib](https://github.com/pc-dae/observability/tree/develop/lib/obs-lib/README.md). Charts that don't use them ignore them.

### Registries

Two settings, in your bash profile, say where images and OCI charts come from. Both may name the same host.

| Variable | Meaning |
| --- | --- |
| `CORP_MIRROR`, `CORP_MIRROR_USER`, `CORP_MIRROR_TOKEN` | A single pull-through mirror for public images and charts. It keeps the upstream image path, so a pull of `<mirror>/paulcarltondae/debug-pod` makes the mirror fetch `docker.io/paulcarltondae/debug-pod`, and `<mirror>/actions/gha-runner-scale-set-controller` is `ghcr.io/actions/...` |
| `CORP_REGISTRY`, `CORP_REGISTRY_USER`, `CORP_REGISTRY_TOKEN` | The organisation's own registry, for the images this repository builds, `paulcarltondae/arc-runner` and `paulcarltondae/debug-pod` |

| Set | Public images and OCI charts | Own images (arc-runner, debug-pod) |
| --- | --- | --- |
| neither | upstream (Docker Hub, `ghcr.io`, ...) | Docker Hub |
| `CORP_MIRROR` | `<mirror>/...` | `<mirror>/paulcarltondae/...`, the mirror fetches them from Docker Hub |
| `CORP_REGISTRY` | upstream | `<registry>/paulcarltondae/...` |
| both, or the same host | `<mirror>/...` | `<registry>/paulcarltondae/...` |

Credentials: `setup.sh` and `deploy-apps.sh` create one pull secret, `IMAGE_PULL_SECRET_NAME`, in every addon and app namespace, with an `auths` entry for each host set (or Docker Hub, with `DOCKERHUB_USER` and `DOCKERHUB_TOKEN`, if neither). The same secret authenticates the Flux `OCIRepository` objects that fetch the ARC charts from the mirror, is the `imagePullSecrets` of the ARC controller, listener and runner pods, and of the consul, debug and addon pods. `setup.sh` also runs `helm registry login` for each host, for the flux-operator chart. The cluster's `cluster-config` ConfigMap, in the configuration repository, needs `mirrorRegistry`, `imagePullSecretName` and, new, `registry` (the `CORP_REGISTRY` host). The HelmRelease templates pass them to the charts as `global.corp.mirrorRegistry`, `.imagePullSecretName` and `.registry`.

How the pieces use them:

- `arc-runners`: the runner image is `runnerImage` if set, else `<registry or mirror>/<runnerImageRepository>:<runnerImageTag>`. The upstream chart's `OCIRepository` follows the mirror unless `upstream.registry` is set, with `upstream.secretRef`, or the pull secret, as its credentials.
- `arc-runners-controller`: the same, and the controller image, which it also uses for the listener pods, follows the mirror unless `image.repository` is set.
- `images/arc-runner`: `make push` pushes to `CORP_REGISTRY` and `make login` uses `CORP_REGISTRY_USER`/`CORP_REGISTRY_TOKEN`. The Dockerfile's base image is the mirror's copy when `CORP_MIRROR` is set, override with `BASE_IMAGE`. The tool downloads (GitHub, go.dev, nodejs.org, Maven Central, dl.k8s.io) are still direct, a network that blocks them can't build the image yet.
- `bin/debug.sh` sets the debug chart's `registry` and `imagePullSecretName` from `CORP_REGISTRY` (else `CORP_MIRROR`) and `IMAGE_PULL_SECRET_NAME`.

Known gaps: the core addons' and consul's Helm chart repositories (`https://` `HelmRepository` objects) are not mirrored, only OCI charts are.

Check the charts without a cluster, for each combination above, rendering them with `helm template` and checking every image, OCI chart URL and pod spec:

```bash
bin/check-registries.sh
```

Release values can use the cluster-config settings, e.g. `${dnsSuffix}`, `${clusterName}`, `${clusterType}` and `${ingressClassName}`, `nginx`, or `openshift-default` on crc, and the app's `config` settings. The otel app's `config` takes:

| Setting | Default | Purpose |
| --- | --- | --- |
| `otelNewRelic` | `"true"` | Send metrics and Kubernetes events to New Relic |
| `otelSplunk` | `"true"` | Configure the Splunk exporter; logs are only sent when the gateway's `logging.enabled` is true |
| `otelVictoriaMetrics` | `"false"` | Send Prometheus format metrics to the victoria-metrics app |
| `otelLoki` | `"false"` | Send container logs and Kubernetes events to the loki app |
| `otelControlPlaneComponents` | `"false"` | Scrape kube-controller-manager and kube-scheduler. Needs a Kind cluster created with the `metrics` extra, which `kind-cluster.sh` includes by default |

The otel app's ExternalSecrets still read the New Relic and Splunk secrets from Vault when those targets are disabled, so keep them in `apps.yaml`; any value will do.

Grafana's admin user and password are read from Vault at `apps/grafana/grafana-admin` by the `grafana-admin` ExternalSecret. Add them to the grafana app in `apps.yaml` and set `GRAFANA_ADMIN_PASSWORD` in your bash profile, then run `deploy-apps.sh`:

```yaml
    secrets:
      grafana-admin:
        admin-user: admin
        admin-password: ${GRAFANA_ADMIN_PASSWORD}
```

Grafana doesn't keep its database, so it picks up a changed password when it restarts, e.g. `kubectl -n grafana rollout restart deployment grafana`. To see the current password:

```bash
kubectl -n grafana get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d
```

Grafana has VictoriaMetrics, the default, and Loki datasources. The otel app's otel-cluster collector scrapes the VictoriaMetrics and Loki metrics when `otelVictoriaMetrics` is `"true"`, for the dashboards in Grafana's VictoriaMetrics and Loki folders.

The victoria-metrics, loki and grafana apps haven't been tested on crc, and may need SCC changes for their fixed user IDs.

The kind cluster that creates an EKS target cluster can send its telemetry to the EKS cluster's victoria-metrics and loki apps, rather than running its own. Its `cluster-config` has `targetDnsSuffix`, the EKS cluster's ingress domain, set by `setup.sh` from the EKS cluster's ingress Elastic IP addresses. Set the otel gateway's endpoints and CA, the clusters' ingress certificates are issued by the same CA, and set `inCluster` to `false` in otel-cluster, so it doesn't look for them on the kind cluster:

```yaml
          - name: otel-gateway
            values:
              targets:
                victoriametrics:
                  enabled: ${otelVictoriaMetrics:=false}
                  endpoint: https://victoria-metrics.${targetDnsSuffix}/api/v1/write
                  tls:
                    caConfigMap: local-ca
                    caKey: CA.cer
                loki:
                  enabled: ${otelLoki:=false}
                  endpoint: https://loki.${targetDnsSuffix}/otlp
                  tls:
                    caConfigMap: local-ca
                    caKey: CA.cer
```

The EKS cluster's ingress is only reachable from `INGRESS_SOURCE_RANGES`, which defaults to this machine's public IP address, the kind cluster's too. The address is looked up each time `setup.sh` is run, see [Network access](#network-access).

The splunk app needs `SPLUNK_ADMIN_PASSWORD` (8 characters or more) and `SPLUNK_HEC_TOKEN` (a GUID, e.g. from `uuidgen`) set in your bash profile. Use the same `SPLUNK_HEC_TOKEN` for the otel app's `splunk-hec-token`, so the otel gateway can send to it. To send logs to it, set `logging.enabled: true` and `targets.splunk.endpoint: http://splunk.splunk.svc:8088` in the otel gateway's values, e.g. `local-cluster/apps/config/otel/gateway-values.yaml` in the cluster repository. The `splunk/splunk` image is amd64 only. On Apple Silicon, add `splunk` to `KIND_EXTRAS`, after `registry`, and set `splunkImageRepository: localhost:5001/splunk` in the app config. The extra relabels the image as arm64 and pushes it to the local registry, which is kept when clusters are deleted. It runs when `kind-cluster.sh` creates the cluster, and again when the cluster already exists, but only pushes the image if the registry doesn't have it. Set `KIND_SPLUNK_TAG` if you change the chart's `image.tag`.

The nr-agent and nr-otel apps send to the same New Relic account as the otel app, set their `newrelic-key` secret from the same `NEWRELIC_LICENSE_KEY`. They use the cluster name without the otel `suffix`, so their data can be compared with the otel collectors'. Deploy nr-agent in the `newrelic` namespace. On crc, their `valuesFiles` add the chart's `values-crc.yaml` with the OpenShift settings.

On Kind and Docker Desktop clusters, `local-cluster/core/charts/k8s/node-exporter` deploys node-exporter in `kube-system`, alongside kube-state-metrics. otel-node scrapes it for the Grafana node dashboards.

kube-state-metrics, `local-cluster/core/charts/k8s/kube-state-metrics`, also exports Flux's `gotk_resource_info` for every Flux object, from a custom resource state config, as in [Flux's monitoring example](https://fluxcd.io/flux/monitoring/metrics/). Each series has the labels `name`, `exported_namespace`, `customresource_kind`, `ready`, the status of the object's Ready condition, and `suspended`, when the object sets `spec.suspend`. The Grafana alert rules `FluxReconciliationFailure` and `FluxReconciliationStuck` in pc-dae/observability fire on `ready="False"` and `ready="Unknown"`. The kinds are listed in the chart's `values.yaml`, `fluxResources`, with the API version each CRD serves. Check it with `kubectl -n kube-system port-forward svc/kube-state-metrics 8080` and `curl -s localhost:8080/metrics | grep gotk_resource_info`.

It exports External Secrets' `externalsecrets_resource_info` the same way, for every ExternalSecret and PushSecret, with the labels `name`, `exported_namespace`, `customresource_kind`, `ready`, the status of the Ready condition, and `reason`, its reason, e.g. `Errored`. External Secrets' own metrics have no PushSecret status and no reason. The Grafana alert rule `ExternalSecretNotReady` in pc-dae/observability fires on `ready="False"`. The kinds are in `values.yaml`, `externalSecretsResources`. Check it with `curl -s localhost:8080/metrics | grep externalsecrets_resource_info`.

## Kind extras

`bin/kind-cluster.sh` creates the kind cluster from `resources/kind.yaml` and the extras in `KIND_EXTRAS`, default
`ca metrics registry mirror image-gc`. Each extra is `resources/kind-extras/<extra>.yaml`, merged into the kind configuration,
and/or `<extra>.sh`, with hooks run before and after the cluster is created, see `kind-cluster.sh --help`. A cluster
repository's own `resources/kind-extras` are used before these. kind only reads the configuration when it creates the
cluster, so delete and recreate the cluster, `kind-cluster.sh --delete`, to change the extras.

| Extra | What it does |
| --- | --- |
| `ca` | Uses the CA certificate created by `ca-cert.sh` as the cluster CA |
| `audit` | Enables API server audit logging, to `$KIND_DATA_DIR/audit` |
| `metrics` | Exposes the control plane components' metrics and has the kubelets request serving certificates signed by the cluster CA. `kind-cluster.sh` approves the first requests, and any pending ones when it runs on an existing cluster, then Flux deploys [kubelet-csr-approver](https://github.com/postfinance/kubelet-csr-approver), `local-cluster/core/charts/k8s/kubelet-csr-approver`, which approves later ones, e.g. after a node restart changes its IP address, and the yearly renewal. It only approves `kubernetes.io/kubelet-serving` requests from the kind nodes, for addresses in the kind Docker network |
| `registry` | A local image registry at `localhost:5001`, kept when clusters are deleted, with deletes on, so `bin/registry-gc.sh` can remove old images, see [Disk space on a Mac](#disk-space-on-a-mac) |
| `mirror` | Pull through caches for docker.io, registry.k8s.io, ghcr.io and quay.io, which expire what they cache after 7 days |
| `image-gc` | kubelet removes images a node hasn't used for `KIND_IMAGE_GC_MAX_AGE`, default `72h`, `0s` turns it off. Otherwise it only removes them when the node's disk, all of Docker's, is 85% full. Needs Kubernetes 1.30 or later |
| `splunk` | Relabels the amd64 only Splunk image as arm64 and pushes it to the local registry, see [Observability apps](#observability-apps) |
| `host-data` | Mounts `$KIND_HOST_DATA_DIR` read only on every node at `/var/local-host-data`, for hostPath volumes, e.g. the voters app's data folder. `KIND_HOST_DATA_DIR` must be an existing folder. Docker Desktop shares `/Users` by default. Not in the default `KIND_EXTRAS`, add it in the cluster repository's `.envrc` |

`KIND_CNI=cilium` or `calico` adds the `cni-cilium` or `cni-calico` extra. `bin/test/kind-cluster-test.sh` renders the
kind configuration with stub `kind`, `docker` and `kubectl` commands and checks the extras and the storage classes,
CI runs it.

### Kind storage classes

kind's local-path-provisioner creates the persistent volumes of three storage classes,
`local-cluster/core/charts/k8s/kind-storage/files/storageclasses.yaml`:

| Class | Where its volumes are | When to use it |
| --- | --- | --- |
| `standard`, the default, and `hostpath` | `/var/local-path-provisioner` on the node, the Mac's `$KIND_DATA_DIR/storage`, shared through Docker Desktop's file sharing | Most volumes. They're on the Mac, and kept when the cluster is recreated, though a recreated cluster's volumes start empty, as their folders are named after the volume |
| `local-node` | `/var/local-path-node` on the node, the node container's own disk, in Docker Desktop's VM | Workloads that need extended attributes, which Docker Desktop's file sharing rejects with `operation not supported`, e.g. Mimir's filesystem bucket, `monolithic.storage.storageClass: local-node`. Docker Desktop keeps them while the node container exists, they're lost when the cluster is recreated or Docker Desktop's disk is reset, and they use the VM's disk, not the Mac's folder |

`local-cluster/core/charts/k8s/kind-storage/files/kind-storage.sh` applies the classes and sets each one's path in
local-path-provisioner's ConfigMap, `local-path-storage/local-path-config`, with `storageClassConfigs`. Two things run
it:

- `kind-cluster.sh`, when it creates the cluster and again when it runs on an existing one, e.g. `setup.sh --kind`
- the cluster itself, through the `kind-storage` chart, which `core-k8s` deploys on kind clusters only, `kindCluster`
  true in the `cluster-config` ConfigMap. Its Job, in `local-path-storage`, runs the script when the script, the
  storage classes or the image change, as its name has their checksum, and its CronJob runs it every 15 minutes, for
  classes and volumes added since. So a merge to this repository is enough to change a running cluster's classes and
  paths, without running `setup.sh`. Its ServiceAccount can only read, create and patch storage classes, list
  persistent volumes, and read and patch `local-path-config`. The release doesn't wait for the Job, so a failed Job
  doesn't hold up `core-k8s`, see `kubectl -n local-path-storage get jobs` and its pod's logs

The provisioner reloads the ConfigMap within 30 seconds, and its helper pod creates a class's folder on the node the
first time it creates a volume there. Once `storageClassConfigs` is set, it refuses to create or delete volumes of a
class it doesn't list, so the script lists every `rancher.io/local-path` class, and every class a local-path volume has.
The CronJob picks up another local-path class within 15 minutes, or run `setup.sh --kind`. A PVC's class can't be
changed, so moving a workload to `local-node` means deleting its PVC, and its data, and the StatefulSet or pod that uses
it. `bin/test/kind-storage-test.sh` runs the script as the chart's ServiceAccount against a real API server, CI runs it.

## Disk space on a Mac

Docker, the kind nodes and the mirrors can clean up after themselves once configured, the local registry and Docker's
unused images can't:

| What | Cleaned up by |
| --- | --- |
| Docker's own build cache, which `make build` and `make kind-push` use | Docker Desktop's `builder.gc` settings in `~/.docker/daemon.json`, Settings, Docker Engine. `defaultKeepStorage` is space it keeps, not a cap, add `defaultMaxUsedSpace`, e.g. `"builder": {"gc": {"enabled": true, "defaultMaxUsedSpace": "20GB"}}`, see [Docker's build garbage collection](https://docs.docker.com/build/cache/garbage-collection/) |
| `images/arc-runner`'s `arc-runner-builder` cache, which `make push` uses | `make builder` caps it at `BUILD_CACHE_MAX`, default `20GB`. A builder created before it did needs `make clean` first |
| Docker's unused images | `bin/mac-cleanup.sh`, below. `make prune` in `images/arc-runner` removes its other versions, and `make kind-push` doesn't keep the image it pushes |
| Images on the kind nodes | The `image-gc` kind extra |
| The pull through caches, `kind-mirror-*` | Themselves, after 7 days |
| The local registry, `kind-registry` | `bin/registry-gc.sh` keeps the newest `KIND_REGISTRY_KEEP`, default 3, images of each repository, by when they were built, and garbage collects the rest. A registry created before deletes were on is recreated with them, keeping its images. Don't push to it while it runs |
| The runners' caches, `runner.cache` in the arc-runners chart | `bin/mac-cleanup.sh` empties a scale set's when it's bigger than `MAC_CLEANUP_RUNNER_CACHE_MAX_MB`, default 10240 |
| `Docker.raw`, Docker Desktop's disk on the Mac | Docker Desktop hands freed space back to macOS. Settings, Resources, Disk usage limit caps it |

`bin/mac-cleanup.sh` runs `registry-gc.sh`, removes images no container uses that are older than
`MAC_CLEANUP_IMAGE_AGE`, default `168h`, prunes every running buildx builder's cache older than that and down to
`MAC_CLEANUP_BUILD_CACHE_MAX`, default `20gb`, and empties the runner caches that are too big. `--dry-run` prints what
it would remove. `bin/mac-cleanup.sh --install`, run in the cluster repository's folder so it has its `.envrc`, runs it
every Sunday at 03:00, or when the Mac next wakes, with a launchd agent, `~/Library/LaunchAgents/mn.dae.mac-k8s.cleanup.plist`,
logging to `~/Library/Logs/mac-k8s-cleanup.log`. `--uninstall` removes it.

To free space now, `docker builder prune -a` removes all of Docker's build cache, and `docker image prune -a` every
image no container uses. The next builds are slower until the cache fills again.

## External Vault

By default External Secrets uses the in-cluster vault. Set `EXTERNAL_VAULT=true`, `VAULT_ADDR` and `VAULT_NAMESPACE`
in the cluster repository's `.envrc` to use a namespace in an external Vault Enterprise instead; it's required on
hosted OpenShift (osc), which has no in-cluster vault. Log in with `vault login` before running `setup.sh`. The session
must be able to enable an auth method and write policies in the namespace, unless `VAULT_POLICY` names an existing
shared policy. `external-vault-config.sh` creates a Kubernetes auth mount for the cluster, named after its cluster ID,
and the cluster's secrets are written under `<VAULT_SECRETS_PATH>/<cluster ID>/`, so several clusters can share the
namespace. The Vault server calls the cluster's API server to review tokens, so the API server must be reachable from
it, a kind cluster's isn't. An EKS target cluster always uses its own in-cluster vault. See
`local-cluster/core/charts/lib/addon-lib/README.md` for the settings.

## Flux commit statuses

Flux's `github` notification Providers post each Kustomization's result as a commit status on the commit it applied,
to the repository it was applied from: the global configuration repository, mac-k8s, with `github-status`, the cluster
repository with `github-status-cluster`, both in `flux-system` and in every app namespace, and an app's source
repository with `<app>-source-status`, see `local-cluster/bases/flux/alerts.yaml`,
`local-cluster/templates/namespace/alerts.yaml` and `local-cluster/resourcesets/apps.yaml`. Each Provider's secret has
the same name, made by an ExternalSecret from `github-repo-write-token` in Vault, which `bin/secrets.sh` writes:

- By default, the token, `GITHUB_TOKEN_GITOPS_WRITE`. It needs **Commit statuses: read and write** on every repository
  the Providers post to. A fine-grained token only covers one resource owner's repositories, so when an app's source
  repository has another owner, e.g. pc-dae-voters/voters, its statuses get a 403, and notification-controller logs an
  error for each event.
- With a GitHub App, when `GITHUB_STATUS_APP_ID` and `GITHUB_STATUS_APP_PRIVATE_KEY` are set: each Provider's secret
  then holds the App's ID, its private key and, as `githubAppInstallationOwner`, the owner of the repository it posts
  to, and not the token, which Flux would use instead. notification-controller looks up the App's installation on that
  owner and mints its tokens itself. The App needs only the Repository permission **Commit statuses: read and write**,
  no webhook, installed on each owner, on the repositories Flux applies from. A dedicated App keeps the alerts App,
  see `alerts/README.md`, to Contents on the configuration repositories. Set them in your bash profile, with the key's
  PEM contents in `GITHUB_STATUS_APP_PRIVATE_KEY`, and run `bin/secrets.sh` again, the ExternalSecrets pick it up within
  5 minutes.

To check, `kubectl -n flux-system logs deploy/notification-controller --since=10m | grep '"level":"error"'` should show
no `could not create commit status` errors, and the commits Flux applies show the Kustomizations' statuses on GitHub.

## Flux image automation

pc-dae-gitops/aws-eks-voters' `local-cluster/flux/image-automation.yaml` turns on Flux image automation on the kind
cluster: image-automation-controller pushes new image versions to the configuration repository's `main` branch as a
GitHub App of its own, which the default branch ruleset's bypass list lets through. Its GitRepository, with
`provider: github`, gets the App's credentials from the `github-image-automation` secret in `flux-system`, made by an
ExternalSecret from `github-image-automation` in Vault, which `bin/secrets.sh` writes when `GITHUB_FLUX_AUTOMATION_APP_ID`
and `GITHUB_FLUX_AUTOMATION_APP_PRIVATE_KEY` are set: the App's ID, its private key and, as `githubAppInstallationOwner`,
`GITHUB_MGMT_ORG`. source-controller and image-automation-controller look the App's installation up from the owner, so
no installation ID is needed. The `flux-system` Vault policy, `write_vault_common_policies` in `bin/lib.sh`, lets the
ExternalSecret read it.

Set both in your bash profile, with the key's PEM contents in `GITHUB_FLUX_AUTOMATION_APP_PRIVATE_KEY`, and run
`bin/setup.sh`, or `bin/secrets.sh` and, on a cluster set up before the policy could read the key,
`bin/vault-secrets-config.sh`. Without them `bin/secrets.sh` says so and writes nothing, and the cluster has no image
automation. To check, `kubectl get externalsecret github-image-automation -n flux-system` should be `SecretSynced`.

## GitHub Actions runners

`local-cluster/apps/arc-runners-controller` and `local-cluster/apps/arc-runners` deploy GitHub Actions Runner
Controller and runner scale sets as apps, see `local-cluster/core/charts/lib/addon-lib/README.md` for an example.

### Building images on the CD runners

The runner pods have no Docker daemon, `containerMode.type: none`. The scale sets that publish images, aws-eks-voters's
`cd-*` apps, turn on `runner.buildkit.enabled` in the arc-runners chart, which adds a rootless BuildKit daemon to the
runner pod, a native sidecar listening on `127.0.0.1:1234`, and sets `BUILDKIT_HOST` in the runner. It isn't
privileged, but it has unconfined seccomp and AppArmor profiles, for its user namespace. The other scale sets don't get
it. They need runner image 0.5.0 or later, which has the docker CLI and the buildx plugin. A job builds and pushes
multi-platform images with buildx's remote driver:

```bash
docker buildx create --name buildkit --driver remote "${BUILDKIT_HOST}" --use
docker login --username "${DOCKERHUB_USERNAME}" --password-stdin <<< "${DOCKERHUB_TOKEN}"
docker buildx build --platform linux/amd64,linux/arm64 --push -t docker.io/<user>/<image>:<tag> .
```

`docker login` works without a daemon, it writes `~/.docker/config.json`, which buildx uses for the push. Don't use
`docker/setup-qemu-action`, it runs a privileged container, which needs a daemon, nor `docker/setup-buildx-action`'s
default driver, `docker-container`. BuildKit emulates the other platform with the nodes' kernel's QEMU binfmt handlers:
Docker Desktop's VM, kind's host on a Mac, registers them. On other nodes, register them with
`docker run --privileged --rm tonistiigi/binfmt --install all` on each node's host.

### Scheduling the CD runners first

On a single kind node, the agent and CI runner pods can take every bit of memory a finished job frees before a CD
runner pod, which is bigger, fits, so a merged release waits indefinitely for its image to be published, issue #152.
`runner.priorityClass.create: true` in the arc-runners chart gives a scale set's runner pods a PriorityClass of their
own, `arc-runner-<namespace>-<release>`, value `1000` and `preemptionPolicy: Never`. The scheduler then puts them ahead of
the other runner pods, priority `0`, in its queue, but never evicts a running job for them. Turn it on for the `cd-*`
apps only, or set `runner.priorityClass.name` to use an existing class.

Inside a kind cluster's pods, the ingress domain, `*.${dnsSuffix}`, resolves to the Mac's loopback, so a runner that
calls an ingress URL, e.g. the Claude agent's `https://grafana.${dnsSuffix}`, gets connection refused, issue #158.
`runner.hostAliases` adds the pod spec's `hostAliases` to the runner pods, and kubernetes mode's job pods, e.g. mapping
`grafana.${dnsSuffix}` to the ingress Service's ClusterIP, `${clusterIP}`, as the vault chart does. None by default.

`bin/ci-arc-runners-chart.sh` and `bin/ci-arc-runner-image.sh` check the chart and the image, see CI below.

### Runner resources and caches

The runner container requests 1 CPU and 2Gi and is limited to 4 CPUs and 8Gi, `runner.resources`, as builds and tests
run in it. kind's nodes each report all of Docker's VM, so the scheduler sees three times the Mac's CPUs and memory:
keep the requests small, and `maxRunners` in step with what the Mac can run at once.

`runner.cache.enabled: true` gives a scale set's runners a persistent cache for Go's modules and builds, Maven's
repository, npm and pip, so jobs don't start with empty caches. It's a hostPath volume, by default
`/var/local-path-provisioner/arc-runner-cache/<namespace>/<scale set>`, which on kind is the Mac's
`$KIND_DATA_DIR/storage`, shared by all the nodes and kept when the cluster is recreated. `GOMODCACHE`, `GOCACHE`,
`npm_config_cache`, `PIP_CACHE_DIR` and `MAVEN_OPTS` point the tools at it, a job that sets one of them itself
replaces it. An init container, `cache-permissions`, runs as root with only `CAP_CHOWN` to give the directory to the
runner's user, so the cluster must allow hostPath volumes and root init containers, which OpenShift's restricted SCCs
don't. Each scale set has its own directory, but its jobs share it, so leave it off for scale sets whose jobs publish
with credentials and also run code you don't trust, e.g. pull requests.

### CI

`.github/workflows/ci.yaml` runs on pushes to any branch but `main`, and the CD workflow, below, calls it first on
pull requests and pushes to `main`, on the `pc-dae-gitops-mac-k8s-runners` scale set, or `<prefix>-pc-dae-gitops-mac-k8s-runners`, see `RUNNER_PREFIX` in Where the runners run. `bin/ci-changes.sh` works out
what a change touches and CI runs the checks for it:

| Change | Check |
| --- | --- |
| `local-cluster/apps/arc-runners` | `bin/ci-arc-runners-chart.sh`: `helm lint`, `helm template` with BuildKit off and on, with the runner cache, and with `targetReader`, through the upstream chart, `kubeconform`, checks the sidecar and the cache are only there when they're on, the runner's resources, and that `targetReader` mounts the target's credentials and kubeconfig as files, with no secret in the environment. `bin/ci-arc-runner-version.sh` checks `runnerImageTag` is `images/arc-runner/VERSION` |
| `images/arc-runner` | `bin/ci-arc-runner-image.sh`: `hadolint`, the pinned docker CLI and buildx downloads for amd64 and arm64, and a `docker login` without a daemon, the pinned AWS CLI's downloads for both are signed with `awscli-public-key.asc` and it runs, and that the `Makefile`'s builder caps its build cache. `bin/ci-arc-runner-apt-test.sh`: `apt-get-update.sh`, which the Dockerfile runs to retry `apt-get update`, e.g. while Ubuntu's mirrors sync, retries and gives up as it should, and every `apt-get install` uses it. `bin/ci-arc-runner-version.sh`: `VERSION` is `x.y.z`, the chart's `runnerImageTag`, and raised by one patch, minor or major step when anything in the image but the `Makefile`, `VERSION` and Markdown changes |
| `bin/kind-cluster.sh`, `bin/envs.sh`, `bin/lib.sh`, `resources/tofu-controller-deploy.yaml`, `resources/target-deploy.yaml`, `local-cluster/targets/tofu-controller`, `bin/registry-gc.sh`, `bin/mac-cleanup.sh`, `bin/runner-prefix.sh`, `bin/eks-teardown.sh`, `bin/sync.sh`, `bin/test`, `resources/kind*` | `shellcheck`, `bin/test/kind-cluster-test.sh` renders the kind configuration with stub `kind`, `docker` and `kubectl`, and checks the storage classes and the paths local-path-provisioner gets for them, on new and existing clusters, `bin/test/registry-gc-test.sh` runs `registry-gc.sh` against a real registry, `bin/test/mac-cleanup-test.sh` runs `mac-cleanup.sh` with stub `docker` and `launchctl` and checks the launchd agent it writes, `bin/test/deploy-apps-test.sh` runs `deploy-apps.sh` with a stub `vault`, e.g. checks `targetReader`'s Vault policy and the apps' pre-deploy and post-deploy scripts, `bin/test/check-checkouts-test.sh` checks, against temporary origins and clones, that `setup.sh` and `deploy-apps.sh` fail when the cluster repository or mac-k8s checkout is behind `origin`, or an `apps.yaml` has uncommitted changes, unless `--allow-stale` is given, and `bin/test/runner-prefix-test.sh` runs `runner-prefix.sh` with stub `gh` and `kubectl`, checking which organisations it sets or removes `RUNNER_PREFIX` on, that `--wait` only sets it once the Claude agent runner scale sets are ready, and that it checks `gh`'s access first, ignoring a `GITHUB_TOKEN` without access and running `gh auth refresh` or `gh auth login` in a terminal, and `bin/test/setup-sibling-scripts-test.sh` runs `setup.sh` with stub sibling scripts in its own folder and on `PATH`, checking it only runs those in its own folder, and that no script in `bin` runs a sibling by its bare name, `bin/test/add-to-path-test.sh` checks `lib.sh`'s `add_to_path` with and without `--top`, and `bin/test/sync-test.sh` runs `sync.sh` against scratch git repositories with a logging `git` and stub `direnv` and `setup.sh`, checking it passes its arguments to the mac-k8s clone's `setup.sh` by full path, runs `direnv allow` only when `.envrc` changed, runs a changed `sync.sh`, carries on after a failed pass and stops on SIGINT, and `bin/test/tofu-controller-deploy-test.sh` runs `lib.sh`'s `tofu_controller_deploy` and `apps_have_infra` with a stub `kubectl`, building the cluster repository's `local-cluster/flux` folder with and without tofu-controller and a target, including a `target-deploy.yaml` from before tofu-controller had its own file, and validating it with kubeconform |
| `.github/workflows`, `.github/actions`, `bin/ci-runs-on` | `actionlint`, with the runner labels in `.github/actionlint.yaml`. `bin/ci-runs-on-test.sh` evaluates every job's `runs-on` with GitHub's expression evaluator, `@actions/expressions`, and checks it names the kind cluster's scale set, one of those labels, with `RUNNER_PREFIX` unset, empty or `local`, `aws-<that scale set>` with `aws`, and the `runner` input or `CLAUDE_AGENT_RUNNER` when they're set |
| `.github/actions`, `.github/workflows/claude-agent.yaml` | `bin/ci-claude-actions.sh`: `shellcheck` on the actions' scripts, and tests of the Claude agent's `raise-issue`, `report-origin`, `wait-pr-checks`, `wait-agent-runs`, `wait-checks`, `watch-merge-runs`, `agent-status`, `new-comments`, `activity-log` and `agent-session` with a stub `gh`, of its prompts and of `claude-agent.yaml`'s `authorise` step, `target-access` with stub `kubectl` and `aws`, `mcp-config`'s Grafana and New Relic servers, never writing a key, `observability-line`, `nr-query` against a stub NerdGraph, and a check that a covered run skips the action's later steps |
| `terraform`, `local-cluster/targets/eks/infra`, `resources/eks-config.yaml` | `bin/ci-terraform.sh`: `tofu fmt -check`, `tofu init -backend=false` and `tofu validate` on each module, and checks the Claude agent's role in `terraform/aws/eks/claude-agent.tf` only describes, lists and gets, denies the Terraform state and secret values, and has EKS's view policy, and that `terraform/aws/eks/main.tf` installs the `snapshot-controller` add-on, not `before_compute`, with the EBS CSI driver |
| `.github/actions/alert-issues`, `.github/workflows/alert-issues.yaml`, `.github/workflows/claude-agent.yaml`, `alerts`, `local-cluster/templates/namespace` | `bin/ci-alert-issues.sh`: tests `alert_issues.py` against a stub GitHub API and on Grafana's and New Relic's rendered payloads in its `testdata`, `kubeconform` on the Flux `Provider` and `Alert` and a check that its address comes from `cluster-config`, checks the namespace template's per-namespace `Alert` matches flux-system's and every app namespace gets one, `actionlint` on the configuration repositories' alerts workflow, and tests the alert queue, `alert_queue.py`, and checks its jobs and settings in `alert-issues.yaml` and `claude-agent.yaml` |
| `local-cluster/bases/flux/alerts.yaml`, `local-cluster/templates/namespace`, `local-cluster/resourcesets/apps.yaml`, `bin/secrets.sh`, `bin/lib.sh`, `bin/test/eso-template` | `bin/ci-commit-status.sh`: builds Flux's `github` commit status Providers and their ExternalSecrets, the apps ResourceSet with `flux-operator build rset`, `kubeconform` on them, checks each Provider's secret comes from an ExternalSecret of its own, and renders its template, as External Secrets Operator does, with only the token, and with the commit status App, checking it gives the token or the App with the Provider's repository's owner, never both, see Flux commit statuses, and runs `bin/secrets.sh`'s Flux image automation App block and `bin/lib.sh`'s policies with a stub `vault`, checking the App goes to `github-image-automation` on stdin and Flux's policy reads it, see Flux image automation |
| `images/claude-orchestrator`, `local-cluster/apps/claude-orchestrator`, `.github/actions/claude-agent/agent-session` | `bin/ci-claude-orchestrator.sh`: the orchestration server's pytest tests, `hadolint`, `helm lint`, `helm template` and `kubeconform` on its chart, checks the `config.json` the chart renders loads, its NetworkPolicy, image and RBAC, runs the agent's `agent-session` against its session store, and `bin/ci-arc-runner-version.sh` checks `images/claude-orchestrator/VERSION` is the chart's `appVersion` and raised when the image changes, and that the chart's default `imageTag` is `latest`, which the configuration repositories pin |
| `bin/ci-*.sh`, `ci.yaml` | all of the above, `shellcheck`, `bin/ci-changes-test.sh` and `bin/ci-arc-runner-version-test.sh` |

### CD

`.github/workflows/cd.yaml` builds the runner image, `images/arc-runner`, for `linux/amd64` and `linux/arm64`, and
pushes it to Docker Hub, `docker.io/paulcarltondae/arc-runner`, when `images/arc-runner` or `cd.yaml` changes. It runs
on pull requests from this repository and pushes to `main`, calls CI first and builds only if CI passes:

- A pull request pushes a pre-release, `<version>-<branch>-<yymmdd-hhmmss>`, e.g.
  `0.5.0-claude-issue-45-arc-runner-cd-261215-171500`, a new tag for each push to its branch, so a change can be tried
  before it merges. It isn't tagged `latest`.
- A push to `main`, the merge, pushes the release, `<version>` and `latest`. It doesn't overwrite a version that is
  already on Docker Hub.

`<version>` is `images/arc-runner/VERSION`, which the `Makefile` tags the image with too. Raise it, and the arc-runners
chart's `runnerImageTag`, when the image changes, by one semantic version step: major for a breaking change, minor for
an addition, patch for a fix or update, see Image versions in `.github/actions/claude-agent/agent-policy.md`. CI checks
both. The image job runs on the `cd-pc-dae-gitops-mac-k8s`
scale set, which has `DOCKERHUB_USERNAME`, `DOCKERHUB_TOKEN` and the BuildKit sidecar, see
[Building images on the CD runners](#building-images-on-the-cd-runners), the other jobs on
`pc-dae-gitops-mac-k8s-runners`. A kind cluster with the `mirror` extra can use `paulcarltondae/arc-runner:<version>`
rather than `localhost:5001/arc-runner:<version>`, it pulls it through its Docker Hub cache, with no `make kind-push`.

CD builds the Claude orchestration server's image, `images/claude-orchestrator`, the same way, as
`docker.io/paulcarltondae/claude-orchestrator`, when it or `cd.yaml` changes. Its version is
`images/claude-orchestrator/VERSION`, which must match its chart's `appVersion`, see
[Claude orchestration server](#claude-orchestration-server). The chart's default `imageTag` is `latest`, which CD
moves only once a release is on Docker Hub. The configuration repositories pin it, the `claude-orchestrator` app's
`imageTag` in `apps.yaml`, as they pin the arc-runner image's `runnerImage` and the voters images' tag, and raise it by
pull request once CD has pushed the new version. So a merge here never deploys an image CD hasn't pushed yet, which
left the orchestrator's pod in `ImagePullBackOff` and its Helm upgrade and rollback timing out, issue #153.

## Claude agent

A repository's Claude agent answers its issues and makes the changes they ask for, with pull requests that a human
reviews. It runs Claude Code, with [claude-code-action](https://github.com/anthropics/claude-code-action), on an ARC
runner in the cluster, so it can diagnose the cluster's problems.

| Part | What it does |
| ---- | ------------ |
| `.github/workflows/claude.yaml`, in each repository | Calls the reusable workflow on issue, comment and review events |
| `.github/workflows/claude-agent.yaml` | The reusable workflow. The `agent` job runs the agent, the `merge` job merges the agent's pull requests once a human approves them and every workflow run on the approved commit has passed, then watches the runs the merge starts |
| `.github/actions/claude-agent` | The composite action the `agent` job runs: gets the agent's GitHub tokens, installs its policy, `agent-policy.md`, as `~/.claude/CLAUDE.md`, and runs claude-code-action |
| `local-cluster/apps/arc-runners` | The `claude-<owner>-<repository>` runner scale sets, with `clusterReader`, `runner.envFromSecrets` and `runner.serviceAccountName: claude-runner-sa` |
| `images/arc-runner` | The runner image, with kubectl, flux, helm, gh, openssl, mcp-grafana and the docker CLI and buildx, and JDK 21, Maven, Go, Node.js and a C compiler to build and test changes. and `sudo`, which works only on the Claude runners, so the agent installs other tools it needs |
| `bin/claude-agent-github.sh` | Adds the GitHub App's secrets, the default branch ruleset and the pull request restrictions to the repositories |
| `images/claude-orchestrator`, `local-cluster/apps/claude-orchestrator` | The orchestration server, see [Claude orchestration server](#claude-orchestration-server): nudges the agent about comments it hasn't answered and runs that ended early, can merge approved pull requests instead of the `merge` job, and is the agent's session store |

How it works:

- An issue labelled `claude`, or mentioning `@claude`, from someone who can write to the repository starts the agent,
  as does one raised by another repository's agent. Other issues are ignored until the label is added or a comment
  mentions `@claude`. While an issue has the `claude` label, every comment on it is processed without `@claude`. Once
  the label is removed, only comments mentioning `@claude` are. A comment or review mentioning `@claude` always starts
  the agent. The `authorise` job, on the repository's Claude runner, asks the API for the person's permission, the
  events' `author_association` says `CONTRIBUTOR` for organisation members whose membership is private. Anyone else's issues and comments are ignored, the
  repositories are public and the agent can read the cluster.
- The agent answers questions with a comment. It makes changes on `claude/` branches and opens a pull request.
- The agent uses `claude-agent.yaml`'s `model` input, `claude-opus-5-5` by default, unless a human picks another for a
  run, `select-model` in the action:
  - a `/model <name>` line, on its own, in the comment or review that starts the run, or in a new issue's body, for
    that run only, e.g. `/model fable`
  - a `model:<name>` label on the issue or pull request, e.g. `model:sonnet`, for every run on it while the label is
    there. A `/model` line wins over the label

  `<name>` is one of the `models` input's names, `fable` (`claude-fable-5-2`), `opus` (`claude-opus-5-5`) and `sonnet`
  (`claude-sonnet-5-5`) by default, or its model id. Any other name is ignored, the run uses the next choice and its
  status comment says so, so a comment can't choose a model the workflow doesn't allow or put its own text on Claude
  Code's command line. Bots' comments and reviews, e.g. the Claude reviewer's, can't choose one, and only people who can
  write to the repository start the agent at all. The status comment says which model the run used and what chose it.
  A caller can pass its own `models`, or `""` to turn the choice off. Each of the agent's commits records its model in
  a `Claude-Agent-Model:` trailer, `model-trailer`, a `prepare-commit-msg` hook in the agent's checkout, so the Claude
  reviewer can use a different one.
- Each run resumes the agent's Claude Code session from its last run on the issue or pull request, `agent-session` in
  the action, so a follow-up comment carries on the conversation, with what the agent read, found and did, rather than
  re-reading the issue, the repository and CI logs from nothing. A pull request's first run resumes the session of the
  issue it closes. The Claude reviewer never resumes a session, each review starts with only the pull request. The
  sessions are kept in the cluster, never in GitHub: after every run, even a failed one, the session is sent to the
  session store, the orchestration server's API, issue #118, which keeps the latest for each issue and pull request on
  its volume, and the next run fetches it, whatever branch or event started it. The runner authenticates with its
  ServiceAccount token, projected for the store's audience, and the store only serves a runner the repository its
  namespace is for. A runner scale set uses the store when the arc-runners chart's `sessionStore` is enabled with its
  URL. Without it, or when the store is down, a session is missing, larger than 50MB or isn't a Claude Code session,
  the run starts a new conversation, as does every run when `claude-agent.yaml`'s `resume-sessions` input is `false`.
  Claude Code compacts a long conversation itself.
- Each run posts a status comment on the issue or pull request when it starts, saying what started it, e.g. a link to
  the comment, with the run's link, and edits it when it finishes, with the conclusion, how long it took and the
  agent's own summary, `agent-status` in the action. The run's log, in the Run Claude step, shows what the agent does
  as it does it: each tool call, with a Bash command's description or a file's path, and anything the agent says
  between them, from `activity-log`, a Claude Code `PreToolUse` hook. Never the tools' output, the logs are public,
  and not the model's thinking, which Claude Code doesn't record in readable form.
- One run at a time works on an issue or pull request, the `agent` job's concurrency group, and at most one more waits,
  GitHub cancels an older waiting run when a newer one queues. Before it finishes, the agent runs `new-comments`, which
  prints the comments, reviews and inline comments humans added while it worked, acts on them, and records when it
  last checked in its status comment. The waiting run then finds its comment was handled and stops in seconds, without
  starting Claude or posting a status comment. The agent answers each of those comments with a new comment mentioning
  its author, not by editing an earlier one, as GitHub notifies nobody of an edit. It waits for its pull request's
  checks with `wait-checks`, which runs `new-comments` between polls and stops when a human comments, so the agent
  answers while CI runs rather than after it.
- A human reviews the pull request. On the agent's own pull requests, every review that isn't an approval, and every
  comment, goes to the agent without `@claude`: it reads the review's inline comments with `pr-review-comments`, pushes
  the changes to the pull request's branch and replies. Inline comments start it once, with their review, not one by
  one. On other pull requests a comment or review needs `@claude`. An approval
  starts the `merge` job, not Claude, which waits for every workflow run on the approved commit to pass, see Workflow
  failures, then squash-merges it. The agent can't merge or push to the
  default branch: the default branch's ruleset requires a pull request approved by someone other than the last pusher,
  and `gh pr merge` and `gh pr review` are denied as a backstop.
- The agent pushes only to its own `claude/` branches, and to the branch of an open pull request from the repository
  that a person labelled `claude`, e.g. to fix a human's pull request's CI when asked, pull request #265. `push-branch`
  checks that the label's last `labeled` event was a person's, not a bot's, so the agent can't give itself a branch by
  labelling it. As the agent is then the last pusher, the pull request's author can approve it.
- Apart from the merge, and the approval it needs, the agent may carry out the rest of an issue's or pull request's
  life cycle, issue #235: close and reopen issues and pull requests, edit them, label and assign them and request
  reviews, saying why in a comment when it closes something.
- The agent runs Claude Code with `--permission-mode bypassPermissions`: no permission prompts, it can do anything in
  its ephemeral runner pod, including installing packages with `sudo`, which the Claude runners' container security
  context allows (`allowPrivilegeEscalation: true`, default capabilities), and using the internet. The guard rails are
  outside the pod: the ServiceAccount's read-only RBAC, the App token's permissions and the ruleset's human approval.
- `claude-code-action` denies commands that run the checkout's code, e.g. `go`, `make`, `npm`, `python` and `bash`, on
  pull requests whose author it can't confirm has write access, and it never trusts a bot, logging a warning that the
  author "is not confirmed to have write access" and that `claude_args` turns off permission checks. The action's
  `pr-trust` turns that restriction off only on the agent's own pull requests, opened by its bot from a `claude/` branch
  in the repository, so the agent can test the changes a review asks for. Only the agent's App and people with write
  access can push those branches. Other pull requests, e.g. a fork's or Dependabot's, keep it, and their runs still log
  both warnings: commands on the action's deny list are denied, other commands run without approval.
- The agent verifies a change in the runner, adds the CI checks that prove it, pushes, which starts CD and so CI, and
  fixes what CI finds, see Verifying changes in `.github/actions/claude-agent/agent-policy.md`.
- The agent's GitHub App token for its own repository has contents, pull request, issue and actions write. For the other
  repositories, `cross-repo-targets`, it gets a token that reads their contents and pull requests and raises issues,
  with `read-repo` and `repo-gh` to use it, it can't push to them. When another repository needs a change, the agent
  raises an issue there with `raise-issue`, and that repository's agent makes it. It can also raise issues on its own
  repository with `raise-issue`, which start the agent like any new issue, the gate is a human approving the pull
  request that results. `raise-issue` labels each issue with the agent's label, `claude`, after opening it, so the
  agent acts on every later comment on it, not only those mentioning `@claude`, and starts once, on the issue opening.
- An issue an agent raised is a request to act: its agent makes the change and opens the pull request without asking
  first, unless the right solution is clearly ambiguous, then it comments with the specific question and the option it
  recommends.
- `raise-issue` records the issue or pull request the agent was working on, the issue it was raised from, with a
  `<!-- claude-origin: owner/repo#number -->` marker. The agent working on the raised issue reports its outcome there
  with `report-origin`: the pull request it opened, the questions it needs answered, or what a human must do, copied in
  full, so the humans following the originating issue see it there. Once the pull request has merged, the merge job
  reports that too. A report is a comment of the agents' App starting with a `<!-- claude-agent-report` marker, the
  only comment of the App's that `authorise` lets start the agent, so the originating issue's agent carries on with
  whatever waited on it. Reports only go to the issue an issue was raised from, so they can't loop.
- The runner's `claude-runner-sa` can get, list and watch everything in the cluster except Secrets and `pods/exec`, see
  `clusterReader` in the chart's values. It isn't in the namespace's Vault role, so the agent can't read Vault, unlike
  `arc-runner-sa`.
- When the cluster needs fixing, the agent writes the commands, including destructive ones, in a comment for a human to
  run. For a permanent fix it raises an issue on the configuration repository, `CLAUDE_AGENT_CONFIG_REPO`, the
  cluster-config's `GitHubOrg`/`GitHubRepo`, e.g. `pc-dae-gitops/aws-eks-voters`. That repository's agent opens the pull
  request, and once it is merged, Flux deploys it, so the agents can test changes by deploying them.

### Claude orchestration server

The orchestration server, `images/claude-orchestrator`, issue #118, runs in the kind cluster with its own GitHub App,
`pc-dae-claude-orchestrator`. It polls the repositories' open issues labelled `claude` and the agent's pull requests:

- When a human's comment has had no answer for 15 minutes and no agent run is queued for it, it posts a nudge, a
  comment that mentions `@claude`.
- When an agent run ended before it finished, it reruns it, then nudges.
- For the repositories it is told to merge for, it does what the `merge` job does, without holding a runner.

It is also the agent's session store, see `agent-session`. Its other comments, notices, never mention `@claude`.
`authorise` only lets the orchestrator App's comments that mention it, and its issues, start the agent, see
`orchestrator-app-slug` in `claude-agent.yaml`. Its README has the API, the App's permissions, how to deploy it, and
how to switch a repository's merges from the `merge` job to the server with `merge-on-approval: false`, and back.

From 0.17.0 it also starts the agent, issue #204. A repository whose `claude.yaml` passes `notify-orchestrator: true`
sends each event `authorise` passes to the server, from the `notify` job, instead of starting the agent itself. The
server keeps the events on activities, an issue with the pull requests that close it, and starts the agent's runs with
`workflow_dispatch`, alerts first and work already under way before new work, as many as the cluster's memory has room
for, and none while CI/CD jobs wait for a runner. When the server doesn't answer `2xx` within about a minute, the run
starts the agent itself, as before. The agent reads the queue with `agent-activities`. Its README, "Starting the
agent", has the priorities, how to set them in `apps.yaml`, and how to turn it on for a repository.

### Claude reviewer

A second Claude, using a different model, reviews the pull requests, so the agent's work is checked by something that
doesn't share its blind spots, before a human reviews it.

| Part | What it does |
| ---- | ------------ |
| `.github/workflows/claude-review.yaml`, in each repository | Calls the reusable workflow on pull request events, approvals and comments |
| `.github/workflows/claude-reviewer.yaml` | The reusable workflow: the `authorise` job, which runs `review-request`, then the `review` job on the repository's Claude runner, and the `cancel` job, which an approval starts |
| `.github/actions/claude-reviewer` | The composite action: installs `reviewer-policy.md` and `submit-review`, chooses the model with `reviewer-model`, runs claude-code-action read-only, and fails, saying so on the pull request, when no review was posted |

- Every commit to a pull request from a branch of the repository itself, labelled `claude` or opened by the agent, is
  reviewed. Fork pull requests aren't, they can't use the secrets or the runners. Adding the label reviews the
  pull request too.
- The reviewer reads the pull request and posts one review with `submit-review`, as the agent's GitHub App, with inline
  comments. It can't edit files, approve, request changes or merge, a human still approves.
- On the agent's own pull request, a review with findings starts the agent, like a human's review does, without
  `@claude`. It reassesses, pushes fixes to the branch, and replies, and the push is reviewed again. The reviewer can be
  wrong, the agent says in its reply when it disagrees. A review with nothing to change is a plain comment, which doesn't
  start the agent. On other labelled pull requests the review is advice for the author, the agent never pushes to
  branches it didn't create.
- A human's approval cancels the review queued or running, issue #235: the `cancel` job shares the `review` job's
  concurrency group, and a commit a human has already approved isn't reviewed, the review would come after the
  decision. The merge job's `wait-pr-checks` and the orchestration server, from 0.18.0, don't wait for the reviewer's
  runs or rerun them, a review is advice, not a check.
- Anyone who can write to the repository, or the agent, asks for another review of one of its pull requests with a
  comment whose first line is `/claude-review`, optionally followed by a model: one of the `models` input's names,
  `sonnet`, `opus`, `fable` or `haiku`, or a `claude-` model id, e.g. `/claude-review opus`. Without one the reviewer
  chooses as it does for a push, below, Sonnet unless the agent wrote the commits with it. The review is of the pull
  request's head, approved or not. An unknown model gets a comment saying so instead. These comments start the
  reviewer, not the agent, and the agent's `new-comments` and the orchestration server's nudges leave them alone.
- `max-rounds`, four by default, limits the reviewer's automatic reviews of one pull request, and those the agent asks
  for, so the two can't loop. After that, only humans review it, or ask for a review with `/claude-review`.
- The reviewer uses a model that wrote none of the pull request's commits, from their `Claude-Agent-Model:` trailers,
  `reviewer-model`: the `model` input, `claude-sonnet-5-5` by default, unless the agent used it, e.g. after
  `/model sonnet`, then the first of `fallback-models`, `claude-opus-5-5 claude-fable-5-2` by default, that it didn't
  use. When the agent used them all, the reviewer uses `model` and warns in its log. Each review names the model that
  wrote it. Commits without the trailer, e.g. a human's, don't count. A `/claude-review <model>` comment's model is
  used whoever wrote the commits.
- The reviewer writes its review to `/tmp/review.json`, which its Claude Code permissions allow as
  `Edit(//tmp/review.json)`. Claude Code checks the Write tool, and shell redirects, only against `Edit` rules. It
  accepts a `Write(path)` rule but never matches it, so `Write(//tmp/review.json)` denied every review until issue
  #239. A rule's leading `//` is an absolute path, and a single `/` is relative to the project, issue #235.
- The reviewer's log lists the tool calls Claude Code denied it, with `permission-denials`, issue #239: each call's
  tool and path, or a command's program and subcommand, but not the rest of its input. When it posts no review, its
  comment on the pull request lists them too.
- claude-code-action can't confirm that a bot can write to the repository, so on the agent's pull requests it warns
  that `commands that run code from the checkout are denied`. The reviewer leaves `restrict_untrusted_prs` on: its deny
  list covers only build tools and shells, none of which the reviewer is allowed, and it keeps the pull request's
  `.claude` settings and hooks from loading into the reviewer. The warning is expected.
- A repository's `claude-review.yaml` needs the `pull_request_review` and `issue_comment` triggers as well as
  `pull_request`, as this repository's has. Without them an approval doesn't cancel a review and a `/claude-review`
  comment doesn't start one.
- The reviews carry the `<!-- claude-reviewer -->` marker, which `claude-agent.yaml` uses to accept the bot's reviews.

To add it to a repository, add `.github/workflows/claude-review.yaml`, as in this repository's, next to its
`claude.yaml`. It uses the same secrets and runner. Set `model` and `fallback-models` to use other models.

### Workflow failures

There is no separate monitor of workflow runs, whoever starts a run looks after it:

- **The agent's pushes.** The agent waits for the checks its pushes start, reads the failed jobs' logs, fixes the
  cause and pushes again. For a transient failure it reruns the failed jobs with `gh run rerun --failed`, at most twice
  per run, rather than pushing an empty commit, which needs the App's Actions read and write permission, see Set up.
  When it can't fix a failure it says so on the pull request and the issue it is for, see Verifying changes
  in `.github/actions/claude-agent/agent-policy.md`.
- **The agent's own runs.** When a human approves the agent's pull request, the merge job first runs
  `wait-agent-runs`: it waits for any agent run still going on the pull request or the issues it closes, one whose
  status comment hasn't been edited to say it finished, so merging doesn't close an issue while the agent is still
  answering a comment on it. When one is still going at the deadline, the pull request isn't merged and the job says so
  on it. This and `wait-pr-checks` share the one `merge-wait-minutes` deadline.
- **The approved commit's runs.** When a human approves the agent's pull request, the merge job runs `wait-pr-checks`
  before merging: it waits up to `merge-wait-minutes`, 60 by default, for every workflow run on the approved commit,
  e.g. CI and CD, not only the ruleset's required checks, taking the latest run of each workflow and ignoring the Claude
  agent's own runs. A failure that looks transient, a cancelled run, or a failed job whose log or annotations show a lost
  runner, or a network, DNS or registry timeout or rate limit, is rerun with `gh run rerun --failed`, at most
  `merge-max-reruns` times, 2 by default. When a run still fails, the pull request isn't merged: the job comments on the
  pull request, with a report that starts the agent to fix it on the branch, and on the issues it closes, and a human
  approves again once it is fixed. Runs still going at the deadline are reported the same way, without starting the
  agent. A head commit that isn't the approved one isn't merged either.
- **The merge job's merges.** After merging an approved pull request, the merge job in `claude-agent.yaml` runs
  `watch-merge-runs`, which waits up to `merge-watch-minutes`, 60 by default, for the merge commit's `push` and
  `workflow_run` runs on the default branch, e.g. CD. When one fails, `failure`, `timed_out` or `startup_failure`, it
  raises an issue with `raise-issue`, labelled `claude`, which starts the agent to fix it, and links it on the pull
  request. A rerun of the job doesn't raise a second issue for the same merge commit. Runs still going at the deadline
  are listed on the pull request for a human. Cancelled runs, e.g. by a newer run's concurrency group, aren't failures.
- **Humans' pushes and merges.** The human who pushed or merged watches the runs, as they would without the agent, and
  can ask the agent for help with `@claude`.

### Alerts

Grafana alerts and Flux reconcile failures become issues for the agent, which diagnoses and fixes them, see
[`alerts/README.md`](alerts/README.md). Grafana does the detection and the raise, repeat and resolve timing. Its webhook
contact points, provisioned by pc-dae/observability's grafana chart, and Flux's `githubdispatch` provider send `repository_dispatch` events straight to the configuration
repository of the cluster an alert is about, chosen by its `cluster` label, whose alerts workflow calls
`.github/workflows/alert-issues.yaml`. That opens an issue there with the agent's App for a new alert, keeps a still
firing comment up to date with when it last fired, adding a new one only when someone has commented since, and closes
the issue when it resolves. The agent there diagnoses it, and raises issues on other
repositories when the fix belongs there. The agent works on one alert issue at a time per repository, by default, and
queues the rest in the issues' labels, so a burst of alerts can't fill the kind cluster's node with agent runners, see
One alert at a time in [`alerts/README.md`](alerts/README.md), issue #173.

### Where the runners run

Each repository has one runner scale set, `claude-<owner>-<repository>`, e.g. `claude-pc-dae-observability`, which
the repository's workflow runs on. The kind cluster always runs them, from its configuration repository's
`local-cluster/apps/inputs/apps.yaml`, e.g. `pc-dae-gitops/aws-eks-voters`'s, so the agent reads the kind cluster. An
EKS cluster, `setup.sh --target eks`, never runs them, so a repository's scale set runs in only one cluster. An EKS
cluster's scale sets have a prefix on their names instead, e.g. `aws-`, chosen with `RUNNER_PREFIX`.

The `RUNNER_PREFIX` Actions variable picks which cluster's scale sets every job runs on, this repository's CI and CD
jobs, the reusable workflows' agent, merge, reviewer and alert issues jobs:

| `RUNNER_PREFIX` | Scale sets | e.g. |
| --- | --- | --- |
| unset, or `local` | the kind cluster's, the default | `claude-pc-dae-gitops-mac-k8s`, `pc-dae-gitops-mac-k8s-runners`, `cd-pc-dae-gitops-mac-k8s` |
| anything else, e.g. `aws` | `<prefix>-<scale set>`, e.g. the EKS cluster's | `aws-claude-pc-dae-gitops-mac-k8s`, `aws-pc-dae-gitops-mac-k8s-runners`, `aws-cd-pc-dae-gitops-mac-k8s` |

Set it for every repository in an organisation with an organisation variable, and override it for one repository
with a repository variable, which wins, GitHub resolves `vars` from the environment, then the repository, then the
organisation:

```sh
# Every repository in the organisation, that the variable's repository access allows, runs on the EKS cluster's scale sets
gh variable set RUNNER_PREFIX --org <organisation> --visibility all --body aws
# But this one runs on the kind cluster's. A variable can't be empty, so local means no prefix
gh variable set RUNNER_PREFIX --repo <owner>/<repository> --body local
# Back to the organisation's
gh variable delete RUNNER_PREFIX --repo <owner>/<repository>
```

`setup.sh --target eks` sets it for you: once the EKS cluster is set up it waits for the EKS cluster's Claude agent
runner scale sets, the `claude-runnerset` HelmReleases in its `claude-*` namespaces, and their Kustomizations to be
ready, then sets `RUNNER_PREFIX` to `aws` on each organisation. `eks-teardown.sh` removes it before it destroys the EKS
cluster. Both use `bin/runner-prefix.sh`, which you can run yourself, it needs `gh` logged in as an organisation owner
with the `admin:org` scope. Before it changes anything it checks `gh` can manage each organisation's Actions variables,
and `setup.sh --target eks` runs that check, `runner-prefix.sh --check`, before it builds the cluster. When `gh` can't,
and `GH_TOKEN` or `GITHUB_TOKEN` is set, e.g. to a token without the `admin:org` scope, which `gh` uses rather than its
stored login, it ignores them and tries the stored login. When that can't either, and it runs in a terminal, it runs
`gh auth refresh -h github.com -s admin:org`, or `gh auth login -h github.com -s admin:org` when `gh` has no stored
login, and checks again, `--no-login` stops it. It still changes the organisations it can manage, and fails naming the
others:

```sh
# Set RUNNER_PREFIX=aws on pc-dae, pc-dae-voters and pc-dae-gitops, or the organisations named, or in RUNNER_PREFIX_ORGS
runner-prefix.sh [--prefix aws] [<organisation> ...]
# The same, once the Claude agent runner scale sets in the kubeconfig's cluster are ready, waiting at most 30 minutes
runner-prefix.sh --wait ~/.kube/eks-<EKS_CLUSTER_NAME>.yaml --timeout 1800
# Remove it, jobs go back to the kind cluster's scale sets
runner-prefix.sh --remove [<organisation> ...]
# Only check gh can manage the organisations' variables, logging in if needed
runner-prefix.sh --check [<organisation> ...]
```

The prefixed scale sets must exist before the variable names them, e.g. the `aws-<owner>-<repository>-runners` apps in
the configuration repository's `target-cluster/apps/inputs/apps.yaml`, and the `aws-claude-<owner>-<repository>` and
`aws-cd-<owner>-<repository>` ones, with the same secrets and cluster access as the kind cluster's. An organisation
variable reaches private repositories only on a paid plan, GitHub Free organisations' variables only reach public ones.

The Claude orchestration server, `images/claude-orchestrator`, follows the same variable: each cluster's server acts
only on the repositories whose `RUNNER_PREFIX` matches its chart's `config.runnerPrefix`, `local` for the kind
cluster's, `aws` for the EKS cluster's, so both can run at once and never both nudge or merge. Its session stores are
separate, so the first agent run on an issue after a switch starts a new conversation, see its README's "Where it
runs".

To run a repository's agent on one particular scale set, whatever `RUNNER_PREFIX` says, set the repository's
`CLAUDE_AGENT_RUNNER` Actions variable to the scale set's name, `gh variable set CLAUDE_AGENT_RUNNER --body <name>`, or
pass the workflows' `runner` input, which wins over both. The reusable workflows' jobs, the agent's and the
reviewer's, run there, and so the agent reads that scale set's cluster. GitHub has no runner fallback: a job waits for
the scale set it names, so a job for the kind cluster's scale set waits while the MacBook sleeps, and a job for a
prefixed one that doesn't exist waits until it times out, 24 hours.

The merge job runs on the repository's general runners, `[<RUNNER_PREFIX>-]<owner>-<repository>-runners`, not its Claude
runner, unless the `merge-runner` or `runner` input names another, e.g. `merge-runner: ubuntu-latest`. It runs no
Claude, but waits for up to two hours for the approved commit's runs and the merge's, which need the cluster's memory
for their runners. On a Claude runner, 3Gi with its BuildKit sidecar, it could hold the memory they were waiting for.
The alert queue's `alert-slot` and `alert-release` jobs, and the `notify` job that sends events to the orchestration
server, run on the same runners, as they only call APIs.

### Metrics, logs and alerts

The agent queries metrics and logs, read only, through Grafana's MCP server,
[mcp-grafana](https://github.com/grafana/mcp-grafana), which is in the runner image from 0.6.0. It goes through
Grafana's data sources for everything, `query_prometheus` for metrics, whichever Prometheus compatible backend that is,
e.g. VictoriaMetrics or Mimir, and `query_loki_logs` for logs, so a backend can change without changing the agent.

Each runner scale set talks to one Grafana, the environment's or the cluster's own, whichever holds the telemetry of
the clusters its repository is about. The configuration repository's `apps.yaml` sets it for each
`claude-<owner>-<repository>` app, with the chart's `runner.extraEnv` and `runner.envFromSecrets`:

```yaml
        secrets:
          claude-grafana-viewer-token:
            GRAFANA_SERVICE_ACCOUNT_TOKEN: ${CLAUDE_GRAFANA_VIEWER_TOKEN}
        ...
              runner:
                envFromSecrets:
                  - claude-code-oauth-token
                  - claude-grafana-viewer-token
                extraEnv:
                  # Grafana's ingress, e.g. the EKS cluster's when the runners are on the kind cluster
                  - name: CLAUDE_AGENT_GRAFANA_URL
                    value: https://grafana.${targetDnsSuffix}
```

| Variable | Meaning |
| --- | --- |
| `CLAUDE_AGENT_GRAFANA_URL` | Grafana's ingress URL. Unset, the agent has no MCP server, e.g. for a repository whose agent shouldn't see the telemetry |
| `GRAFANA_SERVICE_ACCOUNT_TOKEN` | The token of a Grafana service account with the Viewer role, from a secret. Not written to the MCP configuration, mcp-grafana inherits it |
| `CLAUDE_AGENT_GRAFANA_CA_FILE` | Optional, the CA certificate file for the ingress's certificate, when the runner's trust store doesn't have it, e.g. with the chart's `customCA` mounted without `completeBundle` |

Use the ingress URL, not the Service, so it works when Grafana is on another cluster. Create the service account in
Grafana, Administration, Users and access, Service accounts, with the Viewer role, add a token, and set
`CLAUDE_GRAFANA_VIEWER_TOKEN` to it before running `deploy-apps.sh`.

The action's `mcp-config` writes the MCP configuration, passed to Claude Code as inline JSON with `--mcp-config`,
as claude-code-action keeps a file path only when it adds no MCP servers of its own, and the agent's
"This run" instructions say which Grafana it has. mcp-grafana runs with `--disable-write`, which removes every tool
that creates, changes or deletes something, e.g. dashboards, alert rules, silences, annotations and incidents, and
`--disable-api`, which removes the raw API and data source proxy tool. The Viewer token is the real guard rail:
Grafana refuses a Viewer's writes whatever the client. The agent's policy says how to triage the `alert` issues raised
from Grafana and Flux alerts, and never to silence or change an alert rule to close one.

#### New Relic

A runner scale set whose clusters send their telemetry to New Relic rather than Grafana, or as well, reads New Relic's
metrics, logs, events, APM data, entities and alert issues with a New Relic API key, issue #226. Set it for the
`claude-<owner>-<repository>` app the same way:

```yaml
        secrets:
          claude-newrelic-api-key:
            NEW_RELIC_API_KEY: ${CLAUDE_NEWRELIC_API_KEY}
        ...
              runner:
                envFromSecrets:
                  - claude-code-oauth-token
                  - claude-newrelic-api-key
                extraEnv:
                  - name: CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID
                    value: "1234567"
                  - name: CLAUDE_AGENT_NEWRELIC_REGION
                    value: EU
                  # Only once the organisation allows New Relic's MCP server
                  - name: CLAUDE_AGENT_NEWRELIC_MCP
                    value: "true"
```

| Variable | Meaning |
| --- | --- |
| `CLAUDE_AGENT_NEWRELIC_ACCOUNT_ID` | The New Relic account's ID. Unset, the agent has no New Relic access |
| `CLAUDE_AGENT_NEWRELIC_REGION` | `US` or `EU`, the account's data centre, `US` when unset |
| `CLAUDE_AGENT_NEWRELIC_MCP` | `true` adds New Relic's MCP server. Off by default, as it must be allowed by the organisation first, the agent then has `nr-query` alone |
| `NEW_RELIC_API_KEY` | A **User** key, `NRAK-...`, of a dedicated New Relic user with the read-only standard role, from a secret. Not written to the MCP configuration |

With them set, the action installs `nr-query`, which runs NRQL through NerdGraph, `https://api.newrelic.com/graphql`
or `https://api.eu.newrelic.com/graphql`, and prints the results as JSON. NRQL reaches the metrics, logs, events, APM
data and alert incidents and issues, `NrAiIncident` and `NrAiIssue`:

```sh
nr-query "SELECT count(*) FROM Log WHERE clusterName = 'voters' AND level = 'error' SINCE 30 minutes ago FACET namespaceName"
```

With `CLAUDE_AGENT_NEWRELIC_MCP` set to `true` as well, `mcp-config` adds New Relic's own MCP server, the remote `https://mcp.newrelic.com/mcp/`, or
`https://mcp.eu.newrelic.com/mcp/` for EU accounts, see [New Relic's MCP docs](https://docs.newrelic.com/docs/agentic-ai/mcp/overview/).
Its `headersHelper`, the action's `newrelic-mcp-headers`, gives Claude Code the key in the `api-key` header when it
connects, read from the environment, so the key is never in the configuration, which is on Claude Code's command
line. Its `include-tags` header limits it to the `discovery`, `data-access`, `alerting`, `incident-response` and
`performance-analytics` tools, which only read, e.g. `execute_nrql_query`, `list_recent_logs`, `search_incident` and
`list_alert_conditions`. New Relic's tools that need OAuth, e.g. `natural_language_to_nrql_query`, aren't available
with a key.

**The key can't be made read only by the client**, as a Grafana Viewer token is, and NerdGraph and the MCP server
accept writes from a key whose user may make them. The guard rail is the user's role: create a dedicated user, e.g.
`claude-agent`, in Administration, User management, give it only the **Read only** standard role on the account, and
create its User key, in its API keys, then set `CLAUDE_NEWRELIC_API_KEY` to it before running `deploy-apps.sh`. Never
use an admin's or a full platform user's key. Before setting `CLAUDE_AGENT_NEWRELIC_MCP`, a New Relic admin
must also turn on the MCP server's API key access, off by default in its feature controls, see New Relic's MCP docs.

### The EKS target cluster and AWS

A configuration repository that creates an EKS target cluster from the kind cluster, `setup.sh --kind --target eks`,
has its agent on the kind cluster, whose `claude-runner-sa` can only read the kind cluster. The agent can also read the
EKS cluster and its AWS account, read only, so it can diagnose alerts and failures there:

- `terraform/aws/eks/claude-agent.tf` creates the `<cluster>-claude-agent-read` IAM role: AWS's `ViewOnlyAccess`, plus
  the describe, list and metadata calls diagnosis needs, e.g. `ec2:Describe*`, `rds:Describe*`,
  `elasticloadbalancing:Describe*`, CloudWatch metrics and logs, and explicit denies for `s3:GetObject` on the
  Terraform state bucket, which has the outputs and e.g. database passwords, `secretsmanager:GetSecretValue`,
  `ssm:GetParameter*`, `kms:Decrypt` and `ec2:GetPasswordData`. Not `ReadOnlyAccess`, which reads them. Its EKS access
  entry has `AmazonEKSViewPolicy`, cluster scoped, which can't read Secrets. Its ARN is `claude_agent_read_role_arn`
  in the `eks-outputs` secret.
- Its trust policy allows the identity tofu-controller runs as, the `aws-credentials` secret's, e.g. the AWS SSO role,
  and EKS Pod Identity. `aws-creds.sh`, which `aws-creds-agent.sh` runs every 15 minutes, assumes it once the role
  exists and writes its credentials, which last an hour, the most role chaining allows, to Vault at
  `<prefix>claude-agent-aws-read`, with `AWS_REGION` and the expiry. It writes a kubeconfig for the EKS cluster, from
  the `eks-outputs` secret, to `<prefix>claude-agent-eks-kubeconfig`. It holds no credentials, its user runs
  `aws eks get-token`, the AWS credentials are what grant access. `eks-target.sh --finish` runs `aws-creds.sh` again
  once the cluster is ready, so both are there from the start.
- The arc-runners chart's `targetReader` adds an ExternalSecret for the two Vault paths in the runner's namespace and
  mounts it at `/etc/claude-agent-target` as files, not environment variables, so a job running longer than the
  credentials' hour reads the refreshed ones the kubelet writes: `AWS_SHARED_CREDENTIALS_FILE` and `AWS_CONFIG_FILE`
  for the AWS CLI, which is in the runner image from 0.7.0, and `TARGET_KUBECONFIG`, for
  `kubectl --kubeconfig "$TARGET_KUBECONFIG"`. `KUBECONFIG` stays unset, so plain `kubectl` still reads the kind
  cluster, where tofu-controller, Vault and the `eks` Terraform object are. `deploy-apps.sh` gives the namespace's
  Vault role read access to the two paths when `targetReader` is enabled. With an existing shared Vault policy,
  `VAULT_POLICY`, that policy must grant them.
- On the EKS cluster, the `aws-claude-*` scale sets need no keys: `EKS_CLAUDE_AGENT_NAMESPACES`, comma separated, the
  `eks` Terraform object's `claude_agent_namespaces`, gets a Pod Identity association for `claude-runner-sa` in each,
  e.g. `claude-pc-dae-gitops-aws-eks-voters`. By default it is the namespaces of the apps in the cluster repository's
  `target-cluster/apps/inputs/apps.yaml` whose runners run as `claude-runner-sa`, `eks_claude_agent_namespaces` in
  `bin/lib.sh`, so each agent's scale set gets the role, set it in `.envrc` to choose others, or empty for none.
  `setup.sh --target eks` renders it into `local-cluster/flux/eks-config.yaml`, rerun it, or edit that file and push
  it, after adding an agent's app. A pod only gets the role when it starts after its association exists, so the
  "This run" of an agent that started before says it has no AWS credentials. In-cluster is the target there, so leave `targetReader` off. Pod
  Identity doesn't set the region, set `AWS_REGION` with `runner.extraEnv`.
- The action's `target-access` adds the target cluster and the AWS account, region and role to the agent's "This
  run", and its policy says to use them read only, never to read Terraform state or secret values, and to make AWS
  changes through the configuration repository's Terraform or a human.

Turn it on for an agent's app in the configuration repository's `apps.yaml`:

```yaml
              targetReader:
                enabled: true
                vaultSecretsPrefix: ${vaultSecretsPrefix:=}
```

Then run `deploy-apps.sh`, in the configuration repository's top level folder, so the namespace's Vault role can read
the two paths, and `aws-creds.sh`, so they exist. Flux applies the `apps.yaml` change by itself, but not the Vault
policy: until `deploy-apps.sh` runs, Vault answers the `claude-target` ExternalSecret with `403 permission denied`,
Helm's wait for it times out, the release rolls back and the agent's "This run" says it has no target cluster or AWS.
Check it with `kubectl describe externalsecret claude-target -n <namespace>`, it should be `SecretSynced`.

What the agent can and can't do: it can list and describe the account's resources, read CloudWatch metrics and logs,
and get, list and watch the EKS cluster's resources but Secrets. It can't change anything in AWS or the cluster, read
Secrets, the Terraform state, Secrets Manager secrets, SSM parameters or decrypt with KMS. Its credentials are only as
fresh as `aws-creds-agent.sh` keeps them: when the AWS SSO session ends they expire within the hour, and the agent says
so.

### Set up

1. Create a GitHub App for the agent, e.g. `pc-dae-claude-agent`, the reusable workflow's default `app-slug`. Give it
   these repository permissions: Actions, Contents, Issues, Pull requests and Workflows read and write; Checks and
   Metadata read. Actions write lets the agent rerun its pull requests' failed jobs with `gh run rerun`, it also lets
   the App cancel and delete runs, delete logs and caches and dispatch workflows. Workflows lets the agent change `.github/workflows` in its pull requests, which a human reviews like
   any other change, but a workflow on the agent's branch can run before that review, with the repository's secrets.
   Don't give it Administration. It needs no webhook. Install it on the `pc-dae`, `pc-dae-voters` and
   `pc-dae-gitops` organisations, for the repositories in `cross-repo-targets`. Generate a private key.
2. Export the App's ID and private key, as `GITHUB_CLAUDE_AGENT_APP_ID` and `GITHUB_CLAUDE_AGENT_APP_PRIVATE_KEY`, and
   the Claude Code OAuth token, from `claude setup-token`, as `CLAUDE_CODE_OAUTH_TOKEN`, e.g. in `~/.bash_creds.sh`.
3. Run `bin/claude-agent-github.sh`. It adds the App's secrets and the default branch ruleset to each repository, and
   restricts pull requests to collaborators, with approval for external contributors' workflows, so a fork's pull
   request can't run its code on the self-hosted runners. `--no-secrets` does the rest without the App's secrets, e.g.
   for a configuration repository with no agent. A private repository needs a paid plan for rulesets, without one
   nothing stops the agent pushing to its default branch. Repository admins can bypass the ruleset, so `setup.sh` and
   `deploy-apps.sh` can still push to configuration repositories. The ruleset requires a code owner's approval, so
   add `.github/CODEOWNERS` to each repository naming the humans who approve, e.g. `* @paul-carlton`, as this
   repository's does: then the agent's App can't approve anyone's pull request in their place. The script warns when
   a repository has none.
4. The CD workflow pushes the runner image to Docker Hub, see [CD](#cd). To build it by hand, `make push` or
   `make kind-push`, for a kind cluster's local registry, in `images/arc-runner`.
5. Add the `claude-<owner>-<repository>` apps to the kind cluster's apps.yaml, as in `pc-dae-gitops/aws-eks-voters`'s
   `local-cluster/apps/inputs/apps.yaml`. Run `deploy-apps.sh`, in the configuration repository's top level folder,
   with `CLAUDE_CODE_OAUTH_TOKEN` set. It writes the token to the cluster's Vault, at
   `apps/<app>/claude-code-oauth-token`, from which External Secrets creates the runner's `claude-code-oauth-token`
   secret. Run it again when the token changes.
6. Add `.github/workflows/claude.yaml` to each repository, see the top of `.github/workflows/claude-agent.yaml`.

The agent installs tools it lacks while it runs. Tools it needs often go in the runner image, `images/arc-runner`,
the agent raises an issue here for them. The Claude runners need the runner image 0.4.0 or later, for `sudo`, and
`runner.containerSecurityContext` with `allowPrivilegeEscalation: true` and no dropped capabilities, see
aws-eks-voters's Claude apps.

## Cluster repository branch

Flux deploys the cluster repository's `main` branch. To use another branch, e.g. one for a different cluster type, set `GITHUB_MGMT_BRANCH` in that branch's `.envrc` and check it out before running `setup.sh`. It's used for the `flux-system` GitRepository in `flux-system` and in each app namespace. `setup.sh`, `crc-setup.sh` and `deploy-apps.sh` commit and push generated files to the checked out branch, so they fail if it isn't `GITHUB_MGMT_BRANCH`.

## Keeping a cluster in step with Git

`bin/sync.sh` runs `setup.sh` every 5 minutes, after pulling the configuration repository and the mac-k8s clone, so a cluster follows what merges to both. Run it in the configuration repository's top level folder, with the arguments `setup.sh` needs, which it passes through unchanged, and stop it with Ctrl-C:

```bash
sync.sh --kind
SYNC_INTERVAL=60 sync.sh --kind   # every minute
```

Each pass:

- runs `git pull` in the configuration repository, the current folder's, and in the mac-k8s clone, `${utils_dir}` from the configuration repository's `.envrc`, or else the clone `sync.sh` is in
- when the pull changed `.envrc`, runs `direnv allow` and loads its environment, so the new settings apply to that pass
- when the pull changed the mac-k8s clone's `bin/sync.sh`, runs the new `sync.sh` with the same arguments
- prints the time and both clones' commits, then runs `setup.sh` by its full path in the mac-k8s clone, `${utils_dir}/bin/setup.sh`, never a `setup.sh` found first on `PATH`, which may be an older copy that writes old Vault policies and secrets. A `sync.sh` found first on `PATH` that isn't the mac-k8s clone's runs the clone's instead

A failed pass, e.g. a failed pull or `setup.sh`, is reported and the next pass runs as usual. `setup.sh` fails when a checkout is still behind `origin`, see [Observability apps](#observability-apps), unless `--allow-stale` is given.

To put the mac-k8s clone's `bin` first on `PATH`, ahead of an older copy of the scripts, a configuration repository's `.envrc` can call `add_to_path --top "${utils_dir}/bin"`, from `bin/lib.sh`. Without `--top`, `add_to_path` only adds a folder that isn't on `PATH` yet. With `--top`, it removes every entry for the folder, puts it first, and drops empty entries, which would put the current folder on `PATH`. `type -a setup.sh` then lists the mac-k8s clone's first.

## OpenShift Local (crc)

`bin/setup.sh` detects an OpenShift Local cluster from the current context's api server (`https://api.crc.testing:6443`)
and runs `bin/crc-setup.sh` instead, e.g.

```bash
crc start
oc login -u kubeadmin https://api.crc.testing:6443
setup.sh
```

The Flux Kustomizations are generated from `resources/flux-crc.yaml` rather than `resources/flux-mac.yaml`. Differences from
Kind and Docker Desktop clusters:

| Component | crc |
| --- | --- |
| Ingress | OpenShift router, Ingresses are converted to Routes, Traefik is not deployed |
| Storage | `crc-csi-hostpath-provisioner` storage class provided by crc |
| cert-manager | cert-manager Operator for Red Hat OpenShift, `local-cluster/core/crc/cert-manager` |
| Secrets store csi driver | Secrets Store CSI Driver Operator for Red Hat OpenShift, `local-cluster/core/crc/csi` |
| metrics-server, kube-state-metrics, node-exporter | Provided by OpenShift cluster monitoring, not deployed |
| kyverno, reloader, external-secrets, vault | Shared helm releases, OpenShift values are applied by patches in `resources/flux-crc.yaml` |
| SCCs | `local-cluster/core/crc/scc` grants the `nonroot-v2` SCC to components with fixed uids and `privileged` to the vault csi provider |

crc serves ingress host names on 127.0.0.1, set `local_dns=apps-crc.testing` in `.envrc` to use the domain crc
resolves, or add the host names to `/etc/hosts`. Stop kind or Docker Desktop ingress listening on ports 80 and 443 before
starting crc.

## EKS

`setup.sh --kind --target eks`, run in the cluster repository's top level folder, creates a kind cluster, set up as usual from `local-cluster`, which runs [tofu-controller](https://github.com/flux-iac/tofu-controller) to create an EKS cluster. The EKS cluster's configuration is in the cluster repository's `target-cluster` folder, e.g. its apps are in `target-cluster/apps/inputs/apps.yaml`.

```bash
aws sso login # or however you get AWS credentials for the session
setup.sh --kind --target eks
```

This sets up both clusters: the kind cluster, the EKS cluster, then the EKS cluster's core addons and apps, by running `setup.sh` in the `target-cluster` folder. To run that step again, e.g. after changing the target cluster's apps:

```bash
cd target-cluster # direnv uses target-cluster/.envrc, so kubectl uses the EKS cluster
setup.sh
```

`setup.sh` runs `eks-target.sh` before deploying Flux, which:

1. Runs `aws-creds.sh --no-vault`, which checks the credentials in the cluster repository's `creds/aws.sh`, which is not in git. If the file is missing or the credentials have expired, it writes the current session's credentials to it using `aws configure export-credentials`.
2. Runs `aws-tf-backend.sh`, which creates the Terraform state S3 bucket, versioned, encrypted and with public access blocked, and DynamoDB lock table using the AWS CLI, if they don't exist.
3. Writes `local-cluster/flux/target-deploy.yaml` and `local-cluster/flux/eks-config.yaml`, from `resources/target-deploy.yaml` and `resources/eks-config.yaml`. `setup.sh` also writes `local-cluster/flux/tofu-controller.yaml`, from `resources/tofu-controller-deploy.yaml`, see [tofu-controller on a kind cluster](#tofu-controller-on-a-kind-cluster), and commits and pushes them with the cluster config.

The `tofu-controller` Kustomization deploys tofu-controller, `local-cluster/targets/tofu-controller`. It is in its own file, not `target-deploy.yaml`, so the kind cluster's apps' `infra` can use it without a target, and removing a target doesn't remove it. `setup.sh` moves it out of a `target-deploy.yaml` an earlier version wrote, as Flux can't apply a folder with the same object in it twice. The `eks-infra` Kustomization deploys `local-cluster/targets/eks/infra`:

- The `aws-credentials` ExternalSecret, which creates the `aws-credentials` secret used by the tofu-controller runner pods from Vault's `secrets/aws-credentials`.
- The `eks` Terraform object, which applies the OpenTofu configuration in `terraform/aws/eks`: a VPC with public and private subnets in three availability zones and a single NAT gateway, and an EKS cluster with a managed node group, the VPC CNI, CoreDNS, kube-proxy, Pod Identity agent and EBS CSI driver addons and a default storage class. The identity in `creds/aws.sh` is a cluster admin. Its outputs are written to the `eks-outputs` secret in `flux-system`.

Once the kind cluster's Vault is set up, `setup.sh` runs `eks-target.sh --finish`, which runs `aws-creds.sh` to write the credentials to Vault, waits for the `eks` Terraform object to be ready, which takes 15 to 20 minutes, and writes the cluster's kubeconfig to `~/.kube/eks-<EKS_CLUSTER_NAME>.yaml`. kubectl gets its token from `eks-token.sh`, which caches the token from `aws eks get-token` for 10 minutes in `~/.kube/cache/eks-token`, as getting one takes seconds with AWS SSO. The default kubeconfig still points at the kind cluster, so use one shell for the kind cluster and another in the `target-cluster` folder, or with `export KUBECONFIG=~/.kube/eks-<EKS_CLUSTER_NAME>.yaml`, for the EKS cluster. It writes and commits `target-cluster/.envrc`, which sources the repository's `.envrc` then sets `KUBECONFIG`, `CLUSTER_TYPE=eks`, `CLUSTER_NAME`, `target_path`, `local_dns` and `VAULT_INIT_FILE`. Then it runs `setup.sh` in the `target-cluster` folder, use `eks-target.sh --finish --no-target-setup` to skip this.

Use `setup.sh --kind --target eks --no-wait` to skip waiting for the EKS cluster, then `eks-target.sh --finish` to wait later. To see progress, with the default kubeconfig pointing at the kind cluster:

```bash
kubectl get terraform -n flux-system eks
kubectl logs -n flux-system eks-tf-runner -f
```

#### Viewing Terraform plans and output

These work for any `Terraform` object, set `tf` to its name, e.g. `eks` on the kind cluster:

```bash
tf=eks
```

Status, the last applied and planned revisions and any error:

```bash
kubectl get terraform -n flux-system ${tf}
kubectl get terraform -n flux-system ${tf} -o jsonpath='{range .status.conditions[*]}{.type}{": "}{.reason}{" - "}{.message}{"\n"}{end}'
kubectl describe terraform -n flux-system ${tf}
kubectl get events -n flux-system --field-selector involvedObject.name=${tf} --sort-by=.lastTimestamp
```

The latest plan. The `eks` object has `storeReadablePlan: human`, so tofu-controller writes it to the `tfplan-default-<name>` ConfigMap, each plan replaces the previous one. The runner pod's logs don't have the plan:

```bash
kubectl get configmap -n flux-system tfplan-default-${tf} -o jsonpath='{.data.tfplan}'
```

The apply output, in the runner pod's logs. The runner pod is deleted once it has finished, so this only works while it is running:

```bash
kubectl logs -n flux-system ${tf}-tf-runner -f
```

On an EKS cluster the runner pods' logs are kept by Loki, query them in Grafana's Explore page, using the Loki data source, e.g. for the `voters-db` object:

```
{k8s_namespace_name="flux-system", k8s_pod_name="voters-db-tf-runner"}
```

Use `{service_name="tf-runner"}` for all the runner pods, and add `!= "\"logger\":"` for only the Terraform output, without the runner's own log lines. The kind cluster doesn't collect logs, so the `eks` object's runner logs are lost once the pod is deleted.

The outputs, for objects with `writeOutputsToSecret`, e.g. the `eks` object's `eks-outputs`. This only lists their names:

```bash
kubectl get secret -n flux-system ${tf}-outputs -o json | jq -r '.data | keys[]'
```

To plan and apply now, rather than at the object's interval:

```bash
kubectl annotate terraform -n flux-system ${tf} --overwrite reconcile.fluxcd.io/requestedAt="$(date +%s)"
```

The EKS settings are set in the cluster repository's `.envrc`. The Terraform variables are in the `target-config` ConfigMap, so changing them and running `setup.sh --kind --target eks` again updates the cluster.

| Variable | Description | Default |
| --- | --- | --- |
| `AWS_REGION` | AWS region | `AWS_DEFAULT_REGION`, or `eu-west-1` |
| `EKS_CLUSTER_NAME` | EKS cluster name, also used to name the VPC and IAM roles | `GITHUB_MGMT_REPO` |
| `EKS_K8S_VERSION` | Kubernetes version, changing it upgrades the cluster | `1.36` |
| `EKS_VPC_CIDR` | VPC CIDR block | `10.0.0.0/16` |
| `EKS_NODE_INSTANCE_TYPES` | Comma separated node instance types | `t3.large` |
| `EKS_NODE_MIN`, `EKS_NODE_MAX`, `EKS_NODE_DESIRED` | Node group size, the desired size is only used when the node group is created | `2`, `4` and `3` |
| `EKS_NODE_AMI_RELEASE` | Node AMI release version, see [Node AMI](#node-ami) | The latest when the cluster is created |
| `EKS_PUBLIC_ACCESS_CIDRS` | Comma separated CIDR blocks that can reach the Kubernetes API | This machine's public IP address, looked up each time `setup.sh --target eks` is run |
| `EKS_CLAUDE_AGENT_NAMESPACES` | Comma separated namespaces on the EKS cluster whose `claude-runner-sa` gets the Claude agent's read-only role through EKS Pod Identity, see The EKS target cluster and AWS. Empty for none | The namespaces of `target-cluster/apps/inputs/apps.yaml`'s apps that run as `claude-runner-sa` |
| `TF_STATE_BUCKET` | Terraform state bucket | `tfstate-<account>-<region>-<EKS_CLUSTER_NAME>` |
| `TF_LOCK_TABLE` | Terraform state lock table | `tfstate-lock-<EKS_CLUSTER_NAME>` |
| `AWS_CREDS_FILE` | AWS credentials file | `creds/aws.sh` in the cluster repository |

### Node AMI

The node group's AMI release version, `node_ami_release_version` in the cluster repository's `local-cluster/flux/eks-config.yaml`, is pinned to the latest for the Kubernetes version when the cluster is created, so tofu-controller doesn't replace the nodes each time AWS releases a new AMI. Running `setup.sh --kind --target eks` again keeps it, unless `EKS_K8S_VERSION` has changed, when it is set to the latest for the new version. To update the nodes, change it and commit and push the file, or use `eks-ami.sh`:

```bash
eks-ami.sh                    # Show the pinned and latest release versions
eks-ami.sh --update           # Update to the latest
eks-ami.sh --update <version> # Update to the given release version, e.g. 1.36.4-20261012
```

The nodes are replaced one at a time, which takes 15 to 30 minutes.

### EKS cluster setup

`setup.sh` in the `target-cluster` folder sets up the EKS cluster like a kind cluster. Scripts run in a folder with its own `.envrc` use it, see `bin/envs.sh`, and use the cluster repository folder in `target_path`, `./target-cluster`, rather than `./local-cluster`: Flux syncs `target-cluster/flux` and the apps are in `target-cluster/apps/inputs/apps.yaml`. The differences from a kind cluster are:

| Component | EKS |
| --- | --- |
| Core addons | `local-cluster/core/charts/eks`, the k8s and common charts with `clusterType` `eks`. Networking, CoreDNS, kube-proxy and EBS storage are EKS addons, see `terraform/aws/eks` |
| Ingress | Traefik, two replicas in different availability zones, with an internet facing network load balancer created by the AWS Load Balancer Controller, only reachable from `INGRESS_SOURCE_RANGES`, comma separated CIDR blocks, default this machine's public IP address. The load balancer has an Elastic IP address in each availability zone, created by `terraform/aws/eks`, so its addresses don't change when it is replaced |
| DNS | `local_dns` is `<first Elastic IP address>.sslip.io`, set by `setup.sh` and saved in `target-cluster/.envrc` |
| Certificates | Issued by the same local CA as the kind cluster, `resources/CA.cer`, so they are trusted on this machine |
| Vault | Its own root token and unseal keys in `target-cluster/resources/.vault-init.json`, `VAULT_INIT_FILE`, not in git |
| Terraform | tofu-controller applies Terraform objects deployed to the EKS cluster, e.g. an application's infrastructure. The runner pods use the `tf-runner` IAM role, created by `terraform/aws/eks/tf-runner.tf`, using EKS Pod Identity, with EC2 and RDS access and access to the state bucket and lock table. `setup.sh` writes the `tf-config` ConfigMap, see `resources/eks-tf-config.yaml`, with the region, EKS cluster name, state bucket and lock table, owner email and `ssh_cidrs`, `INGRESS_SOURCE_RANGES`, for the Terraform objects' backend configuration and variables |

`eks-setup.sh`, run by `setup.sh`, fails if the current context isn't an EKS cluster, so it can't set up the kind cluster by mistake.

`setup.sh` and the other scripts commit and push the files they generate only if they have changed, see `commit_and_push` in `lib.sh`, other changes in the working tree aren't committed.

### Network access

The EKS cluster's only inbound access from the internet is restricted to this machine's public IP address by default:

| Access | Restricted by |
| --- | --- |
| Kubernetes API endpoint | `EKS_PUBLIC_ACCESS_CIDRS`, the `eks` Terraform object's `endpoint_public_access_cidrs`. The nodes use the private endpoint |
| Ingress load balancer | `INGRESS_SOURCE_RANGES`, and the CIDR blocks of the EKS VPC and VPCs peered with it, the Traefik Service's `loadBalancerSourceRanges`, the AWS Load Balancer Controller adds them to the load balancer's security group |
| VMs created by the EKS cluster's Terraform objects, e.g. SSH | `ssh_cidrs` in the `tf-config` ConfigMap, `INGRESS_SOURCE_RANGES` |

The address is looked up, using https://checkip.amazonaws.com, each time `setup.sh` is run, so if your ISP changes it rerun `setup.sh --target eks` in the cluster repository's root folder. It writes the new address to `local-cluster/flux/eks-config.yaml`, runs the `eks` Terraform object to update the API endpoint, then runs `setup.sh` in the `target-cluster` folder, which updates the ingress and `ssh_cidrs`. Until then `setup.sh` in the `target-cluster` folder stops, as it can't reach the API endpoint. Set `EKS_PUBLIC_ACCESS_CIDRS` or `INGRESS_SOURCE_RANGES` in `.envrc` to allow other addresses.

The EKS cluster's pods can use its ingress domain, e.g. `https://vault.<ingress domain>`, rather than in-cluster addresses, so they use HTTPS and only need network access to Traefik. `terraform/aws/eks` creates a Route 53 private hosted zone for the ingress domain, `<Elastic IP address>.sslip.io`, no public domain is needed. `setup.sh` sets its records, the domain and `*.<domain>`, to the load balancer's private IP addresses, so in the EKS VPC the ingress host names resolve to them, and connections come from the VPC's CIDR block, which is allowed. Elsewhere, e.g. on this machine, sslip.io resolves them to the public IP addresses.

An application VPC, e.g. one with VMs, can do the same: peer it with the EKS VPC, with routes in both, and associate it with the zone using `aws_route53_zone_association`, its ID is `ingress_private_zone_id` in the `tf-config` ConfigMap. The `tf-runner` role can associate VPCs with the zone and add records to it, e.g. a CNAME for an application's database, so its pods use a known name, use names other than the ingress host names. Run `setup.sh` in the `target-cluster` folder once the peering exists, so the peered VPC's CIDR block is allowed. If the load balancer is replaced, e.g. Traefik's Service is deleted, run `setup.sh` again to update the zone's records.

### AWS credentials

Temporary credentials, e.g. from AWS SSO, expire, after which the `eks` Terraform object fails to reconcile. Get new credentials for the session, e.g. `aws sso login`, then run `aws-creds.sh` in the cluster repository's top level folder, with the default kubeconfig pointing at the kind cluster. It replaces `creds/aws.sh` if its credentials have expired or expire within `AWS_CREDS_MIN_MINUTES`, default 45, because a runner pod keeps the credentials it started with, writes the new credentials to Vault, refreshes the `aws-credentials` ExternalSecret and reconciles the Terraform objects. Once the `eks` Terraform object has created the Claude agent's read-only role, it also writes the role's credentials and the agent's EKS kubeconfig to Vault, see The EKS target cluster and AWS in the Claude agent section. `aws-creds-agent.sh --install` runs it every 15 minutes with a launchd agent.

### Destroy

`eks-teardown.sh` destroys the EKS cluster and VPC. First it removes the `RUNNER_PREFIX` organisation variables, `runner-prefix.sh --remove`, so jobs go back to the kind cluster's runner scale sets, see Where the runners run. Then it deletes the EKS cluster's Terraform objects, so its tofu-controller destroys their resources, e.g. an application's infrastructure. Then it removes the AWS resources the EKS cluster created, which aren't in the Terraform state: it stops Flux on the EKS cluster, deletes the LoadBalancer services, whose load balancers stop the VPC being destroyed, and the persistent volume claims, so their EBS volumes are deleted. Then it suspends the `eks-infra` Kustomization, so Flux doesn't recreate the `eks` Terraform object, deletes the object and waits for tofu-controller to destroy the AWS resources. `setup.sh --target eks` resumes it, creating the cluster again, or use `flux resume kustomization eks-infra`. If the teardown is still destroying the cluster, `setup.sh --target eks` stops and says so, rather than waiting for an object Flux won't create. `eks-teardown.sh --backend` also deletes the state bucket and lock table, `aws-tf-backend.sh --delete` refuses to delete them while the state has resources.

Deleting the kind cluster doesn't destroy the AWS resources, their state is kept in the S3 bucket. Run `setup.sh --kind --target eks` to recreate the kind cluster, it uses the existing state, then `eks-teardown.sh`.

To stop a Terraform object's plan or apply, e.g. one that won't succeed, run `terminate-tf-runner.sh <namespace>/<name>`, e.g. `terminate-tf-runner.sh flux-system/eks`, rather than deleting its runner pod, which leaves the state locked and may leave its digest out of date. It suspends the Terraform object, so tofu-controller doesn't start another run, then interrupts tofu in the runner pod, as Ctrl-C does, so it stops its resource operations, writes the state and releases the lock. Resources being created are in the state, tainted, so the next apply replaces them. Then it checks the S3 backend's lock, removing it if the runner holds it but tofu has stopped, and the state's digest, `--fix-digest` sets it to the state in S3's. `--resume` resumes the Terraform object afterwards.

Removing `target-deploy.yaml` from the cluster repository's `local-cluster/flux` folder, or the Terraform object from `local-cluster/targets/eks/infra`, also destroys the EKS cluster.

`setup.sh` without `--target` doesn't deploy a target cluster. If an earlier `setup.sh --target eks` left `target-deploy.yaml` in the cluster repository's `local-cluster/flux` folder, e.g. when the kind cluster is recreated with `setup.sh --kind`, `setup.sh` removes it and commits and pushes the removal, so Flux doesn't deploy the `eks` Terraform object. It removes `tofu-controller.yaml` too, unless the kind cluster's apps have `infra` or the cluster still has `Terraform` objects, see [tofu-controller on a kind cluster](#tofu-controller-on-a-kind-cluster). `eks-config.yaml` is kept, so its settings, e.g. the pinned node AMI, are used if `--target eks` is used again. If the cluster already has Terraform objects in `flux-system`, e.g. the `eks` object, `target-deploy.yaml` is kept and `setup.sh` prints a warning, as removing it would destroy the EKS cluster. Run `eks-teardown.sh` first, then `setup.sh` again to remove it.
