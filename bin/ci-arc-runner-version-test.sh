#!/usr/bin/env bash

# Tests bin/ci-arc-runner-version.sh and bin/ci-arc-runner-tag.sh on commits in a scratch git repository.
# Usage: bin/ci-arc-runner-version-test.sh
# Version: 1.1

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

base="${head}"
head="$(commit 0.10.0 0.10.0 images/arc-runner/Dockerfile)"
expect pass "the Dockerfile changed with a higher version, compared as versions" "${VERSION_CHECK}" "${base}" "${head}"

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
# Another image's tag, from its own VERSION
mkdir -p images/claude-monitor
echo 0.1.0 > images/claude-monitor/VERSION
got="$("${TAG}" push main images/claude-monitor)"
if [[ "${got}" != $'tag=0.1.0\nrelease=true' ]]; then
    echo "FAIL: another image's tag: ${got}" >&2
    failures=$((failures + 1))
fi
echo 1.0 > images/claude-monitor/VERSION
expect fail "another image's version that isn't x.y.z" "${TAG}" push main images/claude-monitor

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} test(s) failed" >&2
    exit 1
fi
echo "bin/ci-arc-runner-version.sh and bin/ci-arc-runner-tag.sh tests passed"
