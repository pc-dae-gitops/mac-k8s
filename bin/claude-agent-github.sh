#!/usr/bin/env bash

# Sets up GitHub for the Claude agent, see the Claude agent section of the README, on each repository:
# - the CLAUDE_AGENT_APP_ID and CLAUDE_AGENT_APP_PRIVATE_KEY Actions secrets, from GITHUB_CLAUDE_AGENT_APP_ID and
#   GITHUB_CLAUDE_AGENT_APP_PRIVATE_KEY, e.g. exported by ~/.bash_creds.sh, used by the reusable workflow
#   .github/workflows/claude-agent.yaml
# - the "Default branch: reviewed pull requests" ruleset, changes to the default branch only by pull request, with an
#   approval from someone other than the last pusher, so the agent can't change it or merge its own pull requests.
#   Repository admins can bypass it, so setup.sh and deploy-apps.sh can still push the cluster's generated files to a
#   configuration repository. It requires a code owner's approval, so only the humans named in the repository's
#   .github/CODEOWNERS can approve, not the agent's GitHub App, which could otherwise approve someone else's pull
#   request. The script warns when a repository has no CODEOWNERS, add one naming the humans, e.g. * @paul-carlton
# - pull requests only from collaborators, people with write access, so a fork's pull request can't change a workflow to
#   run its code on the repository's self-hosted runners. Anyone can still open issues, the agent ignores those from
#   people who aren't owners, members or collaborators
# - approval for the workflows of all external contributors' pull requests, as well
# Version: 1.2
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--no-secrets] [<owner/repo> ...]" >&2
    echo "This script will add the Claude agent GitHub App's secrets, the default branch ruleset and the pull request" >&2
    echo "restrictions to the repositories" >&2
    echo "Repositories default to: ${default_repos}" >&2
    echo "  --no-secrets: only add or update the ruleset and the pull request restrictions, not the App's secrets" >&2
    echo "  --debug: emmit debugging information" >&2
}

default_repos="pc-dae/observability pc-dae-voters/voters pc-dae-gitops/mac-k8s pc-dae-gitops/aws-eks-voters"

function args()
{
  no_secrets=false
  repos=()
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x;;
     "--no-secrets") no_secrets=true;;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi
           repos+=("${arg_list[${arg_index}]}");;
    esac
    (( arg_index+=1 ))
  done
  if [[ ${#repos[@]} -eq 0 ]]; then
    read -r -a repos <<< "${default_repos}"
  fi
}

ruleset_name="Default branch: reviewed pull requests"

function ruleset()
{
  # actor_id 5 is the repository admin role
  jq -n --arg name "${ruleset_name}" '{
    name: $name,
    target: "branch",
    enforcement: "active",
    conditions: {ref_name: {include: ["~DEFAULT_BRANCH"], exclude: []}},
    bypass_actors: [{actor_id: 5, actor_type: "RepositoryRole", bypass_mode: "always"}],
    rules: [
      {type: "deletion"},
      {type: "non_fast_forward"},
      {type: "pull_request", parameters: {
        required_approving_review_count: 1,
        dismiss_stale_reviews_on_push: true,
        require_code_owner_review: true,
        require_last_push_approval: true,
        required_review_thread_resolution: false
      }}
    ]
  }'
}

function add_ruleset()
{
  local repo="$1" id
  id="$(gh api "repos/${repo}/rulesets" --jq ".[] | select(.name == \"${ruleset_name}\") | .id")"
  if [[ -n "${id}" ]]; then
    echo "Update ruleset: ${repo}, ${ruleset_name}"
    ruleset | gh api -X PUT "repos/${repo}/rulesets/${id}" --input - >/dev/null
  elif ! ruleset | gh api -X POST "repos/${repo}/rulesets" --input - >/dev/null; then
    # Private repositories need GitHub Team or Pro for rulesets
    echo "Warning: could not add the ruleset to ${repo}, a private repository needs a paid plan for rulesets," \
      "nothing stops the agent pushing to its default branch there" >&2
    return
  else
    echo "Add ruleset: ${repo}, ${ruleset_name}"
  fi
}

function check_codeowners()
{
  local repo="$1"
  if ! gh api "repos/${repo}/contents/.github/CODEOWNERS" --jq .path >/dev/null 2>&1 &&
     ! gh api "repos/${repo}/contents/CODEOWNERS" --jq .path >/dev/null 2>&1; then
    echo "Warning: ${repo} has no CODEOWNERS on its default branch, the ruleset's code owner review has no owners to" \
      "require, so any approval counts, including the agent's App's. Add .github/CODEOWNERS naming the humans" >&2
  fi
}

function restrict_pull_requests()
{
  local repo="$1"
  echo "Restrict pull requests: ${repo}, collaborators only, approval for all external contributors' workflows"
  gh api -X PATCH "repos/${repo}" -f pull_request_creation_policy=collaborators_only >/dev/null
  gh api -X PUT "repos/${repo}/actions/permissions/fork-pr-contributor-approval" \
    -f approval_policy=all_external_contributors >/dev/null
}

function add_secrets()
{
  local repo="$1"
  echo "Set Actions secrets: ${repo}, CLAUDE_AGENT_APP_ID, CLAUDE_AGENT_APP_PRIVATE_KEY"
  gh secret set CLAUDE_AGENT_APP_ID --repo "${repo}" < <(printf '%s' "${GITHUB_CLAUDE_AGENT_APP_ID}") >/dev/null
  gh secret set CLAUDE_AGENT_APP_PRIVATE_KEY --repo "${repo}" < <(printf '%s\n' "${GITHUB_CLAUDE_AGENT_APP_PRIVATE_KEY}") >/dev/null
}

args "$@"

if [[ "${no_secrets}" != "true" ]] &&
    [[ -z "${GITHUB_CLAUDE_AGENT_APP_ID:-}" || -z "${GITHUB_CLAUDE_AGENT_APP_PRIVATE_KEY:-}" ]]; then
  echo "GITHUB_CLAUDE_AGENT_APP_ID and GITHUB_CLAUDE_AGENT_APP_PRIVATE_KEY must be set, e.g. in ~/.bash_creds.sh" >&2
  exit 1
fi

for repo in "${repos[@]}"; do
  if [[ "${no_secrets}" != "true" ]]; then
    add_secrets "${repo}"
  fi
  add_ruleset "${repo}"
  check_codeowners "${repo}"
  restrict_pull_requests "${repo}"
done
