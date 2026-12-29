#!/usr/bin/env bash

# Checks that every earlier release of the Claude orchestration server, from the oldest the chart supports on, loads
# the config.json the chart renders with its defaults, issue #183. The configuration repositories render the chart from
# main but run the image at the imageTag they pin, so a chart that renders a key only a newer server knows stops the
# pinned one: #170's chart rendered config.actions.allowed and kinds, and the 0.8.0 server exited with "actions has
# unknown keys". Renders the chart with its defaults, with a repository, and with the recovery actions on, finds each
# release's commit, the first whose images/claude-orchestrator/VERSION is that version, and loads each config with that
# commit's claude_orchestrator.config.load, as the server does when it starts. The current VERSION is left to
# bin/ci-claude-orchestrator.sh, which loads the configs with the working tree's server.
# Raise OLDEST_RELEASE when no configuration repository pins a release older than it any more.
# Environment: REPO_DIR, the repository, by default this one, PYTHON, by default python3, OLDEST_RELEASE, by default
# 0.8.0. Needs git, helm, yq and the Python packages the server's config module imports.
# Usage: bin/ci-claude-orchestrator-compat.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
REPO_DIR="${REPO_DIR:-${ROOT_DIR}}"
PYTHON="${PYTHON:-python3}"
OLDEST_RELEASE="${OLDEST_RELEASE:-0.8.0}"
IMAGE="images/claude-orchestrator"
CHART="${REPO_DIR}/local-cluster/apps/claude-orchestrator/chart"
SEMVER='^[0-9]+\.[0-9]+\.[0-9]+$'

[[ "${OLDEST_RELEASE}" =~ ${SEMVER} ]] || { echo "OLDEST_RELEASE ${OLDEST_RELEASE} isn't x.y.z" >&2; exit 1; }
current="$(tr -d '[:space:]' < "${REPO_DIR}/${IMAGE}/VERSION")"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Each version's release commit, the first commit whose VERSION is it, oldest first
declare -A release=()
versions=()
while read -r commit; do
    version="$(git -C "${REPO_DIR}" show "${commit}:${IMAGE}/VERSION" 2> /dev/null | tr -d '[:space:]')" || continue
    [[ "${version}" =~ ${SEMVER} ]] || continue
    if [[ -z "${release[${version}]:-}" ]]; then
        release["${version}"]="${commit}"
        versions+=("${version}")
    fi
done < <(git -C "${REPO_DIR}" log --reverse --format=%H -- "${IMAGE}/VERSION")
[[ -n "${release[${OLDEST_RELEASE}]:-}" ]] ||
    { echo "no commit released OLDEST_RELEASE ${OLDEST_RELEASE}, no ${IMAGE}/VERSION is it" >&2; exit 1; }

# The releases to check: from OLDEST_RELEASE, below the current version
function older() {
    [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$1" ]]
}
checked=()
for version in "${versions[@]}"; do
    if ! older "${version}" "${OLDEST_RELEASE}" && older "${version}" "${current}"; then
        checked+=("${version}")
    fi
done

# The configs, from the chart's defaults
cat > "${work}/repos.yaml" <<'VALUES'
config:
  repositories:
    - repo: example/repository
      namespace: claude-example-repository
VALUES
configs=()
function render() {
    local name="$1"
    shift
    helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator "$@" > "${work}/${name}.yaml" ||
        { echo "helm template, ${name}, failed" >&2; exit 1; }
    yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/${name}.yaml" > "${work}/${name}.json"
    configs+=("${work}/${name}.json")
}
render defaults
render repository -f "${work}/repos.yaml"
render actions -f "${work}/repos.yaml" --set config.actions.enabled=true

failures=0
for version in "${checked[@]}"; do
    commit="${release[${version}]}"
    mkdir -p "${work}/${version}"
    git -C "${REPO_DIR}" archive "${commit}" "${IMAGE}/claude_orchestrator" | tar -x -C "${work}/${version}"
    for config in "${configs[@]}"; do
        if out="$(cd "${work}/${version}/${IMAGE}" && "${PYTHON}" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
config.load(sys.argv[1])
' "${config}" 2>&1)"; then
            echo "${version}, released by ${commit:0:7}, loads the chart's $(basename "${config}" .json) config"
        else
            echo "FAIL: ${version}, released by ${commit:0:7}, doesn't load the chart's $(basename "${config}" .json)" \
                "config: $(tail -n 1 <<< "${out}")" >&2
            failures=$((failures + 1))
        fi
    done
done
[[ "${#checked[@]}" -gt 0 ]] || echo "no release from ${OLDEST_RELEASE} below ${current} to check"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} config(s) an earlier release doesn't load: leave a new key out of config.json while it's its" \
        "default, see claude-orchestrator.newActionDefaults in the chart's _helpers.tpl" >&2
    exit 1
fi
