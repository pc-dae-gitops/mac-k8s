#!/usr/bin/env bash

# Checks the arc-runners chart, local-cluster/apps/arc-runners/chart: helm lint, then renders it with the BuildKit sidecar
# off, the default, and on, checks the sidecar is only there when it's on, checks the upstream chart's OCIRepository URL
# with and without a CORP_MIRROR, renders the upstream gha-runner-scale-set chart with the values the wrapper passes it,
# and validates everything with kubeconform against the Kubernetes and CRD schemas. Needs helm, yq and jq, installs
# kubeconform with bin/ci-tools.sh.
# Usage: bin/ci-arc-runners-chart.sh
# Version: 1.1

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/local-cluster/apps/arc-runners/chart"
KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.37.0}"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" kubeconform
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

helm lint "${CHART}" -f "${work}/base.yaml"
helm lint "${CHART}" -f "${work}/base.yaml" -f "${work}/buildkit.yaml"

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
helm pull "${upstream_url}" --version "${upstream_version}" --untar --untardir "${work}/upstream"

for mode in off on; do
    args=(-f "${work}/base.yaml")
    if [[ "${mode}" == "on" ]]; then
        args+=(-f "${work}/buildkit.yaml")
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

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "arc-runners chart checks passed"
