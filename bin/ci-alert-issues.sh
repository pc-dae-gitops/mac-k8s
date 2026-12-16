#!/usr/bin/env bash

# Checks the alert to issue pieces, see alerts/README.md:
# - tests .github/actions/alert-issues/alert_issues.py against a stub GitHub API, and on the Grafana payloads in its
#   testdata, which Grafana's alerting library rendered from the contact point in pc-dae/observability's grafana chart
# - validates the Flux Provider and Alert, alerts/flux, with kubeconform against the Flux CRD schemas, after
#   substituting the cluster-config variables, and checks the Provider's address comes from cluster-config
# - lints the configuration repositories' alerts workflow, alerts/config-repo-workflow.yaml, with actionlint, and checks
#   it accepts Grafana's, Alertmanager's and Flux's events, and matches the example in alert-issues.yaml
# - checks the alert workflows run on self-hosted runners, not GitHub-hosted ones
# Needs Python 3, installs kubeconform and actionlint with bin/ci-tools.sh.
# Usage: bin/ci-alert-issues.sh
# Version: 1.4

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" kubeconform actionlint shellcheck
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

echo "--- Test alert_issues.py"
python3 -I "${ROOT_DIR}/.github/actions/alert-issues/test_alert_issues.py" || fail "alert_issues.py tests"

echo "--- kubeconform the Flux Provider and Alert"
# Flux's postBuild substitutes these from the cluster's cluster-config ConfigMap, e.g. pc-dae-gitops/aws-eks-voters'.
# The ${...} are Flux's variables, not the shell's
mkdir -p "${work}/flux"
# shellcheck disable=SC2016
{
    sed -e 's/\${GitHubServer}/github.com/g' -e 's/\${GitHubOrg}/example-org/g' -e 's/\${GitHubRepo}/example-repo/g' \
        -e 's/\${clusterName}/example-cluster/g' "${ROOT_DIR}/alerts/flux/provider.yaml" >"${work}/flux/provider.yaml"
    if grep -n '\${' "${work}/flux/provider.yaml"; then
        fail "alerts/flux/provider.yaml uses a variable that isn't in cluster-config"
    fi
}
kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" \
    "${work}/flux" || fail "kubeconform alerts/flux"
address="$(yq 'select(.kind == "Provider") | .spec.address' "${ROOT_DIR}/alerts/flux/provider.yaml")"
[[ "${address}" == "https://\${GitHubServer}/\${GitHubOrg}/\${GitHubRepo}" ]] ||
    fail "the Flux Provider's address is ${address}, not the cluster's configuration repository from cluster-config"

echo "--- actionlint the configuration repositories' alerts workflow"
# actionlint only lints files in a .github/workflows directory
mkdir -p "${work}/repo/.github/workflows"
cp "${ROOT_DIR}/alerts/config-repo-workflow.yaml" "${work}/repo/.github/workflows/alerts.yaml"
(cd "${work}/repo" && git init -q && actionlint) || fail "actionlint alerts/config-repo-workflow.yaml"
condition="$(yq '.jobs.alert-issues.if' "${ROOT_DIR}/alerts/config-repo-workflow.yaml")"
for accepted in "github.event.action == 'grafana-alert'" "github.event.action == 'alertmanager-alert'" \
    "contains(github.event.action, '/')"; do
    [[ "${condition}" == *"${accepted}"* ]] ||
        fail "alerts/config-repo-workflow.yaml doesn't accept the events matching ${accepted}"
done
grep -qF "#       if: ${condition}" "${ROOT_DIR}/.github/workflows/alert-issues.yaml" ||
    fail ".github/workflows/alert-issues.yaml's example caller doesn't match alerts/config-repo-workflow.yaml's if"

echo "--- Check the alert workflows run on self-hosted runners"
# Every workflow runs on the self-hosted runner scale sets, never on GitHub-hosted runners
for workflow in "${ROOT_DIR}/.github/workflows/alert-issues.yaml" "${ROOT_DIR}/alerts/config-repo-workflow.yaml"; do
    if grep -nE 'runs-on:.*(ubuntu|windows|macos)-' "${workflow}"; then
        fail "${workflow#"${ROOT_DIR}/"} runs on a GitHub-hosted runner"
    fi
done
runs_on="$(yq '.jobs.alert-issues.runs-on' "${ROOT_DIR}/.github/workflows/alert-issues.yaml")"
expected="\${{ inputs.runner != '' && inputs.runner || format('{0}-{1}-runners', github.repository_owner, github.event.repository.name) }}"
[[ "${runs_on}" == "${expected}" ]] ||
    fail ".github/workflows/alert-issues.yaml runs-on is ${runs_on}, not the runner input or <owner>-<repository>-runners"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "alert issue checks passed"
