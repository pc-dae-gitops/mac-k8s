#!/usr/bin/env bash

# Works out the arc-runner image's tag for the CD workflow, .github/workflows/cd.yaml, from images/arc-runner/VERSION,
# and prints tag=<tag> and release=<true|false> lines, for $GITHUB_OUTPUT.
# - push (to main): the release, <version>, which is also tagged latest.
# - Otherwise, a pull request: a pre-release, <version>-<branch>-<yymmdd-hhmmss>, the time in UTC, with the branch made
#   Docker tag safe, characters other than A-Za-z0-9._- become -, and cut to 60 characters. Not tagged latest.
# VERSION_FILE tags another image the same way, e.g. images/claude-orchestrator/VERSION.
# Usage: bin/ci-arc-runner-tag.sh <event> <branch>
# Version: 1.1

set -euo pipefail

EVENT="${1:?usage: ${0} <event> <branch>}"
BRANCH="${2:?usage: ${0} <event> <branch>}"

ROOT_DIR="${ROOT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)}"

# A Docker tag: up to 128 characters, starting with a letter, digit or _
TAG_REGEX='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'

VERSION_FILE="${VERSION_FILE:-images/arc-runner/VERSION}"
version="$(tr -d '[:space:]' < "${ROOT_DIR}/${VERSION_FILE}")"
if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "${VERSION_FILE} isn't a version, x.y.z: ${version}" >&2
    exit 1
fi

if [[ "${EVENT}" == "push" ]]; then
    tag="${version}"
    release=true
else
    branch="$(tr -c 'A-Za-z0-9._\n-' '-' <<<"${BRANCH}")"
    tag="${version}-${branch:0:60}-$(date -u +%y%m%d-%H%M%S)"
    release=false
fi

if [[ ! "${tag}" =~ ${TAG_REGEX} ]]; then
    echo "${tag} isn't a valid image tag" >&2
    exit 1
fi

echo "tag=${tag}"
echo "release=${release}"
