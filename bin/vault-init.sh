#!/usr/bin/env bash

# Utility for initializing vault
# Version: 1.1
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] " >&2
    echo "This script will initialize vault" >&2
}

function args() {
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  tls_skip=""
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--tls-skip") tls_skip="-tls-skip-verify";;
          "--debug") set -x;;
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
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/envs.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib.sh"

export_vault_cacert

# vault status exits 0 when unsealed, 2 when sealed or uninitialised, anything else means it could not be reached.
# Then stop: carrying on would initialise, and lose the keys of, a Vault that is only unreachable
set +e
vault_status="$(vault status --format=json $tls_skip)"
status_rc=$?
set -e
if [ "${status_rc}" -ne 0 ] && [ "${status_rc}" -ne 2 ]; then
  echo "vault status failed, exit code ${status_rc}, not initializing vault" >&2
  exit 1
fi
initialized="$(jq -r '.initialized' <<< "${vault_status}")"

if [ "${initialized}" == "true" ]; then
  if [ ! -s "${VAULT_INIT_FILE}" ]; then
    echo "Vault is initialized but ${VAULT_INIT_FILE}, its root token and unseal keys, is missing or empty." >&2
    echo "Restore the file, or delete vault's data volume and pod to initialize it again" >&2
    exit 1
  fi
  echo "Vault already initialized"
  exit 0
fi
if [ "${initialized}" != "false" ]; then
  echo "vault status did not say whether vault is initialized, not initializing vault" >&2
  exit 1
fi

# The keys are written to a temporary file and moved into place once vault operator init succeeds, a redirect
# straight to VAULT_INIT_FILE empties it before the command runs, which lost the keys when the command then failed
mkdir -p "$(dirname "${VAULT_INIT_FILE}")"
init_tmp="$(umask 077; mktemp "${VAULT_INIT_FILE}.XXXXXX")"
trap 'rm -f "${init_tmp}"' EXIT
vault operator init $tls_skip -format=json > "${init_tmp}"
if [ "$(jq -r '.root_token // empty' "${init_tmp}")" == "" ]; then
  echo "vault operator init returned no root token, ${VAULT_INIT_FILE} left as it was" >&2
  exit 1
fi
mv -f "${init_tmp}" "${VAULT_INIT_FILE}"
