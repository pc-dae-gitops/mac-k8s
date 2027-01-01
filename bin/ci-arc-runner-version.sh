#!/usr/bin/env bash

# Checks the arc-runner image's version, images/arc-runner/VERSION, which the Makefile and the CD workflow tag the image
# with: that it is x.y.z, that the arc-runners chart's default runnerImageTag is that version, and, given a base commit,
# that a change to what goes into the image, anything in images/arc-runner except the Makefile, VERSION and Markdown,
# raises it by one semantic version step, a patch (x.y.z+1), minor (x.y+1.0) or major (x+1.0.0) release, so the CD
# workflow's release on main doesn't reuse a version already on Docker Hub, see Image versions in
# .github/actions/claude-agent/agent-policy.md.
# IMAGE_DIR, VALUES and VALUES_KEY check another image the same way, e.g. bin/ci-claude-orchestrator.sh's
# images/claude-orchestrator, whose chart's appVersion is its version. A base that isn't on the default branch,
# DEFAULT_BRANCH_REF, origin/main by default, e.g. a branch's previous push, is replaced by the branch's merge base with
# it, so a branch's second push isn't compared with a version its first push already raised.
# Usage: bin/ci-arc-runner-version.sh [<base commit> [<head commit>]]
# Version: 1.3

set -euo pipefail

BASE="${1:-}"
HEAD="${2:-HEAD}"

ROOT_DIR="${ROOT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)}"
IMAGE_DIR="${IMAGE_DIR:-images/arc-runner}"
VERSION_FILE="${IMAGE_DIR}/VERSION"
VALUES="${VALUES:-local-cluster/apps/arc-runners/chart/values.yaml}"
VALUES_KEY="${VALUES_KEY:-runnerImageTag}"

cd "${ROOT_DIR}"

function fail() {
    echo "FAIL: $*" >&2
    exit 1
}

version="$(tr -d '[:space:]' < "${VERSION_FILE}")"
[[ "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "${VERSION_FILE} isn't a version, x.y.z: ${version}"
echo "ok ${VERSION_FILE} is ${version}"

chart_tag="$(sed -n "s/^${VALUES_KEY}:[[:space:]]*//p" "${VALUES}" | tr -d "\"'[:space:]")"
[[ "${chart_tag}" == "${version}" ]] ||
    fail "${VALUES}'s ${VALUES_KEY}, ${chart_tag}, isn't ${VERSION_FILE}'s ${version}"
echo "ok ${VALUES}'s ${VALUES_KEY} is ${version}"

# No base, or a new branch's push, with an all zero base or one that isn't in the clone: nothing to compare with
if [[ -z "${BASE}" || "${BASE}" =~ ^0+$ ]] || ! git cat-file -e "${BASE}^{commit}" 2>/dev/null; then
    echo "no base commit, not checking that the version was raised"
    exit 0
fi

# A push to a branch other than the default one has its previous push as its base, which may already have raised the
# version, so a second push that changes the image again would fail, issue #251. When the base isn't on the default
# branch, compare with the commit the branch left it at, its merge base with it, as the pull request's check does.
# DEFAULT_BRANCH_REF, by default origin/main, which a fetch-depth 0 checkout has. Without it, the base is used as given
default_ref="${DEFAULT_BRANCH_REF:-origin/main}"
if git rev-parse -q --verify "${default_ref}^{commit}" > /dev/null &&
    ! git merge-base --is-ancestor "${BASE}" "${default_ref}" 2> /dev/null; then
    fork="$(git merge-base "${default_ref}" "${HEAD}" 2> /dev/null || true)"
    if [[ -n "${fork}" ]]; then
        echo "the base ${BASE} isn't on ${default_ref}, comparing with the branch's merge base with it, ${fork}"
        BASE="${fork}"
    fi
fi

# Not the tests either, they aren't in the image, see its .dockerignore
image_changes="$(git diff --name-only "${BASE}" "${HEAD}" -- "${IMAGE_DIR}" |
    grep -Ev "^${IMAGE_DIR}/(Makefile|VERSION|.*\.md|tests/.*|requirements-test\.txt|pyproject\.toml|\.dockerignore)$" || true)"
if [[ -z "${image_changes}" ]]; then
    echo "ok the image didn't change"
    exit 0
fi
base_version="$(git show "${BASE}:${VERSION_FILE}" 2>/dev/null | tr -d '[:space:]' || true)"
if [[ -z "${base_version}" ]]; then
    echo "ok ${VERSION_FILE} is new"
    exit 0
fi
if [[ ! "${base_version}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    echo "ok ${VERSION_FILE} was ${base_version}, not x.y.z, so any x.y.z is a raise"
    exit 0
fi
major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}" patch="${BASH_REMATCH[3]}"
# 10# so a leading zero isn't read as octal
patch_release="${major}.${minor}.$((10#${patch} + 1))"
minor_release="${major}.$((10#${minor} + 1)).0"
major_release="$((10#${major} + 1)).0.0"
case "${version}" in
    "${patch_release}") step="patch" ;;
    "${minor_release}") step="minor" ;;
    "${major_release}") step="major" ;;
    *)
        fail "the image changed, $(paste -sd, - <<<"${image_changes}"), but ${VERSION_FILE}, ${version}, isn't" \
            "the next patch, minor or major release after ${base_version}: ${patch_release}, ${minor_release} or" \
            "${major_release}. If the base moved on, merge it and raise its version"
        ;;
esac
echo "ok the image changed and ${VERSION_FILE} went from ${base_version} to ${version}, a ${step} release"
