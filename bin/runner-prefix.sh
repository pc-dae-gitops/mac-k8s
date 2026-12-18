#!/usr/bin/env bash

# Sets or removes the RUNNER_PREFIX Actions variable on GitHub organisations, see Where the runners run in the README.
# The variable picks which cluster's runner scale sets every job in the organisation's repositories runs on: unset, the
# kind cluster's, e.g. claude-<owner>-<repository>, aws, the EKS cluster's, e.g. aws-claude-<owner>-<repository>.
# setup.sh --target eks sets it to aws once the EKS cluster's Claude agent runner scale sets are ready, eks-teardown.sh
# removes it before it destroys the EKS cluster, so no job waits for a scale set that no longer exists.
# A repository's own RUNNER_PREFIX variable, e.g. local, still wins over the organisation's.
# Needs gh logged in as an organisation owner, with the admin:org scope. Before it changes anything it checks gh can
# manage each organisation's variables. When it can't and GH_TOKEN or GITHUB_TOKEN is set, e.g. a token without the
# admin:org scope, it ignores them and tries gh's stored login. When that can't either, and it runs in a terminal, it
# runs gh auth refresh -s admin:org, or gh auth login -s admin:org when gh has no stored login, and checks again.
# Version: 1.1
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

default_orgs="${RUNNER_PREFIX_ORGS:-pc-dae pc-dae-voters pc-dae-gitops}"

function usage()
{
    echo "usage ${0} [--debug] [--check] [--remove] [--prefix <prefix>] [--wait <kubeconfig>] [--timeout <seconds>]" >&2
    echo "       [--no-login] [<organisation> ...]" >&2
    echo "This script sets the RUNNER_PREFIX Actions variable on each organisation, visible to all its repositories," >&2
    echo "or removes it with --remove" >&2
    echo "Organisations default to: ${default_orgs}, set RUNNER_PREFIX_ORGS to change the default" >&2
    echo "  --check: only check gh can manage each organisation's variables, logging in if needed, change nothing" >&2
    echo "  --no-login: don't run gh auth refresh or gh auth login when gh can't manage the variables, fail instead," >&2
    echo "          the default when stdin isn't a terminal" >&2
    echo "  --remove: delete the variable, jobs go back to the kind cluster's runner scale sets" >&2
    echo "  --prefix <prefix>: the value to set, default aws" >&2
    echo "  --wait <kubeconfig>: before setting the variable, wait for the cluster's Claude agent runner scale sets, the" >&2
    echo "          claude-runnerset HelmReleases in its claude-* namespaces, and their Kustomizations to be ready" >&2
    echo "  --timeout <seconds>: how long --wait waits, default 1800" >&2
    echo "  --debug: emmit debugging information" >&2
}

function args()
{
  remove=0
  check=0
  login=auto
  prefix="aws"
  wait_kubeconfig=""
  timeout=1800
  orgs=()
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x;;
         "--remove") remove=1;;
          "--check") check=1;;
       "--no-login") login=0;;
         "--prefix") (( arg_index+=1 )); prefix="${arg_list[${arg_index}]:-}"
                     if [ -z "${prefix}" ]; then echo "--prefix needs a value" >&2; usage; exit 1; fi;;
           "--wait") (( arg_index+=1 )); wait_kubeconfig="${arg_list[${arg_index}]:-}"
                     if [ -z "${wait_kubeconfig}" ]; then echo "--wait needs a kubeconfig" >&2; usage; exit 1; fi;;
        "--timeout") (( arg_index+=1 )); timeout="${arg_list[${arg_index}]:-}"
                     if ! [[ "${timeout}" =~ ^[0-9]+$ ]]; then echo "--timeout needs a number of seconds" >&2; usage; exit 1; fi;;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi
           orgs+=("${arg_list[${arg_index}]}");;
    esac
    (( arg_index+=1 ))
  done
  if [[ ${#orgs[@]} -eq 0 ]]; then
    read -r -a orgs <<< "${default_orgs}"
  fi
  if [ "${login}" == "auto" ]; then
    # RUNNER_PREFIX_LOGIN overrides whether stdin is a terminal, for the tests
    if [ -n "${RUNNER_PREFIX_LOGIN:-}" ]; then login="${RUNNER_PREFIX_LOGIN}"; elif [ -t 0 ]; then login=1; else login=0; fi
  fi
  if [[ "${remove}" == "0" && ! "${prefix}" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]]; then
    echo "--prefix ${prefix} isn't a valid runner scale set name prefix, letters, digits and -" >&2
    exit 1
  fi
}

# Prints why the cluster's Claude agent runner scale sets aren't ready, nothing when they are: the flux-system apps
# Kustomization, which applies the apps' Kustomizations, and every Kustomization in a claude-* namespace are Ready, and
# each of those namespaces has a Ready claude-runnerset HelmRelease, the runner scale set
function claude_runners_not_ready()
{
  local kc=(--kubeconfig "${wait_kubeconfig}") apps kss hrs
  apps="$(kubectl "${kc[@]}" get kustomizations.kustomize.toolkit.fluxcd.io apps -n flux-system -o json 2>/dev/null)" || {
    echo "the flux-system apps Kustomization doesn't exist yet"; return; }
  if [ "$(jq -r '[.status.conditions[]? | select(.type == "Ready")][0].status // "Unknown"' <<<"${apps}")" != "True" ]; then
    echo "the flux-system apps Kustomization isn't ready"; return
  fi
  kss="$(kubectl "${kc[@]}" get kustomizations.kustomize.toolkit.fluxcd.io -A -o json 2>/dev/null)" || {
    echo "can't list the Kustomizations"; return; }
  hrs="$(kubectl "${kc[@]}" get helmreleases.helm.toolkit.fluxcd.io -A -o json 2>/dev/null)" || {
    echo "can't list the HelmReleases"; return; }
  jq -rn --argjson kss "${kss}" --argjson hrs "${hrs}" '
    def ready: ([.status.conditions[]? | select(.type == "Ready")][0].status // "Unknown") == "True";
    [$kss.items[] | select(.metadata.namespace | startswith("claude-"))] as $ks
    | [$hrs.items[] | select((.metadata.namespace | startswith("claude-")) and .metadata.name == "claude-runnerset")] as $hr
    | ($ks | map(.metadata.namespace) | unique) as $namespaces
    | if ($namespaces | length) == 0 then "there are no Claude agent runner Kustomizations, in claude-* namespaces, yet"
      else
        ($ks[] | select(ready | not) | "Kustomization \(.metadata.namespace)/\(.metadata.name) isn'"'"'t ready"),
        ($namespaces[] as $ns | ($hr | map(select(.metadata.namespace == $ns))) as $r
          | if ($r | length) == 0 then "HelmRelease \($ns)/claude-runnerset doesn'"'"'t exist yet"
            elif ($r[0] | ready | not) then "HelmRelease \($ns)/claude-runnerset isn'"'"'t ready"
            else empty end)
      end'
}

function wait_for_claude_runners()
{
  local end=$((SECONDS + timeout)) not_ready
  echo "Waiting for the Claude agent runner scale sets in the cluster of ${wait_kubeconfig} to be ready"
  while true; do
    not_ready="$(claude_runners_not_ready)"
    if [ -z "${not_ready}" ]; then
      echo "The Claude agent runner scale sets are ready:"
      kubectl --kubeconfig "${wait_kubeconfig}" get helmreleases.helm.toolkit.fluxcd.io -A \
        --field-selector metadata.name=claude-runnerset 2>/dev/null || true
      return 0
    fi
    if (( SECONDS >= end )); then
      echo "Timed out after ${timeout} seconds waiting for the Claude agent runner scale sets:" >&2
      echo "${not_ready}" >&2
      return 1
    fi
    echo "${not_ready}" | head -n 1
    sleep "${RUNNER_PREFIX_POLL_SECS:-15}"
  done
}

# Prints the organisations, of those given, whose Actions variables gh can't manage, each with gh's error on stderr.
# Listing an organisation's variables needs the same access as changing them, an organisation owner, or a fine-grained
# token's organisation variables permission, and a classic token's admin:org scope
function orgs_without_access()
{
  local org out
  for org in "$@"; do
    if ! out="$(gh api "orgs/${org}/actions/variables?per_page=1" --silent 2>&1)"; then
      echo "${org}: ${out}" | head -n 1 >&2
      echo "${org}"
    fi
  done
}

# Makes sure gh can manage every organisation's variables, see the comment at the top. Sets no_access to the
# organisations it still can't manage, returns 1 when there are any
function ensure_access()
{
  local user
  read -r -a no_access <<< "$(orgs_without_access "${orgs[@]}" 2>/dev/null | xargs)"
  [[ ${#no_access[@]} -eq 0 ]] && return 0
  if [[ -n "${GH_TOKEN:-}" || -n "${GITHUB_TOKEN:-}" ]]; then
    echo "The GH_TOKEN or GITHUB_TOKEN environment variable can't manage the Actions variables of: ${no_access[*]}," >&2
    echo "ignoring it and using gh's stored login" >&2
    unset GH_TOKEN GITHUB_TOKEN
    read -r -a no_access <<< "$(orgs_without_access "${orgs[@]}" 2>/dev/null | xargs)"
    [[ ${#no_access[@]} -eq 0 ]] && return 0
  fi
  if [ "${login}" == "1" ]; then
    echo "gh can't manage the Actions variables of: ${no_access[*]}, it needs an organisation owner's login with the" >&2
    echo "admin:org scope" >&2
    if gh auth status --hostname github.com >/dev/null 2>&1; then
      echo "Running gh auth refresh --hostname github.com --scopes admin:org" >&2
      gh auth refresh --hostname github.com --scopes admin:org || true
    else
      echo "Running gh auth login --hostname github.com --scopes admin:org" >&2
      gh auth login --hostname github.com --scopes admin:org || true
    fi
  fi
  read -r -a no_access <<< "$(orgs_without_access "${orgs[@]}" | xargs)"
  [[ ${#no_access[@]} -eq 0 ]] && return 0
  user="$(gh api user --jq .login 2>/dev/null || echo "not logged in")"
  echo "gh, logged in as ${user}, can't manage the Actions variables of: ${no_access[*]}" >&2
  echo "Log in as an owner of each organisation with the admin:org scope: unset GH_TOKEN and GITHUB_TOKEN, then run" >&2
  echo "gh auth refresh -h github.com -s admin:org, or gh auth login -h github.com -s admin:org" >&2
  return 1
}

function set_prefix()
{
  local org="${1}"
  # set -e is off in a function called with ||, so a failure is returned explicitly
  gh variable set RUNNER_PREFIX --org "${org}" --visibility all --body "${prefix}" >/dev/null || return 1
  echo "Set RUNNER_PREFIX=${prefix} on organisation ${org}"
}

function remove_prefix()
{
  local org="${1}" out
  if out="$(gh variable delete RUNNER_PREFIX --org "${org}" 2>&1)"; then
    echo "Removed RUNNER_PREFIX from organisation ${org}"
  elif grep -qiE "not found|404" <<<"${out}"; then
    echo "Organisation ${org} has no RUNNER_PREFIX variable"
  else
    echo "${out}" >&2
    return 1
  fi
}

args "$@"

# Checked first, so a login prompt comes before the wait, not half an hour later
no_access=()
if ! ensure_access && [ "${check}" == "1" ]; then
  exit 1
fi
if [ "${check}" == "1" ]; then
  echo "gh can manage the Actions variables of: ${orgs[*]}"
  exit 0
fi
if [[ ${#no_access[@]} -eq ${#orgs[@]} ]]; then
  echo "RUNNER_PREFIX has not been $( [ "${remove}" == "1" ] && echo removed || echo set ) on any organisation" >&2
  exit 1
fi

if [[ "${remove}" == "0" && -n "${wait_kubeconfig}" ]]; then
  if [ ! -f "${wait_kubeconfig}" ]; then
    echo "${wait_kubeconfig} doesn't exist, RUNNER_PREFIX is not set" >&2
    exit 1
  fi
  wait_for_claude_runners
fi

# The organisations gh can't manage are reported as failures, the others are still done
# ${a[@]+"${a[@]}"} as macOS's bash 3.2 treats an empty array as unset with set -u
failed=(${no_access[@]+"${no_access[@]}"})
for org in "${orgs[@]}"; do
  if [[ " ${no_access[*]+${no_access[*]}} " == *" ${org} "* ]]; then
    continue
  elif [ "${remove}" == "1" ]; then
    remove_prefix "${org}" || failed+=("${org}")
  else
    set_prefix "${org}" || failed+=("${org}")
  fi
done

if [[ ${#failed[@]} -gt 0 ]]; then
  echo "Failed to $( [ "${remove}" == "1" ] && echo remove || echo set ) RUNNER_PREFIX on: ${failed[*]}" >&2
  echo "gh needs an organisation owner's login with the admin:org scope, unset GH_TOKEN and GITHUB_TOKEN, then run" >&2
  echo "gh auth refresh -h github.com -s admin:org" >&2
  exit 1
fi
