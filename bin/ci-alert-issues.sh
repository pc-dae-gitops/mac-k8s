#!/usr/bin/env bash

# Checks the alert to issue pieces, see alerts/README.md:
# - renders the Grafana contact point's custom payload, alerts/grafana/contact-point.yaml, with Grafana's own alerting
#   library, alerts/payload-test, and checks it is the repository_dispatch request GitHub expects
# - tests .github/actions/alert-issues/alert_issues.py against a stub GitHub API, and on the rendered payloads
# - validates the Flux Provider and Alert, alerts/flux, with kubeconform against the Flux CRD schemas
# - lints the configuration repositories' alerts workflow, alerts/config-repo-workflow.yaml, with actionlint
# - checks the alert workflows run on self-hosted runners, not GitHub-hosted ones
# Needs Go and Python 3, installs kubeconform and actionlint with bin/ci-tools.sh.
# Usage: bin/ci-alert-issues.sh
# Version: 1.2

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

echo "--- Render the Grafana payload with Grafana's alerting library"
mkdir -p "${work}/payloads"
(cd "${ROOT_DIR}/alerts/payload-test" && PAYLOAD_OUT="${work}/payloads" go test -count=1 -v ./...) ||
    fail "alerts/payload-test"

echo "--- Test alert_issues.py"
PAYLOAD_DIR="${work}/payloads" python3 -I "${ROOT_DIR}/.github/actions/alert-issues/test_alert_issues.py" ||
    fail "alert_issues.py tests"
if [[ -z "$(ls -A "${work}/payloads")" ]]; then
    fail "no rendered payloads to test alert_issues.py on"
fi

echo "--- kubeconform the Flux Provider and Alert"
kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" \
    "${ROOT_DIR}/alerts/flux" || fail "kubeconform alerts/flux"

echo "--- actionlint the configuration repositories' alerts workflow"
# actionlint only lints files in a .github/workflows directory
mkdir -p "${work}/repo/.github/workflows"
cp "${ROOT_DIR}/alerts/config-repo-workflow.yaml" "${work}/repo/.github/workflows/alerts.yaml"
(cd "${work}/repo" && git init -q && actionlint) || fail "actionlint alerts/config-repo-workflow.yaml"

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
