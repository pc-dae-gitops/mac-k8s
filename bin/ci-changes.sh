#!/usr/bin/env bash

# Works out what a change affects, for the CI workflow, .github/workflows/ci.yaml. Prints name=value lines, true or
# false, for $GITHUB_OUTPUT: arc_runners_chart (local-cluster/apps/arc-runners and
# resources/cluster-config.yaml), arc_runner_image (images/arc-runner),
# kind (kind-cluster.sh, the scripts it sources, its configuration and extras, the clean-up scripts registry-gc.sh and
# mac-cleanup.sh, deploy-apps.sh, aws-creds.sh, runner-prefix.sh and eks-teardown.sh, which runs it, eks-target.sh, sync.sh, vault-init.sh,
# and bin/test,
# and the tofu-controller and target Flux files setup.sh renders, resources/tofu-controller-deploy.yaml,
# resources/target-deploy.yaml and local-cluster/targets/tofu-controller, which bin/test/tofu-controller-deploy-test.sh
# checks), workflows
# (.github/workflows, .github/actions, .github/actionlint.yaml and bin/ci-runs-on, the runs-on test), claude_actions (.github/actions and
# .github/workflows/claude-agent.yaml, whose authorise step it tests, and claude-review.yaml and claude-reviewer.yaml, the
# Claude reviewer's, issue #235) and
# ci_scripts (bin/ci-*.sh and .github/merge-components.json, the orchestration server's components, which
# bin/ci-merge-components.sh checks are these groups, issue #189) and alert_issues (the alert issues action and workflow,
# the agent workflow, whose alert queue settings it checks, alerts/, and
# the files that apply alerts/flux and its secret, the namespace template's per-namespace Flux Alert,
# local-cluster/templates/namespace, bin/secrets.sh, bin/lib.sh and local-cluster/release.yaml,
# resources/cluster-config.yaml, which has the variables alerts/flux uses and the alerts App's IDs, and the
# Kustomizations whose health check timeouts it checks, resources/flux.yaml, resources/*-ks.yaml,
# local-cluster/resourcesets/apps.yaml and local-cluster/core/charts/crc/release.yaml). A change to the CI
# scripts, workflow or merge components runs every check. After changing a group, run bin/ci-merge-components.sh --write. terraform is the Terraform modules tofu-controller applies, terraform/, and the
# eks Terraform object and its variables, local-cluster/targets/eks/infra and resources/eks-config.yaml.
# commit_status is Flux's github commit status Providers and their credentials, bin/ci-commit-status.sh: their manifests,
# local-cluster/bases/flux/alerts.yaml, local-cluster/templates/namespace and local-cluster/resourcesets/apps.yaml, the
# script that writes their Vault key, bin/secrets.sh, its Vault policies, bin/lib.sh, and bin/test/eso-template. It also
# checks bin/secrets.sh writes the Flux image automation App's github-image-automation key and Flux's policy reads it.
# helm_release_wait is the app HelmReleases' disableWait and the FluxInstance's size, bin/ci-helm-release-wait.sh: the
# apps ResourceSet, local-cluster/resourcesets/apps.yaml, its HelmRelease templates, local-cluster/templates/helm-release*,
# and resources/flux-instance.yaml.
# core_charts is the core addon charts and the HelmReleases that deploy them, local-cluster/core/charts,
# bin/ci-core-charts.sh, and the kind-storage chart's test against a real API server, bin/test/kind-storage-test.sh.
# kind includes the kind-storage chart's script and storage classes, which bin/kind-cluster.sh runs too.
# claude_orchestrator is the Claude agent's orchestration server and session store, images/claude-orchestrator, its
# chart, local-cluster/apps/claude-orchestrator, and the agent's session client, which bin/ci-claude-orchestrator.sh
# runs against it, .github/actions/claude-agent/agent-session, cluster-action and start-issue, issue #267, and mcp-config and
# orchestrator-mcp-headers, issue #259, and the test of its recovery actions'
# RBAC and admission policy against a real API server, bin/test/claude-orchestrator-admission-test.sh.
# claude_orchestrator_build is for the CD workflow, which
# builds and pushes its image when images/claude-orchestrator or cd.yaml changes.
# arc_runner_build is for the CD workflow, .github/workflows/cd.yaml, which builds and pushes the arc-runner image when
# images/arc-runner or cd.yaml changes, but not for a change to the CI scripts, which doesn't change the image.
# Usage: bin/ci-changes.sh <base commit> [<head commit>]
# Version: 1.25

set -euo pipefail

BASE="${1:?usage: ${0} <base commit> [<head commit>]}"
HEAD="${2:-HEAD}"

# A new branch's push has an all zero base, or a base that isn't in the clone: check everything
if [[ "${BASE}" =~ ^0+$ ]] || ! git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
  files="$(git ls-files)"
else
  files="$(git diff --name-only "${BASE}" "${HEAD}")"
fi

function changed() {
  if grep -Eq "$1" <<<"${files}"; then echo true; else echo false; fi
}

ci="$(changed '^(bin/ci-[^/]*\.sh|\.github/workflows/ci\.yaml|\.github/merge-components\.json)$')"
function check() {
    if [[ "${ci}" == "true" ]]; then echo true; else changed "$1"; fi
}

echo "arc_runners_chart=$(check '^(local-cluster/apps/arc-runners/|resources/cluster-config\.yaml$)')"
echo "arc_runner_image=$(check '^images/arc-runner/')"
echo "kind=$(check '^(bin/kind-cluster\.sh|bin/setup\.sh|bin/envs\.sh|bin/lib\.sh|bin/registry-gc\.sh|bin/mac-cleanup\.sh|bin/deploy-apps\.sh|bin/aws-creds\.sh|bin/runner-prefix\.sh|bin/eks-teardown\.sh|bin/eks-target\.sh|bin/sync\.sh|bin/vault-init\.sh|bin/test/|resources/kind|resources/(tofu-controller|target)-deploy\.yaml$|local-cluster/targets/tofu-controller/|local-cluster/core/charts/k8s/kind-storage/files/)')"
echo "workflows=$(check '^(\.github/(workflows/|actions/|actionlint\.yaml$)|bin/ci-runs-on/)')"
echo "claude_actions=$(check '^(\.github/actions/|\.github/workflows/claude(-agent|-review|-reviewer)?\.yaml$)')"
echo "ci_scripts=${ci}"
echo "alert_issues=$(check '^(\.github/actions/alert-issues/|local-cluster/templates/namespace/|\.github/workflows/(alert-issues|claude-agent)\.yaml$|alerts/|bin/secrets\.sh$|bin/lib\.sh$|local-cluster/release\.yaml$|resources/cluster-config\.yaml$|resources/flux\.yaml$|resources/[^/]*-ks\.yaml$|local-cluster/resourcesets/apps\.yaml$|local-cluster/core/charts/crc/release\.yaml$)')"
echo "terraform=$(check '^(terraform/|local-cluster/targets/eks/infra/|resources/eks-config\.yaml$)')"
echo "arc_runner_build=$(changed '^(images/arc-runner/|\.github/workflows/cd\.yaml$)')"
echo "commit_status=$(check '^(local-cluster/bases/flux/alerts\.yaml$|local-cluster/templates/namespace/|local-cluster/resourcesets/apps\.yaml$|bin/secrets\.sh$|bin/lib\.sh$|bin/test/eso-template/)')"
echo "helm_release_wait=$(check '^(local-cluster/resourcesets/apps\.yaml$|local-cluster/templates/helm-release[^/]*/|resources/flux-instance\.yaml$)')"
echo "core_charts=$(check '^(local-cluster/core/charts/|bin/test/kind-storage-test\.sh$)')"
echo "claude_orchestrator=$(check '^(images/claude-orchestrator/|local-cluster/apps/claude-orchestrator/|\.github/actions/claude-agent/(agent-session|cluster-action|agent-activities|start-issue|mcp-config|orchestrator-mcp-headers)$|bin/test/claude-orchestrator-admission-test\.sh$)')"
echo "claude_orchestrator_build=$(changed '^(images/claude-orchestrator/|\.github/workflows/cd\.yaml$)')"
