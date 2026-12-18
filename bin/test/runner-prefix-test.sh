#!/usr/bin/env bash

# Tests bin/runner-prefix.sh, which setup.sh --target eks runs to set the RUNNER_PREFIX organisation variables once the
# EKS cluster's Claude agent runner scale sets are ready, and eks-teardown.sh runs to remove them. Stub gh and kubectl
# commands log their calls, kubectl returns the Kustomizations and HelmReleases each case needs.
# usage: bin/test/runner-prefix-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
SCRIPT="$(cd "${SCRIPT_DIR}/.." && pwd)/runner-prefix.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/runner-prefix-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

mkdir -p "${test_dir}/stubs"
# STUB_GH_FAIL: organisations whose gh variable calls fail, STUB_GH_MISSING: organisations without the variable,
# STUB_GH_DENY: organisations whose variables gh can't list, so can't manage, until gh auth refresh or login has run,
# STUB_GH_DENY_TOKEN: when set, gh can't list any organisation's variables while GH_TOKEN or GITHUB_TOKEN is set,
# STUB_GH_NO_LOGIN: when set, gh has no stored login, STUB_GH_LOGIN_FIXES: when empty, logging in doesn't help
cat > "${test_dir}/stubs/gh" <<'EOT'
#!/usr/bin/env bash
echo "gh $*" >> "${STUB_LOG}"
token=""; [[ -n "${GH_TOKEN:-}" || -n "${GITHUB_TOKEN:-}" ]] && token=" token"
if [ "$1" == "auth" ]; then
  echo "gh auth $2${token}" >> "${STUB_LOG}.auth"
  case "$2" in
    status) [ -z "${STUB_GH_NO_LOGIN:-}" ] || exit 1 ;;
    refresh|login) [ -z "${STUB_GH_LOGIN_FIXES-x}" ] || touch "${STUB_DIR}/logged-in" ;;
  esac
  exit 0
fi
if [ "$1" == "api" ]; then
  [ "$2" == "user" ] && { echo "a-user"; exit 0; }
  org="${2#orgs/}"; org="${org%%/*}"
  if [[ -n "${STUB_GH_DENY_TOKEN:-}" && -n "${token}" ]]; then
    echo "HTTP 403: You must be an org admin or have the actions variables fine-grained permission." >&2; exit 1
  fi
  for o in ${STUB_GH_DENY:-}; do
    if [[ "${o}" == "${org}" && ! -f "${STUB_DIR}/logged-in" ]]; then
      echo "HTTP 403: You must be an org admin or have the actions variables fine-grained permission." >&2; exit 1
    fi
  done
  exit 0
fi
org=""
for (( i=1; i<=$#; i++ )); do
  if [ "${!i}" == "--org" ]; then j=$((i+1)); org="${!j}"; fi
done
for o in ${STUB_GH_FAIL:-}; do
  if [ "${o}" == "${org}" ]; then echo "HTTP 403: Must have admin rights to Repository." >&2; exit 1; fi
done
if [ "$1 $2" == "variable delete" ]; then
  for o in ${STUB_GH_MISSING:-}; do
    if [ "${o}" == "${org}" ]; then echo "failed to delete variable RUNNER_PREFIX: HTTP 404: Not Found" >&2; exit 1; fi
  done
fi
EOT
# The Kustomizations and HelmReleases are read from ${STUB_DIR}/<kind>.json, apps.json is the flux-system apps
# Kustomization, it doesn't exist when the file doesn't
cat > "${test_dir}/stubs/kubectl" <<'EOT'
#!/usr/bin/env bash
echo "kubectl $*" >> "${STUB_LOG}"
case "$*" in
  *"get kustomizations.kustomize.toolkit.fluxcd.io apps -n flux-system"*)
    [ -f "${STUB_DIR}/apps.json" ] || { echo "not found" >&2; exit 1; }
    cat "${STUB_DIR}/apps.json" ;;
  *"get kustomizations.kustomize.toolkit.fluxcd.io -A"*) cat "${STUB_DIR}/kustomizations.json" ;;
  *"get helmreleases.helm.toolkit.fluxcd.io -A -o json"*) cat "${STUB_DIR}/helmreleases.json" ;;
  *"get helmreleases.helm.toolkit.fluxcd.io -A --field-selector"*) echo "NAMESPACE NAME READY" ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOT
chmod +x "${test_dir}/stubs/gh" "${test_dir}/stubs/kubectl"
touch "${test_dir}/kubeconfig"

# obj <namespace> <name> <Ready status>
function obj() {
  jq -n --arg ns "$1" --arg name "$2" --arg ready "$3" \
    '{metadata: {namespace: $ns, name: $name}, status: {conditions: [{type: "Ready", status: $ready}]}}'
}
# cluster <apps Ready status|none> <Kustomizations, ns/name=status ...> -- <HelmReleases, ns/name=status ...>
function cluster() {
  local apps="$1" kind=kustomizations item ns name ready
  shift
  rm -f "${test_dir}/apps.json"
  if [ "${apps}" != "none" ]; then obj flux-system apps "${apps}" > "${test_dir}/apps.json"; fi
  : > "${test_dir}/kustomizations.items"; : > "${test_dir}/helmreleases.items"
  for item in "$@"; do
    if [ "${item}" == "--" ]; then kind=helmreleases; continue; fi
    ns="${item%%/*}"; name="${item#*/}"; ready="${name#*=}"; name="${name%%=*}"
    obj "${ns}" "${name}" "${ready}" >> "${test_dir}/${kind}.items"
  done
  for kind in kustomizations helmreleases; do
    jq -s '{items: .}' "${test_dir}/${kind}.items" > "${test_dir}/${kind}.json"
  done
}

# run_case <args ...>, the output is in ${test_dir}/output, the stubs' calls in ${test_dir}/calls
function run_case() {
  local status=0
  : > "${test_dir}/calls"; : > "${test_dir}/calls.auth"; rm -f "${test_dir}/logged-in"
  PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/calls" STUB_DIR="${test_dir}" RUNNER_PREFIX_POLL_SECS=1 \
    "${SCRIPT}" "$@" > "${test_dir}/output" 2>&1 || status=$?
  return ${status}
}

function calls() {
  grep -c "^gh variable $1" "${test_dir}/calls" || true
}

# Set on the default organisations
if ! run_case; then fail "setting on the default organisations failed: $(cat "${test_dir}/output")"; fi
for org in pc-dae pc-dae-voters pc-dae-gitops; do
  grep -qx "gh variable set RUNNER_PREFIX --org ${org} --visibility all --body aws" "${test_dir}/calls" || \
    fail "RUNNER_PREFIX=aws not set on ${org}: $(cat "${test_dir}/calls")"
done
[ "$(calls set)" == "3" ] || fail "expected 3 sets, got $(calls set)"

# Named organisations and another prefix
if ! run_case --prefix eks2 org-a; then fail "--prefix eks2 org-a failed: $(cat "${test_dir}/output")"; fi
grep -qx "gh variable set RUNNER_PREFIX --org org-a --visibility all --body eks2" "${test_dir}/calls" || \
  fail "RUNNER_PREFIX=eks2 not set on org-a: $(cat "${test_dir}/calls")"
[ "$(calls set)" == "1" ] || fail "expected 1 set for org-a, got $(calls set)"

# RUNNER_PREFIX_ORGS changes the default organisations
if ! RUNNER_PREFIX_ORGS="org-x org-y" run_case --remove; then fail "RUNNER_PREFIX_ORGS --remove failed"; fi
[ "$(calls delete)" == "2" ] || fail "expected 2 deletes for RUNNER_PREFIX_ORGS, got $(calls delete)"
grep -qx "gh variable delete RUNNER_PREFIX --org org-y" "${test_dir}/calls" || fail "RUNNER_PREFIX not removed from org-y"

# Remove, an organisation without the variable isn't a failure
if ! STUB_GH_MISSING=pc-dae-voters run_case --remove; then
  fail "--remove failed when an organisation has no variable: $(cat "${test_dir}/output")"
fi
[ "$(calls delete)" == "3" ] || fail "expected 3 deletes, got $(calls delete)"
grep -q "pc-dae-voters has no RUNNER_PREFIX" "${test_dir}/output" || fail "missing variable not reported"

# A failure on one organisation fails the script, but the others are still done
if STUB_GH_FAIL=pc-dae run_case --remove; then fail "--remove succeeded when gh failed for pc-dae"; fi
[ "$(calls delete)" == "3" ] || fail "the other organisations weren't removed after pc-dae failed"
grep -q "Failed to remove RUNNER_PREFIX on: pc-dae$" "${test_dir}/output" || fail "the failure isn't reported: $(cat "${test_dir}/output")"
if STUB_GH_FAIL=org-b run_case org-a org-b; then fail "setting succeeded when gh failed for org-b"; fi

# Invalid arguments
if run_case --prefix "a b"; then fail "an invalid prefix was accepted"; fi
[ "$(calls set)" == "0" ] || fail "a variable was set with an invalid prefix"
if run_case --bogus; then fail "an invalid argument was accepted"; fi
if run_case --wait; then fail "--wait without a kubeconfig was accepted"; fi
if run_case --wait "${test_dir}/missing"; then fail "--wait with a missing kubeconfig was accepted"; fi
[ "$(calls set)" == "0" ] || fail "a variable was set without the kubeconfig"

ready=(claude-a/release-claude=True claude-b/release-claude=True arc-x/release-pc=False
       -- claude-a/claude=True claude-a/claude-runnerset=True claude-b/claude-runnerset=True arc-x/pc-runnerset=False)

# --wait sets the variable when the Claude runner scale sets are ready, other apps don't matter
cluster True "${ready[@]}"
if ! run_case --wait "${test_dir}/kubeconfig" --timeout 5; then fail "--wait failed when ready: $(cat "${test_dir}/output")"; fi
[ "$(calls set)" == "3" ] || fail "--wait didn't set the variables when ready: $(cat "${test_dir}/output")"

# --wait times out, without setting the variable, when they aren't ready
function not_ready_case() {
  local why="$1" expect="$2"
  shift 2
  cluster "$@"
  if run_case --wait "${test_dir}/kubeconfig" --timeout 2; then fail "--wait succeeded when ${why}"; fi
  [ "$(calls set)" == "0" ] || fail "--wait set the variables when ${why}"
  grep -q "${expect}" "${test_dir}/output" || fail "--wait didn't say ${expect} when ${why}: $(cat "${test_dir}/output")"
}
not_ready_case "the apps Kustomization doesn't exist" "apps Kustomization doesn't exist" none "${ready[@]}"
not_ready_case "the apps Kustomization isn't ready" "apps Kustomization isn't ready" False "${ready[@]}"
not_ready_case "there are no Claude runners" "no Claude agent runner Kustomizations" True arc-x/release-pc=True
not_ready_case "a Kustomization isn't ready" "claude-b/release-claude isn't ready" True \
  claude-a/release-claude=True claude-b/release-claude=False -- claude-a/claude-runnerset=True claude-b/claude-runnerset=True
not_ready_case "a scale set's HelmRelease doesn't exist" "claude-b/claude-runnerset doesn't exist" True \
  claude-a/release-claude=True claude-b/release-claude=True -- claude-a/claude-runnerset=True claude-b/claude=True
not_ready_case "a scale set's HelmRelease isn't ready" "claude-a/claude-runnerset isn't ready" True \
  claude-a/release-claude=True -- claude-a/claude-runnerset=False

# gh's access is checked before anything changes, issue #99
unset GH_TOKEN GITHUB_TOKEN

# --check only checks, it changes nothing
if ! run_case --check; then fail "--check failed with access: $(cat "${test_dir}/output")"; fi
[ "$(grep -c "^gh api orgs/.*/actions/variables" "${test_dir}/calls")" == "3" ] || fail "--check didn't check 3 organisations"
[ "$(calls set)$(calls delete)" == "00" ] || fail "--check changed a variable"

# Without a terminal it doesn't log in, fails --check, and only changes the organisations it can manage
if RUNNER_PREFIX_LOGIN=0 STUB_GH_DENY=pc-dae run_case --check; then fail "--check succeeded without access to pc-dae"; fi
[ ! -s "${test_dir}/calls.auth" ] || fail "--check logged in without a terminal: $(cat "${test_dir}/calls.auth")"
grep -q "can't manage the Actions variables of: pc-dae$" "${test_dir}/output" || fail "no access not reported: $(cat "${test_dir}/output")"
if RUNNER_PREFIX_LOGIN=0 STUB_GH_DENY=pc-dae run_case --remove; then fail "--remove succeeded without access to pc-dae"; fi
[ "$(calls delete)" == "2" ] || fail "expected 2 deletes without access to pc-dae, got $(calls delete)"
grep -q "variable delete RUNNER_PREFIX --org pc-dae$" "${test_dir}/calls" && fail "tried to remove RUNNER_PREFIX from pc-dae without access"
grep -q "Failed to remove RUNNER_PREFIX on: pc-dae$" "${test_dir}/output" || fail "pc-dae failure not reported: $(cat "${test_dir}/output")"
if RUNNER_PREFIX_LOGIN=0 STUB_GH_DENY="pc-dae pc-dae-voters pc-dae-gitops" run_case; then fail "succeeded without any access"; fi
[ "$(calls set)" == "0" ] || fail "set a variable without any access"

# With a terminal it runs gh auth refresh, or gh auth login without a stored login, then carries on
if ! RUNNER_PREFIX_LOGIN=1 STUB_GH_DENY=pc-dae run_case --remove; then fail "--remove failed after gh auth refresh: $(cat "${test_dir}/output")"; fi
grep -qx "gh auth refresh" "${test_dir}/calls.auth" || fail "gh auth refresh not run: $(cat "${test_dir}/calls.auth")"
grep -qx "gh auth refresh --hostname github.com --scopes admin:org" "${test_dir}/calls" || fail "gh auth refresh without admin:org"
[ "$(calls delete)" == "3" ] || fail "expected 3 deletes after gh auth refresh, got $(calls delete)"
if ! RUNNER_PREFIX_LOGIN=1 STUB_GH_DENY=pc-dae STUB_GH_NO_LOGIN=1 run_case --check; then fail "--check failed after gh auth login"; fi
grep -qx "gh auth login" "${test_dir}/calls.auth" || fail "gh auth login not run: $(cat "${test_dir}/calls.auth")"
grep -qx "gh auth login --hostname github.com --scopes admin:org" "${test_dir}/calls" || fail "gh auth login without admin:org"
# --no-login stops it logging in, even in a terminal
if RUNNER_PREFIX_LOGIN=1 STUB_GH_DENY=pc-dae run_case --check --no-login; then fail "--no-login --check succeeded without access"; fi
[ ! -s "${test_dir}/calls.auth" ] || fail "--no-login logged in"
# Logging in as someone who isn't an owner still fails, naming the login
if RUNNER_PREFIX_LOGIN=1 STUB_GH_DENY=pc-dae STUB_GH_LOGIN_FIXES="" run_case --check; then fail "--check succeeded when logging in didn't help"; fi
grep -q "logged in as a-user, can't manage the Actions variables of: pc-dae$" "${test_dir}/output" || \
  fail "the login without access isn't reported: $(cat "${test_dir}/output")"

# A GITHUB_TOKEN or GH_TOKEN without access is ignored for gh's stored login, which is checked before logging in
for var in GITHUB_TOKEN GH_TOKEN; do
  if ! (export "${var}=x"; RUNNER_PREFIX_LOGIN=1 STUB_GH_DENY_TOKEN=1 run_case); then fail "${var} without access wasn't ignored: $(cat "${test_dir}/output")"; fi
  [ "$(calls set)" == "3" ] || fail "expected 3 sets with ${var} ignored, got $(calls set)"
  [ ! -s "${test_dir}/calls.auth" ] || fail "logged in although gh's stored login has access: $(cat "${test_dir}/calls.auth")"
  grep -q "ignoring it and using gh's stored login" "${test_dir}/output" || fail "ignoring ${var} not reported"
done
# The token is unset before gh auth refresh, as gh refuses to refresh while one is set
if ! GITHUB_TOKEN=x RUNNER_PREFIX_LOGIN=1 STUB_GH_DENY_TOKEN=1 STUB_GH_DENY=pc-dae run_case --check; then fail "--check with GITHUB_TOKEN and refresh failed"; fi
grep -qx "gh auth refresh" "${test_dir}/calls.auth" || fail "gh auth refresh ran with the token set: $(cat "${test_dir}/calls.auth")"
# A token with access is used as it is
if ! GITHUB_TOKEN=x run_case; then fail "GITHUB_TOKEN with access failed"; fi
grep -q "ignoring it" "${test_dir}/output" && fail "a GITHUB_TOKEN with access was ignored"

# --remove doesn't wait
cluster none
if ! run_case --remove --wait "${test_dir}/kubeconfig" --timeout 1; then fail "--remove --wait failed"; fi
[ "$(calls delete)" == "3" ] || fail "--remove --wait didn't remove the variables"

if (( failures > 0 )); then
  echo "${failures} runner-prefix.sh test(s) failed" >&2
  exit 1
fi
echo "runner-prefix.sh tests passed"
