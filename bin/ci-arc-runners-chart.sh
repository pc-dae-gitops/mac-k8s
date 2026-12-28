#!/usr/bin/env bash

# Checks the arc-runners chart, local-cluster/apps/arc-runners/chart: helm lint, then renders it with the BuildKit sidecar
# off, the default, and on, and with the runner cache on, checks the sidecar is only there when it's on, the cache's
# hostPath volume, init container and environment only when it's on, and the runner's default resources, checks the upstream chart's OCIRepository URL
# with and without a CORP_MIRROR, renders the upstream gha-runner-scale-set chart with the values the wrapper passes it,
# and validates everything with kubeconform against the Kubernetes and CRD schemas. Also renders the cluster-config
# ConfigMap, resources/cluster-config.yaml, as setup.sh does, and checks the runner image the chart builds from its
# registry, with and without a CORP_REGISTRY, and with an unrelated REGISTRY in the environment. Renders targetReader, the
# Claude agent's read-only EKS and AWS access, off and on, and checks its ExternalSecret, volume and environment, and
# sessionStore, the agent's session store, off and on, its projected token, mount and environment, orchestratorEvents,
# the intake job's token for the orchestration server's events API, issue #192, the same way, and runner.priorityClass
# off, created and named, its PriorityClass and the runner pod's priorityClassName, and runner.hostAliases off and set,
# on the runner pod and kubernetes mode's job pods. Needs helm, yq and jq,
# installs kubeconform with bin/ci-tools.sh and envsubst with bin/test/install-ci-tools.sh.
# Usage: bin/ci-arc-runners-chart.sh
# Version: 1.8

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/local-cluster/apps/arc-runners/chart"
KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.37.0}"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" kubeconform
command -v envsubst >/dev/null || "${ROOT_DIR}/bin/test/install-ci-tools.sh" envsubst
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

function kubeconform_check() {
    kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" \
        -schema-location default -schema-location "${CRD_SCHEMAS}" "$@"
}

cat > "${work}/base.yaml" <<'VALUES'
githubConfigUrl: https://github.com/example/repository
githubConfigSecret: example-gha
runnerScaleSetName: example
region: local
VALUES
cat > "${work}/buildkit.yaml" <<'VALUES'
runner:
  envFromSecrets:
    - dockerhub-credentials
  buildkit:
    enabled: true
VALUES
cat > "${work}/cache.yaml" <<'VALUES'
runner:
  cache:
    enabled: true
VALUES

helm lint "${CHART}" -f "${work}/base.yaml"
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/buildkit.yaml"
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/cache.yaml"

# The upstream chart, from the URL and tag the wrapper's OCIRepository gives Flux: upstream.registry is empty by
# default, the chart then comes from the CORP_MIRROR, or ghcr.io when there is none
function oci_repository() {
    yq 'select(.kind == "OCIRepository") | .spec.url + " " + .spec.ref.tag'
}
read -r upstream_url upstream_version < <(helm template example "${CHART}" --namespace example -f "${work}/base.yaml" | oci_repository)
upstream_chart="$(yq '.upstream.chart' "${CHART}/values.yaml")"
[[ "${upstream_url}" == "oci://ghcr.io/actions/actions-runner-controller-charts/${upstream_chart}" ]] ||
    fail "no mirror: the upstream chart isn't from ghcr.io, ${upstream_url}"
read -r mirror_url _ < <(helm template example "${CHART}" --namespace example -f "${work}/base.yaml" \
    --set global.corp.mirrorRegistry=mirror.example.com/ | oci_repository)
[[ "${mirror_url}" == "oci://mirror.example.com/actions/actions-runner-controller-charts/${upstream_chart}" ]] ||
    fail "with a mirror: the upstream chart isn't from the mirror, ${mirror_url}"
# The runner image, with global.corp.registry from the cluster-config ConfigMap's registry, rendered by envsubst as
# setup.sh renders it, in an environment with only PATH and the given variables. A REGISTRY in the shell, e.g. a Docker
# Hub namespace, must not end up in front of the image's own paulcarltondae/... path, issue #40
runner_repository="$(yq '.runnerImageRepository' "${CHART}/values.yaml")"
runner_tag="$(yq '.runnerImageTag' "${CHART}/values.yaml")"
# runner_image_check <expected image> [<VAR=value>...]
function runner_image_check() {
    local expected="$1" registry image
    shift
    registry="$(env -i PATH="${PATH}" "$@" envsubst < "${ROOT_DIR}/resources/cluster-config.yaml" | yq '.data.registry')"
    image="$(helm template example "${CHART}" --namespace example -f "${work}/base.yaml" \
        --set-string global.corp.registry="${registry}" |
        yq 'select(.kind == "HelmRelease" and .metadata.name == "example-runnerset") | .spec.values.template.spec.containers[] | select(.name == "runner") | .image')"
    [[ "${image}" == "${expected}" ]] || fail "runner image [$*]: ${image}, expected ${expected}"
}
runner_image_check "${runner_repository}:${runner_tag}"
runner_image_check "${runner_repository}:${runner_tag}" REGISTRY=paulcarltondae
runner_image_check "registry.example.com/${runner_repository}:${runner_tag}" CORP_REGISTRY=registry.example.com
runner_image_check "registry.example.com/${runner_repository}:${runner_tag}" CORP_REGISTRY=registry.example.com REGISTRY=paulcarltondae

helm pull "${upstream_url}" --version "${upstream_version}" --untar --untardir "${work}/upstream"

# Modes: off, the defaults, on, the BuildKit sidecar, and cache, the runner cache and the BuildKit sidecar together
for mode in off on cache; do
    args=(-f "${work}/base.yaml")
    if [[ "${mode}" != "off" ]]; then
        args+=(-f "${work}/buildkit.yaml")
    fi
    if [[ "${mode}" == "cache" ]]; then
        args+=(-f "${work}/cache.yaml")
    fi
    rendered="${work}/wrapper-${mode}.yaml"
    helm template example "${CHART}" --namespace example "${args[@]}" > "${rendered}"
    echo "--- buildkit ${mode}: the wrapper chart"
    kubeconform_check "${rendered}"

    # The values the wrapper's HelmRelease passes the upstream chart, rendered as Flux would
    yq 'select(.kind == "HelmRelease") | .spec.values' "${rendered}" > "${work}/upstream-values-${mode}.yaml"
    upstream="${work}/upstream-${mode}.yaml"
    helm template example-upstream "${work}/upstream/${upstream_chart}" --namespace example \
        --kube-version "${KUBERNETES_VERSION}" -f "${work}/upstream-values-${mode}.yaml" > "${upstream}"
    echo "--- buildkit ${mode}: the upstream chart"
    kubeconform_check "${upstream}"

    # The runner pod, as a Pod, so its spec is checked against the Kubernetes schema too
    yq 'select(.kind == "AutoscalingRunnerSet") | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "runner"}, "spec": .spec.template.spec}' \
        "${upstream}" > "${work}/pod-${mode}.yaml"
    echo "--- buildkit ${mode}: the runner pod"
    kubeconform_check "${work}/pod-${mode}.yaml"

    pod="${work}/pod-${mode}.yaml"
    cache_volumes="$(yq '[.spec.volumes[]? | select(.name == "cache")] | length' "${pod}")"
    cache_inits="$(yq '[.spec.initContainers[]? | select(.name == "cache-permissions")] | length' "${pod}")"
    cache_env="$(yq '[.spec.containers[] | select(.name == "runner") | .env[]? | select(.name == "GOMODCACHE")] | length' "${pod}")"
    if [[ "${mode}" != "cache" ]]; then
        [[ "${cache_volumes}${cache_inits}${cache_env}" == "000" ]] ||
            fail "cache off (${mode}): the runner pod has the cache volume, init container or environment"
    else
        [[ "$(yq '.spec.volumes[] | select(.name == "cache") | .hostPath.path' "${pod}")" == "/var/local-path-provisioner/arc-runner-cache/example/example" ]] ||
            fail "cache on: the cache isn't the scale set's own hostPath directory, <hostPath>/<namespace>/<scale set>"
        [[ "$(yq '.spec.volumes[] | select(.name == "cache") | .hostPath.type' "${pod}")" == "DirectoryOrCreate" ]] ||
            fail "cache on: the cache's hostPath type isn't DirectoryOrCreate"
        [[ "$(yq '.spec.initContainers[0].name' "${pod}")" == "cache-permissions" ]] ||
            fail "cache on: cache-permissions isn't the first init container"
        [[ "$(yq '.spec.initContainers[] | select(.name == "cache-permissions") | .securityContext.capabilities.add | join(",")' "${pod}")" == "CHOWN" ]] ||
            fail "cache on: cache-permissions has capabilities other than CHOWN"
        [[ "$(yq '.spec.initContainers[] | select(.name == "cache-permissions") | .command[2]' "${pod}")" == "chown 1001:123 /cache"* ]] ||
            fail "cache on: cache-permissions doesn't give the runner's uid and fsGroup the cache"
        [[ "$(yq '.spec.containers[] | select(.name == "runner") | .volumeMounts[] | select(.name == "cache") | .mountPath' "${pod}")" == "/home/runner/_cache" ]] ||
            fail "cache on: the runner doesn't mount the cache at /home/runner/_cache"
        for name in GOMODCACHE GOCACHE npm_config_cache PIP_CACHE_DIR MAVEN_OPTS; do
            value="$(NAME="${name}" yq '.spec.containers[] | select(.name == "runner") | .env[] | select(.name == strenv(NAME)) | .value' "${pod}")"
            [[ "${value}" == *"/home/runner/_cache/"* ]] || fail "cache on: the runner's ${name} isn't in the cache, ${value}"
        done
    fi
    # Issue #64: builds and tests get up to 4 CPUs and 8Gi, the scheduler sees 1 CPU and 2Gi
    [[ "$(yq '.spec.containers[] | select(.name == "runner") | .resources | [.requests.cpu, .requests.memory, .limits.cpu, .limits.memory] | join(" ")' "${pod}")" == "1 2Gi 4 8Gi" ]] ||
        fail "${mode}: the runner's resources aren't requests 1 CPU, 2Gi and limits 4 CPUs, 8Gi"

    sidecars="$(yq '[.spec.initContainers[]? | select(.name == "buildkit")] | length' "${pod}")"
    buildkit_host="$(yq '[.spec.containers[] | select(.name == "runner") | .env[]? | select(.name == "BUILDKIT_HOST")] | length' "${pod}")"
    volumes="$(yq '[.spec.volumes[]? | select(.name == "buildkit")] | length' "${pod}")"
    if [[ "${mode}" == "off" ]]; then
        [[ "${sidecars}" == "0" ]] || fail "buildkit off: the runner pod has a buildkit sidecar"
        [[ "${buildkit_host}" == "0" ]] || fail "buildkit off: the runner has BUILDKIT_HOST"
        [[ "${volumes}" == "0" ]] || fail "buildkit off: the runner pod has a buildkit volume"
        continue
    fi
    [[ "${sidecars}" == "1" ]] || fail "buildkit on: the runner pod has no buildkit sidecar"
    [[ "${volumes}" == "1" ]] || fail "buildkit on: the runner pod has no buildkit volume"
    [[ "$(yq '.spec.initContainers[] | select(.name == "buildkit") | .restartPolicy' "${pod}")" == "Always" ]] ||
        fail "buildkit on: the buildkit sidecar isn't a native sidecar, restartPolicy Always"
    [[ "$(yq '.spec.initContainers[] | select(.name == "buildkit") | .args | join(" ")' "${pod}")" == *"--addr tcp://127.0.0.1:1234"* ]] ||
        fail "buildkit on: buildkitd doesn't listen on 127.0.0.1 only"
    [[ "$(yq '.spec.containers[] | select(.name == "runner") | .env[] | select(.name == "BUILDKIT_HOST") | .value' "${pod}")" == "tcp://127.0.0.1:1234" ]] ||
        fail "buildkit on: the runner's BUILDKIT_HOST isn't tcp://127.0.0.1:1234"
    # The runner container keeps the chart's hardening, only the sidecar is unconfined
    [[ "$(yq '.spec.containers[] | select(.name == "runner") | .securityContext.allowPrivilegeEscalation' "${pod}")" == "false" ]] ||
        fail "buildkit on: the runner container allows privilege escalation"
    [[ "$(yq '.spec.initContainers[] | select(.name == "buildkit") | .securityContext.privileged // false' "${pod}")" == "false" ]] ||
        fail "buildkit on: the buildkit sidecar is privileged"
done

# targetReader, issue #81: off by default, then no ExternalSecret, volume or environment. On, the ExternalSecret reads
# the two Vault paths with the prefix, and the runner mounts its secret as a directory, optional, read only, so the
# kubelet refreshes the credentials, with their paths in the environment, and no secret value in the environment
cat > "${work}/target.yaml" <<'VALUES'
targetReader:
  enabled: true
  vaultSecretsPrefix: clusters/example/
VALUES
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/target.yaml"
off="${work}/wrapper-off.yaml"
[[ "$(yq '[select(.kind == "ExternalSecret")] | length' "${off}" | sort -u | tail -1)" == "0" ]] ||
    fail "targetReader off: the chart renders an ExternalSecret"
[[ "$(yq '[.spec.containers[] | select(.name == "runner") | .env[]? | select(.name == "TARGET_KUBECONFIG" or .name == "AWS_SHARED_CREDENTIALS_FILE")] | length' "${work}/pod-off.yaml")" == "0" ]] ||
    fail "targetReader off: the runner has the target's environment"
[[ "$(yq '[.spec.volumes[]? | select(.name == "claude-agent-target")] | length' "${work}/pod-off.yaml")" == "0" ]] ||
    fail "targetReader off: the runner pod has the target's volume"

rendered="${work}/wrapper-target.yaml"
helm template claude "${CHART}" --namespace example -f "${work}/base.yaml" -f "${work}/target.yaml" > "${rendered}"
echo "--- targetReader on: the wrapper chart"
kubeconform_check "${rendered}"
yq 'select(.kind == "HelmRelease") | .spec.values' "${rendered}" > "${work}/upstream-values-target.yaml"
helm template example-upstream "${work}/upstream/${upstream_chart}" --namespace example \
    --kube-version "${KUBERNETES_VERSION}" -f "${work}/upstream-values-target.yaml" > "${work}/upstream-target.yaml"
yq 'select(.kind == "AutoscalingRunnerSet") | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "runner"}, "spec": .spec.template.spec}' \
    "${work}/upstream-target.yaml" > "${work}/pod-target.yaml"
echo "--- targetReader on: the runner pod"
kubeconform_check "${work}/upstream-target.yaml" "${work}/pod-target.yaml"
pod="${work}/pod-target.yaml"
es="$(yq 'select(.kind == "ExternalSecret")' "${rendered}")"
[[ "$(yq '.metadata.name + " " + .spec.target.name + " " + .metadata.labels."app.kubernetes.io/component"' <<<"${es}")" == "claude-target claude-target claude-agent-target" ]] ||
    fail "targetReader on: the ExternalSecret isn't claude-target, with the claude-agent-target component label aws-creds.sh refreshes"
[[ "$(yq '[.spec.data[].remoteRef.key] | unique | join(" ")' <<<"${es}")" == "clusters/example/claude-agent-aws-read clusters/example/claude-agent-eks-kubeconfig" ]] ||
    fail "targetReader on: the ExternalSecret doesn't read the prefixed Vault paths, $(yq '[.spec.data[].remoteRef.key] | unique | join(" ")' <<<"${es}")"
[[ "$(yq '.spec.target.template.data | keys | join(" ")' <<<"${es}")" == "credentials config kubeconfig" ]] ||
    fail "targetReader on: the secret's files aren't credentials, config and kubeconfig"
[[ "$(yq '.spec.target.template.data.credentials' <<<"${es}")" == *"aws_session_token = {{ .session_token }}"* ]] ||
    fail "targetReader on: the credentials file template isn't left for External Secrets to render"
for pair in AWS_SHARED_CREDENTIALS_FILE=/etc/claude-agent-target/credentials AWS_CONFIG_FILE=/etc/claude-agent-target/config \
        TARGET_KUBECONFIG=/etc/claude-agent-target/kubeconfig; do
    value="$(NAME="${pair%%=*}" yq '.spec.containers[] | select(.name == "runner") | .env[] | select(.name == strenv(NAME)) | .value' "${pod}")"
    [[ "${value}" == "${pair#*=}" ]] || fail "targetReader on: the runner's ${pair%%=*} is ${value}, expected ${pair#*=}"
done
[[ "$(yq '[.spec.containers[] | select(.name == "runner") | .env[]? | select(.name == "KUBECONFIG" or .name == "AWS_ACCESS_KEY_ID" or .name == "AWS_SECRET_ACCESS_KEY" or .name == "AWS_SESSION_TOKEN" or .valueFrom.secretKeyRef)] | length' "${pod}")" == "0" ]] ||
    fail "targetReader on: the runner has KUBECONFIG or a secret in its environment"
[[ "$(yq '[.spec.containers[] | select(.name == "runner") | .envFrom[]? | select(.secretRef.name == "claude-target")] | length' "${pod}")" == "0" ]] ||
    fail "targetReader on: the runner has the target's secret in its environment"
[[ "$(yq '.spec.containers[] | select(.name == "runner") | .volumeMounts[] | select(.name == "claude-agent-target") | [.mountPath, .readOnly, has("subPath")] | join(" ")' "${pod}")" == "/etc/claude-agent-target true false" ]] ||
    fail "targetReader on: the runner doesn't mount the target's secret read only as a directory at /etc/claude-agent-target"
[[ "$(yq '.spec.volumes[] | select(.name == "claude-agent-target") | .secret | [.secretName, .optional] | join(" ")' "${pod}")" == "claude-target true" ]] ||
    fail "targetReader on: the volume isn't the optional claude-target secret"


# sessionStore, issue #116: off by default, then no token, mount or environment. On, the runner gets the store's URL
# and a ServiceAccount token projected for the store's audience, mounted read only, and the chart needs the URL
for name in CLAUDE_AGENT_SESSION_STORE_URL CLAUDE_AGENT_SESSION_TOKEN_FILE; do
    [[ "$(NAME="${name}" yq '[.spec.containers[] | select(.name == "runner") | .env[]? | select(.name == strenv(NAME))] | length' "${work}/pod-off.yaml")" == "0" ]] ||
        fail "sessionStore off: the runner has ${name}"
done
[[ "$(yq '[.spec.volumes[]? | select(.name == "claude-session-store")] | length' "${work}/pod-off.yaml")" == "0" ]] ||
    fail "sessionStore off: the runner pod has the session store's token volume"
if helm template claude "${CHART}" --namespace example -f "${work}/base.yaml" --set sessionStore.enabled=true > /dev/null 2>&1; then
    fail "sessionStore on without a url: the chart renders"
fi
cat > "${work}/session.yaml" <<'VALUES'
sessionStore:
  enabled: true
  url: http://claude-orchestrator.claude-orchestrator.svc:8080
VALUES
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/session.yaml"
rendered="${work}/wrapper-session.yaml"
helm template claude "${CHART}" --namespace example -f "${work}/base.yaml" -f "${work}/session.yaml" > "${rendered}"
echo "--- sessionStore on: the wrapper chart"
kubeconform_check "${rendered}"
yq 'select(.kind == "HelmRelease") | .spec.values' "${rendered}" > "${work}/upstream-values-session.yaml"
helm template example-upstream "${work}/upstream/${upstream_chart}" --namespace example \
    --kube-version "${KUBERNETES_VERSION}" -f "${work}/upstream-values-session.yaml" > "${work}/upstream-session.yaml"
yq 'select(.kind == "AutoscalingRunnerSet") | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "runner"}, "spec": .spec.template.spec}' \
    "${work}/upstream-session.yaml" > "${work}/pod-session.yaml"
echo "--- sessionStore on: the runner pod"
kubeconform_check "${work}/upstream-session.yaml" "${work}/pod-session.yaml"
pod="${work}/pod-session.yaml"
for pair in CLAUDE_AGENT_SESSION_STORE_URL=http://claude-orchestrator.claude-orchestrator.svc:8080 \
        CLAUDE_AGENT_SESSION_TOKEN_FILE=/var/run/secrets/claude-session-store/token; do
    value="$(NAME="${pair%%=*}" yq '.spec.containers[] | select(.name == "runner") | .env[] | select(.name == strenv(NAME)) | .value' "${pod}")"
    [[ "${value}" == "${pair#*=}" ]] || fail "sessionStore on: the runner's ${pair%%=*} is ${value}, expected ${pair#*=}"
done
[[ "$(yq '.spec.volumes[] | select(.name == "claude-session-store") | .projected.sources[0].serviceAccountToken | [.audience, .expirationSeconds, .path] | join(" ")' "${pod}")" == "claude-session-store 3600 token" ]] ||
    fail "sessionStore on: the volume isn't a ServiceAccount token projected for the claude-session-store audience"
[[ "$(yq '.spec.containers[] | select(.name == "runner") | .volumeMounts[] | select(.name == "claude-session-store") | [.mountPath, .readOnly] | join(" ")' "${pod}")" == "/var/run/secrets/claude-session-store true" ]] ||
    fail "sessionStore on: the runner doesn't mount the token read only at /var/run/secrets/claude-session-store"

# orchestratorEvents, issue #192: off by default, then no token, mount or environment. On, the runner gets the events
# API's URL and a ServiceAccount token projected for its audience, mounted read only, and the chart needs the URL
for name in CLAUDE_ORCHESTRATOR_EVENTS_URL CLAUDE_ORCHESTRATOR_EVENTS_TOKEN_FILE; do
    [[ "$(NAME="${name}" yq '[.spec.containers[] | select(.name == "runner") | .env[]? | select(.name == strenv(NAME))] | length' "${work}/pod-off.yaml")" == "0" ]] ||
        fail "orchestratorEvents off: the runner has ${name}"
done
[[ "$(yq '[.spec.volumes[]? | select(.name == "claude-orchestrator-events")] | length' "${work}/pod-off.yaml")" == "0" ]] ||
    fail "orchestratorEvents off: the runner pod has the events API's token volume"
if helm template example "${CHART}" --namespace example -f "${work}/base.yaml" --set orchestratorEvents.enabled=true > /dev/null 2>&1; then
    fail "orchestratorEvents on without a url: the chart renders"
fi
cat > "${work}/events.yaml" <<'VALUES'
orchestratorEvents:
  enabled: true
  url: http://claude-orchestrator.claude-orchestrator.svc:8080
VALUES
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/events.yaml"
rendered="${work}/wrapper-events.yaml"
helm template example "${CHART}" --namespace example -f "${work}/base.yaml" -f "${work}/events.yaml" > "${rendered}"
echo "--- orchestratorEvents on: the wrapper chart"
kubeconform_check "${rendered}"
yq 'select(.kind == "HelmRelease") | .spec.values' "${rendered}" > "${work}/upstream-values-events.yaml"
helm template example-upstream "${work}/upstream/${upstream_chart}" --namespace example \
    --kube-version "${KUBERNETES_VERSION}" -f "${work}/upstream-values-events.yaml" > "${work}/upstream-events.yaml"
yq 'select(.kind == "AutoscalingRunnerSet") | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "runner"}, "spec": .spec.template.spec}' \
    "${work}/upstream-events.yaml" > "${work}/pod-events.yaml"
echo "--- orchestratorEvents on: the runner pod"
kubeconform_check "${work}/upstream-events.yaml" "${work}/pod-events.yaml"
pod="${work}/pod-events.yaml"
for pair in CLAUDE_ORCHESTRATOR_EVENTS_URL=http://claude-orchestrator.claude-orchestrator.svc:8080 \
        CLAUDE_ORCHESTRATOR_EVENTS_TOKEN_FILE=/var/run/secrets/claude-orchestrator-events/token; do
    value="$(NAME="${pair%%=*}" yq '.spec.containers[] | select(.name == "runner") | .env[] | select(.name == strenv(NAME)) | .value' "${pod}")"
    [[ "${value}" == "${pair#*=}" ]] || fail "orchestratorEvents on: the runner's ${pair%%=*} is ${value}, expected ${pair#*=}"
done
[[ "$(yq '.spec.volumes[] | select(.name == "claude-orchestrator-events") | .projected.sources[0].serviceAccountToken | [.audience, .expirationSeconds, .path] | join(" ")' "${pod}")" == "claude-orchestrator-events 3600 token" ]] ||
    fail "orchestratorEvents on: the volume isn't a ServiceAccount token projected for the claude-orchestrator-events audience"
[[ "$(yq '.spec.containers[] | select(.name == "runner") | .volumeMounts[] | select(.name == "claude-orchestrator-events") | [.mountPath, .readOnly] | join(" ")' "${pod}")" == "/var/run/secrets/claude-orchestrator-events true" ]] ||
    fail "orchestratorEvents on: the runner doesn't mount the token read only at /var/run/secrets/claude-orchestrator-events"
# Its own audience, never the session store's, so a general runner's token can't use the sessions
[[ "$(yq '.orchestratorEvents.audience' "${CHART}/values.yaml")" != "$(yq '.sessionStore.audience' "${CHART}/values.yaml")" ]] ||
    fail "orchestratorEvents and sessionStore have the same audience"
[[ "$(yq '.orchestratorEvents.audience' "${CHART}/values.yaml")" == \
    "$(yq '.config.eventsAudience' "${ROOT_DIR}/local-cluster/apps/claude-orchestrator/chart/values.yaml")" ]] ||
    fail "orchestratorEvents.audience isn't the orchestrator chart's config.eventsAudience"

# runner.priorityClass, issue #152: off by default, then no PriorityClass and no priorityClassName. With create on, as
# for the cd-* scale sets, the chart renders its own PriorityClass, arc-runner-<namespace>-<release>, above the default
# and with preemptionPolicy Never, so its pods go first in the scheduler's queue but never evict a running job, and the
# runner pod uses it. With only name set, the runner pod uses that class and the chart renders none
[[ "$(yq '[select(.kind == "PriorityClass")] | length' "${work}/wrapper-off.yaml" | sort -u | tail -1)" == "0" ]] ||
    fail "priorityClass off: the chart renders a PriorityClass"
[[ "$(yq '.spec.priorityClassName // ""' "${work}/pod-off.yaml")" == "" ]] ||
    fail "priorityClass off: the runner pod has a priorityClassName"
cat > "${work}/priority.yaml" <<'VALUES'
runner:
  priorityClass:
    create: true
VALUES
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/buildkit.yaml" -f "${work}/priority.yaml"
rendered="${work}/wrapper-priority.yaml"
helm template cd "${CHART}" --namespace cd-example -f "${work}/base.yaml" -f "${work}/buildkit.yaml" \
    -f "${work}/priority.yaml" > "${rendered}"
echo "--- priorityClass on: the wrapper chart"
kubeconform_check "${rendered}"
yq 'select(.kind == "HelmRelease") | .spec.values' "${rendered}" > "${work}/upstream-values-priority.yaml"
helm template example-upstream "${work}/upstream/${upstream_chart}" --namespace cd-example \
    --kube-version "${KUBERNETES_VERSION}" -f "${work}/upstream-values-priority.yaml" > "${work}/upstream-priority.yaml"
yq 'select(.kind == "AutoscalingRunnerSet") | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "runner"}, "spec": .spec.template.spec}' \
    "${work}/upstream-priority.yaml" > "${work}/pod-priority.yaml"
echo "--- priorityClass on: the runner pod"
kubeconform_check "${work}/upstream-priority.yaml" "${work}/pod-priority.yaml"
[[ "$(yq 'select(.kind == "PriorityClass") | [.metadata.name, .value, .preemptionPolicy, .globalDefault] | join(" ")' "${rendered}")" == "arc-runner-cd-example-cd 1000 Never false" ]] ||
    fail "priorityClass on: the PriorityClass isn't arc-runner-cd-example-cd, value 1000, preemptionPolicy Never, not the global default"
[[ "$(yq '.spec.priorityClassName' "${work}/pod-priority.yaml")" == "arc-runner-cd-example-cd" ]] ||
    fail "priorityClass on: the runner pod doesn't use the chart's PriorityClass"
[[ "$(helm template cd "${CHART}" --namespace cd-example -f "${work}/base.yaml" -f "${work}/priority.yaml" \
        --set containerMode.type=kubernetes | yq 'select(.kind == "ConfigMap" and .metadata.name == "arc-container-hook-template") | .data."pod-template.yaml"' |
        yq '.spec.priorityClassName')" == "arc-runner-cd-example-cd" ]] ||
    fail "priorityClass on: kubernetes mode's job pods don't use the chart's PriorityClass"
rendered="${work}/wrapper-priority-name.yaml"
helm template cd "${CHART}" --namespace cd-example -f "${work}/base.yaml" \
    --set runner.priorityClass.name=existing-class > "${rendered}"
[[ "$(yq '[select(.kind == "PriorityClass")] | length' "${rendered}" | sort -u | tail -1)" == "0" ]] ||
    fail "priorityClass name only: the chart renders a PriorityClass"
[[ "$(yq 'select(.kind == "HelmRelease") | .spec.values.template.spec.priorityClassName' "${rendered}")" == "existing-class" ]] ||
    fail "priorityClass name only: the runner pod doesn't use the named class"

# runner.hostAliases, issue #158: none by default. Set, as aws-eks-voters sets it for the kind cluster's Claude runners so
# they reach the ingress domain, the runner pod, and kubernetes mode's job pods, get the pod spec's hostAliases
[[ "$(yq '.spec.hostAliases // [] | length' "${work}/pod-off.yaml")" == "0" ]] ||
    fail "hostAliases off: the runner pod has hostAliases"
cat > "${work}/host-aliases.yaml" <<'VALUES'
runner:
  hostAliases:
    - ip: 10.96.244.79
      hostnames:
        - grafana.kubernetes.local.internal
        - vault.kubernetes.local.internal
VALUES
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/host-aliases.yaml"
rendered="${work}/wrapper-host-aliases.yaml"
helm template claude "${CHART}" --namespace example -f "${work}/base.yaml" -f "${work}/host-aliases.yaml" > "${rendered}"
echo "--- hostAliases on: the wrapper chart"
kubeconform_check "${rendered}"
yq 'select(.kind == "HelmRelease") | .spec.values' "${rendered}" > "${work}/upstream-values-host-aliases.yaml"
helm template example-upstream "${work}/upstream/${upstream_chart}" --namespace example \
    --kube-version "${KUBERNETES_VERSION}" -f "${work}/upstream-values-host-aliases.yaml" > "${work}/upstream-host-aliases.yaml"
yq 'select(.kind == "AutoscalingRunnerSet") | {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "runner"}, "spec": .spec.template.spec}' \
    "${work}/upstream-host-aliases.yaml" > "${work}/pod-host-aliases.yaml"
echo "--- hostAliases on: the runner pod"
kubeconform_check "${work}/upstream-host-aliases.yaml" "${work}/pod-host-aliases.yaml"
[[ "$(yq '.spec.hostAliases | map(.ip + "=" + (.hostnames | join(","))) | join(" ")' "${work}/pod-host-aliases.yaml")" == "10.96.244.79=grafana.kubernetes.local.internal,vault.kubernetes.local.internal" ]] ||
    fail "hostAliases on: the runner pod's hostAliases aren't the values', $(yq -o=json -I=0 '.spec.hostAliases' "${work}/pod-host-aliases.yaml")"
[[ "$(helm template claude "${CHART}" --namespace example -f "${work}/base.yaml" -f "${work}/host-aliases.yaml" \
        --set containerMode.type=kubernetes | yq 'select(.kind == "ConfigMap" and .metadata.name == "arc-container-hook-template") | .data."pod-template.yaml"' |
        yq '.spec.hostAliases | map(.ip + "=" + (.hostnames | join(","))) | join(" ")')" == "10.96.244.79=grafana.kubernetes.local.internal,vault.kubernetes.local.internal" ]] ||
    fail "hostAliases on: kubernetes mode's job pods don't get the hostAliases"
[[ "$(helm template claude "${CHART}" --namespace example -f "${work}/base.yaml" \
        --set containerMode.type=kubernetes | yq 'select(.kind == "ConfigMap" and .metadata.name == "arc-container-hook-template") | .data."pod-template.yaml"' |
        yq '.spec.hostAliases // [] | length')" == "0" ]] ||
    fail "hostAliases off: kubernetes mode's job pods have hostAliases"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "arc-runners chart checks passed"
