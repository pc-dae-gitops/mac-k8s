#!/usr/bin/env bash

# Utility for creating secrets in Vault
# Version: 1.1
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--tls-skip]" >&2
    echo "This script will create secrets in Vault" >&2
    echo " The json files in resources/secrets will be loaded into Vault" >&2
    echo "use the --tls-skip option to load data prior to ingress certificate setup" >&2
}

function args() {
  tls_skip=""
  script_tls_skip=""

  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  debug_str=""
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
          "--tls-skip") tls_skip="-tls-skip-verify"; script_tls_skip="--tls-skip";;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit
           fi;
           break;;
    esac
    (( arg_index+=1 ))
  done
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source $SCRIPT_DIR/envs.sh
source $SCRIPT_DIR/lib.sh

export CLUSTER_NAME="${CLUSTER_NAME:-$(default_cluster_name)}"
configure_vault_environment

# --debug traces argument parsing, the Vault writes below contain secret values, never trace them
set +x

while IFS= read -r -d '' secret_file; do
  secret_name=${secret_file#resources/secrets/}
  secret_name=${secret_name%.json}
  envsubst < ${secret_file} | vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}${secret_name}" -
done < <(find resources/secrets -type f -name '*.json' -print0)

vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}github-repo-write-token" token=${GITHUB_TOKEN_GITOPS_WRITE}

# The alerts GitHub App, e.g. pc-dae-claude-mon, for Flux's github-alerts Provider, see alerts/README.md. Optional, a
# cluster without it has no alert issues for failed reconciliations. The key goes to Vault on stdin, not the command line
if [[ -n "${GITHUB_CLAUDE_MON_APP_ID:-}" && -n "${GITHUB_CLAUDE_MON_APP_PRIVATE_KEY:-}" ]]; then
  jq -n --arg id "${GITHUB_CLAUDE_MON_APP_ID}" --arg key "${GITHUB_CLAUDE_MON_APP_PRIVATE_KEY}" \
      --arg owner "${GITHUB_MGMT_ORG:?GITHUB_MGMT_ORG must be set, the account the alerts App is installed on}" \
      '{githubAppID: $id, githubAppPrivateKey: $key, githubAppInstallationOwner: $owner}' |
    vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}github-alerts" - >/dev/null
  echo "Wrote ${VAULT_SECRETS_PREFIX}github-alerts for the alerts GitHub App ${GITHUB_CLAUDE_MON_APP_ID}"
else
  echo "GITHUB_CLAUDE_MON_APP_ID and GITHUB_CLAUDE_MON_APP_PRIVATE_KEY aren't set, not writing ${VAULT_SECRETS_PREFIX}github-alerts" >&2
fi
vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}github-repo-read-credentials" username=git password=${GITHUB_TOKEN_GITOPS_READ}

RECEIVER_TOKEN=$(head -c 12 /dev/urandom | shasum | cut -d ' ' -f1)
vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}receiver-token" token=${RECEIVER_TOKEN}
