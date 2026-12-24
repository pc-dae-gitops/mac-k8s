#!/usr/bin/env bash

# Checks the app HelmReleases' disableWait and the Flux controllers' concurrency, issue #91: an EKS cluster's 10
# arc-runners wrapper releases, upgrading at once, held all of helm-controller's 10 workers waiting for the HelmReleases
# they deploy, which then never reconciled.
# - builds the apps ResourceSet, local-cluster/resourcesets/apps.yaml, with sample releases, renders each release's
#   HelmRelease template, local-cluster/templates/helm-release, helm-release-oci and helm-release-helm, with its release
#   Kustomization's postBuild substitutions, as Flux does, and checks install.disableWait and upgrade.disableWait are
#   true for the arc-runners wrapper chart and false for other charts, unless the release sets disableWait, and that
#   they are booleans, validated with kubeconform against the HelmRelease CRD's schema
# - checks the ResourceSet fails for a disableWait that isn't true or false
# - checks the Kustomizations the ResourceSet makes for each kind of app, issue #122: app-<app> for a sourcePath, or at
#   apps/<app> for an app with neither releases nor infra, and none for an app made only of releases or only of infra
# - checks the FluxInstance, resources/flux-instance.yaml, is size large, 20 concurrent reconciles per controller
# Needs kubectl, flux, yq and jq, installs kubeconform, flux-operator and shellcheck with bin/ci-tools.sh.
# Usage: bin/ci-helm-release-wait.sh
# Version: 1.1

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" kubeconform flux-operator shellcheck
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

echo "--- shellcheck"
shellcheck "${ROOT_DIR}/bin/ci-helm-release-wait.sh" || fail "shellcheck bin/ci-helm-release-wait.sh"

echo "--- Build the apps ResourceSet"
# <release> <expected disableWait>, the releases below
expected="wrapper true
wrapper-slash true
wrapper-waits false
other false
other-no-wait true
oci-chart false
helm-chart false"
cat >"${work}/inputs.yaml" <<'EOF'
- apps:
    - name: runners
      namespace: runners
      releases:
        - name: wrapper
          chart: ./local-cluster/apps/arc-runners/chart
        - name: wrapper-slash
          chart: local-cluster/apps/arc-runners/chart/
        - name: wrapper-waits
          chart: ./local-cluster/apps/arc-runners/chart
          disableWait: false
    - name: others
      namespace: others
      releases:
        - name: other
          chart: ./charts/other
        - name: other-no-wait
          chart: ./charts/other
          disableWait: true
        - name: oci-chart
          chart: example
          chartSource:
            type: oci
            url: oci://registry.example.com/charts
            version: "1.0.0"
        - name: helm-chart
          chart: example
          chartSource:
            type: helm
            url: https://charts.example.com
            version: "1.0.0"
EOF
flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/inputs.yaml" \
    >"${work}/build.yaml" || fail "flux-operator build local-cluster/resourcesets/apps.yaml"

echo "--- Render each release's HelmRelease"
: >"${work}/helmreleases.yaml"
while read -r release want; do
    ks="$(RELEASE="${release}" yq -o=json -I=0 \
        'select(.kind == "Kustomization" and .metadata.name == "release-" + strenv(RELEASE))' "${work}/build.yaml")"
    if [[ -z "${ks}" ]]; then
        fail "${release}: the ResourceSet has no release-${release} Kustomization"
        continue
    fi
    got="$(jq -r '.spec.postBuild.substitute.releaseDisableWait' <<<"${ks}")"
    [[ "${got}" == "${want}" ]] || fail "${release}: releaseDisableWait is ${got}, expected ${want}"
    # The release Kustomization's substitutions, and the cluster-config and app-vars ones its templates use
    env_args=(nameSpace=example appName=example)
    while IFS= read -r pair; do
        env_args+=("${pair}")
    done < <(jq -r '.spec.postBuild.substitute | to_entries[] | "\(.key)=\(.value)"' <<<"${ks}")
    path="${ROOT_DIR}/$(jq -r '.spec.path' <<<"${ks}")"
    if ! kubectl kustomize "${path}" >"${work}/template.yaml"; then
        fail "${release}: kustomize build ${path}"
        continue
    fi
    hr="$(env -i PATH="${PATH}" "${env_args[@]}" flux envsubst <"${work}/template.yaml" | yq 'select(.kind == "HelmRelease")')"
    for action in install upgrade; do
        value="$(ACTION="${action}" yq '.spec[strenv(ACTION)].disableWait | (tag + " " + (. | tostring))' <<<"${hr}")"
        [[ "${value}" == "!!bool ${want}" ]] ||
            fail "${release}: the HelmRelease's ${action}.disableWait is ${value}, expected the boolean ${want}"
    done
    {
        echo "---"
        echo "${hr}"
    } >>"${work}/helmreleases.yaml"
done <<<"${expected}"
kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" "${work}/helmreleases.yaml" ||
    fail "kubeconform the HelmReleases"

echo "--- A disableWait that isn't true or false"
cat >"${work}/invalid.yaml" <<'EOF'
- apps:
    - name: invalid
      namespace: invalid
      releases:
        - name: invalid
          chart: ./charts/invalid
          disableWait: sometimes
EOF
if flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/invalid.yaml" \
    >"${work}/invalid-build.yaml" 2>"${work}/invalid-error.txt"; then
    fail "the ResourceSet accepted disableWait: sometimes"
elif ! grep -q "disableWait must be true or false" "${work}/invalid-error.txt"; then
    fail "the ResourceSet failed for disableWait: sometimes, but not with its own message: $(cat "${work}/invalid-error.txt")"
fi

echo "--- Each kind of app's Kustomizations"
cat >"${work}/kinds.yaml" <<'EOF'
- apps:
    - name: infra-only
      namespace: infra-only
      source:
        sourceGitHubRepo: infra-repo
      infra:
        path: infra/flux
    - name: infra-path
      namespace: infra-path
      source:
        sourcePath: deploy/eks
      infra:
        path: infra/aws/flux
    - name: releases-only
      namespace: releases-only
      releases:
        - name: chart-release
          chart: ./charts/chart
    - name: releases-path
      namespace: releases-path
      source:
        sourcePath: ./deploy
      releases:
        - name: path-release
          chart: ./charts/chart
    - name: manifests
      namespace: manifests
EOF
# <app> <its Kustomizations, sorted, as namespace/name> [<app-<app>'s path, when it has one>]
expected_ks="infra-only flux-system/infra-only-infra,flux-system/infra-only-infra-source,flux-system/namespace-infra-only,infra-only/app-source-infra-only
infra-path flux-system/infra-path-infra,flux-system/infra-path-infra-source,flux-system/namespace-infra-path,infra-path/app-infra-path,infra-path/app-source-infra-path ./deploy/eks
releases-only flux-system/namespace-releases-only,releases-only/app-source-releases-only,releases-only/release-chart-release
releases-path flux-system/namespace-releases-path,releases-path/app-releases-path,releases-path/app-source-releases-path,releases-path/release-path-release ./deploy
manifests flux-system/namespace-manifests,manifests/app-manifests,manifests/app-source-manifests ./apps/manifests"
if flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/kinds.yaml" \
    >"${work}/kinds-build.yaml"; then
    while read -r app want_ks want_path; do
        # The app's Kustomizations: those in its namespace, and its namespace and infra ones in flux-system
        got_ks="$(APP="${app}" yq --no-doc 'select(.kind == "Kustomization") |
            select(.metadata.namespace == strenv(APP) or
                (.metadata.name | test("^(namespace-" + strenv(APP) + "|" + strenv(APP) + "-infra(-source)?)$")))
            | .metadata.namespace + "/" + .metadata.name' "${work}/kinds-build.yaml" | sort | paste -sd, -)"
        [[ "${got_ks}" == "${want_ks}" ]] || fail "${app}: the Kustomizations are ${got_ks}, expected ${want_ks}"
        got_path="$(APP="${app}" yq --no-doc 'select(.kind == "Kustomization" and .metadata.name == "app-" + strenv(APP)) | .spec.path' \
            "${work}/kinds-build.yaml")"
        [[ "${got_path}" == "${want_path:-}" ]] || fail "${app}: app-${app}'s path is ${got_path:-none}, expected ${want_path:-none}"
        # app-<app>'s commit status Provider, in the app's namespace, only when it has app-<app>
        got_provider="$(APP="${app}" yq --no-doc 'select(.kind == "Provider" and .metadata.namespace == strenv(APP)) | .metadata.name' \
            "${work}/kinds-build.yaml")"
        want_provider=""
        [[ -z "${want_path:-}" ]] || want_provider="${app}-source-status"
        [[ "${got_provider}" == "${want_provider}" ]] ||
            fail "${app}: the commit status Provider in ${app} is ${got_provider:-none}, expected ${want_provider:-none}"
    done <<<"${expected_ks}"
else
    fail "flux-operator build local-cluster/resourcesets/apps.yaml with each kind of app"
fi

echo "--- The FluxInstance's size"
size="$(yq '.spec.cluster.size' "${ROOT_DIR}/resources/flux-instance.yaml")"
[[ "${size}" == "large" ]] || fail "resources/flux-instance.yaml is size ${size}, expected large, 20 concurrent reconciles"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All HelmRelease wait checks passed"
