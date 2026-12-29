#!/usr/bin/env bash

# Checks the Claude agent's orchestration server and session store, issue #118: its pytest tests, in a virtual
# environment, its Dockerfile with hadolint, its chart, local-cluster/apps/claude-orchestrator/chart, with helm lint,
# helm template and kubeconform, that the config.json the chart renders is one the server loads, with its runnerPrefix,
# queuedRerunMinutes and the alert re-nudge values, issue #144, its merge waits and a repository's selfPaths, issue #165, versionFiles, issue #182, componentsFile, issue #189, and the events API's intakeNamespace, eventsAudience and acknowledge, issue #192, local by default and aws when set, and its NetworkPolicy and image. Runs the agent's own session client, .github/actions/claude-agent/agent-session, against the server's
# session store, so the two agree on the API, the intake job's send-event against its events API, issue #192, and the
# agent's recovery actions client, cluster-action, against its actions API, issue #136. Checks the chart's actions RBAC grants only the actions' verbs, that the chart's
# config.actions.kinds and allowed defaults are the server's, that the RBAC and admission policy follow a custom
# allowed, and that the chart and the server both refuse an invalid one, issue #166, that config.json leaves out the
# default kinds and allowed and that every earlier release from 0.8.0 loads it, bin/ci-claude-orchestrator-compat.sh,
# and its test, issue #183, and runs
# bin/test/claude-orchestrator-admission-test.sh, which checks the RBAC and admission policy against a real API server.
# Checks the image's version, images/claude-orchestrator/VERSION, is the
# chart's appVersion, and, given a base commit, that a change to the image raises it, with bin/ci-arc-runner-version.sh,
# and that the chart's default imageTag is latest, which the configuration repositories override, issue #153.
# Installs hadolint and kubeconform with bin/ci-tools.sh. Needs python3, helm, yq and jq.
# Usage: bin/ci-claude-orchestrator.sh [<base commit> [<head commit>]]
# Version: 1.10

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
      intakeNamespace: arc-pc-dae-gitops-mac-k8s-runners
      merge: true
      selfPaths:
        - local-cluster/apps/claude-orchestrator/
      versionFiles:
        - images/*/VERSION
    - repo: pc-dae-voters/voters
      componentsFile: ci/components.json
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
assert (c.alert_label, c.alert_renudge_minutes, c.alert_renudge_max) == ("alert", 60, 3), \
    "the chart must set alertLabel alert, alertRenudgeMinutes 60 and alertRenudgeMax 3, issue #144"
assert (c.merge_wait_minutes, c.merge_give_up_minutes) == (60, 360), \
    "the chart must set mergeWaitMinutes 60 and mergeGiveUpMinutes 360, issue #165"
assert [r.self_paths for r in c.repositories] == [["local-cluster/apps/claude-orchestrator/"], []], \
    "the repositories selfPaths must reach the server, issue #165"
assert [r.version_files for r in c.repositories] == [["images/*/VERSION"], ["VERSION", "*/VERSION"]], \
    "the repositories versionFiles must reach the server, and default to every VERSION file, issue #182"
assert [r.components_file for r in c.repositories] == [".github/merge-components.json", "ci/components.json"], \
    "the repositories componentsFile must reach the server, and default to .github/merge-components.json, issue #189"
assert [(r.intake_namespace, r.intake_service_account) for r in c.repositories] == [
    ("arc-pc-dae-gitops-mac-k8s-runners", "arc-runner-sa"), ("", "arc-runner-sa")], \
    "the repositories intakeNamespace must reach the server, issue #192"
assert (c.events_audience, c.acknowledge) == ("claude-orchestrator-events", False), \
    "the chart must set eventsAudience claude-orchestrator-events and default acknowledge to false, issue #192"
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
    "${work}/repos-out.yaml")" == "claude-pc-dae-gitops-mac-k8s,arc-pc-dae-gitops-mac-k8s-runners,claude-pc-dae-voters-voters" ]] ||
    fail "the NetworkPolicy doesn't let exactly the repositories' namespaces and intakeNamespaces in, issue #192"
[[ "$(yq 'select(.kind == "NetworkPolicy") | .spec.ingress | length' "${work}/default.yaml")" == 0 ]] ||
    fail "without repositories the NetworkPolicy lets something in"
grep -q "kind: NetworkPolicy" "${work}/no-policy.yaml" && fail "networkPolicy.enabled=false still renders one"
version="$(tr -d '[:space:]' < "${IMAGE_DIR}/VERSION")"
# The chart's default tag is latest, which CD moves only once a release is on Docker Hub. The configuration
# repositories pin imageTag, so a merge here doesn't deploy an image CD hasn't pushed yet, issue #153
[[ "$(yq '.imageTag' "${CHART}/values.yaml")" == "latest" ]] ||
    fail "the chart's default imageTag isn't latest, a merge would deploy an image CD may not have pushed yet"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' "${work}/default.yaml")" == \
    "paulcarltondae/claude-orchestrator:latest" ]] || fail "the default image isn't Docker Hub's latest"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image' "${work}/repos-out.yaml")" == \
    "registry.example.com/paulcarltondae/claude-orchestrator:latest" ]] || fail "the image isn't the CORP_REGISTRY's"
[[ "$(helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set imageTag=0.6.0 |
    yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].image')" == \
    "paulcarltondae/claude-orchestrator:0.6.0" ]] || fail "the configuration repositories' imageTag doesn't pin the image"
[[ "$(yq '.appVersion' "${CHART}/Chart.yaml")" == "${version}" ]] || fail "the chart's appVersion isn't ${version}"
[[ "$(yq 'select(.kind == "ClusterRole") | .rules | to_json(0)' "${work}/default.yaml")" == \
    '[{"apiGroups":["authentication.k8s.io"],"resources":["tokenreviews"],"verbs":["create"]}]' ]] ||
    fail "the ClusterRole grants more than creating TokenReviews"
[[ "$(yq 'select(.kind == "Service") | .spec.type' "${work}/default.yaml")" == ClusterIP ]] ||
    fail "the session store isn't cluster-internal"

echo "--- the recovery actions in the chart"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.actions.enabled=true > "${work}/actions.yaml" || fail "helm template with config.actions.enabled"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.actions.enabled=true --set admissionPolicy.enabled=false > "${work}/actions-no-policy.yaml" ||
    fail "helm template with config.actions.enabled and no admission policy"
helm lint "${CHART}" -f "${work}/repos.yaml" --set config.actions.enabled=true || fail "helm lint with actions"
kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" "${work}/actions.yaml" \
    "${work}/actions-no-policy.yaml" || fail "kubeconform with actions"
yq 'select(.kind == "ConfigMap") | .data["config.json"]' "${work}/actions.yaml" > "${work}/actions-config.json"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
c = config.load(sys.argv[1]).actions
assert c.enabled is True and c.dry_run is True, "actions must default to a dry run"
assert (c.max_per_hour, c.max_per_object, c.per_object_window_minutes, c.suspend_reminder_hours) == (10, 1, 1, 24), \
    f"the chart must allow 10 actions an hour per repository, and one a minute per object, issue #144: {c}"
for ns in ("kube-system", "flux-system", "vault", "external-secrets", "kyverno"):
    assert ns in c.denied_namespaces, ns
d = config.load(sys.argv[2]).actions
assert d.enabled is False and d.dry_run is True
' "${work}/actions-config.json" "${work}/config.json") || fail "the chart's actions config isn't one the server loads, or not as expected"
# Off by default: no actions RBAC and no policy
for f in default repos-out; do
    [[ "$(yq 'select(.kind == "ClusterRole") | .metadata.name' "${work}/${f}.yaml" | grep -c actions || true)" == 0 ]] ||
        fail "the actions ClusterRole renders without config.actions.enabled"
    grep -q "kind: ValidatingAdmissionPolicy" "${work}/${f}.yaml" && fail "the admission policy renders without config.actions.enabled"
done
grep -q "kind: ValidatingAdmissionPolicyBinding" "${work}/actions.yaml" || fail "config.actions.enabled doesn't render the admission policy's binding"
grep -q "kind: ValidatingAdmissionPolicy$" "${work}/actions-no-policy.yaml" && fail "admissionPolicy.enabled=false still renders it"
rules="$(yq 'select(.kind == "ClusterRole" and (.metadata.name | test("-actions$"))) | .rules' "${work}/actions.yaml")"
# No wildcards, no Secrets or other refused kinds, and only get, list, patch and delete. The one exception is
# delete-custom-resources' delete on every group, issue #163, which the admission policy narrows to a release's custom
# resources: exactly that rule, delete only, and only with the admission policy. yq's == treats * as a glob, hence test
wildcard='{"apiGroups":["*"],"resources":["*"],"verbs":["delete"]}'
[[ "$(yq -o json -I 0 '[.[] | select(.apiGroups | any_c(test("^\\*$")))]' <<< "${rules}")" == "[${wildcard}]" ]] ||
    fail "the actions ClusterRole's only wildcard isn't delete-custom-resources' delete on every group"
[[ -z "$(yq 'select(.kind == "ClusterRole" and (.metadata.name | test("-actions$"))) | .rules[] |
    select(.apiGroups | any_c(test("^\\*$")))' "${work}/actions-no-policy.yaml")" ]] ||
    fail "admissionPolicy.enabled=false still grants delete on every group"
rules="$(yq '[.[] | select(.apiGroups | any_c(test("^\\*$")) | not)]' <<< "${rules}")"
[[ "$(yq '[.[].verbs[]] | unique | sort | join(",")' <<< "${rules}")" == "delete,get,list,patch" ]] ||
    fail "the actions ClusterRole grants verbs other than get, list, patch and delete"
[[ "$(yq '[.[] | (.apiGroups[], .resources[], .verbs[]) | select(test("\*"))] | length' <<< "${rules}")" == 0 ]] ||
    fail "the actions ClusterRole has a wildcard"
[[ "$(yq '[.[].resources[]] | sort | join(",")' <<< "${rules}")" == \
    "daemonsets,deployments,gitrepositories,helmcharts,helmreleases,helmrepositories,jobs,kustomizations,ocirepositories,pods,replicasets,services,statefulsets" ]] ||
    fail "the actions ClusterRole grants resources other than the actions' kinds"
[[ "$(yq '[.[] | select(.verbs[] == "patch") | .resources[]] | sort | join(",")' <<< "${rules}")" == \
    "daemonsets,deployments,gitrepositories,helmcharts,helmreleases,helmrepositories,kustomizations,ocirepositories,statefulsets" ]] ||
    fail "the actions ClusterRole can patch something other than workloads and Flux objects"
[[ "$(yq '[.[] | select(.verbs[] == "delete") | .resources[]] | sort | join(",")' <<< "${rules}")" == \
    "daemonsets,deployments,jobs,pods,replicasets,services,statefulsets" ]] ||
    fail "the actions ClusterRole can delete something other than what a controller or Flux recreates"
[[ "$(yq 'select(.kind == "ValidatingAdmissionPolicy") | .spec.validations[2].expression' "${work}/actions.yaml")" == \
    *"'claude-orchestrator', 'claude-pc-dae-gitops-mac-k8s', 'claude-pc-dae-voters-voters', 'external-secrets', 'flux-system'"* ]] ||
    fail "the admission policy doesn't deny the server's, the repositories' and the default namespaces"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[0].name' "${work}/actions.yaml")" == POD_NAMESPACE ]] ||
    fail "the server isn't told its own namespace, POD_NAMESPACE"

echo "--- the recovery actions' verbs and kinds from config.actions.allowed and kinds, issue #166"
# The chart's defaults, values.yaml's, are the server's, today's actions
yq -o=json '.config.actions' "${CHART}/values.yaml" > "${work}/values-actions.json"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import json, sys
sys.path.insert(0, ".")
from claude_orchestrator import config
c = json.load(open(sys.argv[1]))
assert {v: tuple(k) for v, k in c["allowed"].items()} == config.DEFAULT_ALLOWED, c["allowed"]
kinds = {n: config.Kind(n, k["api"], k["plural"], tuple(k["aliases"])) for n, k in c["kinds"].items()}
assert kinds == config.DEFAULT_KINDS, kinds
' "${work}/values-actions.json") || fail "the chart's config.actions.kinds and allowed defaults aren't the server's"
# config.json leaves out kinds and allowed while they are the defaults, so a release before 0.10.0, which rejects
# them, still loads it, and the server applies the same defaults, issue #183. That they are left out also checks the
# chart's claude-orchestrator.newActionDefaults are values.yaml's
for rendered in config actions-config; do
    [[ "$(jq -c '.actions | (has("kinds"), has("allowed"))' "${work}/${rendered}.json" | tr '\n' ' ')" == "false false " ]] ||
        fail "the chart's ${rendered}.json has the default config.actions.kinds or allowed, which releases before 0.10.0 reject"
done
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
a = config.load(sys.argv[1]).actions
assert a.allowed == config.DEFAULT_ALLOWED and a.kinds == config.DEFAULT_KINDS
' "${work}/actions-config.json") || fail "the server doesn't apply the default kinds and allowed the chart leaves out"
# Turning a verb off renders allowed, without it
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set config.actions.allowed.restart=null |
    yq 'select(.kind == "ConfigMap") | .data["config.json"]' > "${work}/no-restart.json" ||
    fail "helm template with config.actions.allowed.restart=null"
[[ "$(jq -c '.actions | (has("kinds"), (.allowed | has("restart")), (.allowed | has("delete")))' "${work}/no-restart.json" |
    tr '\n' ' ')" == "false false true " ]] ||
    fail "config.actions.allowed.restart=null doesn't render allowed without restart, and without the default kinds"
cat > "${work}/custom-actions.yaml" <<'VALUES'
config:
  actions:
    enabled: true
    kinds:
      Certificate: {api: /apis/cert-manager.io/v1, plural: certificates, aliases: [cert]}
    allowed:
      restart: [Deployment]
      delete: [Pod, Certificate]
      reconcile: [Kustomization]
      force: null
      suspend: []
      resume: []
      uninstall-without-hooks: null
      delete-custom-resources: null
VALUES
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    -f "${work}/custom-actions.yaml" > "${work}/custom.yaml" || fail "helm template with a custom config.actions.allowed"
kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" "${work}/custom.yaml" ||
    fail "kubeconform with a custom config.actions.allowed"
[[ "$(yq 'select(.kind == "ClusterRole" and (.metadata.name | test("-actions$"))) | .rules | to_json(0)' "${work}/custom.yaml")" == \
    '[{"apiGroups":[""],"resources":["pods"],"verbs":["delete","get"]},{"apiGroups":["apps"],"resources":["deployments"],"verbs":["get","patch"]},{"apiGroups":["cert-manager.io"],"resources":["certificates"],"verbs":["delete","get"]},{"apiGroups":["kustomize.toolkit.fluxcd.io"],"resources":["kustomizations"],"verbs":["get","patch"]}]' ]] ||
    fail "the actions ClusterRole doesn't match a custom config.actions.allowed"
policy_vars="$(yq 'select(.kind == "ValidatingAdmissionPolicy") | .spec.variables | map({"key": .name, "value": .expression}) | from_entries' "${work}/custom.yaml")"
[[ "$(yq '.workload' <<< "${policy_vars}")" == "variables.resource in ['apps/deployments']" ]] ||
    fail "the admission policy's workloads don't follow allowed.restart"
[[ "$(yq '.flux' <<< "${policy_vars}")" == "variables.resource in ['kustomize.toolkit.fluxcd.io/kustomizations']" ]] ||
    fail "the admission policy's Flux objects don't follow allowed"
[[ "$(yq '.suspendable' <<< "${policy_vars}")" == false ]] || fail "the admission policy allows a suspend that is off"
[[ "$(yq '.uninstallWithoutHooks' <<< "${policy_vars}")" == "false &&"* ]] ||
    fail "the admission policy allows uninstall-without-hooks that is off"
[[ "$(yq '.deletable' <<< "${policy_vars}")" == "variables.resource in ['/pods', 'cert-manager.io/certificates'] &&"* ]] ||
    fail "the admission policy's deletes don't follow allowed.delete"
[[ "$(yq '.releaseCustomResource' <<< "${policy_vars}")" == false ]] ||
    fail "the admission policy allows delete-custom-resources' deletes that are off"
yq 'select(.kind == "ConfigMap") | .data["config.json"]' "${work}/custom.yaml" > "${work}/custom-config.json"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
a = config.load(sys.argv[1]).actions
assert a.allowed == {"restart": ("Deployment",), "delete": ("Pod", "Certificate"), "reconcile": ("Kustomization",)}, \
    a.allowed
assert a.lookup("cert").resource == "cert-manager.io/certificates"
' "${work}/custom-config.json") || fail "the server doesn't load the chart's custom config.actions.allowed as expected"
# An invalid allowed, kinds or deniedNamespaces fails the chart, as it fails the server's startup
for invalid in 'config.actions.allowed.force[0]=Deployment' 'config.actions.allowed.annotate[0]=Pod' \
    'config.actions.allowed.delete[0]=Widget' 'config.actions.allowed.delete[0]=Kustomization' \
    'config.actions.kinds.Creds.api=/api/v1,config.actions.kinds.Creds.plural=secrets,config.actions.allowed.delete[0]=Creds' \
    'config.actions.kinds.Deployment.api=/api/v1,config.actions.kinds.Deployment.plural=secrets,config.actions.allowed.delete[0]=Deployment' \
    'config.actions.kinds.Widget.api=https://example.com/x,config.actions.kinds.Widget.plural=widgets,config.actions.allowed.delete[0]=Widget' \
    'config.actions.deniedNamespaces[0]=voters'; do
    if helm template x "${CHART}" --set config.actions.enabled=true --set "${invalid}" > /dev/null 2>&1; then
        fail "the chart renders an invalid ${invalid}"
    fi
done

echo "--- earlier releases load the chart's config, issue #183"
PYTHON="${work}/venv/bin/python" "${ROOT_DIR}/bin/ci-claude-orchestrator-compat.sh" ||
    fail "an earlier release doesn't load the chart's config"
"${ROOT_DIR}/bin/ci-claude-orchestrator-compat-test.sh" || fail "bin/ci-claude-orchestrator-compat-test.sh"

echo "--- the recovery actions' RBAC and admission policy against a real API server"
PYTHON="${work}/venv/bin/python" "${ROOT_DIR}/bin/test/claude-orchestrator-admission-test.sh" ||
    fail "the recovery actions' RBAC and admission policy"

echo "--- the agent's session client against the session store"
# The server's session store, with a stub TokenReview: the-runner-token is claude-example-repository's runner's,
# another-runner another namespace's
# The actions API with a fake Kubernetes API that has one Deployment, voters/web, and logs its writes, and a fake GitHub
cat > "${work}/serve.py" <<'PY'
import json, sys, time
from claude_orchestrator.actions import Actions
from claude_orchestrator.config import parse
from claude_orchestrator.events import EventQueue, Events, Managed
from claude_orchestrator.kube import Kube
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve
from tests.fake import FakeGitHub

deployment = "/apis/apps/v1/namespaces/voters/deployments/web"
def kube(method, path, body, content_type):
    if method != "GET":
        with open(sys.argv[-3], "a") as f:
            f.write(json.dumps([method, path, body]) + "\n")
    if path == deployment:
        return 200, {"metadata": {"name": "web", "namespace": "voters", "uid": "u"}, "spec": {}}
    return 404, {"message": "not found"}
github = FakeGitHub()
github.on("GET", "/repos/example/repository/actions/organization-variables", {"variables": []})
github.on("GET", "/repos/example/repository/issues/12", {"number": 12, "state": "open"})

users = {"the-runner-token": ("claude-example-repository", "claude-runner-sa"),
         "another-runner": ("claude-other", "claude-runner-sa"),
         "the-intake-token": ("arc-example-repository-runners", "arc-runner-sa")}
def api(body):
    ns, sa = users.get(body["spec"]["token"], (None, None))
    if not ns:
        return {"status": {"authenticated": False}}
    return {"status": {"authenticated": True, "audiences": body["spec"]["audiences"],
                       "user": {"username": f"system:serviceaccount:{ns}:{sa}"}}}
config = parse({"repositories": [{"repo": "example/repository", "namespace": "claude-example-repository",
                                  "intakeNamespace": "arc-example-repository-runners"},
                                 {"repo": "example/other", "namespace": "claude-other"}],
                "dryRun": False, "actions": {"enabled": True, "dryRun": False}})
actions = Actions(config, Kube(kube), lambda repo: github.client(), "claude-orchestrator")
# The events API, issue #192, its queue in a file the script reads
queue = EventQueue(sys.argv[-2] + "/queue.json")
events = Events(TokenReviewer("claude-orchestrator-events", api), queue, Managed(config, lambda repo: github.client()))
server = serve(config, SessionStore(sys.argv[-2]), TokenReviewer("claude-session-store", api), port=0,
               actions=actions, events=events)
with open(sys.argv[-1], "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
PY
(cd "${IMAGE_DIR}" && exec "${work}/venv/bin/python" -I -c 'import sys; sys.path.insert(0, "."); exec(open(sys.argv[1]).read())' \
    "${work}/serve.py" "${work}/kube.log" "${work}/sessions" "${work}/port") &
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

    echo "--- the intake job's send-event against the events API, issue #192"
    SEND="${ROOT_DIR}/.github/actions/claude-intake/send-event"
    printf 'the-intake-token\n' > "${work}/intake-token"
    jq -n '{action: "created", sender: {login: "human"}, issue: {number: 12, id: 1200},
        comment: {id: 101, html_url: "https://github.com/example/repository/issues/12#issuecomment-101",
                  created_at: "2026-12-28T17:22:01Z", body: "@claude please"}}' > "${work}/comment-event.json"
    function send_event() {
        local token="$1"
        : > "${work}/send.gh"
        env -i PATH="${PATH}" GITHUB_EVENT_NAME=issue_comment GITHUB_EVENT_PATH="${work}/comment-event.json" \
            GITHUB_REPOSITORY=example/repository GITHUB_RUN_ID=99 GITHUB_RUN_ATTEMPT=1 GITHUB_OUTPUT="${work}/send.gh" \
            CLAUDE_ORCHESTRATOR_EVENTS_URL="http://127.0.0.1:${port}" CLAUDE_ORCHESTRATOR_EVENTS_TOKEN_FILE="${token}" \
            CLAUDE_INTAKE_RETRY_SECONDS=0 "${SEND}" > "${work}/send.out" 2>&1
        sed -n 's/^outcome=//p' "${work}/send.gh"
    }
    [[ "$(send_event "${work}/intake-token")" == queued ]] ||
        fail "send-event couldn't send an event to the events API: $(cat "${work}/send.out")"
    # A rerun of the intake job: stored once
    [[ "$(send_event "${work}/intake-token")" == queued ]] || fail "send-event's rerun wasn't accepted"
    [[ "$(jq -c '.items["example/repository#12"].events | map([.id, .sender, .runId])' "${work}/sessions/queue.json" 2> /dev/null)" == \
        '[["issue_comment:101","human","99"]]' ]] ||
        fail "the events API didn't store the intake job's event once: $(cat "${work}/sessions/queue.json" 2> /dev/null)"
    # The Claude runner's token isn't the intake job's: refused, the step fails, the agent still runs
    [[ "$(send_event "${work}/token")" == refused ]] || fail "the events API took an event with the Claude runner's token"

    echo "--- the agent's cluster-action against the actions API"
    ACTION="${ROOT_DIR}/.github/actions/claude-agent/cluster-action"
    function action() {
        local token="$1"
        shift
        env -i PATH="${PATH}" GITHUB_REPOSITORY=example/repository \
            CLAUDE_AGENT_SESSION_STORE_URL="http://127.0.0.1:${port}" CLAUDE_AGENT_SESSION_TOKEN_FILE="${token}" \
            "${ACTION}" "$@"
    }
    out="$(action "${work}/token" 12 restart deployment/web -n voters --reason "it's stuck, see the logs" 2>&1)" ||
        fail "cluster-action restart failed: ${out}"
    [[ "${out}" == "Restarted Deployment voters/web" ]] || fail "cluster-action restart printed: ${out}"
    [[ "$(jq -c '.[2].spec.template.metadata.annotations | keys' "${work}/kube.log" 2> /dev/null)" == \
        '["kubectl.kubernetes.io/restartedAt"]' ]] || fail "the restart didn't patch only restartedAt"
    if out="$(action "${work}/token" 12 delete secret/creds -n voters --reason "x" 2>&1)"; then
        fail "cluster-action deleted a Secret"
    else
        [[ "${out}" == *"refused, 400"* ]] || fail "cluster-action's refusal of a Secret printed: ${out}"
    fi
    action "${work}/other-token" 12 restart deployment/web -n voters --reason "x" > /dev/null 2>&1 &&
        fail "another namespace's runner restarted this repository's Deployment"
    action "${work}/token" 12 restart deployment/web -n flux-system --reason "x" > /dev/null 2>&1 &&
        fail "cluster-action acted in flux-system"
    rc=0
    action "${work}/token" 12 restart deployment/web -n voters > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 2 ]] || fail "cluster-action without --reason exited ${rc}, not 2"
    rc=0
    env -i PATH="${PATH}" GITHUB_REPOSITORY=example/repository "${ACTION}" 12 restart deployment/web -n voters \
        --reason x > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 1 ]] || fail "cluster-action without a server exited ${rc}, not 1"
    [[ "$(wc -l < "${work}/kube.log")" == 1 ]] || fail "the refused actions wrote to the Kubernetes API"
fi

echo "--- the image's version"
# The chart's appVersion is the version, its imageTag is latest, see above
IMAGE_DIR=images/claude-orchestrator VALUES=local-cluster/apps/claude-orchestrator/chart/Chart.yaml VALUES_KEY=appVersion \
    "${ROOT_DIR}/bin/ci-arc-runner-version.sh" "$@" || fail "the image's version"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "claude-orchestrator checks passed"
