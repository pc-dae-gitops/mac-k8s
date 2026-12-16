#!/usr/bin/env bash

# Works out what a change affects, for the CI workflow, .github/workflows/ci.yaml. Prints name=value lines, true or
# false, for $GITHUB_OUTPUT: arc_runners_chart (local-cluster/apps/arc-runners and
# resources/cluster-config.yaml), arc_runner_image (images/arc-runner),
# kind (kind-cluster.sh, the scripts it sources, its configuration and extras, and bin/test), workflows
# (.github/workflows, .github/actions and .github/actionlint.yaml), claude_actions (.github/actions) and
# ci_scripts (bin/ci-*.sh) and claude_monitor (images/claude-monitor, its chart, local-cluster/apps/claude-monitor,
# and its end to end test, bin/test/claude-monitor-webhook-test.sh and bin/test/github-stub.py).
# A change to the CI scripts or workflow runs every check.
# arc_runner_build and claude_monitor_build are for the CD workflow, .github/workflows/cd.yaml, which builds and pushes
# the arc-runner image when images/arc-runner or cd.yaml changes, and the claude-monitor image when
# images/claude-monitor or cd.yaml changes, but not for a change to the CI scripts, which doesn't change the images.
# Usage: bin/ci-changes.sh <base commit> [<head commit>]
# Version: 1.6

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

ci="$(changed '^(bin/ci-[^/]*\.sh|\.github/workflows/ci\.yaml)$')"
function check() {
    if [[ "${ci}" == "true" ]]; then echo true; else changed "$1"; fi
}

echo "arc_runners_chart=$(check '^(local-cluster/apps/arc-runners/|resources/cluster-config\.yaml$)')"
echo "arc_runner_image=$(check '^images/arc-runner/')"
echo "kind=$(check '^(bin/kind-cluster\.sh|bin/setup\.sh|bin/envs\.sh|bin/lib\.sh|bin/test/|resources/kind)')"
echo "workflows=$(check '^\.github/(workflows/|actions/|actionlint\.yaml$)')"
echo "claude_actions=$(check '^\.github/actions/')"
echo "ci_scripts=${ci}"
echo "arc_runner_build=$(changed '^(images/arc-runner/|\.github/workflows/cd\.yaml$)')"
echo "claude_monitor=$(check '^(images/claude-monitor/|local-cluster/apps/claude-monitor/|bin/test/(claude-monitor-|github-stub))')"
echo "claude_monitor_build=$(changed '^(images/claude-monitor/|\.github/workflows/cd\.yaml$)')"
