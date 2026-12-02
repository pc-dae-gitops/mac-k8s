#!/usr/bin/env bash

# Utility to provide kubectl with an EKS token, cached so each kubectl command doesn't run aws eks get-token
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] <region> <cluster name>" >&2
    echo "This script is a kubectl exec credential plugin, see eks-target.sh, which sets it in the EKS cluster's kubeconfig" >&2
    echo "It outputs the ExecCredential from aws eks get-token, cached in ~/.kube/cache/eks-token for 10 minutes, the" >&2
    echo "tokens last 15. aws eks get-token takes seconds with AWS SSO, so uncached kubectl commands are slow" >&2
    echo "The cache is per region, cluster and AWS_PROFILE" >&2
    echo "  --debug: emmit debugging information" >&2
}

function args()
{
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x;;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi;
           break;;
    esac
    (( arg_index+=1 ))
  done
  region="${arg_list[${arg_index}]:-}"
  cluster="${arg_list[$(( arg_index + 1 ))]:-}"
  if [ -z "${region}" ] || [ -z "${cluster}" ]; then
    usage; exit 1
  fi
}

args "$@"

max_age_secs=600
cache_dir="${HOME}/.kube/cache/eks-token"
cache_file="${cache_dir}/${region}-${cluster}-${AWS_PROFILE:-default}.json"

if [ -f "${cache_file}" ]; then
  if [[ "$OSTYPE" == "darwin"* ]]; then
    modified="$(stat -f %m "${cache_file}")"
  else
    modified="$(stat -c %Y "${cache_file}")"
  fi
  if (( $(date +%s) - modified < max_age_secs )); then
    cat "${cache_file}"
    exit
  fi
fi

mkdir -p "${cache_dir}"
chmod 700 "${cache_dir}"
token="$(aws --region "${region}" eks get-token --cluster-name "${cluster}" --output json)"
# Written then moved, so a concurrent kubectl doesn't read a partial file
( umask 077; echo "${token}" > "${cache_file}.$$" )
mv "${cache_file}.$$" "${cache_file}"
echo "${token}"
