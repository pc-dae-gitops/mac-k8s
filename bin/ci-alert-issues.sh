#!/usr/bin/env bash

# Checks the alert to issue pieces, see alerts/README.md:
# - tests .github/actions/alert-issues/alert_issues.py against a stub GitHub API, and on the Grafana payloads in its
#   testdata, which Grafana's alerting library rendered from the contact point in pc-dae/observability's grafana chart
# - builds alerts/flux with kustomize and validates its ExternalSecret, Provider and Alert with kubeconform against the
#   CRD schemas, after substituting the cluster-config variables, and checks the Provider's address comes from
#   cluster-config
# - checks local-cluster/release.yaml's flux-alerts Kustomization applies alerts/flux in every cluster without waiting,
#   bin/secrets.sh writes the alerts App's github-alerts secret to Vault, and Flux's Vault policy in bin/lib.sh reads it
# - builds the namespace template, local-cluster/templates/namespace and its -external overlay, and checks it makes an
#   Alert in flux-system, for the github-alerts Provider, with the same kinds, severity, exclusionList and
#   eventMetadata as alerts/flux's, for the namespace's own objects, and builds the apps ResourceSet with sample apps
#   and checks every namespace it makes Flux objects in has a namespace Kustomization applying the template, issue #124
# - lints the configuration repositories' alerts workflow, alerts/config-repo-workflow.yaml, with actionlint, and checks
#   it accepts Grafana's, Alertmanager's and Flux's events, and matches the example in alert-issues.yaml
# - checks the alert workflows run on self-hosted runners, not GitHub-hosted ones
# - checks the Flux Alert sends Kustomizations' "Health check passed" events, which close their issues, and that every
#   Kustomization that waits gives its health checks at least 2 minutes, so one whose sources are still starting
#   doesn't raise an error event, see alerts/README.md
# - checks the alert-issues job's if lets through every Flux event alert_issues.py acts on, and that the script's rule
#   is still the one the if copies
# - checks the action keeps the Flux grace period record in the Actions cache, restoring and saving the same path
# - checks the workflow passes its reopen-minutes input, and the action's handle step reads it and the agent's login,
#   so a flapping alert's issue is reopened rather than another opened, issue #245
# - checks the flux-recovery job, which closes the issues of Flux objects that recovered without a recovery event, runs
#   recover on schedule and workflow_dispatch, and after alert dispatches at most once every
#   recovery-interval-minutes, issue #208, on the Claude agent's scale set, which can read the clusters, and that the
#   configuration repositories' workflow is scheduled and lets those events through. It also runs when there are open
#   Grafana issues, which recover closes when Grafana no longer lists their alerts as active, issue #237, reading
#   Grafana with the runner's URL and Viewer token, never one passed to the action
# - renders resources/cluster-config.yaml with a8m envsubst, as setup.sh does, and checks it puts the pc-dae-claude-mon
#   App's IDs, GITHUB_CLAUDE_MON_APP_ID and GITHUB_CLAUDE_MON_APP_INSTALL_ID, in claudeMonAppId and
#   claudeMonAppInstallId, empty when they aren't set, for the configuration repositories' grafana app
# Needs Python 3, kubectl and yq, installs kubeconform, actionlint, shellcheck and flux-operator with bin/ci-tools.sh and envsubst-a8m with
# bin/test/install-ci-tools.sh.
# - checks the alert-issues job's queue output and queue-interval-minutes are wired to the handle step, and alert-queue
#   skips a dispatch that only repeated a Flux object's error, issue #263
# - tests the alert queue, alert_queue.py, which runs the agent on alert issues a few at a time, issue #173, and checks
#   the alerts workflow's alert-queue job starts queued issues and counts the open Flux issues on the general runners,
#   flux-recovery only runs when there are some, and the queue's settings match the agent workflow's
# Usage: bin/ci-alert-issues.sh
# Version: 1.15

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" kubeconform actionlint shellcheck flux-operator
PATH="${HOME}/.local/bin:${PATH}"
command -v envsubst-a8m >/dev/null || "${ROOT_DIR}/bin/test/install-ci-tools.sh" envsubst-a8m

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

echo "--- Test alert_issues.py"
python3 -I "${ROOT_DIR}/.github/actions/alert-issues/test_alert_issues.py" || fail "alert_issues.py tests"

echo "--- kubeconform the Flux ExternalSecret, Provider and Alert"
# The flux-alerts Kustomization in local-cluster/release.yaml builds alerts/flux, and its postBuild substitutes these
# from the cluster's cluster-config ConfigMap, resources/cluster-config.yaml. The ${...} are Flux's variables, not the
# shell's
mkdir -p "${work}/flux"
# shellcheck disable=SC2016
{
    kubectl kustomize "${ROOT_DIR}/alerts/flux" >"${work}/build.yaml" || fail "kustomize build alerts/flux"
    sed -e 's/\${GitHubServer}/github.com/g' -e 's/\${GitHubOrg}/example-org/g' -e 's/\${GitHubRepo}/example-repo/g' \
        -e 's/\${clusterName}/example-cluster/g' -e 's/\${vaultSecretsPrefix:=}/example-cluster\//g' \
        "${work}/build.yaml" >"${work}/flux/alerts.yaml"
    if grep -n '\${' "${work}/flux/alerts.yaml"; then
        fail "alerts/flux uses a variable that isn't in cluster-config"
    fi
    for variable in GitHubServer GitHubOrg GitHubRepo clusterName vaultSecretsPrefix; do
        grep -q "^  ${variable}: " "${ROOT_DIR}/resources/cluster-config.yaml" ||
            fail "resources/cluster-config.yaml has no ${variable}, which alerts/flux uses"
    done
}
kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" \
    "${work}/flux" || fail "kubeconform alerts/flux"
for object in ExternalSecret/github-alerts Provider/github-alerts Alert/github-alerts; do
    [[ "$(yq "select(.kind == \"${object%/*}\" and .metadata.name == \"${object#*/}\") | .metadata.namespace" \
        "${work}/flux/alerts.yaml")" == flux-system ]] || fail "alerts/flux doesn't make ${object} in flux-system"
done
[[ "$(yq 'select(.kind == "ExternalSecret") | .spec.target.name' "${work}/flux/alerts.yaml")" == \
    "$(yq 'select(.kind == "Provider") | .spec.secretRef.name' "${work}/flux/alerts.yaml")" ]] ||
    fail "the github-alerts ExternalSecret's target isn't the Provider's secret"

echo "--- Check every cluster applies alerts/flux, without waiting for it"
# A cluster without the alerts App has no github-alerts secret in Vault, so its ExternalSecret and Provider aren't
# Ready: the Kustomization mustn't wait for them, or it fails
ks='select(.kind == "Kustomization" and .metadata.name == "flux-alerts")'
release="${ROOT_DIR}/local-cluster/release.yaml"
[[ "$(yq "${ks} | .spec.path" "${release}")" == ./alerts/flux ]] ||
    fail "local-cluster/release.yaml has no flux-alerts Kustomization applying ./alerts/flux"
[[ "$(yq "${ks} | .spec.wait" "${release}")" == false ]] ||
    fail "local-cluster/release.yaml's flux-alerts Kustomization waits, it must not, see alerts/README.md"
[[ "$(yq "${ks} | .spec.healthChecks" "${release}")" == null ]] ||
    fail "local-cluster/release.yaml's flux-alerts Kustomization has health checks, it must not"
[[ "$(yq "${ks} | .spec.postBuild.substituteFrom[0].name" "${release}")" == cluster-config ]] ||
    fail "local-cluster/release.yaml's flux-alerts Kustomization doesn't substitute from cluster-config"

echo "--- Check every namespace's Flux objects raise alert issues"
# An Alert's event source without a namespace only matches its own namespace's objects, so alerts/flux's Alert only
# covers flux-system. The namespace template, local-cluster/templates/namespace, adds an Alert in flux-system for the
# namespace's own objects, see local-cluster/templates/namespace/flux-alerts.yaml
flux_alert="$(yq -o json -I 0 'select(.kind == "Alert") | .spec' "${work}/flux/alerts.yaml")"
for template in namespace namespace-external; do
    # shellcheck disable=SC2016
    kubectl kustomize "${ROOT_DIR}/local-cluster/templates/${template}" |
        sed -e 's/\${nameSpace}/example-ns/g' -e 's/\${clusterName}/example-cluster/g' |
        yq 'select(.kind == "Alert" and .metadata.name == "github-alerts-example-ns")' \
            >"${work}/namespace-alert.yaml" || fail "kustomize build local-cluster/templates/${template}"
    if [[ ! -s "${work}/namespace-alert.yaml" ]]; then
        fail "local-cluster/templates/${template} has no github-alerts-\${nameSpace} Alert"
        continue
    fi
    kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" \
        "${work}/namespace-alert.yaml" || fail "kubeconform local-cluster/templates/${template}'s Alert"
    alert="$(yq -o json -I 0 '.' "${work}/namespace-alert.yaml")"
    [[ "$(jq -r .metadata.namespace <<<"${alert}")" == flux-system ]] ||
        fail "local-cluster/templates/${template}'s Alert isn't in flux-system, where the github-alerts Provider is"
    [[ "$(jq -r .spec.providerRef.name <<<"${alert}")" == github-alerts ]] ||
        fail "local-cluster/templates/${template}'s Alert doesn't send to the github-alerts Provider"
    for field in eventSeverity exclusionList eventMetadata; do
        [[ "$(jq -c ".spec.${field}" <<<"${alert}")" == "$(jq -c ".${field}" <<<"${flux_alert}")" ]] ||
            fail "local-cluster/templates/${template}'s Alert's ${field} isn't alerts/flux/provider.yaml's"
    done
    [[ "$(jq -c '[.eventSources[] | .kind] | sort' <<<"${flux_alert}")" == \
        "$(jq -c '[.spec.eventSources[] | .kind] | sort' <<<"${alert}")" ]] ||
        fail "local-cluster/templates/${template}'s Alert's kinds aren't alerts/flux/provider.yaml's"
    for kind in GitRepository OCIRepository HelmChart Kustomization HelmRelease; do
        jq -e --arg kind "${kind}" 'any(.spec.eventSources[]; .kind == $kind)' <<<"${alert}" >/dev/null ||
            fail "local-cluster/templates/${template}'s Alert doesn't cover ${kind}"
    done
    jq -e 'all(.spec.eventSources[]; .name == "*" and .namespace == "example-ns" and .matchLabels == null)' \
        <<<"${alert}" >/dev/null ||
        fail "local-cluster/templates/${template}'s Alert doesn't match every object in the namespace"
done
# Every namespace the apps ResourceSet makes Flux objects in, other than flux-system, must have a namespace
# Kustomization applying the template, with its nameSpace
cat >"${work}/apps-inputs.yaml" <<'INPUTS'
- apps:
    - name: with-releases
      namespace: with-releases
      clusterConfig: true
      releases:
        - name: example
          chart: charts/example
        - name: example-oci
          chart: example
          chartSource:
            url: oci://example.com/charts
            version: 1.0.0
    - name: with-source
      namespace: with-source
      infra:
        path: infra
INPUTS
flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/apps-inputs.yaml" \
    >"${work}/apps.yaml" || fail "flux-operator build local-cluster/resourcesets/apps.yaml"
namespaces="$(yq '[.] | .[] | select(.kind == "GitRepository" or .kind == "OCIRepository" or .kind == "HelmRepository" or
    .kind == "HelmChart" or .kind == "Kustomization" or .kind == "HelmRelease") | .metadata.namespace' "${work}/apps.yaml" |
    grep -vx -e flux-system -e '---' | sort -u)"
[[ "$(echo "${namespaces}" | tr '\n' ' ')" == "with-releases with-source " ]] ||
    fail "the apps ResourceSet's sample apps make Flux objects in ${namespaces//$'\n'/ }, not with-releases and with-source"
for ns in ${namespaces}; do
    ks="$(yq -o json -I 0 "select(.kind == \"Kustomization\" and .metadata.name == \"namespace-${ns}\")" \
        "${work}/apps.yaml")"
    [[ "$(jq -r '.spec.path' <<<"${ks}")" == ./local-cluster/templates/namespace* &&
        "$(jq -r '.spec.postBuild.substitute.nameSpace' <<<"${ks}")" == "${ns}" &&
        "$(jq -r '.spec.postBuild.substituteFrom[0].name' <<<"${ks}")" == cluster-config ]] ||
        fail "the apps ResourceSet makes Flux objects in ${ns} without a namespace-${ns} Kustomization applying the namespace template, so they raise no alert issues"
done
[[ "$(yq '.spec.path' "${ROOT_DIR}/resources/namespace-ks.yaml")" == ./local-cluster/templates/namespace ]] ||
    fail "resources/namespace-ks.yaml doesn't apply the namespace template"

echo "--- Check secrets.sh writes the alerts App's secret and Flux's Vault policy reads it"
# SC2034: its argument parsing sets variables the other setup scripts use, which this one doesn't
shellcheck -S warning -e SC2034 "${ROOT_DIR}/bin/secrets.sh" || fail "shellcheck bin/secrets.sh"
# shellcheck disable=SC2016
grep -q '"${VAULT_SECRETS_PREFIX}github-alerts"' "${ROOT_DIR}/bin/secrets.sh" ||
    fail "bin/secrets.sh doesn't write github-alerts to Vault"
for key in githubAppID githubAppPrivateKey githubAppInstallationOwner; do
    grep -q "${key}: " "${ROOT_DIR}/bin/secrets.sh" || fail "bin/secrets.sh doesn't write ${key} to github-alerts"
done
# shellcheck disable=SC2016
grep -q 'path "${secrets}github-alerts"' <<<"$(sed -n '/VAULT_POLICY_PREFIX}flux-system"/,/^EOF/p' "${ROOT_DIR}/bin/lib.sh")" ||
    fail "bin/lib.sh's flux-system Vault policy can't read github-alerts"

address="$(yq 'select(.kind == "Provider") | .spec.address' "${ROOT_DIR}/alerts/flux/provider.yaml")"
[[ "${address}" == "https://\${GitHubServer}/\${GitHubOrg}/\${GitHubRepo}" ]] ||
    fail "the Flux Provider's address is ${address}, not the cluster's configuration repository from cluster-config"

echo "--- Check Flux sends recovery events, and waiting Kustomizations' health checks have time to pass"
# kustomize-controller's only recovery event a githubdispatch Provider gets is "Health check passed", see
# alerts/flux/provider.yaml
if grep -qi 'health check passed' <<<"$(yq 'select(.kind == "Alert") | .spec.exclusionList[]' "${ROOT_DIR}/alerts/flux/provider.yaml")"; then
    fail "alerts/flux/provider.yaml's Alert excludes \"Health check passed\", so Kustomizations' issues never close"
fi
# A duration in seconds, for Flux's simple durations, e.g. 30s, 3m, 1h30m
function seconds() {
    local d="$1" total=0 n unit
    [[ "${d}" =~ ^([0-9]+[hms])+$ ]] || { echo -1; return; }
    while [[ "${d}" =~ ^([0-9]+)([hms])(.*)$ ]]; do
        n="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}" d="${BASH_REMATCH[3]}"
        case "${unit}" in h) total=$((total + n * 3600)) ;; m) total=$((total + n * 60)) ;; s) total=$((total + n)) ;; esac
    done
    echo "${total}"
}
for file in "${ROOT_DIR}"/resources/flux.yaml "${ROOT_DIR}"/resources/*-ks.yaml "${ROOT_DIR}/local-cluster/release.yaml" \
    "${ROOT_DIR}/local-cluster/core/charts/crc/release.yaml"; do
    while IFS=$'\t' read -r name timeout; do
        [[ "$(seconds "${timeout}")" -ge 120 ]] ||
            fail "${file#"${ROOT_DIR}/"}'s Kustomization ${name} waits with a timeout of ${timeout}, it needs at least 2m"
    done < <(yq -o tsv 'select(.kind == "Kustomization" and (.spec.wait == true or (.spec.healthChecks | length) > 0)) | [.metadata.name, .spec.timeout // "missing"]' "${file}")
done
# The ResourceSet's templates aren't YAML until rendered, check their literal timeouts
while IFS= read -r line; do
    timeout="${line##*timeout: }"
    [[ "$(seconds "${timeout}")" -ge 120 ]] ||
        fail "local-cluster/resourcesets/apps.yaml has a Kustomization with a timeout of ${timeout}, it needs at least 2m"
done < <(grep -E '^ +timeout: [0-9]+[hms]' "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml")

echo "--- Check the action keeps the Flux grace period record in the Actions cache"
action="${ROOT_DIR}/.github/actions/alert-issues/action.yml"
# The grace period record, and when recover last ran, issue #208, each restored and saved at its own path
for record in "grace period record:handle:STATE_FILE:state.json:grace period record" \
    "recovery record:recover:RECOVERY_STATE_FILE:recovery.json:when recover last ran"; do
    IFS=: read -r what id variable file name <<<"${record}"
    restore="$(yq ".runs.steps[] | select(.uses == \"actions/cache/restore@*\" and (.name | test(\"${name}\"))) | .with.path" "${action}")"
    save="$(yq ".runs.steps[] | select(.uses == \"actions/cache/save@*\" and (.name | test(\"${name}\"))) | .with.path" "${action}")"
    [[ -n "${restore}" && "${restore}" != *$'\n'* && "${restore}" == "${save}" ]] ||
        fail "${action#"${ROOT_DIR}/"} doesn't restore and save the ${what} at the same path"
    # shellcheck disable=SC2016
    [[ "$(yq ".runs.steps[] | select(.id == \"${id}\") | .env.${variable}" "${action}")" == *"${restore#"\${{ runner.temp }}/"}/${file}"* ]] ||
        fail "${action#"${ROOT_DIR}/"}'s ${variable} isn't in the cached path, ${restore}"
done
# shellcheck disable=SC2016
grep -q 'flux-grace-minutes: ${{ inputs.flux-grace-minutes }}' "${ROOT_DIR}/.github/workflows/alert-issues.yaml" ||
    fail ".github/workflows/alert-issues.yaml doesn't pass its flux-grace-minutes input to the action"
# Reopening a flapping alert's issue, issue #245: the workflow passes its input, and the handle step reads it
# shellcheck disable=SC2016
grep -q 'reopen-minutes: ${{ inputs.reopen-minutes }}' "${ROOT_DIR}/.github/workflows/alert-issues.yaml" ||
    fail ".github/workflows/alert-issues.yaml doesn't pass its reopen-minutes input to the action"
for variable in REOPEN_MINUTES AGENT_BOT; do
    [[ "$(yq ".runs.steps[] | select(.id == \"handle\") | .env.${variable}" "${action}")" == *inputs.* ]] ||
        fail "${action#"${ROOT_DIR}/"}'s handle step doesn't set ${variable} from its inputs"
done

echo "--- actionlint the configuration repositories' alerts workflow"
# actionlint only lints files in a .github/workflows directory
mkdir -p "${work}/repo/.github/workflows"
cp "${ROOT_DIR}/alerts/config-repo-workflow.yaml" "${work}/repo/.github/workflows/alerts.yaml"
(cd "${work}/repo" && git init -q && actionlint) || fail "actionlint alerts/config-repo-workflow.yaml"
condition="$(yq '.jobs.alert-issues.if' "${ROOT_DIR}/alerts/config-repo-workflow.yaml")"
for accepted in "github.event.action == 'grafana-alert'" "github.event.action == 'alertmanager-alert'" \
    "contains(github.event.action, '/')"; do
    [[ "${condition}" == *"${accepted}"* ]] ||
        fail "alerts/config-repo-workflow.yaml doesn't accept the events matching ${accepted}"
done
grep -qF "#       if: ${condition}" "${ROOT_DIR}/.github/workflows/alert-issues.yaml" ||
    fail ".github/workflows/alert-issues.yaml's example caller doesn't match alerts/config-repo-workflow.yaml's if"

echo "--- Check the alert workflows run on self-hosted runners"
# Every workflow runs on the self-hosted runner scale sets, never on GitHub-hosted runners
for workflow in "${ROOT_DIR}/.github/workflows/alert-issues.yaml" "${ROOT_DIR}/alerts/config-repo-workflow.yaml"; do
    if grep -nE 'runs-on:.*(ubuntu|windows|macos)-' "${workflow}"; then
        fail "${workflow#"${ROOT_DIR}/"} runs on a GitHub-hosted runner"
    fi
done
runs_on="$(yq '.jobs.alert-issues.runs-on' "${ROOT_DIR}/.github/workflows/alert-issues.yaml")"
# bin/ci-runs-on-test.sh evaluates it with RUNNER_PREFIX unset, local and aws
expected="\${{ inputs.runner != '' && inputs.runner || format('{0}{1}-{2}-runners', vars.RUNNER_PREFIX != '' && vars.RUNNER_PREFIX != 'local' && format('{0}-', vars.RUNNER_PREFIX) || '', github.repository_owner, github.event.repository.name) }}"
[[ "${runs_on}" == "${expected}" ]] ||
    fail ".github/workflows/alert-issues.yaml runs-on is ${runs_on}, not the runner input or [<RUNNER_PREFIX>-]<owner>-<repository>-runners"

echo "--- Check the alert-issues job only skips the Flux events alert_issues.py ignores"
# The job's if skips Flux info events alert_issues.py ignores, so they start no runner. It must still let through
# every event the script acts on: error events, info events whose reason ends Succeeded or Ready or whose message
# starts "Health check passed", and Grafana's and Alertmanager's payloads, which have no involvedObject
job_if="$(yq '.jobs.alert-issues.if' "${ROOT_DIR}/.github/workflows/alert-issues.yaml")"
for condition in "github.event_name == 'repository_dispatch'" \
    "!github.event.client_payload.involvedObject" \
    "github.event.client_payload.severity == 'error'" \
    "endsWith(github.event.client_payload.reason, 'Succeeded')" \
    "endsWith(github.event.client_payload.reason, 'Ready')" \
    "startsWith(github.event.client_payload.message, 'Health check passed')"; do
    [[ "${job_if}" == *"${condition}"* ]] ||
        fail ".github/workflows/alert-issues.yaml's alert-issues job if doesn't have ${condition}"
done
script="${ROOT_DIR}/.github/actions/alert-issues/alert_issues.py"
if ! grep -qF 'FLUX_RECOVERED = re.compile(r"(Succeeded|Ready)$")' "${script}" ||
    ! grep -qF 'FLUX_HEALTH_PASSED = re.compile(r"^Health check passed")' "${script}"; then
    fail "alert_issues.py's Flux recovery rule changed, update the alert-issues job's if to match"
fi

echo "--- Check the flux-recovery job closes recovered Flux objects' issues"
# Flux sends no recovery event the workflow gets for some failures, e.g. a GitRepository that failed before it had an
# artifact, or PatchOperationFailed, so a scheduled job reads the objects with kubectl, see alerts/README.md
reusable="${ROOT_DIR}/.github/workflows/alert-issues.yaml"
config_workflow="${ROOT_DIR}/alerts/config-repo-workflow.yaml"
# GitHub runs the schedule hours apart, so alert-queue and flux-recovery also run after the dispatches alert-issues
# handles, flux-recovery at most once every recovery-interval-minutes, issue #208
[[ "$(yq '.jobs.alert-queue.needs' "${reusable}")" == alert-issues &&
    "$(yq '.jobs.alert-queue.if' "${reusable}")" == "!cancelled() && (github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' || (needs.alert-issues.result != 'skipped' && needs.alert-issues.outputs.queue != 'false'))" ]] ||
    fail ".github/workflows/alert-issues.yaml's alert-queue job doesn't run on schedule, workflow_dispatch and after the alert-issues job, unless it only repeated a Flux object's error"
# A Flux object that keeps failing sends a dispatch about every 30 seconds, as its messages differ by the health check's
# duration, so alert-queue only runs after one that changed an issue, or every queue-interval-minutes, issue #263
# shellcheck disable=SC2016
[[ "$(yq '.jobs.alert-issues.outputs.queue' "${reusable}")" == '${{ steps.handle.outputs.queue }}' &&
    "$(yq '.jobs.alert-issues.steps[] | select(.id == "handle") | .with.queue-interval-minutes' "${reusable}")" == '${{ inputs.queue-interval-minutes }}' &&
    "$(yq '.on.workflow_call.inputs.queue-interval-minutes.default' "${reusable}")" -gt 0 &&
    "$(yq '.outputs.queue.value' "${action}")" == '${{ steps.handle.outputs.queue }}' &&
    "$(yq '.runs.steps[] | select(.id == "handle") | .env.QUEUE_INTERVAL_MINUTES' "${action}")" == '${{ inputs.queue-interval-minutes }}' ]] ||
    fail "the alert-issues job's queue output, or the queue-interval-minutes input, isn't wired from the workflow to the action's handle step"
recovery_if="$(yq '.jobs.flux-recovery.if' "${reusable}")"
[[ "$(yq '.jobs.flux-recovery.needs' "${reusable}")" == alert-queue &&
    "${recovery_if}" == *"!cancelled() && ("* &&
    "${recovery_if}" == *"(needs.alert-queue.result == 'success' && (needs.alert-queue.outputs.flux-issues != '0' || needs.alert-queue.outputs.grafana-issues != '0') && needs.alert-queue.outputs.recovery-due != 'false')"* &&
    "${recovery_if}" == *"(needs.alert-queue.result == 'failure' && (github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'))"* ]] ||
    fail ".github/workflows/alert-issues.yaml's flux-recovery job doesn't run when there are open Flux or Grafana issues and it is due, or, on schedule and workflow_dispatch, they couldn't be counted"
# shellcheck disable=SC2016
interval='${{ github.event_name == '"'"'repository_dispatch'"'"' && inputs.recovery-interval-minutes || 0 }}'
[[ "$(yq '.jobs.flux-recovery.steps[0].with.recovery-interval-minutes' "${reusable}")" == "${interval}" &&
    "$(yq '.jobs.alert-queue.steps[] | select(.with.command == "flux-open") | .with.recovery-interval-minutes' "${reusable}")" == "${interval}" ]] ||
    fail ".github/workflows/alert-issues.yaml doesn't pass recovery-interval-minutes to flux-open and recover on repository_dispatch only"
# shellcheck disable=SC2016
[[ "$(yq '.jobs.alert-queue.outputs.recovery-due' "${reusable}")" == '${{ steps.flux-open.outputs.recovery-due }}' &&
    "$(yq '.outputs.recovery-due.value' "${action}")" == '${{ steps.flux-open.outputs.due }}' ]] ||
    fail "the alert-issues action's recovery-due output, or alert-queue's, isn't wired to its step"
[[ "$(yq '.runs.steps[] | select(.id == "recover") | .env.RECOVERY_STATE_FILE' "${action}")" == \
    "$(yq '.runs.steps[] | select(.id == "flux-open") | .env.RECOVERY_STATE_FILE' "${action}")" &&
    "$(yq '.runs.steps[] | select(.name == "Save when recover last ran") | .if' "${action}")" == "always() && steps.recover.outputs.recorded == 'true'" ]] ||
    fail "the alert-issues action's flux-open and recover don't share the recovery record, or it isn't saved when recover records it"
[[ "$(yq '.jobs.alert-issues.if' "${reusable}")" == *"github.event_name == 'repository_dispatch' &&"* ]] ||
    fail ".github/workflows/alert-issues.yaml's alert-issues job runs on events other than repository_dispatch"
step='.jobs.flux-recovery.steps[0]'
[[ "$(yq "${step}.uses" "${reusable}")" == pc-dae-gitops/mac-k8s/.github/actions/alert-issues@main &&
    "$(yq "${step}.with.command" "${reusable}")" == recover ]] ||
    fail ".github/workflows/alert-issues.yaml's flux-recovery job doesn't run the action's recover command"
# shellcheck disable=SC2016
for input in alert-label agent-label close-on-resolve flux-recovered-minutes grafana-resolved-minutes; do
    [[ "$(yq "${step}.with.${input}" "${reusable}")" == "\${{ inputs.${input} }}" ]] ||
        fail ".github/workflows/alert-issues.yaml's flux-recovery job doesn't pass its ${input} input to the action"
done
# The general scale set has no cluster access, the Claude agent's reads the Kind cluster, and the EKS cluster through
# TARGET_KUBECONFIG. bin/ci-runs-on-test.sh evaluates it with RUNNER_PREFIX unset, local and aws
expected="\${{ inputs.recovery-runner != '' && inputs.recovery-runner || vars.CLAUDE_AGENT_RUNNER || format('{0}claude-{1}-{2}', vars.RUNNER_PREFIX != '' && vars.RUNNER_PREFIX != 'local' && format('{0}-', vars.RUNNER_PREFIX) || '', github.repository_owner, github.event.repository.name) }}"
[[ "$(yq '.jobs.flux-recovery.runs-on' "${reusable}")" == "${expected}" ]] ||
    fail ".github/workflows/alert-issues.yaml's flux-recovery job doesn't run on the recovery-runner input or the Claude agent's scale set"
action="${ROOT_DIR}/.github/actions/alert-issues/action.yml"
# shellcheck disable=SC2016
[[ "$(yq '.runs.steps[] | select(.id == "recover") | .if' "${action}")" == "inputs.command == 'recover' || inputs.command == 'reconcile-grafana'" &&
    "$(yq '.runs.steps[] | select(.id == "recover") | .run' "${action}")" == *'alert_issues.py" "${COMMAND}"'* &&
    "$(yq '.runs.steps[] | select(.id == "recover") | .env.COMMAND' "${action}")" == '${{ inputs.command }}' ]] ||
    fail "${action#"${ROOT_DIR}/"} doesn't run alert_issues.py recover and reconcile-grafana for those commands"
# The Grafana issues whose resolved notification was lost, issue #237: recover reads Grafana's active alerts with the
# runner's Grafana URL and Viewer token, which the action must never take as an input, so no secret passes through it
# shellcheck disable=SC2016
[[ "$(yq '.runs.steps[] | select(.id == "recover") | .env.GRAFANA_URL' "${action}")" == '${{ inputs.grafana-url }}' &&
    "$(yq '.runs.steps[] | select(.id == "recover") | .env.GRAFANA_RESOLVED_MINUTES' "${action}")" == '${{ inputs.grafana-resolved-minutes }}' &&
    "$(yq '.runs.steps[] | select(.id == "recover") | .env | has("GRAFANA_SERVICE_ACCOUNT_TOKEN")' "${action}")" == false &&
    "$(yq '.inputs | keys | map(select(test("token"))) | length' "${action}")" == 0 ]] ||
    fail "${action#"${ROOT_DIR}/"}'s recover step doesn't read Grafana at grafana-url, or the runner's, with the runner's token"
[[ "$(yq '.on.workflow_call.inputs.grafana-resolved-minutes.default' "${reusable}")" == \
    "$(yq '.inputs.grafana-resolved-minutes.default' "${action}")" ]] ||
    fail "alert-issues.yaml's and the action's grafana-resolved-minutes defaults differ"
[[ "$(yq '[.runs.steps[] | select(.id == "state" or .id == "handle") | .if] | join(",")' "${action}")" == \
    "inputs.command == 'handle',inputs.command == 'handle'" ]] ||
    fail "${action#"${ROOT_DIR}/"} runs handle's steps for another command"

echo "--- Check the alert queue, issue #173"
# alert-queue, on the general runners, starts queued alert issues and counts the open Flux issues, so flux-recovery
# only takes a Claude runner when there are some
expected="\${{ inputs.runner != '' && inputs.runner || format('{0}{1}-{2}-runners', vars.RUNNER_PREFIX != '' && vars.RUNNER_PREFIX != 'local' && format('{0}-', vars.RUNNER_PREFIX) || '', github.repository_owner, github.event.repository.name) }}"
[[ "$(yq '.jobs.alert-queue.runs-on' "${reusable}")" == "${expected}" ]] ||
    fail ".github/workflows/alert-issues.yaml's alert-queue job doesn't run on the general runners"
[[ "$(yq '[.jobs.alert-queue.steps[].with.command] | join(",")' "${reusable}")" == "queue-next,flux-open" ]] ||
    fail ".github/workflows/alert-issues.yaml's alert-queue job doesn't run queue-next and flux-open"
# shellcheck disable=SC2016
[[ "$(yq '.jobs.alert-queue.outputs.flux-issues' "${reusable}")" == '${{ steps.flux-open.outputs.flux-issues }}' &&
    "$(yq '.outputs.flux-issues.value' "${action}")" == '${{ steps.flux-open.outputs.count }}' &&
    "$(yq '.jobs.alert-queue.outputs.grafana-issues' "${reusable}")" == '${{ steps.flux-open.outputs.grafana-issues }}' &&
    "$(yq '.outputs.grafana-issues.value' "${action}")" == '${{ steps.flux-open.outputs.grafana }}' &&
    "$(yq '.outputs.run.value' "${action}")" == '${{ steps.queue.outputs.run }}' ]] ||
    fail "the alert-issues action's flux-issues, grafana-issues and run outputs, or alert-queue's, aren't wired to their steps"
# The agent workflow and the alerts workflow must agree on the queue's settings
agent_workflow="${ROOT_DIR}/.github/workflows/claude-agent.yaml"
for input in alert-concurrency alert-start-label alert-label; do
    [[ "$(yq ".on.workflow_call.inputs.${input}.default" "${agent_workflow}")" == \
        "$(yq ".on.workflow_call.inputs.${input}.default" "${reusable}")" ]] ||
        fail "claude-agent.yaml's and alert-issues.yaml's ${input} defaults differ"
done
[[ "$(yq '.inputs.start-label.default' "${action}")" == "$(yq '.on.workflow_call.inputs.alert-start-label.default' "${agent_workflow}")" ]] ||
    fail "the alert-issues action's start-label default isn't claude-agent.yaml's alert-start-label"
python3 -I "${ROOT_DIR}/.github/actions/alert-issues/test_alert_queue.py" || fail "alert_queue.py tests"
[[ "$(yq '.on.schedule[0].cron' "${config_workflow}")" != null && "$(yq '.on | has("workflow_dispatch")' "${config_workflow}")" == true ]] ||
    fail "alerts/config-repo-workflow.yaml isn't scheduled, or has no workflow_dispatch, so recovered Flux objects' issues never close"
[[ "$(yq '.jobs.alert-issues.if' "${config_workflow}")" == "github.event_name != 'repository_dispatch' || "* ]] ||
    fail "alerts/config-repo-workflow.yaml's if doesn't let schedule and workflow_dispatch through"
grep -qF "#       - cron: \"$(yq '.on.schedule[0].cron' "${config_workflow}")\"" "${reusable}" ||
    fail ".github/workflows/alert-issues.yaml's example caller's schedule isn't alerts/config-repo-workflow.yaml's"

echo "--- Check cluster-config has the alerts App's IDs"
# The configuration repositories' grafana app's GitHub contact point needs the pc-dae-claude-mon App's App ID and
# installation ID, see alerts/README.md, and Flux substitutes only cluster-config and the app's config in its values
function render_cluster_config() {
    env -i PATH="${PATH}" "$@" envsubst-a8m <"${ROOT_DIR}/resources/cluster-config.yaml" |
        yq -o json -I 0 '[.data.claudeMonAppId, .data.claudeMonAppInstallId]'
}
got="$(render_cluster_config GITHUB_CLAUDE_MON_APP_ID=123 GITHUB_CLAUDE_MON_APP_INSTALL_ID=456)" ||
    fail "render resources/cluster-config.yaml"
[[ "${got}" == '["123","456"]' ]] ||
    fail "resources/cluster-config.yaml's claudeMonAppId and claudeMonAppInstallId are ${got}, not the App's IDs"
got="$(render_cluster_config)" || fail "render resources/cluster-config.yaml"
[[ "${got}" == '["",""]' ]] ||
    fail "resources/cluster-config.yaml's claudeMonAppId and claudeMonAppInstallId are ${got} without the App's IDs, not empty"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "alert issue checks passed"
