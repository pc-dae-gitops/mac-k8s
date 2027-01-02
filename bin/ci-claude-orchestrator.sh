#!/usr/bin/env bash

# Checks the Claude agent's orchestration server and session store, issue #118: its pytest tests, in a virtual
# environment, its Dockerfile with hadolint, its chart, local-cluster/apps/claude-orchestrator/chart, with helm lint,
# helm template and kubeconform, that the config.json the chart renders is one the server loads, with its runnerPrefix,
# queuedRerunMinutes and the alert re-nudge values, issue #144, its merge waits and a repository's selfPaths, issue #165, versionFiles, issue #182, and componentsFile, issue #189, local by default and aws when set, and its NetworkPolicy and image. Runs the agent's own session client, .github/actions/claude-agent/agent-session, against the server's
# session store, so the two agree on the API, and the agent's recovery actions client, cluster-action, against its
# actions API, issue #136. Checks the chart's actions RBAC grants only the actions' verbs, that the chart's
# config.actions.kinds and allowed defaults are the server's, that the RBAC and admission policy follow a custom
# allowed, and that the chart and the server both refuse an invalid one, issue #166, that delete-orphaned grants only
# get and delete on its kinds and its own admission rule, issue #242, that config.json leaves out the
# default kinds and allowed and that every earlier release from 0.8.0 loads it, bin/ci-claude-orchestrator-compat.sh,
# and its test, issue #183, that the chart renders giveUpIssues and LOG_FORMAT json, refuses another logFormat, and that
# the server with LOG_FORMAT=json logs one JSON object per line, issue #252, that the alert context bundle's
# ClusterRole only lists pods, events, HelmReleases and Kustomizations, that pods' logs are read only in its
# logNamespaces, none by default, with a Role in each, and that the chart's contextBundle is the server's, issue #251,
# that the agent's mcp-config configures the server's MCP server, issue #259, whose tools list, call and refuse
# invalid tokens, that the scheduler's ClusterRole reads the nodes' metrics and that its CPU gate's keys, maxNodeCpu,
# cpuCalmSeconds and agentCpu, stay out of the default rules and load when set, issue #260, and runs
# bin/test/claude-orchestrator-admission-test.sh, which checks the RBAC and admission policy against a real API server.
# Checks the daily review, issue #250: config.dailyReview is left out of config.json while it is off, the server loads
# it when it is on, its scheduler class is below issue, and newRelicApiKeySecret mounts the key's Secret as an optional
# volume, not subPath, whose file NEW_RELIC_API_KEY_FILE names, so a Secret synced after the pod started is used.
# Checks the image's version, images/claude-orchestrator/VERSION, is the
# chart's appVersion, and, given a base commit, that a change to the image raises it, with bin/ci-arc-runner-version.sh,
# and that the chart's default imageTag is latest, which the configuration repositories override, issue #153.
# Installs hadolint and kubeconform with bin/ci-tools.sh. Needs python3, helm, yq and jq.
# Usage: bin/ci-claude-orchestrator.sh [<base commit> [<head commit>]]
# Checks the self rollout check's settings reach the server, and its Role only gets the server's own HelmRelease,
# issue #253. Runs the agent's start-issue, and the MCP server's start_issue, against the server's start API, issue #267.
# Version: 1.16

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
      selfPaths:
        - local-cluster/apps/claude-orchestrator/
      selfVersionFile: images/claude-orchestrator/VERSION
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
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/repos-out.yaml" > "${work}/config.json"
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
assert (c.rollout_check, c.rollout_timeout_minutes, c.rollout_helm_release) == ("self", 90, "claude-orchestrator"), \
    "the chart must set rolloutCheck self, rolloutTimeoutMinutes 90 and rolloutHelmRelease claude-orchestrator, issue #253"
assert [r.self_version_file for r in c.repositories] == ["images/claude-orchestrator/VERSION"] * 2, \
    "the repositories selfVersionFile must reach the server, and default to images/claude-orchestrator/VERSION, issue #253"
assert [r.version_files for r in c.repositories] == [["images/*/VERSION"], ["VERSION", "*/VERSION"]], \
    "the repositories versionFiles must reach the server, and default to every VERSION file, issue #182"
assert [r.components_file for r in c.repositories] == [".github/merge-components.json", "ci/components.json"], \
    "the repositories componentsFile must reach the server, and default to .github/merge-components.json, issue #189"
g = c.give_up_issues
assert (g.enabled, g.max_per_day, g.reopen_hours) == (True, 10, 24), "the chart must set giveUpIssues, issue #252"
assert g.kinds == {"merge": True, "queuedRerun": True, "failedRerun": True, "stillFiring": True}, g.kinds
assert [(r.repo, r.namespace, r.merge) for r in c.repositories] == [
    ("pc-dae-gitops/mac-k8s", "claude-pc-dae-gitops-mac-k8s", True),
    ("pc-dae-voters/voters", "claude-pc-dae-voters-voters", False)], c.repositories
' "${work}/config.json") || fail "the chart's config.json isn't one the server loads, or not as expected"

# The log format, issue #252: json by default, text when set, nothing else
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[] | select(.name == "LOG_FORMAT") |
    .value' "${work}/repos-out.yaml")" == json ]] || fail "the chart must set LOG_FORMAT json by default, issue #252"
[[ "$(helm template x "${CHART}" --set logFormat=text | yq 'select(.kind == "StatefulSet") |
    .spec.template.spec.containers[0].env[] | select(.name == "LOG_FORMAT") | .value')" == text ]] ||
    fail "logFormat=text must set LOG_FORMAT text"
if helm template x "${CHART}" --set logFormat=xml > /dev/null 2>&1; then
    fail "the chart must refuse logFormat xml"
fi
# The server logs JSON lines with LOG_FORMAT=json: without the App's credentials it logs an error and exits 1
(cd "${IMAGE_DIR}" && env -u GITHUB_APP_ID -u GITHUB_APP_PRIVATE_KEY -u GITHUB_TOKEN LOG_FORMAT=json \
    "${work}/venv/bin/python" -m claude_orchestrator --config "${work}/config.json" --once \
    > /dev/null 2> "${work}/json.log") && fail "the server polled without the App's credentials"
jq -e -s 'length > 0 and all(.[]; has("time") and has("level") and has("logger") and has("message")) and
    any(.[]; .level == "ERROR" and .event == "no_github_app")' "${work}/json.log" > /dev/null ||
    { cat "${work}/json.log" >&2; fail "LOG_FORMAT=json didn't log JSON lines with time, level, logger, message and event"; }
[[ "$(yq '.config | has("runnerPrefix")' "${CHART}/values.yaml")" == true ]] ||
    fail "values.yaml doesn't declare config.runnerPrefix, aws-eks-voters' bin/ci-apps.sh relies on it"
# The EKS cluster's server
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.runnerPrefix=aws > "${work}/aws.yaml" || fail "helm template with runnerPrefix aws"
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/aws.yaml" > "${work}/aws-config.json"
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
[[ "$(yq 'select(.kind == "ClusterRole" and (.metadata.name | test("-token-review$"))) | .rules | to_json(0)' "${work}/default.yaml")" == \
    '[{"apiGroups":["authentication.k8s.io"],"resources":["tokenreviews"],"verbs":["create"]}]' ]] ||
    fail "the ClusterRole grants more than creating TokenReviews"

echo "--- the self rollout check in the chart, issue #253"
# Its Role gets only the server's own HelmRelease, in its own namespace, and only with rolloutCheck self
[[ "$(yq 'select(.kind == "Role" and .metadata.name == "claude-orchestrator-rollout") | .metadata.namespace + " " + (.rules | to_json(0))' "${work}/default.yaml")" == \
    'claude-orchestrator [{"apiGroups":["helm.toolkit.fluxcd.io"],"resources":["helmreleases"],"resourceNames":["claude-orchestrator"],"verbs":["get"]}]' ]] ||
    fail "the rollout Role doesn't get only the claude-orchestrator HelmRelease in the server's namespace"
[[ "$(yq 'select(.kind == "RoleBinding" and .metadata.name == "claude-orchestrator-rollout") | .subjects[0].name + "," + .roleRef.name' "${work}/default.yaml")" == \
    "claude-orchestrator,claude-orchestrator-rollout" ]] || fail "the rollout RoleBinding isn't the server's"
for setting in config.rolloutCheck=agent config.rolloutHelmRelease=; do
    [[ "$(helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set "${setting}" |
        yq ea '[select(.metadata.name == "claude-orchestrator-rollout")] | length')" == 0 ]] ||
        fail "${setting} still renders the rollout Role"
done
if helm template x "${CHART}" --set config.rolloutCheck=both > /dev/null 2>&1; then
    fail "the chart renders rolloutCheck both, only self or agent"
fi
# The image has its VERSION, which the server checks against the version a self-merge releases
grep -q '^COPY VERSION ./VERSION$' "${IMAGE_DIR}/Dockerfile" ||
    fail "the Dockerfile doesn't copy VERSION into the image, the server can't tell its own version"
grep -qx VERSION "${IMAGE_DIR}/.dockerignore" && fail ".dockerignore leaves VERSION out of the image"

echo "--- the scheduler in the chart, issue #204"
# Its ClusterRole only reads nodes, lists pods and reads the nodes' metrics, issue #260, and only with readCluster
[[ "$(yq 'select(.kind == "ClusterRole" and (.metadata.name | test("-scheduler$"))) | .rules | to_json(0)' "${work}/default.yaml")" == \
    '[{"apiGroups":[""],"resources":["nodes"],"verbs":["get","list"]},{"apiGroups":[""],"resources":["pods"],"verbs":["list"]},{"apiGroups":["metrics.k8s.io"],"resources":["nodes"],"verbs":["get","list"]}]' ]] ||
    fail "the scheduler's ClusterRole grants more than reading nodes, listing pods and reading the nodes' metrics"
[[ "$(yq ea '[select(.kind == "ClusterRole")] | length' "${work}/default.yaml")" == 3 ]] ||
    fail "the chart renders a ClusterRole other than the TokenReview, scheduler and context bundle ones by default"
[[ "$(helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set scheduler.readCluster=false |
    yq ea '[select((.kind == "ClusterRole" or .kind == "ClusterRoleBinding") and (.metadata.name | test("-scheduler$")))] | length')" == 0 ]] ||
    fail "scheduler.readCluster=false still renders the scheduler's ClusterRole"

echo "--- the alert context bundle in the chart, issue #251"
# Its ClusterRole only lists pods, events, HelmReleases and Kustomizations and reads pods' logs, only when enabled
[[ "$(yq 'select(.kind == "ClusterRole" and (.metadata.name | test("-context$"))) | .rules | to_json(0)' "${work}/default.yaml")" == \
    '[{"apiGroups":[""],"resources":["pods","events"],"verbs":["list"]},{"apiGroups":["helm.toolkit.fluxcd.io"],"resources":["helmreleases"],"verbs":["list"]},{"apiGroups":["kustomize.toolkit.fluxcd.io"],"resources":["kustomizations"],"verbs":["list"]}]' ]] ||
    fail "the context bundle's ClusterRole grants more than listing pods, events, HelmReleases and Kustomizations"
# Pods' logs: no Role by default, and with logNamespaces one Role and RoleBinding in each, get pods/log and no more.
# The self rollout check's own Role and RoleBinding, claude-orchestrator-rollout, are checked in its section, issue #253
[[ "$(yq ea '[select((.kind == "Role" or .kind == "RoleBinding") and .metadata.name != "claude-orchestrator-rollout")] | length' "${work}/default.yaml")" == 0 ]] ||
    fail "the chart grants reading pods' logs without config.contextBundle.logNamespaces"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator \
    --set 'config.contextBundle.logNamespaces={voters,web}' > "${work}/logs.yaml" || fail "helm template with logNamespaces"
[[ "$(yq 'select(.kind == "Role" and .metadata.name != "claude-orchestrator-rollout") | .metadata.namespace + ":" + (.rules | to_json(0))' "${work}/logs.yaml" | grep -v '^---$' | paste -sd ' ')" == \
    'voters:[{"apiGroups":[""],"resources":["pods/log"],"verbs":["get"]}] web:[{"apiGroups":[""],"resources":["pods/log"],"verbs":["get"]}]' ]] ||
    fail "config.contextBundle.logNamespaces doesn't render a Role with only get pods/log in exactly each of them"
[[ "$(yq 'select(.kind == "RoleBinding" and .metadata.name != "claude-orchestrator-rollout") | .metadata.namespace + ":" + (.subjects | to_json(0))' "${work}/logs.yaml" | grep -v '^---$' | paste -sd ' ')" == \
    'voters:[{"kind":"ServiceAccount","name":"claude-orchestrator","namespace":"claude-orchestrator"}] web:[{"kind":"ServiceAccount","name":"claude-orchestrator","namespace":"claude-orchestrator"}]' ]] ||
    fail "the logNamespaces' RoleBindings aren't each bound to the server's ServiceAccount alone"
kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" "${work}/logs.yaml" || fail "kubeconform with logNamespaces"
if helm template x "${CHART}" --set 'config.contextBundle.logNamespaces={Bad_NS}' > /dev/null 2>&1; then
    fail "the chart renders a logNamespaces entry that isn't a namespace name"
fi
[[ "$(yq 'select(.kind == "ClusterRoleBinding" and (.metadata.name | test("-context$"))) | .subjects | to_json(0)' "${work}/default.yaml")" == \
    '[{"kind":"ServiceAccount","name":"claude-orchestrator","namespace":"claude-orchestrator"}]' ]] ||
    fail "the context bundle's ClusterRole isn't bound to the server's ServiceAccount alone"
[[ "$(helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set config.contextBundle.enabled=false |
    yq ea '[select(.metadata.name | test("-context$"))] | length')" == 0 ]] ||
    fail "config.contextBundle.enabled=false still renders the context bundle's ClusterRole"
# The chart's defaults are the server's, and a custom value reaches it
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/default.yaml" \
    > "${work}/default-config.json"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator \
    --set 'config.contextBundle.repositories[0]=pc-dae-voters/voters' --set config.contextBundle.cluster=kind-local \
    --set 'config.contextBundle.logNamespaces={voters}' |
    yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' \
    > "${work}/context-config.json"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set config.contextBundle.logLines=-1 |
    yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' \
    > "${work}/bad-context-config.json"
(cd "${IMAGE_DIR}" && "${work}/venv/bin/python" -I -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
from claude_orchestrator.context import BundleConfig
assert config.load(sys.argv[1]).context_bundle == BundleConfig(), "the chart contextBundle defaults differ from the server defaults"
b = config.load(sys.argv[2]).context_bundle
assert (b.repositories, b.cluster, b.log_namespaces) == (["pc-dae-voters/voters"], "kind-local", ["voters"]), b
d = config.load(sys.argv[1]).context_bundle
assert (d.cluster, d.log_namespaces) == ("", []), "by default the bundle must read neither the cluster nor any logs"
try:
    config.load(sys.argv[3])
    raise SystemExit("the server takes contextBundle.logLines -1")
except ValueError:
    pass
' "${work}/default-config.json" "${work}/context-config.json" "${work}/bad-context-config.json") ||
    fail "the chart's contextBundle isn't what the server loads, or an invalid one is taken"
# Its rules, a ConfigMap of their own mounted as a directory, so a change reaches the server without a restart, and
# the server loads them
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator-scheduler") | .data["scheduler.json"]' \
    "${work}/default.yaml" > "${work}/scheduler.json"
(cd "${IMAGE_DIR}" && "${PYTHON:-python3}" -c '
import json, sys
sys.path.insert(0, ".")
from claude_orchestrator.scheduler import parse_rules
rules = parse_rules(json.load(open(sys.argv[1])))
assert [c["name"] for c in rules["classes"]] == ["alert", "pull-request", "issue"], rules["classes"]
assert rules["enabled"] and rules["maxRuns"] == 2 and rules["pause"]["enabled"]
assert (rules["maxNodeCpu"], rules["cpuCalmSeconds"], rules["agentCpu"]) == ("70%", 30, "500m"), "the CPU gate, issue #260, is off by default"
' "${work}/scheduler.json") || fail "the chart's scheduler rules aren't ones the server loads, or not the defaults"
# The CPU gate's keys, issue #260, stay out of the chart's default rules, which a server before 0.23.0 refuses, and a
# value set in the configuration repository reaches the server, which refuses an invalid one
yq -e 'has("maxNodeCpu") or has("cpuCalmSeconds") or has("agentCpu")' "${work}/scheduler.json" > /dev/null 2>&1 &&
    fail "the chart's default scheduler rules render maxNodeCpu, cpuCalmSeconds or agentCpu, which a server before 0.23.0 refuses"
for cpu in '80%' 'lots'; do
    helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator --set-string "scheduler.maxNodeCpu=${cpu}" \
        --set scheduler.cpuCalmSeconds=45 --set scheduler.agentCpu=250m |
        yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator-scheduler") | .data["scheduler.json"]' \
        > "${work}/cpu-scheduler.json" || fail "helm template with scheduler.maxNodeCpu ${cpu}"
    (cd "${IMAGE_DIR}" && "${PYTHON:-python3}" -c '
import json, sys
sys.path.insert(0, ".")
from claude_orchestrator.scheduler import parse_rules
try:
    rules = parse_rules(json.load(open(sys.argv[1])))
except ValueError:
    sys.exit(0 if sys.argv[2] == "lots" else 1)
sys.exit(0 if (sys.argv[2], rules["maxNodeCpu"], rules["cpuCalmSeconds"], rules["agentCpu"]) == ("80%", "80%", 45, "250m") else 1)
' "${work}/cpu-scheduler.json" "${cpu}") || fail "scheduler.maxNodeCpu ${cpu} isn't loaded, or refused, as it should be"
done
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].volumeMounts[] | select(.name == "scheduler") | .mountPath + "," + (.subPath // "")' "${work}/default.yaml")" == \
    "/etc/claude-orchestrator-scheduler," ]] ||
    fail "the scheduler's rules aren't mounted as a directory at /etc/claude-orchestrator-scheduler"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.metadata.annotations | keys | join(",")' "${work}/default.yaml")" == \
    *scheduler* ]] && fail "a change to the scheduler's rules restarts the server"
if helm template x "${CHART}" --set scheduler.maxRuns=-1 > "${work}/bad-scheduler.yaml" 2> /dev/null; then
    yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator-scheduler") | .data["scheduler.json"]' \
        "${work}/bad-scheduler.yaml" > "${work}/bad-scheduler.json"
    (cd "${IMAGE_DIR}" && "${PYTHON:-python3}" -c '
import json, sys
sys.path.insert(0, ".")
from claude_orchestrator.scheduler import parse_rules
try:
    parse_rules(json.load(open(sys.argv[1])))
except ValueError:
    sys.exit(0)
sys.exit(1)
' "${work}/bad-scheduler.json") || fail "the server takes scheduler rules with maxRuns -1"
fi
# The events API: each repository's eventsNamespace, the general runners', reaches the server
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator \
    --set 'config.repositories[0].repo=a/b' --set 'config.repositories[0].namespace=claude-a-b' \
    --set 'config.repositories[0].eventsNamespace=arc-a-b-runners' --set 'networkPolicy.statusFrom[0]=ops' \
    > "${work}/events.yaml" || fail "helm template with an eventsNamespace"
[[ "$(yq 'select(.kind == "NetworkPolicy") | .spec.ingress[0].from[0].namespaceSelector.matchExpressions[0].values | join(",")' \
    "${work}/events.yaml")" == "claude-a-b,arc-a-b-runners,ops" ]] ||
    fail "the NetworkPolicy doesn't let the repository's eventsNamespace and statusFrom in"
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/events.yaml" \
    > "${work}/events-config.json"
(cd "${IMAGE_DIR}" && "${PYTHON:-python3}" -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
c = config.load(sys.argv[1])
assert c.events_repository_for("arc-a-b-runners", "arc-runner-sa").repo == "a/b"
assert c.events_repository_for("claude-a-b", "claude-runner-sa") is None
' "${work}/events-config.json") || fail "the server doesn't map the eventsNamespace's runners to their repository"
[[ "$(yq 'select(.kind == "Service") | .spec.type' "${work}/default.yaml")" == ClusterIP ]] ||
    fail "the session store isn't cluster-internal"

echo "--- the daily review in the chart, issue #250"
# Off by default, and then left out of config.json, so an earlier release sees no change
[[ "$(yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' \
    "${work}/default.yaml" | jq 'has("dailyReview")')" == false ]] ||
    fail "config.json has dailyReview while config.dailyReview.enabled is false"
grep -q NEW_RELIC_API_KEY <<< "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[].name' \
    "${work}/default.yaml")" && fail "the server gets a New Relic key without newRelicApiKeySecret.name"
[[ "$(yq ea '[select(.kind == "StatefulSet") | .spec.template.spec.volumes[] | select(.name == "newrelic")] | length' \
    "${work}/default.yaml")" == 0 ]] || fail "the chart mounts a New Relic Secret without newRelicApiKeySecret.name"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.dailyReview.enabled=true --set config.dailyReview.maxIssues=2 \
    --set config.dailyReview.newRelic.accountId=8638414 --set config.dailyReview.newRelic.region=EU \
    --set config.dailyReview.newRelic.cluster=kind --set newRelicApiKeySecret.name=claude-newrelic \
    > "${work}/review.yaml" || fail "helm template with config.dailyReview.enabled"
kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" "${work}/review.yaml" ||
    fail "kubeconform with config.dailyReview.enabled"
# The key's Secret is an optional volume, not an environment variable, which a pod reads only when it starts: the kind
# cluster's server started before its Secret synced and ran its first review without it, issue #250
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.volumes[] | select(.name == "newrelic") | .secret |
    .secretName + "," + (.optional | tostring) + "," + (.items | map(.key + ":" + .path) | join(";"))' \
    "${work}/review.yaml")" == "claude-newrelic,true,new_relic_api_key:new_relic_api_key" ]] ||
    fail "newRelicApiKeySecret doesn't mount its Secret as an optional volume with the key's file"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].volumeMounts[] | select(.name == "newrelic") |
    .mountPath + "," + (.subPath // "") + "," + (.readOnly | tostring)' "${work}/review.yaml")" == \
    "/etc/claude-orchestrator-newrelic,,true" ]] ||
    fail "the New Relic Secret isn't mounted read only as a directory, not subPath, which the kubelet wouldn't update"
[[ "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[] | select(.name == "NEW_RELIC_API_KEY_FILE") |
    .value' "${work}/review.yaml")" == "/etc/claude-orchestrator-newrelic/new_relic_api_key" ]] ||
    fail "NEW_RELIC_API_KEY_FILE doesn't name the mounted key's file"
grep -qx NEW_RELIC_API_KEY <<< "$(yq 'select(.kind == "StatefulSet") | .spec.template.spec.containers[0].env[].name' \
    "${work}/review.yaml")" && fail "the key is still an environment variable, read only when the pod starts"
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/review.yaml" \
    > "${work}/review-config.json"
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator-scheduler") | .data["scheduler.json"]' \
    "${work}/review.yaml" > "${work}/review-scheduler.json"
(cd "${IMAGE_DIR}" && "${PYTHON:-python3}" -c '
import json, sys
sys.path.insert(0, ".")
from claude_orchestrator import config
from claude_orchestrator.scheduler import parse_rules, with_daily_review
c = config.load(sys.argv[1])
r = c.daily_review
assert (r.enabled, r.time, r.max_issues, r.model, r.priority, r.dry_run) == (True, "06:00", 2, "sonnet", 50, False), r
assert (r.newrelic_account, r.newrelic_region, r.newrelic_cluster) == ("8638414", "EU", "kind"), r
rules = with_daily_review(parse_rules(json.load(open(sys.argv[2]))), c)
classes = [(k["name"], k["priority"]) for k in rules["classes"]]
assert classes == [("alert", 300), ("pull-request", 200), ("daily-review", 50), ("issue", 100)], classes
' "${work}/review-config.json" "${work}/review-scheduler.json") ||
    fail "the server doesn't load the chart's dailyReview, or its scheduler class isn't below issue"
if helm template x "${CHART}" -f "${work}/repos.yaml" --set config.dailyReview.enabled=true \
    --set config.dailyReview.time=6am > "${work}/bad-review.yaml" 2> /dev/null; then
    yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' \
        "${work}/bad-review.yaml" > "${work}/bad-review.json"
    (cd "${IMAGE_DIR}" && "${PYTHON:-python3}" -c '
import sys
sys.path.insert(0, ".")
from claude_orchestrator import config
try:
    config.load(sys.argv[1])
except ValueError:
    sys.exit(0)
sys.exit(1)
' "${work}/bad-review.json") || fail "the server takes a dailyReview.time of 6am"
fi

echo "--- the recovery actions in the chart"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.actions.enabled=true > "${work}/actions.yaml" || fail "helm template with config.actions.enabled"
helm template claude-orchestrator "${CHART}" --namespace claude-orchestrator -f "${work}/repos.yaml" \
    --set config.actions.enabled=true --set admissionPolicy.enabled=false > "${work}/actions-no-policy.yaml" ||
    fail "helm template with config.actions.enabled and no admission policy"
helm lint "${CHART}" -f "${work}/repos.yaml" --set config.actions.enabled=true || fail "helm lint with actions"
kubeconform -strict -summary -kubernetes-version "${KUBERNETES_VERSION}" "${work}/actions.yaml" \
    "${work}/actions-no-policy.yaml" || fail "kubeconform with actions"
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/actions.yaml" > "${work}/actions-config.json"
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
    "daemonsets,deployments,gitrepositories,helmcharts,helmreleases,helmrepositories,jobs,kustomizations,ocirepositories,pods,pushsecrets,replicasets,services,statefulsets" ]] ||
    fail "the actions ClusterRole grants resources other than the actions' kinds"
[[ "$(yq '[.[] | select(.verbs[] == "patch") | .resources[]] | sort | join(",")' <<< "${rules}")" == \
    "daemonsets,deployments,gitrepositories,helmcharts,helmreleases,helmrepositories,kustomizations,ocirepositories,statefulsets" ]] ||
    fail "the actions ClusterRole can patch something other than workloads and Flux objects"
[[ "$(yq '[.[] | select(.verbs[] == "delete") | .resources[]] | sort | join(",")' <<< "${rules}")" == \
    "daemonsets,deployments,jobs,pods,pushsecrets,replicasets,services,statefulsets" ]] ||
    fail "the actions ClusterRole can delete something other than what a controller or Flux recreates, or delete-orphaned's kinds"
# delete-orphaned, issue #242: get and delete on a PushSecret, nothing else, and its orphan rule on its kinds only
[[ "$(yq -o json -I 0 '[.[] | select(.resources[] == "pushsecrets")]' <<< "${rules}")" == \
    '[{"apiGroups":["external-secrets.io"],"resources":["pushsecrets"],"verbs":["delete","get"]}]' ]] ||
    fail "the actions ClusterRole doesn't grant delete-orphaned exactly get and delete on PushSecrets"
[[ "$(yq 'select(.kind == "ValidatingAdmissionPolicy") | .spec.variables[] | select(.name == "orphan") | .expression' "${work}/actions.yaml")" == \
    "variables.resource in ['batch/jobs', 'external-secrets.io/pushsecrets'] &&"* ]] ||
    fail "the admission policy's delete-orphaned rule isn't for its default kinds, Job and PushSecret"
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
    yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' > "${work}/no-restart.json" ||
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
      delete-orphaned: null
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
[[ "$(yq '.orphan' <<< "${policy_vars}")" == "false &&"* ]] ||
    fail "the admission policy allows delete-orphaned's deletes that are off"
yq 'select(.kind == "ConfigMap" and .metadata.name == "claude-orchestrator") | .data["config.json"]' "${work}/custom.yaml" > "${work}/custom-config.json"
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
    'config.actions.allowed.delete-orphaned[0]=HelmRelease' \
    'config.actions.kinds.Creds.api=/api/v1,config.actions.kinds.Creds.plural=secrets,config.actions.allowed.delete-orphaned[0]=Creds' \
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
from claude_orchestrator.activities import Activities, Events, Managed
from claude_orchestrator.config import parse
from claude_orchestrator.scheduler import Scheduler
from claude_orchestrator.kube import Kube
from claude_orchestrator.mcp_server import McpServer
from claude_orchestrator.sessions import SessionStore, TokenReviewer, serve
from claude_orchestrator.starts import Starter
from claude_orchestrator.tools import Tools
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
# Issue #267: issue 71 waits on 12, with the agent's label, issue 73 is closed
github.on("GET", "/repos/example/repository/issues/71", {"number": 71, "state": "open", "labels": [{"name": "claude"}]})
github.on("GET", "/repos/example/repository/issues/72", {"number": 72, "state": "open", "labels": [{"name": "claude"}]})
github.on("GET", "/repos/example/repository/issues/73", {"number": 73, "state": "closed", "labels": [{"name": "claude"}]})

users = {"the-runner-token": "claude-example-repository", "another-runner": "claude-other"}
def api(body):
    ns = users.get(body["spec"]["token"])
    if not ns:
        return {"status": {"authenticated": False}}
    return {"status": {"authenticated": True, "audiences": body["spec"]["audiences"],
                       "user": {"username": f"system:serviceaccount:{ns}:claude-runner-sa"}}}
config = parse({"repositories": [{"repo": "example/repository", "namespace": "claude-example-repository"},
                                 {"repo": "example/other", "namespace": "claude-other"}],
                "dryRun": False, "actions": {"enabled": True, "dryRun": False}})
actions = Actions(config, Kube(kube), lambda repo: github.client(), "claude-orchestrator")
# The status API, issue #204, with one activity queued for issue 12
activities = Activities(None)
activities.add("example/repository", 12, {"id": "e1", "event": "issues", "action": "labeled", "number": 12,
                                          "sender": "a-human", "objectId": 0, "url": "", "time": time.time(),
                                          "runId": 1, "runAttempt": 1})
scheduler = Scheduler(config, activities, None)
events = Events(TokenReviewer("claude-orchestrator-events", api), activities, Managed(config, None), scheduler)
# Starting another issue, issue #267, with a scheduler that dispatches, as the status API's doesn't, so the MCP tool and
# start-issue share its checks and rate limit
start_activities = Activities(None)
start_events = Events(None, start_activities, Managed(config, lambda repo: github.client()),
                      Scheduler(config, start_activities, lambda repo: github.client()))
starter = Starter(config, start_events, lambda repo: github.client())
# The MCP server, issue #259, with the same actions, so its tools and cluster-action share the rate limit
mcp = McpServer(Tools(config, actions=actions, events=events, scheduler=scheduler,
                      client=lambda repo: github.client(), starter=starter)).start()
server = serve(config, SessionStore(sys.argv[-2]), TokenReviewer("claude-session-store", api), port=0,
               actions=actions, events=events, mcp=mcp, starter=starter)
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

    echo "--- the agent's agent-activities against the status API, issue #204"
    ACTIVITIES="${ROOT_DIR}/.github/actions/claude-agent/agent-activities"
    function activities() {
        env -i PATH="${PATH}" GITHUB_REPOSITORY=example/repository \
            CLAUDE_AGENT_SESSION_STORE_URL="http://127.0.0.1:${port}" "${ACTIVITIES}" "$@"
    }
    out="$(activities 2>&1)" || fail "agent-activities failed: ${out}"
    [[ "${out}" == *"example/repository#12"* ]] || fail "agent-activities didn't list the queued activity: ${out}"
    out="$(activities --json 12 2>&1)" || fail "agent-activities --json 12 failed: ${out}"
    [[ "$(jq -r '.key + " " + .state + " " + .events[0].sender' <<< "${out}" 2> /dev/null)" == \
        "example/repository#12 queued a-human" ]] || fail "agent-activities --json 12 printed: ${out}"
    rc=0
    activities example/repository#13 > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 1 ]] || fail "agent-activities for an issue without an activity exited ${rc}, not 1"
    rc=0
    activities 'not a number' > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 2 ]] || fail "agent-activities with a bad argument exited ${rc}, not 2"
    rc=0
    env -i PATH="${PATH}" "${ACTIVITIES}" > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 1 ]] || fail "agent-activities without a server exited ${rc}, not 1"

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

    echo "--- the agent's mcp-config and the MCP server, issue #259"
    MCP_CONFIG="${ROOT_DIR}/.github/actions/claude-agent/mcp-config"
    out="$(env -i PATH="${PATH}" HOME="${work}" CLAUDE_AGENT_SESSION_STORE_URL="http://127.0.0.1:${port}" \
        CLAUDE_AGENT_SESSION_TOKEN_FILE="${work}/token" "${MCP_CONFIG}" "${work}/mcp.json" 2>&1)" ||
        fail "mcp-config failed against the server: ${out}"
    jq -e --arg url "http://127.0.0.1:${port}/mcp" '(.mcpServers | keys) == ["orchestrator"] and
        .mcpServers.orchestrator.type == "http" and .mcpServers.orchestrator.url == $url and
        (.mcpServers.orchestrator.headersHelper | endswith("orchestrator-mcp-headers"))' "${work}/mcp.json" \
        > /dev/null 2>&1 || fail "mcp-config didn't configure the orchestrator's MCP server: $(cat "${work}/mcp.json" 2> /dev/null)"
    grep -qF "the-runner-token" "${work}/mcp.json" 2> /dev/null && fail "mcp-config wrote the runner's token"
    # The headers as Claude Code gets them, from the helper run in a shell
    helper="$(jq -r .mcpServers.orchestrator.headersHelper "${work}/mcp.json" 2> /dev/null)"
    headers="$(env -i PATH="${PATH}" CLAUDE_AGENT_SESSION_TOKEN_FILE="${work}/token" bash -c "${helper}" 2>&1)" ||
        fail "orchestrator-mcp-headers failed: ${headers}"
    [[ "${headers}" == '{"Authorization":"Bearer the-runner-token"}' ]] ||
        fail "orchestrator-mcp-headers printed ${headers}"
    function mcp() {
        local token="$1" method="$2" params="$3"
        jq -nc --arg method "${method}" --argjson params "${params}" \
            '{jsonrpc: "2.0", id: 1, method: $method, params: $params}' |
            curl -sS --max-time 20 -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: application/json" \
                -H "Accept: application/json, text/event-stream" -H "MCP-Protocol-Version: 2025-06-18" \
                --data-binary @- -w '\n%{http_code}' "http://127.0.0.1:${port}/mcp"
    }
    out="$(mcp the-runner-token tools/list '{}')"
    [[ "${out##*$'\n'}" == 200 ]] || fail "the MCP server's tools/list answered ${out}"
    [[ "$(jq -c '[.result.tools[].name] | sort' <<< "${out%$'\n'*}" 2> /dev/null)" == \
        '["activities","activity","cluster_action","daily_digest","issue_context","recent_actions","start_issue"]' ]] ||
        fail "the MCP server's tools/list listed: ${out}"
    # What cluster-action did is in recent_actions, and a second restart is rate limited, with when to try again
    out="$(mcp the-runner-token tools/call '{"name": "recent_actions", "arguments": {"namespace": "voters"}}')"
    [[ "$(jq -r '.result.structuredContent.actions[0] | .action + " " + .name + " " + .ref' <<< "${out%$'\n'*}" \
        2> /dev/null)" == "restart web example/repository#12" ]] || fail "recent_actions answered ${out}"
    out="$(mcp the-runner-token tools/call '{"name": "cluster_action", "arguments": {"number": 12, "action": "restart",
        "kind": "Deployment", "namespace": "voters", "name": "web", "reason": "again"}}')"
    jq -e '.result.isError and .result.structuredContent.error.status == 429 and
        (.result.structuredContent.error.retryAfter | test("^[0-9-]+T[0-9:]+Z$"))' <<< "${out%$'\n'*}" > /dev/null 2>&1 ||
        fail "a rate-limited cluster_action answered ${out}"
    for token in nobody another-runner-unknown; do
        out="$(mcp "${token}" tools/list '{}')"
        [[ "${out##*$'\n'}" == 401 ]] || fail "the MCP server answered ${out} for an invalid token"
    done
    [[ "$(wc -l < "${work}/kube.log")" == 1 ]] || fail "the refused MCP calls wrote to the Kubernetes API"

    echo "--- the agent's start-issue and the start_issue tool, issue #267"
    START="${ROOT_DIR}/.github/actions/claude-agent/start-issue"
    function start() {
        local token="$1"
        shift
        env -i PATH="${PATH}" GITHUB_REPOSITORY=example/repository \
            CLAUDE_AGENT_SESSION_STORE_URL="http://127.0.0.1:${port}" CLAUDE_AGENT_SESSION_TOKEN_FILE="${token}" \
            "${START}" "$@"
    }
    out="$(start "${work}/token" 12 71 --reason "#12's pull request has merged" 2>&1)" || fail "start-issue failed: ${out}"
    [[ "${out}" == "queued example/repository#71 for the agent"*$'\n'"notice: "* ]] || fail "start-issue printed: ${out}"
    rc=0
    out="$(start "${work}/token" 12 71 --reason "again" 2>&1)" || rc=$?
    [[ "${rc}" == 1 && "${out}" == *"refused, 409"* ]] || fail "start-issue started a queued issue again: ${rc} ${out}"
    rc=0
    out="$(start "${work}/token" 12 73 --reason "x" 2>&1)" || rc=$?
    [[ "${rc}" == 1 && "${out}" == *"refused, 403"*"isn't open"* ]] || fail "start-issue started a closed issue: ${rc} ${out}"
    rc=0
    start "${work}/other-token" 12 72 --reason "x" > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 1 ]] || fail "another namespace's runner started this repository's issue"
    rc=0
    start "${work}/token" 12 72 > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 2 ]] || fail "start-issue without --reason exited ${rc}, not 2"
    rc=0
    env -i PATH="${PATH}" GITHUB_REPOSITORY=example/repository "${START}" 12 72 --reason x > /dev/null 2>&1 || rc=$?
    [[ "${rc}" == 1 ]] || fail "start-issue without a server exited ${rc}, not 1"
    out="$(mcp the-runner-token tools/call '{"name": "start_issue", "arguments": {"number": 12, "issue": 72,
        "reason": "#12 merged"}}')"
    [[ "$(jq -r '.result.structuredContent.activity' <<< "${out%$'\n'*}" 2> /dev/null)" == "example/repository#72" ]] ||
        fail "start_issue answered ${out}"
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
