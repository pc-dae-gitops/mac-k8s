#!/usr/bin/env bash

# Tests bin/ci-changes.sh on commits in a scratch git repository, checking its output for each kind of change.
# Usage: bin/ci-changes-test.sh
# Version: 1.18

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHANGES="${ROOT_DIR}/bin/ci-changes.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
cd "${work}"
git init -q
git config user.email ci@example.com
git config user.name ci

failures=0
function commit() {
    for file in "$@"; do
        mkdir -p "$(dirname "${file}")"
        echo "${RANDOM}" >> "${file}"
    done
    git add -A
    git commit -qm change
    git rev-parse HEAD
}

# expect <base> <head> <expected output, one line per name=value>
function expect() {
    local got
    got="$("${CHANGES}" "$1" "$2")"
    if [[ "${got}" != "$3" ]]; then
        echo "FAIL: ${CHANGES} $1 $2" >&2
        diff <(echo "$3") <(echo "${got}") >&2 || true
        failures=$((failures + 1))
    fi
}

function outputs() {
    # terraform, the ninth argument, is printed before arc_runner_build, commit_status, the tenth, and
    # helm_release_wait, the eleventh, and core_charts, the twelfth, after it. They default to false, so the cases written
    # before they were added are unchanged
    local build="${8}" terraform="${9:-false}" commit_status="${10:-false}" helm_release_wait="${11:-false}"
    local core_charts="${12:-false}" orchestrator="${13:-false}" orchestrator_build="${14:-false}"
    printf 'arc_runners_chart=%s\narc_runner_image=%s\nkind=%s\nworkflows=%s\nclaude_actions=%s\nci_scripts=%s\nalert_issues=%s\nterraform=%s\narc_runner_build=%s\ncommit_status=%s\nhelm_release_wait=%s\ncore_charts=%s\nclaude_orchestrator=%s\nclaude_orchestrator_build=%s' \
        "$1" "$2" "$3" "$4" "$5" "$6" "$7" "${terraform}" "${build}" "${commit_status}" "${helm_release_wait}" "${core_charts}" \
        "${orchestrator}" "${orchestrator_build}"
}

base="$(commit README.md)"
head="$(commit README.md)"
expect "${base}" "${head}" "$(outputs false false false false false false false false)"

base="${head}"
head="$(commit local-cluster/apps/arc-runners/chart/values.yaml)"
expect "${base}" "${head}" "$(outputs true false false false false false false false)"

base="${head}"
head="$(commit resources/cluster-config.yaml)"
expect "${base}" "${head}" "$(outputs true false false false false false true false)"

base="${head}"
head="$(commit images/arc-runner/Dockerfile)"
expect "${base}" "${head}" "$(outputs false true false false false false false true)"

base="${head}"
head="$(commit resources/kind-extras/host-data.yaml)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

base="${head}"
head="$(commit bin/setup.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

base="${head}"
# sync.sh, which runs setup.sh, and its test, issue #220
head="$(commit bin/sync.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

base="${head}"
# vault-init.sh, which setup.sh runs, and its test, pull request #265
head="$(commit bin/vault-init.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

base="${head}"
head="$(commit bin/kind-cluster.sh bin/test/kind-cluster-test.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

base="${head}"
# claude.yaml calls claude-agent.yaml with notify-orchestrator, and ci-claude-actions.sh checks its inputs, issue #204
head="$(commit .github/workflows/claude.yaml)"
expect "${base}" "${head}" "$(outputs false false false true true false false false)"

# The CD workflow builds the images when it changes
base="${head}"
head="$(commit .github/workflows/cd.yaml)"
expect "${base}" "${head}" "$(outputs false false false true false false false true false false false false false true)"

base="${head}"
head="$(commit .github/actions/claude-agent/watch-merge-runs)"
expect "${base}" "${head}" "$(outputs false false false true true false false false)"

# The agent's reusable workflow, its authorise step is tested with the Claude actions, and its alert queue settings with
# the alert issues
base="${head}"
head="$(commit .github/workflows/claude-agent.yaml)"
expect "${base}" "${head}" "$(outputs false false false true true false true false)"

# The Claude reviewer's workflows, tested with the Claude actions, issue #235
base="${head}"
head="$(commit .github/workflows/claude-reviewer.yaml)"
expect "${base}" "${head}" "$(outputs false false false true true false false false)"
base="${head}"
head="$(commit .github/workflows/claude-review.yaml)"
expect "${base}" "${head}" "$(outputs false false false true true false false false)"

base="${head}"
head="$(commit .github/actionlint.yaml)"
expect "${base}" "${head}" "$(outputs false false false true false false false false)"

base="${head}"
head="$(commit bin/ci-runs-on/test.mjs)"
expect "${base}" "${head}" "$(outputs false false false true false false false false)"

base="${head}"
head="$(commit bin/ci-changes.sh)"
expect "${base}" "${head}" "$(outputs true true true true true true true false true true true true true)"

# The orchestration server's merge components, bin/ci-merge-components.sh checks they are these groups, issue #189
base="${head}"
head="$(commit .github/merge-components.json)"
expect "${base}" "${head}" "$(outputs true true true true true true true false true true true true true)"

# The orchestration server, issue #118: its image is built, its chart only checked. The agent's session client is
# checked against it, and is a Claude action and a workflow change
base="${head}"
head="$(commit images/claude-orchestrator/claude_orchestrator/sessions.py)"
expect "${base}" "${head}" "$(outputs false false false false false false false false false false false false true true)"

base="${head}"
head="$(commit local-cluster/apps/claude-orchestrator/chart/values.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false false false false false false false true)"

base="${head}"
head="$(commit .github/actions/claude-agent/agent-session)"
expect "${base}" "${head}" "$(outputs false false false true true false false false false false false false true)"

# The recovery actions' client, issue #136, and their test against a real API server, which is a bin/test script too
base="${head}"
head="$(commit .github/actions/claude-agent/cluster-action)"
expect "${base}" "${head}" "$(outputs false false false true true false false false false false false false true)"

# The status API's client, issue #204, which ci-claude-orchestrator.sh tests against the server
base="${head}"
head="$(commit .github/actions/claude-agent/agent-activities)"
expect "${base}" "${head}" "$(outputs false false false true true false false false false false false false true)"

# Starting another issue's agent, issue #267, which ci-claude-orchestrator.sh tests against the server
base="${head}"
head="$(commit .github/actions/claude-agent/start-issue)"
expect "${base}" "${head}" "$(outputs false false false true true false false false false false false false true)"

# The agent's MCP configuration and the orchestrator's headers helper, issue #259, which ci-claude-orchestrator.sh
# tests against the server's MCP server
for file in mcp-config orchestrator-mcp-headers; do
    base="${head}"
    head="$(commit ".github/actions/claude-agent/${file}")"
    expect "${base}" "${head}" "$(outputs false false false true true false false false false false false false true)"
done

base="${head}"
head="$(commit bin/test/claude-orchestrator-admission-test.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false false false false false true)"

# The alert issues action, its workflow and alerts/, the action is also a Claude action and a workflow change
base="${head}"
head="$(commit .github/actions/alert-issues/alert_issues.py)"
expect "${base}" "${head}" "$(outputs false false false true true false true false)"

base="${head}"
head="$(commit .github/workflows/alert-issues.yaml)"
expect "${base}" "${head}" "$(outputs false false false true false false true false)"

base="${head}"
head="$(commit alerts/flux/provider.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false true false)"

# The files that apply alerts/flux and its secret in every cluster, bin/lib.sh is also the kind cluster's
base="${head}"
head="$(commit bin/secrets.sh local-cluster/release.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false true false false true)"

base="${head}"
head="$(commit bin/lib.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false true false false true)"

# The Kustomizations whose health check timeouts the alert issue checks check
base="${head}"
head="$(commit resources/flux.yaml resources/namespace-ks.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false true false)"

base="${head}"
head="$(commit local-cluster/resourcesets/apps.yaml local-cluster/core/charts/crc/release.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false true false false true true true)"

# The core addon charts and the HelmReleases that deploy them, issue #109
for file in local-cluster/core/charts/k8s/kubelet-csr-approver/values.yaml local-cluster/core/charts/k8s/release.yaml \
        local-cluster/core/charts/lib/addon-lib/templates/_helpers.tpl; do
    base="${head}"
    head="$(commit "${file}")"
    expect "${base}" "${head}" "$(outputs false false false false false false false false false false false true)"
done

# The kind-storage chart's script and storage classes, which bin/kind-cluster.sh runs too, and its test, issue #172
base="${head}"
head="$(commit local-cluster/core/charts/k8s/kind-storage/files/kind-storage.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false false false false true)"
base="${head}"
head="$(commit bin/test/kind-storage-test.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false false false false true)"
base="${head}"
head="$(commit local-cluster/core/charts/k8s/kind-storage/templates/kind-storage.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false false false false false false true)"

# The tofu-controller and target Flux files setup.sh renders, which bin/test/tofu-controller-deploy-test.sh checks,
# issue #228
for file in resources/tofu-controller-deploy.yaml resources/target-deploy.yaml \
    local-cluster/targets/tofu-controller/release.yaml; do
  base="${head}"
  head="$(commit "${file}")"
  expect "${base}" "${head}" "$(outputs false false true false false false false false)"
done

# The app HelmRelease templates and the FluxInstance's size, issue #91
for file in local-cluster/templates/helm-release/helm-release.yaml local-cluster/templates/helm-release-oci/helm-release.yaml \
        local-cluster/templates/helm-release-helm/helm-release.yaml resources/flux-instance.yaml; do
    base="${head}"
    head="$(commit "${file}")"
    expect "${base}" "${head}" "$(outputs false false false false false false false false false false true)"
done

# Flux's github commit status Providers and their ExternalSecrets, issue #86
base="${head}"
head="$(commit local-cluster/bases/flux/alerts.yaml)"
expect "${base}" "${head}" "$(outputs false false false false false false false false false true)"

# The namespace template, which has the namespace's alert issues Alert too, issue #124
for file in local-cluster/templates/namespace/alerts.yaml local-cluster/templates/namespace/flux-alerts.yaml; do
    base="${head}"
    head="$(commit "${file}")"
    expect "${base}" "${head}" "$(outputs false false false false false false true false false true)"
done

# The ExternalSecret template renderer, in bin/test, which the kind job's changes include
base="${head}"
head="$(commit bin/test/eso-template/main.go)"
expect "${base}" "${head}" "$(outputs false false true false false false false false false true)"

# The clean-up scripts and deploy-apps.sh are tested with the kind cluster's
base="${head}"
head="$(commit bin/registry-gc.sh bin/mac-cleanup.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

base="${head}"
head="$(commit bin/deploy-apps.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

# aws-creds.sh, tested by bin/test/aws-creds-test.sh in the kind job, issue #81
base="${head}"
head="$(commit bin/aws-creds.sh)"
expect "${base}" "${head}" "$(outputs false false true false false false false false)"

# runner-prefix.sh and eks-teardown.sh, which runs it, tested by bin/test/runner-prefix-test.sh in the kind job, issue #99
for file in bin/runner-prefix.sh bin/eks-teardown.sh; do
    base="${head}"
    head="$(commit "${file}")"
    expect "${base}" "${head}" "$(outputs false false true false false false false false)"
done

# The Terraform modules, the eks Terraform object and its variables, issue #81
for file in terraform/aws/eks/claude-agent.tf local-cluster/targets/eks/infra/eks.yaml resources/eks-config.yaml; do
    base="${head}"
    head="$(commit "${file}")"
    expect "${base}" "${head}" "$(outputs false false false false false false false false true)"
done

# Other scripts in bin aren't the CI scripts
base="${head}"
head="$(commit bin/ns-list.sh)"
expect "${base}" "${head}" "$(outputs false false false false false false false false)"

# A new branch's push, with no base, checks everything in the repository
expect 0000000000000000000000000000000000000000 "${head}" "$(outputs true true true true true true true true true true true true true true)"
expect 1111111111111111111111111111111111111111 "${head}" "$(outputs true true true true true true true true true true true true true true)"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} test(s) failed" >&2
    exit 1
fi
echo "bin/ci-changes.sh tests passed"
