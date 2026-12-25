#!/usr/bin/env bash

# Checks the Claude agent's orchestration server and session store, issue #118: its pytest tests, in a virtual
# environment, its Dockerfile with hadolint, its chart, local-cluster/apps/claude-orchestrator/chart, with helm lint,
# helm template and kubeconform, that the config.json the chart renders is one the server loads, with its runnerPrefix,
# and queuedRerunMinutes, local by default and aws when set, and its NetworkPolicy and image. Runs the agent's own session client, .github/actions/claude-agent/agent-session, against the server's
# session store, so the two agree on the API. Checks the image's version, images/claude-orchestrator/VERSION, is the
# chart's imageTag and appVersion, and, given a base commit, that a change to the image raises it, with
# bin/ci-arc-runner-version.sh. Installs hadolint and kubeconform with bin/ci-tools.sh. Needs python3, helm, yq and jq.
# Usage: bin/ci-claude-orchestrator.sh [<base commit> [<head commit>]]
# Version: 1.2

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
IMAGE_DIR="${ROOT_DIR}/images/claude-orchestrator"
CHART="${ROOT_DIR}/local-cluster/apps/claude-orchestrator/chart"
KUBERNETES_VERSION="${KUBERNETES_VERSION:-1.37.0}"

"${ROOT_DIR}/bin/ci-tools.sh" hadolint kubeconform
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
server_pid=""
function cleanup() {
    [[ -n "${server_pid}" ]] && kill "${server_pid}" 2> /dev/null || true
    rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

echo "--- pytest"
python3 -m venv "${work}/venv"
"${work}/venv/bin/pip" install -q -r "${IMAGE_DIR}/requirements-test.txt"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -m pytest -q -p no:cacheprovider) || fail "pytest"

echo "--- hadolint"
hadolint --failure-threshold warning "${IMAGE_DIR}/Dockerfile" || fail "hadolint"

echo "--- the chart"
cat > "${work}/repos.yaml" <<'VALUES'
config:
  repositories:
    - repo: pc-dae-gitops/mac-k8s
      namespace: claude-pc-dae-gitops-mac-k8s
      merge: true
    - repo: pc-dae-voters/voters
      namespace: claude-pc-dae-voters-voters
VALUES
helm lint "${CHART}" || fail "helm lint"
helm lint "${CHART}" -f "${work}/repos.yaml" || fail "helm lint with repositories"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator > "${work}/default.yaml" ||
    fail "helm template"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set global.corp.registry=registry.example.com/ --set storageClass=standard > "${work}/repos-out.yaml" ||
    fail "helm template with repositories"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set networkPolicy.enabled=false > "${work}/no-policy.yaml" || fail "helm template without the NetworkPolicy"
kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" \
    "${work}/default.yaml" "${work}/repos-out.yaml" "${work}/no-policy.yaml" || fail "kubeconform"
if helm template x "${CHART}" --set 'config.repositories[0].repo=not-a-repository' \
        --set 'config.repositories[0].namespace=ns' > /dev/null 2>&1; then
    fail "the chart renders a repository that isn't owner/name"
fi

# The config.json the server reads, loaded by the server's own code
yq 'select(.kind == "ConfigMap") | .data["config.json"]' "${work}/repos-out.yaml" > "${work}/config.json"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
c = config.load(sys.argv[1])
assert c.dry_run is True, "the chart must default to a dry run"
assert c.data_dir == "/data" and c.listen_port == 8080
assert c.runner_prefix == "local", "the chart must default to the kind cluster, runnerPrefix: local"
assert c.queued_rerun_minutes == 10, "the chart must set queuedRerunMinutes, 10, issue #128"
assert [(r.repo, r.namespace, r.merge) for r in c.repositories] == [
    ("pc-dae-gitops/mac-k8s", "claude-pc-dae-gitops-mac-k8s", True),
    ("pc-dae-voters/voters", "claude-pc-dae-voters-voters", False)], c.repositories
' "${work}/config.json") || fail "the chart's config.json isn't one the server loads, or not as expected"

[[ "$(yq '.config | has("runnerPrefix")' "${CHART}/values.yaml")" == true ]] ||
    fail "values.yaml doesn't declare config.runnerPrefix, aws-eks-voters' bin/ci-apps.sh relies on it"
# The EKS cluster's server
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.runnerPrefix=aws > "${work}/aws.yaml" || fail "helm template with runnerPrefix aws"
yq 'select(.kind == "ConfigMap") | .data["config.json"]' "${work}/aws.yaml" > "${work}/aws-config.json"
[[ "$(jq -r '.runnerPrefix' "${work}/aws-config.json")" == aws ]] ||
    fail "config.runnerPrefix=aws doesn't put \"runnerPrefix\": \"aws\" in config.json"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
assert config.load(sys.argv[1]).runner_prefix == "aws"
' "${work}/aws-config.json") || fail "the server doesn't load runnerPrefix aws from the chart's config.json"

[[ "$(yq 'select(.kind == "NetworkPolicy") | .spec.ingress[0].from[0].namespaceSelector.matchExpressions[0].values | join(",")' \
    "${work}/repos-out.yaml")" == "claude-pc-dae-gitops-mac-k8s,claude-pc-dae-voters-voters" ]] ||
    fail "the NetworkPolicy doesn't let exactly the repositories' namespaces in"
[[ "$(yq 'select(.kind == "NetworkPolicy") | .spec.ingress | length' "${work}/default.yaml")" == 0 ]] ||
    fail "without repositories the NetworkPolicy lets something in"
grep -q "kind: NetworkPolicy" "${work}/no-policy.yaml" && fail "networkPolicy.enabled=false still renders one"
version="$(tr -d '[:space:]' < "${IMAGE_DIR}/VERSION")"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' "${work}/default.yaml")" == \
    "paulcarltondae/claude-orchestrator:${version}" ]] || fail "the default image isn't Docker Hub's, at VERSION"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' "${work}/repos-out.yaml")" == \
    "registry.example.com/paulcarltondae/claude-orchestrator:${version}" ]] || fail "the image isn't the CORP_REGISTRY's"
[[ "$(yq '.appVersion' "${CHART}/Chart.yaml")" == "${version}" ]] || fail "the chart's appVersion isn't ${version}"
[[ "$(yq 'select(.kind == "ClusterRole") | .rules | to_json(0)' "${work}/default.yaml")" == \
    '[{"apiGroups":["authentication.k8s.io"],"resources":["tokenreviews"],"verbs":["create"]}]' ]] ||
    fail "the ClusterRole grants more than creating TokenReviews"
[[ "$(yq 'select(.kind == "Service") | .spec.type' "${work}/default.yaml")" == ClusterIP ]] ||
    fail "the session store isn't cluster-internal"

echo "--- the agent's session client against the session store"
# The server's session store, with a stub TokenReview: the-runner-token is claude-example-repository's runner's,
# another-runner another namespace's
cat > "${work}/serve.py" <<'PY'
import sys, time
from claude_orchestrator.config import parse
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve

users = {"the-runner-token": "claude-example-repository", "another-runner": "claude-other"}
def api(body):
    ns = users.get(body["spec"]["token"])
    if not ns:
        return {"status": {"authenticated": False}}
    return {"status": {"authenticated": True, "audiences": body["spec"]["audiences"],
                       "user": {"username": f"system:serviceaccount:{ns}:claude-runner-sa"}}}
config = parse({"repositories": [{"repo": "example/repository", "namespace": "claude-example-repository"},
                                 {"repo": "example/other", "namespace": "claude-other"}]})
server = serve(config, SessionStore(sys.argv[-2]), TokenReviewer("claude-session-store", api), port=0)
with open(sys.argv[-1], "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY
(cd "${IMAGE_DIR}" && exec "${work}/venv/bin/python" -I -c 'import sys; sys.path.insert(0, "."); exec(open(sys.argv[1]).read())' \
    "${work}/serve.py" "${work}/sessions" "${work}/port") &
server_pid=$!
for _ in $(seq 50); do [[ -s "${work}/port" ]] && break; sleep 0.1; done
port="$(cat "${work}/port" 2> /dev/null || true)"
if [[ -z "${port}" ]]; then
    fail "the session store didn't start"
else
    SESSION="${ROOT_DIR}/.github/actions/claude-agent/agent-session"
    sid="3b6c288d-a09c-4036-9b47-c0c2d2d1c046"
    ws="${work}/ws"
    mkdir -p "${ws}" "${work}/home1" "${work}/home2"
    project="$(cd "${ws}" && pwd -P)"
    project="${project//[^A-Za-z0-9]/-}"
    mkdir -p "${work}/home1/.claude/projects/${project}"
    printf '{"type":"user","sessionId":"%s","message":{"content":"x"}}\n' "${sid}" \
        > "${work}/home1/.claude/projects/${project}/${sid}.jsonl"
    printf '[{"type":"result","session_id":"%s"}]\n' "${sid}" > "${work}/exec.json"
    printf 'the-runner-token\n' > "${work}/token"
    printf 'another-runner\n' > "${work}/other-token"
    function client() {
        local home="$1" token="$2"
        shift 2
        env -i PATH="${PATH}" HOME="${work}/${home}" CLAUDE_AGENT_WORKSPACE="${ws}" CLAUDE_AGENT_NUMBER=12 \
            GITHUB_REPOSITORY=example/repository GITHUB_RUN_ID=99 \
            CLAUDE_AGENT_SESSION_STORE_URL="http://127.0.0.1:${port}" CLAUDE_AGENT_SESSION_TOKEN_FILE="${token}" \
            "${SESSION}" "$@" 2> /dev/null
    }
    [[ "$(client home1 "${work}/token" save "${work}/exec.json")" == "saved=true" ]] ||
        fail "agent-session couldn't save to the session store"
    [[ "$(client home2 "${work}/token" restore)" == $'session-id='"${sid}"$'\nfrom=12' ]] ||
        fail "agent-session couldn't restore from the session store"
    cmp -s "${work}/home1/.claude/projects/${project}/${sid}.jsonl" "${work}/home2/.claude/projects/${project}/${sid}.jsonl" ||
        fail "the restored session isn't the saved one"
    [[ "$(client home2 "${work}/other-token" restore)" == $'session-id=\nfrom=' ]] ||
        fail "another namespace's runner restored this repository's session"
    [[ "$(client home1 "${work}/other-token" save "${work}/exec.json")" == "saved=false" ]] ||
        fail "another namespace's runner saved this repository's session"
fi

echo "--- the image's version"
IMAGE_DIR=images/claude-orchestrator VALUES=local-cluster/apps/claude-orchestrator/chart/values.yaml VALUES_KEY=imageTag \
    "${ROOT_DIR}/bin/ci-arc-runner-version.sh" "$@" || fail "the image's version"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "claude-orchestrator checks passed"
