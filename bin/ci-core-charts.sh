#!/usr/bin/env bash

# Checks the core addon charts, local-cluster/core/charts: helm lint and helm template for every addon chart, and that
# every chart the core HelmReleases, local-cluster/core/charts/*/release.yaml, point at exists. For the
# kubelet-csr-approver chart, issue #109, checks it renders only on a kind cluster whose kubelet serving certificates are
# signed by the cluster CA, kindCluster true and kubeletInsecureTLS false, its image with and without a mirror, that the
# node name regex and IP prefixes it gives the approver accept the kind nodes' requests and nothing else, and renders the
# upstream chart with those values. For kube-state-metrics, issues #126 and #218, checks it exports Flux's
# gotk_resource_info, with the labels the Flux readiness alerts need, for every Flux kind, and External Secrets'
# externalsecrets_resource_info, with the labels the ExternalSecretNotReady alert needs, for ExternalSecret and
# PushSecret, and that the upstream chart renders the config, its argument and the ClusterRole rules for those kinds. For Kyverno, issues #130, #134, #196 and #222, checks the upstream chart renders
# the kind cluster's controller CPU requests and the cleanup, background and reports controllers' raised memory limits.
# For kind-storage, issue #172, checks it renders only on a kind cluster, in local-path-storage, its image with and
# without a mirror, that its ConfigMap has the script and storage classes, and that its Job's name changes when they do,
# so a merge runs it again, bin/test/kind-storage-test.sh runs the script against a real API server.
# Validates everything with kubeconform against the Kubernetes and CRD schemas. Needs helm, yq and python3, installs
# kubeconform with bin/ci-tools.sh.
# Usage: bin/ci-core-charts.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHARTS="${ROOT_DIR}/local-cluster/core/charts"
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

# Every addon chart, rendered with a kind cluster's settings, the metrics extra's, and with a mirror and pull secret.
# OpenShift's own kinds have no schema, kubeconform skips them
kind_values=(--set kindCluster=true --set kubeletInsecureTLS=false --set dnsSuffix=local.example.com)
openshift_kinds=ClusterCSIDriver,SecurityContextConstraints,Route
mirror_values=(--set mirrorRegistry=mirror.example.com --set imagePullSecretName=pull-secret)
for chart_yaml in "${CHARTS}"/*/*/Chart.yaml; do
    chart="$(dirname "${chart_yaml}")"
    [[ "$(yq '.type // "application"' "${chart_yaml}")" == "library" ]] && continue
    name="${chart#"${CHARTS}/"}"
    helm dependency build "${chart}" >/dev/null || { fail "${name}: helm dependency build"; continue; }
    helm lint "${chart}" "${kind_values[@]}" >/dev/null || fail "${name}: helm lint"
    out="${work}/${name//\//-}.yaml"
    if helm template addon "${chart}" "${kind_values[@]}" > "${out}" &&
        helm template addon "${chart}" "${kind_values[@]}" "${mirror_values[@]}" >> "${out}"; then
        kubeconform_check -skip "${openshift_kinds}" "${out}" >/dev/null || fail "${name}: kubeconform"
    else
        fail "${name}: helm template"
    fi
done

# The charts the core HelmReleases point at
for release in "${CHARTS}"/*/release.yaml; do
    while read -r path; do
        [[ -f "${ROOT_DIR}/${path#./}/Chart.yaml" ]] || fail "${release#"${ROOT_DIR}/"}: chart ${path} doesn't exist"
    done < <(yq -N '.spec.chart.spec.chart' "${release}" | grep '^\./')
done

# kubelet-csr-approver, issue #109
approver="${CHARTS}/k8s/kubelet-csr-approver"
grep -q 'chart: ./local-cluster/core/charts/k8s/kubelet-csr-approver$' "${CHARTS}/k8s/release.yaml" ||
    fail "kubelet-csr-approver: no HelmRelease in local-cluster/core/charts/k8s/release.yaml"
function approver_kinds() {
    helm template addon "${approver}" "$@" | yq -N 'select(.kind) | .kind' | sort | tr '\n' ' '
}
for settings in "false false" "false true" "true true" "true false"; do
    read -r kind insecure <<<"${settings}"
    kinds="$(approver_kinds --set-string kindCluster="${kind}" --set-string kubeletInsecureTLS="${insecure}")"
    expected=""
    [[ "${kind}" == "true" && "${insecure}" == "false" ]] && expected="HelmRelease HelmRepository "
    [[ "${kinds}" == "${expected}" ]] ||
        fail "kubelet-csr-approver kindCluster=${kind} kubeletInsecureTLS=${insecure}: renders [${kinds}], expected [${expected}]"
done

function approver_release() {
    helm template addon "${approver}" "${kind_values[@]}" "$@" | yq 'select(.kind == "HelmRelease")'
}
image="$(approver_release | yq '.spec.values.image.repository')"
[[ "${image}" == "ghcr.io/postfinance/kubelet-csr-approver" ]] || fail "kubelet-csr-approver image: ${image}"
image="$(approver_release "${mirror_values[@]}" | yq '.spec.values.image.repository')"
[[ "${image}" == "mirror.example.com/postfinance/kubelet-csr-approver" ]] ||
    fail "kubelet-csr-approver image with a mirror: ${image}"

approver_release > "${work}/approver-release.yaml"
for setting in bypassDnsResolution ignoreNonSystemNode skipDenyStep; do
    [[ "$(yq ".spec.values.${setting}" "${work}/approver-release.yaml")" == "true" ]] ||
        fail "kubelet-csr-approver: ${setting} isn't true"
done

# The node name regex and IP prefixes, the approver matches a request's DNS name with Go's regexp and its IP addresses
# with the prefixes. The regex is RE2 compatible, so Python's re gives the same answer for it
yq -o json '.spec.values' "${work}/approver-release.yaml" > "${work}/approver-values.json"
python3 -I - "${work}/approver-values.json" <<'PYTHON' || fail "kubelet-csr-approver: node name regex or IP prefixes"
import ipaddress, json, re, sys

values = json.load(open(sys.argv[1]))
regex = re.compile(values["providerRegex"])
prefixes = [ipaddress.ip_network(p) for p in values["providerIpPrefixes"]]
failed = False

def check(what, got, want):
    global failed
    if got != want:
        print(f"FAIL: {what}: {got}, expected {want}", file=sys.stderr)
        failed = True

for name in ["local-control-plane", "local-control-plane2", "local-worker", "local-worker2", "kind-control-plane",
             "my-cluster-worker10"]:
    check(f"node name {name}", bool(regex.fullmatch(name) and regex.search(name)), True)
for name in ["local", "control-plane", "local-control-plane.example.com", "evil.example.com", "local-etcd",
             "-worker", "LOCAL-worker", "local-worker\nx"]:
    check(f"node name {name!r}", bool(regex.search(name)), False)

def allowed(ip):
    return any(ipaddress.ip_address(ip) in p for p in prefixes)

for ip in ["172.18.0.2", "172.18.0.7", "172.19.0.3", "fc00:f853:ccd:e793::2"]:
    check(f"IP address {ip}", allowed(ip), True)
for ip in ["10.0.0.1", "192.168.1.10", "8.8.8.8", "172.32.0.1", "127.0.0.1", "2001:db8::1", "::1"]:
    check(f"IP address {ip}", allowed(ip), False)
sys.exit(1 if failed else 0)
PYTHON

# The upstream chart, with the values the HelmRelease gives it, at the version it pins
repository="$(helm template addon "${approver}" "${kind_values[@]}" | yq 'select(.kind == "HelmRepository") | .spec.url')"
version="$(yq '.spec.chart.spec.version' "${work}/approver-release.yaml")"
yq '.spec.values' "${work}/approver-release.yaml" > "${work}/approver-upstream-values.yaml"
if helm template kubelet-csr-approver kubelet-csr-approver --repo "${repository}" --version "${version}" \
    --namespace kube-system -f "${work}/approver-upstream-values.yaml" > "${work}/approver-upstream.yaml"; then
    kubeconform_check "${work}/approver-upstream.yaml" || fail "kubelet-csr-approver upstream chart: kubeconform"
    args="$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].env' "${work}/approver-upstream.yaml")"
    for expected in 'PROVIDER_REGEX' 'PROVIDER_IP_PREFIXES' 'BYPASS_DNS_RESOLUTION'; do
        grep -q "${expected}" <<<"${args}" || fail "kubelet-csr-approver upstream chart: no ${expected} in the Deployment"
    done
else
    fail "kubelet-csr-approver: helm template of the upstream chart ${repository} ${version}"
fi

# kube-state-metrics' Flux gotk_resource_info, issue #126
ksm="${CHARTS}/k8s/kube-state-metrics"
helm template addon "${ksm}" "${kind_values[@]}" | yq 'select(.kind == "HelmRelease")' > "${work}/ksm-release.yaml"
yq '.spec.values' "${work}/ksm-release.yaml" > "${work}/ksm-values.yaml"
[[ "$(yq '.customResourceState.enabled' "${work}/ksm-values.yaml")" == "true" ]] ||
    fail "kube-state-metrics: customResourceState isn't enabled"
for kind in GitRepository OCIRepository HelmRepository HelmChart Bucket Kustomization HelmRelease Alert Provider Receiver \
    ImageRepository ImagePolicy ImageUpdateAutomation; do
    resource="$(KIND="${kind}" yq '.customResourceState.config.spec.resources[] |
        select(.groupVersionKind.kind == strenv(KIND))' "${work}/ksm-values.yaml")"
    [[ -n "${resource}" ]] || { fail "kube-state-metrics: no custom resource state for ${kind}"; continue; }
    group="$(yq '.groupVersionKind.group' <<<"${resource}")"
    [[ "${group}" == *.toolkit.fluxcd.io ]] || fail "kube-state-metrics ${kind}: group ${group}"
    [[ "$(yq '.metricNamePrefix + "_" + .metrics[0].name' <<<"${resource}")" == "gotk_resource_info" ]] ||
        fail "kube-state-metrics ${kind}: metric isn't gotk_resource_info"
    [[ "$(yq '.metrics[0].each.type' <<<"${resource}")" == "Info" ]] || fail "kube-state-metrics ${kind}: not an Info metric"
    labels="$(yq -o json -I0 '[.metrics[0].each.info.labelsFromPath, .metrics[0].labelsFromPath] | .[0] * .[1]' \
        <<<"${resource}")"
    expected='{"name":["metadata","name"],"exported_namespace":["metadata","namespace"],"ready":["status","conditions","[type=Ready]","status"],"suspended":["spec","suspend"]}'
    [[ "$(jq -cS . <<<"${labels}")" == "$(jq -cS . <<<"${expected}")" ]] ||
        fail "kube-state-metrics ${kind}: labels ${labels}, expected ${expected}"
    plural="$(KIND="${kind}" yq '.fluxResources[] | select(.kind == strenv(KIND)) | .plural' "${ksm}/values.yaml")"
    GROUP="${group}" PLURAL="${plural}" yq -e '.rbac.extraRules[] | select((.apiGroups[] == strenv(GROUP)) and
        (.resources[] == strenv(PLURAL)) and (.verbs | contains(["list", "watch"])))' "${work}/ksm-values.yaml" \
        >/dev/null 2>&1 || fail "kube-state-metrics ${kind}: no ClusterRole rule to list and watch ${plural}.${group}"
done

# kube-state-metrics' External Secrets externalsecrets_resource_info, issue #218, for the ExternalSecretNotReady alert
for kind in ExternalSecret PushSecret; do
    resource="$(KIND="${kind}" yq '.customResourceState.config.spec.resources[] |
        select(.groupVersionKind.kind == strenv(KIND))' "${work}/ksm-values.yaml")"
    [[ -n "${resource}" ]] || { fail "kube-state-metrics: no custom resource state for ${kind}"; continue; }
    group="$(yq '.groupVersionKind.group' <<<"${resource}")"
    [[ "${group}" == "external-secrets.io" ]] || fail "kube-state-metrics ${kind}: group ${group}"
    [[ "$(yq '.metricNamePrefix + "_" + .metrics[0].name' <<<"${resource}")" == "externalsecrets_resource_info" ]] ||
        fail "kube-state-metrics ${kind}: metric isn't externalsecrets_resource_info"
    [[ "$(yq '.metrics[0].each.type' <<<"${resource}")" == "Info" ]] || fail "kube-state-metrics ${kind}: not an Info metric"
    labels="$(yq -o json -I0 '[.metrics[0].each.info.labelsFromPath, .metrics[0].labelsFromPath] | .[0] * .[1]' \
        <<<"${resource}")"
    expected='{"name":["metadata","name"],"exported_namespace":["metadata","namespace"],"ready":["status","conditions","[type=Ready]","status"],"reason":["status","conditions","[type=Ready]","reason"]}'
    [[ "$(jq -cS . <<<"${labels}")" == "$(jq -cS . <<<"${expected}")" ]] ||
        fail "kube-state-metrics ${kind}: labels ${labels}, expected ${expected}"
    plural="$(KIND="${kind}" yq '.externalSecretsResources[] | select(.kind == strenv(KIND)) | .plural' "${ksm}/values.yaml")"
    GROUP="${group}" PLURAL="${plural}" yq -e '.rbac.extraRules[] | select((.apiGroups[] == strenv(GROUP)) and
        (.resources[] == strenv(PLURAL)) and (.verbs | contains(["list", "watch"])))' "${work}/ksm-values.yaml" \
        >/dev/null 2>&1 || fail "kube-state-metrics ${kind}: no ClusterRole rule to list and watch ${plural}.${group}"
done

# The upstream chart, with the values the HelmRelease gives it, at the version it pins
repository="$(helm template addon "${ksm}" "${kind_values[@]}" | yq 'select(.kind == "HelmRepository") | .spec.url')"
version="$(yq '.spec.chart.spec.version' "${work}/ksm-release.yaml")"
if helm template kube-state-metrics kube-state-metrics --repo "${repository}" --version "${version}" \
    --namespace kube-system -f "${work}/ksm-values.yaml" > "${work}/ksm-upstream.yaml"; then
    kubeconform_check "${work}/ksm-upstream.yaml" || fail "kube-state-metrics upstream chart: kubeconform"
    args="$(yq 'select(.kind == "Deployment") | .spec.template.spec.containers[0].args[]' "${work}/ksm-upstream.yaml")"
    grep -q '^--custom-resource-state-config-file=' <<<"${args}" ||
        fail "kube-state-metrics upstream chart: no --custom-resource-state-config-file argument"
    yq 'select(.kind == "ConfigMap") | .data["config.yaml"]' "${work}/ksm-upstream.yaml" > "${work}/ksm-crs.yaml"
    [[ "$(yq '[.spec.resources[] | select(.metricNamePrefix == "gotk")] | length' "${work}/ksm-crs.yaml")" -eq \
        "$(yq '.fluxResources | length' "${ksm}/values.yaml")" ]] ||
        fail "kube-state-metrics upstream chart: the ConfigMap doesn't hold a resource for every Flux kind"
    [[ "$(yq '[.spec.resources[] | select(.metricNamePrefix == "externalsecrets")] | length' "${work}/ksm-crs.yaml")" -eq \
        "$(yq '.externalSecretsResources | length' "${ksm}/values.yaml")" ]] ||
        fail "kube-state-metrics upstream chart: the ConfigMap doesn't hold a resource for every External Secrets kind"
    yq -e 'select(.kind == "ClusterRole") | .rules[] | select(.apiGroups[] == "external-secrets.io") |
        select(.resources[] == "pushsecrets")' "${work}/ksm-upstream.yaml" >/dev/null 2>&1 ||
        fail "kube-state-metrics upstream chart: no External Secrets ClusterRole rule"
    yq -e 'select(.kind == "ClusterRole") | .rules[] | select(.apiGroups[] == "kustomize.toolkit.fluxcd.io")' \
        "${work}/ksm-upstream.yaml" >/dev/null 2>&1 || fail "kube-state-metrics upstream chart: no Flux ClusterRole rule"
else
    fail "kube-state-metrics: helm template of the upstream chart ${repository} ${version}"
fi

# Kyverno's controller resources on a kind cluster, issues #130, #134, #196 and #222: the cleanup, background and reports
# controllers' memory limits are raised above their peaks, their memory requests aren't, and nothing is overridden
# elsewhere
kyverno="${CHARTS}/common/kyverno"
function kyverno_values() {
    helm template addon "${kyverno}" "$@" | yq 'select(.kind == "HelmRelease") | .spec.values'
}
kyverno_values "${kind_values[@]}" > "${work}/kyverno-values.yaml"
repository="$(helm template addon "${kyverno}" "${kind_values[@]}" | yq 'select(.kind == "HelmRepository") | .spec.url')"
version="$(helm template addon "${kyverno}" "${kind_values[@]}" | yq 'select(.kind == "HelmRelease") | .spec.chart.spec.version')"
if helm template kyverno kyverno --repo "${repository}" --version "${version}" --namespace kyverno \
    -f "${work}/kyverno-values.yaml" > "${work}/kyverno-upstream.yaml"; then
    # Only the Deployments, the controllers' resources, there's no schema for the CustomResourceDefinition kind
    yq 'select(.kind == "Deployment")' "${work}/kyverno-upstream.yaml" > "${work}/kyverno-deployments.yaml"
    kubeconform_check "${work}/kyverno-deployments.yaml" >/dev/null || fail "kyverno upstream chart: kubeconform"
    function kyverno_resource() {
        DEPLOY="kyverno-$1" yq "select(.kind == \"Deployment\" and .metadata.name == strenv(DEPLOY)) |
            .spec.template.spec.containers[0].resources.$2" "${work}/kyverno-upstream.yaml"
    }
    for expected in "cleanup-controller limits.memory 192Mi" "cleanup-controller requests.memory 64Mi" \
        "cleanup-controller requests.cpu 25m" "background-controller limits.memory 256Mi" \
        "background-controller requests.memory 64Mi" "reports-controller limits.memory 256Mi" \
        "reports-controller requests.memory 64Mi" "reports-controller requests.cpu 25m" \
        "admission-controller requests.cpu 25m"; do
        read -r deploy field want <<<"${expected}"
        got="$(kyverno_resource "${deploy}" "${field}")"
        [[ "${got}" == "${want}" ]] || fail "kyverno ${deploy} ${field}: ${got}, expected ${want}"
    done
else
    fail "kyverno: helm template of the upstream chart ${repository} ${version}"
fi
[[ "$(kyverno_values --set kindCluster=false | yq '[.cleanupController, .backgroundController, .reportsController] | map(select(. != null)) | length')" == "0" ]] ||
    fail "kyverno: controller resources are overridden on a cluster that isn't kind"

# kind-storage, issue #172
storage="${CHARTS}/k8s/kind-storage"
grep -q 'chart: ./local-cluster/core/charts/k8s/kind-storage$' "${CHARTS}/k8s/release.yaml" ||
    fail "kind-storage: no HelmRelease in local-cluster/core/charts/k8s/release.yaml"
[[ "$(yq -N 'select(.metadata.name == "kind-storage") | (.spec.install.disableWaitForJobs, .spec.upgrade.disableWaitForJobs)' \
    "${CHARTS}/k8s/release.yaml" | tr '\n' ' ')" == "true true " ]] || fail "kind-storage: the HelmRelease waits for its Job, which can hold up core-k8s"
[[ -z "$(helm template addon "${storage}" --set kindCluster=false)" ]] || fail "kind-storage renders on a cluster that isn't kind"
helm template addon "${storage}" "${kind_values[@]}" > "${work}/kind-storage.yaml"
kinds="$(yq -N 'select(.kind) | .kind' "${work}/kind-storage.yaml" | sort | tr '\n' ' ')"
[[ "${kinds}" == "ClusterRole ClusterRoleBinding ConfigMap CronJob Job Role RoleBinding ServiceAccount " ]] ||
    fail "kind-storage: renders [${kinds}]"
[[ "$(yq -N 'select(.metadata.namespace) | .metadata.namespace' "${work}/kind-storage.yaml" | sort -u)" == "local-path-storage" ]] ||
    fail "kind-storage: not everything is in local-path-storage"
for key in kind-storage.sh storageclasses.yaml; do
    diff <(KEY="${key}" yq 'select(.kind == "ConfigMap") | .data[strenv(KEY)]' "${work}/kind-storage.yaml") "${storage}/files/${key}" >/dev/null ||
        fail "kind-storage: the ConfigMap's ${key} isn't files/${key}"
done
images="$(yq -N '.. | select(has("image")) | .image' "${work}/kind-storage.yaml" | sort -u)"
[[ "${images}" == "docker.io/$(yq '.image.repository' "${storage}/values.yaml"):$(yq '.image.tag' "${storage}/values.yaml")" ]] ||
    fail "kind-storage images: ${images}"
images="$(helm template addon "${storage}" "${kind_values[@]}" "${mirror_values[@]}" | yq -N '.. | select(has("image")) | .image' | sort -u)"
[[ "${images}" == mirror.example.com/alpine/k8s:* ]] || fail "kind-storage images with a mirror: ${images}"
job="$(yq -N 'select(.kind == "Job") | .metadata.name' "${work}/kind-storage.yaml")"
cp -R "${storage}" "${work}/kind-storage-changed"
echo "# changed" >> "${work}/kind-storage-changed/files/storageclasses.yaml"
changed="$(helm template addon "${work}/kind-storage-changed" "${kind_values[@]}" | yq -N 'select(.kind == "Job") | .metadata.name')"
[[ "${job}" == kind-storage-* && "${changed}" == kind-storage-* && "${job}" != "${changed}" ]] ||
    fail "kind-storage: the Job's name, ${job}, doesn't change when the storage classes do, ${changed}"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "core addon chart checks passed"
