#!/usr/bin/env bash

# Tests bin/ci-arc-runner-version.sh and bin/ci-arc-runner-tag.sh on commits in a scratch git repository.
# Usage: bin/ci-arc-runner-version-test.sh
# Version: 1.3

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
VERSION_CHECK="${ROOT_DIR}/bin/ci-arc-runner-version.sh"
TAG="${ROOT_DIR}/bin/ci-arc-runner-tag.sh"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
cd "${work}"
git init -q
git config user.email ci@example.com
git config user.name ci
mkdir -p images/arc-runner local-cluster/apps/arc-runners/chart
export ROOT_DIR="${work}"

failures=0
# commit <version> <chart tag> [<file to change>...]
function commit() {
    echo "$1" > images/arc-runner/VERSION
    printf 'runnerImage: ""\nrunnerImageTag: %s\n' "$2" > local-cluster/apps/arc-runners/chart/values.yaml
    shift 2
    for file in "$@"; do
        mkdir -p "$(dirname "${file}")"
        echo "${RANDOM}" >> "${file}"
    done
    git add -A
    git commit -qm change
    git rev-parse HEAD
}

# expect <pass|fail> <description> <command>...
function expect() {
    local want="$1" description="$2" got=pass output
    shift 2
    output="$("$@" 2>&1)" || got=fail
    [[ -z "${DEBUG:-}" ]] || echo "${description}: ${output}" >&2
    if [[ "${got}" != "${want}" ]]; then
        echo "FAIL: ${description}: expected ${want}, got ${got}: ${output}" >&2
        failures=$((failures + 1))
    fi
}

first="$(commit 0.5.0 0.5.0 images/arc-runner/Dockerfile)"
expect pass "no base" "${VERSION_CHECK}"
expect pass "a new branch's all zero base" "${VERSION_CHECK}" 0000000000000000000000000000000000000000
expect pass "a base that isn't in the clone" "${VERSION_CHECK}" 1111111111111111111111111111111111111111

base="${first}"
head="$(commit 0.5.0 0.5.0 README.md)"
expect pass "the image didn't change" "${VERSION_CHECK}" "${base}" "${head}"

base="${head}"
head="$(commit 0.5.0 0.5.0 images/arc-runner/Makefile images/arc-runner/README.md)"
expect pass "only the Makefile and README changed" "${VERSION_CHECK}" "${base}" "${head}"

base="${head}"
head="$(commit 0.5.0 0.5.0 images/arc-runner/Dockerfile)"
expect fail "the Dockerfile changed without a new version" "${VERSION_CHECK}" "${base}" "${head}"

base="${head}"
head="$(commit 0.4.9 0.4.9 images/arc-runner/Dockerfile)"
expect fail "the Dockerfile changed with a lower version" "${VERSION_CHECK}" "${base}" "${head}"

base="$(commit 0.9.3 0.9.3)"
head="$(commit 0.9.4 0.9.4 images/arc-runner/Dockerfile)"
expect pass "the Dockerfile changed with a patch release" "${VERSION_CHECK}" "${base}" "${head}"
head="$(commit 0.10.0 0.10.0 images/arc-runner/Dockerfile)"
expect pass "the Dockerfile changed with a minor release, compared as numbers" "${VERSION_CHECK}" "${base}" "${head}"
head="$(commit 1.0.0 1.0.0 images/arc-runner/Dockerfile)"
expect pass "the Dockerfile changed with a major release" "${VERSION_CHECK}" "${base}" "${head}"
head="$(commit 0.9.5 0.9.5 images/arc-runner/Dockerfile)"
expect fail "the Dockerfile changed with a version that skips a patch release" "${VERSION_CHECK}" "${base}" "${head}"
head="$(commit 0.10.1 0.10.1 images/arc-runner/Dockerfile)"
expect fail "the Dockerfile changed with a minor release that doesn't reset the patch" "${VERSION_CHECK}" \
    "${base}" "${head}"
head="$(commit 1.9.3 1.9.3 images/arc-runner/Dockerfile)"
expect fail "the Dockerfile changed with a major release that doesn't reset the minor and patch" "${VERSION_CHECK}" \
    "${base}" "${head}"
head="$(commit 2.0.0 2.0.0 images/arc-runner/Dockerfile)"
expect fail "the Dockerfile changed with a version that skips a major release" "${VERSION_CHECK}" "${base}" "${head}"
base="$(commit 0.08.9 0.08.9)"
head="$(commit 0.9.0 0.9.0 images/arc-runner/Dockerfile)"
expect pass "a minor release after a base with a leading zero" "${VERSION_CHECK}" "${base}" "${head}"
base="$(commit 1.0 1.0)"
head="$(commit 1.0.1 1.0.1 images/arc-runner/Dockerfile)"
expect pass "a base that isn't x.y.z" "${VERSION_CHECK}" "${base}" "${head}"
base="$(commit 0.9.4 0.9.4)"
head="$(commit 0.10.0 0.10.0 images/arc-runner/Dockerfile)"

base="${head}"
head="$(commit 0.11.0 0.10.0)"
expect fail "the chart's runnerImageTag isn't the version" "${VERSION_CHECK}" "${base}" "${head}"

base="${head}"
head="$(commit 1.0 1.0)"
expect fail "the version isn't x.y.z" "${VERSION_CHECK}" "${base}" "${head}"
expect fail "the tag of a version that isn't x.y.z" "${TAG}" push main

# A VERSION that is new, e.g. the commit that added it, counts as raised
git rm -q images/arc-runner/VERSION
git commit -qm "no version"
base="$(git rev-parse HEAD)"
head="$(commit 0.5.0 0.5.0 images/arc-runner/Dockerfile)"
expect pass "a new VERSION" "${VERSION_CHECK}" "${base}" "${head}"

# The tags
got="$("${TAG}" push main)"
if [[ "${got}" != $'tag=0.5.0\nrelease=true' ]]; then
    echo "FAIL: push to main: ${got}" >&2
    failures=$((failures + 1))
fi
got="$("${TAG}" pull_request 'claude/issue-45 x@y')"
pattern=$'^tag=0\\.5\\.0-claude-issue-45-x-y-[0-9]{6}-[0-9]{6}\nrelease=false$'
if [[ ! "${got}" =~ ${pattern} ]]; then
    echo "FAIL: pull request: ${got}" >&2
    failures=$((failures + 1))
fi
got="$("${TAG}" pull_request "$(printf 'b%.0s' {1..100})")"
pattern=$'^tag=0\\.5\\.0-b{60}-[0-9]{6}-[0-9]{6}\nrelease=false$'
if [[ ! "${got}" =~ ${pattern} ]]; then
    echo "FAIL: pull request with a long branch: ${got}" >&2
    failures=$((failures + 1))
fi

# Another image, the claude-orchestrator's, its version the chart's imageTag. Its tests aren't in the image
mkdir -p images/claude-orchestrator/tests local-cluster/apps/claude-orchestrator/chart
# orchestrator <version> <chart tag> [<file to change>...]
function orchestrator() {
    echo "$1" > images/claude-orchestrator/VERSION
    printf 'image: ""\nimageTag: %s\n' "$2" > local-cluster/apps/claude-orchestrator/chart/values.yaml
    shift 2
    for file in "$@"; do
        echo "${RANDOM}" >> "${file}"
    done
    git add -A
    git commit -qm orchestrator
    git rev-parse HEAD
}
function orchestrator_check() {
    IMAGE_DIR=images/claude-orchestrator VALUES=local-cluster/apps/claude-orchestrator/chart/values.yaml \
        VALUES_KEY=imageTag "${VERSION_CHECK}" "$@"
}
base="$(orchestrator 0.1.0 0.1.0 images/claude-orchestrator/Dockerfile)"
head="$(orchestrator 0.1.0 0.1.0 images/claude-orchestrator/tests/test_x.py images/claude-orchestrator/requirements-test.txt)"
expect pass "orchestrator: only its tests changed" orchestrator_check "${base}" "${head}"
base="${head}"
head="$(orchestrator 0.1.0 0.1.0 images/claude-orchestrator/server.py)"
expect fail "orchestrator: its code changed without a new version" orchestrator_check "${base}" "${head}"
head="$(orchestrator 0.1.1 0.1.1 images/claude-orchestrator/server.py)"
expect pass "orchestrator: its code changed with a patch release" orchestrator_check "${base}" "${head}"
head="$(orchestrator 0.1.2 0.1.1)"
expect fail "orchestrator: the chart's imageTag isn't the version" orchestrator_check "${base}" "${head}"
got="$(VERSION_FILE=images/claude-orchestrator/VERSION "${TAG}" push main)"
if [[ "${got}" != $'tag=0.1.2\nrelease=true' ]]; then
    echo "FAIL: the orchestrator's tag: ${got}" >&2
    failures=$((failures + 1))
fi

# A branch's second push, whose base, its first push, already raised the version: compared with where it left the
# default branch, issue #251
export DEFAULT_BRANCH_REF=trunk
trunk="$(commit 0.20.0 0.20.0)"
git branch -q -f trunk "${trunk}"
first_push="$(commit 0.21.0 0.21.0 images/arc-runner/Dockerfile)"
second_push="$(commit 0.21.0 0.21.0 images/arc-runner/Dockerfile)"
expect pass "a branch's second push, its first push raised the version" "${VERSION_CHECK}" "${first_push}" "${second_push}"
third_push="$(commit 0.22.0 0.22.0 images/arc-runner/Dockerfile)"
expect fail "a branch's push that raises the version twice over the default branch's" "${VERSION_CHECK}" \
    "${second_push}" "${third_push}"
# A push to the default branch, its base on it: compared with its base, not replaced
git checkout -q -b main-push "${trunk}"
pushed="$(commit 0.20.0 0.20.0 images/arc-runner/Dockerfile)"
git branch -q -f trunk "${pushed}"
expect fail "a push to the default branch changes the image without raising the version" "${VERSION_CHECK}" \
    "${trunk}" "${pushed}"
git branch -q -f trunk "${trunk}"
docs="$(git checkout -q -b docs "${trunk}" && commit 0.20.0 0.20.0 README.md)"
docs_image="$(commit 0.20.0 0.20.0 images/arc-runner/Dockerfile)"
expect fail "a branch's second push changes the image without raising the version" "${VERSION_CHECK}" \
    "${docs}" "${docs_image}"
git checkout -q -b back "${second_push}"
expect fail "without the default branch, the base is used as given" env DEFAULT_BRANCH_REF=no-such-branch \
    "${VERSION_CHECK}" "${first_push}" "${second_push}"
unset DEFAULT_BRANCH_REF

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} test(s) failed" >&2
    exit 1
fi
echo "bin/ci-arc-runner-version.sh and bin/ci-arc-runner-tag.sh tests passed"
