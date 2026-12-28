#!/usr/bin/env bash

# Tests bin/ci-claude-orchestrator-compat.sh offline, against a stand-in repository: its 1.0.0 server rejects an
# unknown actions key, as the real 0.8.0 rejected actions.allowed, its 1.1.0 server reads it, and its chart renders
# config.actions into a ConfigMap's config.json, leaving the new key out unless a value sets it. It passes when every
# release from OLDEST_RELEASE below the current VERSION loads the configs, and fails when one rejects them, and when no
# commit released OLDEST_RELEASE. Needs git, helm, yq and python3.
# Usage: bin/ci-claude-orchestrator-compat-test.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CHECK="${ROOT_DIR}/bin/ci-claude-orchestrator-compat.sh"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

repo="${work}/repo"
chart="${repo}/local-cluster/apps/claude-orchestrator/chart"
pkg="${repo}/images/claude-orchestrator/claude_orchestrator"
mkdir -p "${chart}/templates" "${pkg}"
printf '%s\n' 'apiVersion: v2' 'name: claude-orchestrator' 'version: 1.0.0' > "${chart}/Chart.yaml"
: > "${pkg}/__init__.py"
# chart <the configmap's config expression>
function chart() {
    printf '%s\n' 'config:' '  actions:' '    enabled: false' > "${chart}/values.yaml"
    cat > "${chart}/templates/configmap.yaml" <<CHART
apiVersion: v1
kind: ConfigMap
metadata:
  name: claude-orchestrator
data:
  config.json: {{ $1 | toJson | quote }}
CHART
}
# config_py <known actions keys, a Python list>: a loader that rejects any other actions key
function config_py() {
    cat > "${pkg}/config.py" <<PY
import json

KNOWN = $1


def load(path):
    with open(path) as f:
        data = json.load(f)
    unknown = set(data.get("actions", {})) - set(KNOWN)
    if unknown:
        raise ValueError(f"actions has unknown keys {sorted(unknown)}")
    return data
PY
}
# release <version>: commits the stand-in as that version
function release() {
    echo "$1" > "${repo}/images/claude-orchestrator/VERSION"
    git -C "${repo}" add -A
    git -C "${repo}" commit -q -m "$1"
}
git -C "${repo}" init -q -b main
git -C "${repo}" config user.email test@example.com
git -C "${repo}" config user.name test
chart '.Values.config'
config_py '["enabled"]'
release 1.0.0
config_py '["enabled", "allowed"]'
release 1.1.0
# A later commit that doesn't change the version, so the release commit, not the latest, is the one checked
echo "# later" >> "${pkg}/config.py"
git -C "${repo}" commit -q -am "later"

failures=0
# expect <pass|fail> <description> [<VAR=value>...]
function expect() {
    local want="$1" description="$2" got=pass
    shift 2
    if ! env REPO_DIR="${repo}" "$@" "${CHECK}" > "${work}/out" 2>&1; then
        got=fail
    fi
    if [[ "${got}" != "${want}" ]]; then
        echo "FAIL: ${description}: expected ${want}, got ${got}" >&2
        sed 's/^/    /' "${work}/out" >&2
        failures=$((failures + 1))
    fi
}

expect pass "1.0.0 loads a config with only the keys it knows" OLDEST_RELEASE=1.0.0
grep -q "^1.0.0, released by .*, loads the chart's actions config$" "${work}/out" ||
    { echo "FAIL: 1.0.0 wasn't checked" >&2; failures=$((failures + 1)); }
grep -q "^1.1.0" "${work}/out" &&
    { echo "FAIL: the current version, 1.1.0, was checked as an earlier release" >&2; failures=$((failures + 1)); }
expect fail "no commit released OLDEST_RELEASE" OLDEST_RELEASE=0.9.0
expect fail "OLDEST_RELEASE isn't x.y.z" OLDEST_RELEASE=latest

# A chart that always renders the new key, as #170's did
chart '(set (deepCopy .Values.config) "actions" (dict "enabled" false "allowed" (dict)))'
git -C "${repo}" commit -q -am "always render allowed"
expect fail "1.0.0 rejects the always rendered allowed, as 0.8.0 rejected #170's" OLDEST_RELEASE=1.0.0
expect pass "1.0.0 isn't checked once OLDEST_RELEASE is raised past it" OLDEST_RELEASE=1.1.0
# Once 1.2.0 is the current version, 1.1.0, which reads allowed, is checked too
echo 1.2.0 > "${repo}/images/claude-orchestrator/VERSION"
expect pass "1.1.0 reads allowed" OLDEST_RELEASE=1.1.0
grep -q "^1.1.0, released by" "${work}/out" ||
    { echo "FAIL: 1.1.0 wasn't checked below 1.2.0" >&2; failures=$((failures + 1)); }

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} test(s) failed" >&2
    exit 1
fi
echo "bin/ci-claude-orchestrator-compat.sh tests passed"
