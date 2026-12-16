#!/usr/bin/env bash

# Checks the Claude monitor, images/claude-monitor, and its chart, local-cluster/apps/claude-monitor/chart:
# - the Go code: gofmt, go vet, and the tests with the race detector
# - the image: hadolint on the Dockerfile, the pinned kubectl and flux downloads and their checksums exist for both
#   platforms, linux/amd64 and linux/arm64, and the pinned Claude Code CLI version is on npm. The CI runners have no
#   Docker daemon to build the image, the CD workflow builds it on pull requests
# - the version, images/claude-monitor/VERSION: x.y.z, the chart's image.tag, and, given a base commit, raised when
#   what goes into the image changes, anything in images/claude-monitor except the Makefile, VERSION and Markdown
# - the chart: helm lint, helm template with the defaults and with every option, validated with kubeconform, the image
#   with and without a corporate registry or mirror, and the configuration it renders loaded by the monitor itself,
#   claude-monitor -check, so a chart default the monitor rejects fails here, not in the cluster
# Needs go, helm and yq, installs hadolint and kubeconform with bin/ci-tools.sh.
# Usage: bin/ci-claude-monitor.sh [<base commit> [<head commit>]]
# Version: 1.0

set -euo pipefail

BASE="${1:-}"
HEAD="${2:-HEAD}"

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
IMAGE_DIR="${ROOT_DIR}/images/claude-monitor"
CHART="${ROOT_DIR}/local-cluster/apps/claude-monitor/chart"
KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.37.0}"

"${ROOT_DIR}/bin/ci-tools.sh" hadolint kubeconform
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

echo "--- go"
cd "${IMAGE_DIR}"
unformatted="$(gofmt -l .)"
[[ -z "${unformatted}" ]] || fail "not gofmt formatted: ${unformatted}"
go vet ./...
go test -race -count=1 ./...
go build -o "${work}/claude-monitor" .

echo "--- hadolint"
hadolint --failure-threshold warning Dockerfile

echo "--- the image's pinned downloads"
function arg() {
    sed -n "s/^ARG $1=//p" Dockerfile | head -1
}
kubectl_version="$(arg KUBECTL_VERSION)"
flux_version="$(arg FLUX_VERSION)"
claude_code_version="$(arg CLAUDE_CODE_VERSION)"
if [[ -z "${kubectl_version}" || -z "${flux_version}" || -z "${claude_code_version}" ]]; then
    fail "the Dockerfile doesn't pin KUBECTL_VERSION, FLUX_VERSION and CLAUDE_CODE_VERSION"
else
    checksums="$(curl -fsSL "https://github.com/fluxcd/flux2/releases/download/v${flux_version}/flux_${flux_version}_checksums.txt")" ||
        fail "flux ${flux_version}'s checksums don't exist"
    for arch in amd64 arm64; do
        url="https://dl.k8s.io/release/v${kubectl_version}/bin/linux/${arch}/kubectl"
        if curl -fsSLI -o /dev/null "${url}" && grep -Eq '^[0-9a-f]{64}$' <<<"$(curl -fsSL "${url}.sha256")"; then
            echo "ok ${url} and its checksum"
        else
            fail "${url} or its checksum doesn't exist"
        fi
        flux="flux_${flux_version}_linux_${arch}.tar.gz"
        url="https://github.com/fluxcd/flux2/releases/download/v${flux_version}/${flux}"
        if curl -fsSLI -o /dev/null "${url}" && grep -q " ${flux}\$" <<<"${checksums}"; then
            echo "ok ${url} and its checksum"
        else
            fail "${url} or its checksum doesn't exist"
        fi
    done
    if [[ "$(npm view "@anthropic-ai/claude-code@${claude_code_version}" version 2>/dev/null)" == "${claude_code_version}" ]]; then
        echo "ok @anthropic-ai/claude-code@${claude_code_version} is on npm"
    else
        fail "@anthropic-ai/claude-code@${claude_code_version} isn't on npm"
    fi
fi

echo "--- the version"
cd "${ROOT_DIR}"
version="$(tr -d '[:space:]' < images/claude-monitor/VERSION)"
if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fail "images/claude-monitor/VERSION isn't a version, x.y.z: ${version}"
fi
chart_tag="$(yq '.image.tag' "${CHART}/values.yaml")"
[[ "${chart_tag}" == "${version}" ]] || fail "the chart's image.tag, ${chart_tag}, isn't images/claude-monitor/VERSION's ${version}"
if [[ -n "${BASE}" && ! "${BASE}" =~ ^0+$ ]] && git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
    image_changes="$(git diff --name-only "${BASE}" "${HEAD}" -- images/claude-monitor |
        grep -Ev '^images/claude-monitor/(Makefile|VERSION|.*\.md)$' || true)"
    base_version="$(git show "${BASE}:images/claude-monitor/VERSION" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ -n "${image_changes}" && -n "${base_version}" ]] &&
        [[ "${version}" == "${base_version}" || "$(printf '%s\n%s\n' "${base_version}" "${version}" | sort -V | tail -1)" != "${version}" ]]; then
        fail "the image changed, $(paste -sd, - <<<"${image_changes}"), but images/claude-monitor/VERSION, ${version}, isn't above ${base_version}, raise it"
    else
        echo "ok the version, ${version}, is raised if the image changed"
    fi
else
    echo "no base commit, not checking that the version was raised"
fi

echo "--- the chart"
cat > "${work}/base.yaml" <<'VALUES'
clusterName: test-cluster
configRepo: example/config
VALUES
cat > "${work}/full.yaml" <<'VALUES'
clusterName: test-cluster
configRepo: example/config
config:
  modes: [k8s, metrics, logs, alerts]
  interval: 1m
  maxOpenIssues: 5
  response:
    raiseDelay: 2m
    persistDelay: 10m
    clearDelay: 2m
    closeOnClear: false
  k8s:
    response:
      raiseDelay: 30s
    excludeNamespaces: [kube-node-lease]
    restartThreshold: 5
  metrics:
    url: http://vmsingle-vm.victoria-metrics.svc:8428
    response:
      persistDelay: 30m
    rules:
      - name: api-errors
        query: sum by (service) (rate(http_requests_total{code=~"5.."}[5m])) > 1
        title: "{{.service}} is returning errors"
        severity: critical
  logs:
    ignoreCollectors: true
  alerts:
    staleAfter: 12h
  triage:
    model: claude-sonnet-5-5
    maxTurns: 10
    instructions: The voters app is user facing, treat its problems as urgent
alerts:
  tokenSecretName: claude-monitor-alerts
ingress:
  enabled: true
  className: nginx
  host: claude-monitor.example.com
  tlsSecretName: claude-monitor-tls
global:
  corp:
    registry: registry.example.com
    mirrorRegistry: mirror.example.com
    imagePullSecretName: corp-pull
    proxy: "true"
    certs: "true"
VALUES
for values in base full; do
    helm lint "${CHART}" -f "${work}/${values}.yaml"
    helm template claude-monitor "${CHART}" --namespace claude-monitor -f "${work}/${values}.yaml" > "${work}/${values}-rendered.yaml"
    kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" "${work}/${values}-rendered.yaml"
    yq 'select(.kind == "ConfigMap") | .data["config.yaml"]' "${work}/${values}-rendered.yaml" > "${work}/${values}-config.yaml"
    if "${work}/claude-monitor" -check -config "${work}/${values}-config.yaml" > "${work}/${values}-effective.json"; then
        echo "ok the ${values} values' configuration loads"
    else
        fail "the monitor rejects the configuration the chart renders with the ${values} values"
    fi
done

# The effective configuration: the defaults, and the full values' overrides
function effective() {
    jq -r "$2" "${work}/$1-effective.json"
}
[[ "$(effective base '.modes | join(",")')" == "alerts" ]] || fail "the default modes aren't alerts only"
[[ "$(effective base '.response | [.raiseDelay, .persistDelay, .clearDelay, .closeOnClear] | join(",")')" == "1m0s,5m0s,1m0s,true" ]] ||
    fail "the default response settings aren't 1m, 5m, 1m and close on clear"
[[ "$(effective full '.k8s.response.raiseDelay')" == "30s" && "$(effective full '.metrics.rules | length')" == "1" ]] ||
    fail "the full values' overrides aren't in the configuration"
[[ "$(effective full '.github.privateKeyFile')" == "/etc/claude-monitor/github/private-key" ]] ||
    fail "the private key isn't read from the mounted Secret"

# The image, with and without a corporate registry or mirror
function image() {
    helm template claude-monitor "${CHART}" --namespace claude-monitor -f "${work}/base.yaml" "$@" |
        yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].image'
}
repository="$(yq '.image.repository' "${CHART}/values.yaml")"
[[ "$(image)" == "${repository}:${version}" ]] || fail "no registry: the image is $(image)"
[[ "$(image --set global.corp.mirrorRegistry=mirror.example.com/)" == "mirror.example.com/${repository}:${version}" ]] ||
    fail "with a mirror: the image isn't from the mirror"
[[ "$(image --set global.corp.mirrorRegistry=mirror.example.com --set global.corp.registry=registry.example.com)" == "registry.example.com/${repository}:${version}" ]] ||
    fail "with a registry and a mirror: the image isn't from the registry"
[[ "$(image --set imageOverride=localhost:5001/claude-monitor:dev)" == "localhost:5001/claude-monitor:dev" ]] ||
    fail "imageOverride isn't used"

# The full values: proxy, CAs, alert token and the private key only as a file
deployment="$(yq 'select(.kind == "Deployment")' "${work}/full-rendered.yaml")"
for want in HTTPS_PROXY NODE_EXTRA_CA_CERTS ALERTS_TOKEN GITHUB_APP_ID; do
    yq -e ".spec.template.spec.containers[0].env[] | select(.name == \"${want}\")" <<<"${deployment}" >/dev/null ||
        fail "the full values' Deployment has no ${want}"
done
if grep -qx 'private-key' <<<"$(yq '.spec.template.spec.containers[0].env[].valueFrom.secretKeyRef.key' <<<"${deployment}")"; then
    fail "the private key mustn't be in the environment, Claude's commands could see it"
fi
[[ "$(yq '.spec.template.spec.imagePullSecrets[0].name' <<<"${deployment}")" == "corp-pull" ]] || fail "the pull secret isn't used"
[[ "$(yq 'select(.kind == "Ingress") | .spec.rules[0].http.paths[0].path' "${work}/full-rendered.yaml")" == "/alerts" ]] ||
    fail "the ingress should only route /alerts"
if grep -qx 'secrets' <<<"$(yq 'select(.kind == "ClusterRole") | .rules[].resources[]' "${work}/base-rendered.yaml")"; then
    fail "the ClusterRole mustn't read Secrets"
fi

# Without clusterName or configRepo the chart fails
if helm template claude-monitor "${CHART}" >/dev/null 2>&1; then
    fail "the chart rendered without clusterName and configRepo"
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Claude monitor checks passed"
