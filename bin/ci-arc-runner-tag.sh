#!/usr/bin/env bash

# Works out an image's tag for the CD workflow, .github/workflows/cd.yaml, from its VERSION file, images/arc-runner/VERSION
# by default, or <image directory>/VERSION, e.g. images/claude-monitor, and prints tag=<tag> and release=<true|false>
# lines, for $GITHUB_OUTPUT.
# - push (to main): the release, <version>, which is also tagged latest.
# - Otherwise, a pull request: a pre-release, <version>-<branch>-<yymmdd-hhmmss>, the time in UTC, with the branch made
#   Docker tag safe, characters other than A-Za-z0-9._- become -, and cut to 60 characters. Not tagged latest.
# Usage: bin/ci-arc-runner-tag.sh <event> <branch> [<image directory>]
# Version: 1.1

set -euo pipefail

EVENT="${1:?usage: ${0} <event> <branch> [<image directory>]}"
BRANCH="${2:?usage: ${0} <event> <branch> [<image directory>]}"
IMAGE_DIR="${3:-images/arc-runner}"

ROOT_DIR="${ROOT_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)}"

# A Docker tag: up to 128 characters, starting with a letter, digit or _
TAG_REGEX='^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$'

version="$(tr -d '[:space:]' < "${ROOT_DIR}/${IMAGE_DIR}/VERSION")"
if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "${IMAGE_DIR}/VERSION isn't a version, x.y.z: ${version}" >&2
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
