#!/usr/bin/env bash

# Checks the Claude monitor, images/claude-monitor, and its chart, local-cluster/apps/claude-monitor/chart:
# - the Go code: gofmt, go vet, and the tests with the race detector
# - the image: hadolint on the Dockerfile, and its pinned alpine base, the same in the Makefile, is on Docker Hub. The
#   CI runners have no Docker daemon to build the image, the CD workflow builds it on pull requests
# - the version, images/claude-monitor/VERSION: x.y.z, the chart's image.tag, and, given a base commit, raised when
#   what goes into the image changes, anything in images/claude-monitor except the Makefile, VERSION and Markdown
# - the chart: helm lint, helm template with the defaults and with every option, validated with kubeconform, the image
#   with and without a corporate registry or mirror, and the configuration it renders loaded by the monitor itself,
#   claude-monitor -check, so a chart default the monitor rejects fails here, not in the cluster, and the RBAC only
#   for the k8s mode
# - the webhook: runs the monitor against a stub GitHub API, posts an Alertmanager notification firing, again, and
#   resolved, and checks it raised one issue, commented on it and closed it, see bin/test/claude-monitor-webhook-test.sh
# Needs go, helm, yq, jq, curl and openssl, installs hadolint and kubeconform with bin/ci-tools.sh.
# Usage: bin/ci-claude-monitor.sh [<base commit> [<head commit>]]
# Version: 2.0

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

echo "--- the image's base"
# The Dockerfile's and the Makefile's base image are the same pinned tag, and it exists on Docker Hub
base_image="$(sed -n 's/^ARG BASE_IMAGE=//p' Dockerfile | head -1)"
if ! grep -q "BASE_IMAGE  ?= .*,${base_image})" Makefile; then
    fail "the Makefile's BASE_IMAGE isn't the Dockerfile's, ${base_image}"
fi
if [[ "${base_image}" =~ ^alpine:([0-9]+\.[0-9]+)$ ]] &&
    curl -fsSL -o /dev/null "https://hub.docker.com/v2/repositories/library/alpine/tags/${BASH_REMATCH[1]}"; then
    echo "ok ${base_image} is on Docker Hub"
else
    fail "the base image, ${base_image}, isn't a pinned alpine:x.y on Docker Hub"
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
  modes: [alerts, k8s]
  repositories: [example/app]
  maxOpenIssues: 5
  onResolved: comment
  routes:
    critical:
      labels: [needs-human, urgent]
      assignees: [oncall]
    info:
      raise: true
      agent: false
  k8s:
    interval: 1m
    for: 2m
    keepFiringFor: 10m
    repeatInterval: 1h
    excludeNamespaces: [kube-node-lease]
    restartThreshold: 5
  watchdog:
    timeout: 30m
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
[[ "$(effective base '[.routes.critical.agent, .routes.warning.agent, .routes.info.raise, .onResolved] | join(",")')" == "true,true,false,close" ]] ||
    fail "the default routes aren't critical and warning to the agent, info not raised, and close on resolve"
[[ "$(effective base '.watchdog.timeout')" == "0s" ]] || fail "the watchdog should be off by default"
[[ "$(effective full '[.k8s.for, .k8s.repeatInterval, .routes.critical.assignees[0], .watchdog.timeout] | join(",")')" == "2m0s,1h0m0s,oncall,30m0s" ]] ||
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
for want in HTTPS_PROXY ALERTS_TOKEN GITHUB_APP_ID; do
    yq -e ".spec.template.spec.containers[0].env[] | select(.name == \"${want}\")" <<<"${deployment}" >/dev/null ||
        fail "the full values' Deployment has no ${want}"
done
yq -e '.spec.template.spec.containers[0].volumeMounts[] | select(.mountPath == "/etc/ssl/certs/custom-ca.crt")' <<<"${deployment}" >/dev/null ||
    fail "the full values' Deployment doesn't mount the custom CAs"
if grep -qx 'private-key' <<<"$(yq '.spec.template.spec.containers[0].env[].valueFrom.secretKeyRef.key' <<<"${deployment}")"; then
    fail "the private key mustn't be in the environment"
fi
[[ "$(yq '.spec.template.spec.imagePullSecrets[0].name' <<<"${deployment}")" == "corp-pull" ]] || fail "the pull secret isn't used"
[[ "$(yq 'select(.kind == "Ingress") | .spec.rules[0].http.paths[0].path' "${work}/full-rendered.yaml")" == "/alerts" ]] ||
    fail "the ingress should only route /alerts"

# RBAC only for the k8s mode, read-only, without Secrets
if grep -q '^kind: ClusterRole' "${work}/base-rendered.yaml"; then
    fail "the alerts mode alone needs no ClusterRole"
fi
[[ "$(yq 'select(.kind == "Deployment") | .spec.template.spec.automountServiceAccountToken' "${work}/base-rendered.yaml")" == "false" ]] ||
    fail "the alerts mode alone shouldn't mount a ServiceAccount token"
[[ "$(yq '.spec.template.spec.automountServiceAccountToken' <<<"${deployment}")" == "true" ]] ||
    fail "the k8s mode needs its ServiceAccount token"
role="$(yq 'select(.kind == "ClusterRole")' "${work}/full-rendered.yaml")"
[[ -n "${role}" ]] || fail "the k8s mode has no ClusterRole"
if grep -qx 'secrets' <<<"$(yq '.rules[].resources[]' <<<"${role}")"; then
    fail "the ClusterRole mustn't read Secrets"
fi
if [[ "$(yq '[.rules[].verbs[]] | unique | join(",")' <<<"${role}")" != "get,list" ]]; then
    fail "the ClusterRole should only get and list"
fi

# Without clusterName or configRepo the chart fails
if helm template claude-monitor "${CHART}" >/dev/null 2>&1; then
    fail "the chart rendered without clusterName and configRepo"
fi

echo "--- the webhook, end to end"
if "${ROOT_DIR}/bin/test/claude-monitor-webhook-test.sh" "${work}/claude-monitor"; then
    echo "ok the webhook raised, commented on and closed one issue"
else
    fail "the webhook's end to end test failed"
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "Claude monitor checks passed"
