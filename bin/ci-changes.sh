#!/usr/bin/env bash

# Works out what a change affects, for the CI workflow, .github/workflows/ci.yaml. Prints name=value lines, for
# $GITHUB_OUTPUT, true or false, which checks to run:
#   kind       kind-cluster.sh, its configuration and extras: shellcheck and bin/test/kind-cluster-test.sh
#   workflows  GitHub Actions workflows and actions: actionlint
# Usage: bin/ci-changes.sh <base commit> [<head commit>]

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

echo "kind=$(changed '^(bin/kind-cluster\.sh|bin/envs\.sh|bin/lib\.sh|bin/ci-changes\.sh|bin/test/|resources/kind|\.github/workflows/ci\.yaml)')"
echo "workflows=$(changed '^\.github/')"
