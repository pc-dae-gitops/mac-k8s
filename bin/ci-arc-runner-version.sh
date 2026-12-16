#!/usr/bin/env bash

# Checks the arc-runner image's version, images/arc-runner/VERSION, which the Makefile and the CD workflow tag the image
# with: that it is x.y.z, that the arc-runners chart's default runnerImageTag is that version, and, given a base commit,
# that a change to what goes into the image, anything in images/arc-runner except the Makefile, VERSION and Markdown,
# raises it, so the CD workflow's release on main doesn't reuse a version already on Docker Hub.
# Usage: bin/ci-arc-runner-version.sh [<base commit> [<head commit>]]
# Version: 1.0

set -euo pipefail

BASE="${1:-}"
HEAD="${2:-HEAD}"

ROOT_DIR="${ROOT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)}"
VERSION_FILE=images/arc-runner/VERSION
VALUES=local-cluster/apps/arc-runners/chart/values.yaml

cd "${ROOT_DIR}"

function fail() {
    echo "FAIL: $*" >&2
    exit 1
}

version="$(tr -d '[:space:]' < "${VERSION_FILE}")"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "${VERSION_FILE} isn't a version, x.y.z: ${version}"
echo "ok ${VERSION_FILE} is ${version}"

chart_tag="$(sed -n 's/^runnerImageTag:[[:space:]]*//p' "${VALUES}" | tr -d "\"'[:space:]")"
[[ "${chart_tag}" == "${version}" ]] ||
    fail "${VALUES}'s runnerImageTag, ${chart_tag}, isn't ${VERSION_FILE}'s ${version}"
echo "ok ${VALUES}'s runnerImageTag is ${version}"

# No base, or a new branch's push, with an all zero base or one that isn't in the clone: nothing to compare with
if [[ -z "${BASE}" || "${BASE}" =~ ^0+$ ]] || ! git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
    echo "no base commit, not checking that the version was raised"
    exit 0
fi

image_changes="$(git diff --name-only "${BASE}" "${HEAD}" -- images/arc-runner |
    grep -Ev '^images/arc-runner/(Makefile|VERSION|.*\.md)$' || true)"
if [[ -z "${image_changes}" ]]; then
    echo "ok the image didn't change"
    exit 0
fi
base_version="$(git show "${BASE}:${VERSION_FILE}" 2>/dev/null | tr -d '[:space:]' || true)"
if [[ -z "${base_version}" ]]; then
    echo "ok ${VERSION_FILE} is new"
    exit 0
fi
if [[ "${version}" == "${base_version}" ||
    "$(printf '%s\n%s\n' "${base_version}" "${version}" | sort -V | tail -1)" != "${version}" ]]; then
    fail "the image changed, $(paste -sd, - <<<"${image_changes}"), but ${VERSION_FILE}, ${version}, isn't above ${base_version}, raise it"
fi
echo "ok the image changed and ${VERSION_FILE} went from ${base_version} to ${version}"
