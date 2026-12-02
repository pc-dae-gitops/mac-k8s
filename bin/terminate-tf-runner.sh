#!/usr/bin/env bash

# Utility to stop a tofu-controller Terraform object's plan or apply without leaving its state locked or inconsistent
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--timeout <seconds>] [--resume] [--fix-digest] <namespace>/<name>" >&2
    echo "This script stops the Terraform object's runner, the current context is the cluster running tofu-controller" >&2
    echo "It suspends the Terraform object, so tofu-controller doesn't start another run, then interrupts tofu in the" >&2
    echo "runner pod, as Ctrl-C does. tofu stops its resource operations, writes the state and releases the lock. Resources" >&2
    echo "being created when it stopped are in the state, tainted, so the next apply replaces them" >&2
    echo "Then, for an S3 backend, it checks the state lock, removing it if the runner holds it but tofu has stopped, e.g. the" >&2
    echo "runner pod was killed," >&2
    echo "and the state's digest, which is out of date if tofu was killed while writing the state" >&2
    echo "Use kubectl patch terraform <name> -n <namespace> --type merge -p '{\"spec\":{\"suspend\":false}}' to resume it" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "  --timeout: seconds to wait for tofu to stop, default 600" >&2
    echo "  --resume: resume the Terraform object once tofu has stopped and the lock is released" >&2
    echo "  --fix-digest: set the state's digest to the state in S3's, when they differ, so tofu uses that state" >&2
    echo "Needs valid AWS credentials for an S3 backend, the cluster repository's creds/aws.sh is used if it exists" >&2
}

function args()
{
  timeout_secs=600
  resume=0
  fix_digest=0
  target=""
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x;;
        "--timeout") (( arg_index+=1 )); timeout_secs="${arg_list[${arg_index}]:-}";;
         "--resume") resume=1;;
     "--fix-digest") fix_digest=1;;
               "-h") usage; exit;;
           "--help") usage; exit;;
               "-?") usage; exit;;
        *) if [ "${arg_list[${arg_index}]:0:2}" == "--" ];then
               echo "invalid argument: ${arg_list[${arg_index}]}" >&2
               usage; exit 1
           fi;
           target="${arg_list[${arg_index}]}";;
    esac
    (( arg_index+=1 ))
  done
  if [[ ! "${target}" =~ ^[a-z0-9-]+/[a-z0-9.-]+$ ]]; then
    echo "<namespace>/<name> of the Terraform object is needed" >&2
    usage; exit 1
  fi
  if [[ ! "${timeout_secs}" =~ ^[0-9]+$ ]]; then
    echo "--timeout needs a number of seconds" >&2
    usage; exit 1
  fi
}

# Process ID of tofu, or terraform, in the runner pod, empty if it isn't running
function tofu_pid()
{
  kubectl exec -n "${namespace}" "${runner_pod}" -- ps -o pid,args 2>/dev/null | \
    awk '$2 ~ /(^|\/)(tofu|terraform)$/ {print $1; exit}' || true
}

# A setting from the Terraform object's S3 backend configuration, e.g. bucket
function backend_setting()
{
  sed -n "s/^[[:space:]]*${1}[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"]*\)\"\{0,1\}[[:space:]]*$/\1/p" <<<"${backend}" | head -1
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source $SCRIPT_DIR/envs.sh
source $SCRIPT_DIR/lib.sh

namespace="${target%%/*}"
name="${target#*/}"
tf="terraforms.infra.contrib.fluxcd.io/${name}"
# tofu-controller runs the runner pod in the Terraform object's namespace, unless its runnerPodTemplate sets another
runner_ns="$(kubectl get "${tf}" -n "${namespace}" -o jsonpath='{.spec.runnerPodTemplate.metadata.namespace}')"
runner_pod="${name}-tf-runner"
backend="$(kubectl get "${tf}" -n "${namespace}" -o jsonpath='{.spec.backendConfig.customConfiguration}')"
workspace="$(kubectl get "${tf}" -n "${namespace}" -o jsonpath='{.spec.workspace}')"

echo "Suspending ${namespace}/${name}, so tofu-controller doesn't start another run"
kubectl patch "${tf}" -n "${namespace}" --field-manager=terminate-tf-runner --type merge -p '{"spec":{"suspend":true}}' >/dev/null

namespace="${runner_ns:-${namespace}}"
pid="$(tofu_pid)"
if [ -z "${pid}" ]; then
  echo "tofu is not running in ${namespace}/${runner_pod}"
else
  echo "Interrupting tofu, process ${pid} in ${namespace}/${runner_pod}, it stops its resource operations and writes the state"
  # Once only, a second interrupt stops tofu without writing the state or releasing the lock
  kubectl exec -n "${namespace}" "${runner_pod}" -- kill -INT "${pid}"
  end=$((SECONDS + timeout_secs))
  while [ -n "$(tofu_pid)" ]; do
    if (( SECONDS >= end )); then
      echo "tofu has not stopped after ${timeout_secs} seconds, it may still be waiting for a resource operation, see" >&2
      echo "kubectl logs -n ${namespace} ${runner_pod}. Run ${0} again to wait longer, the Terraform object is suspended" >&2
      exit 1
    fi
    echo "Waiting for tofu to stop"
    sleep 10
  done
  echo "tofu has stopped"
  kubectl logs -n "${namespace}" "${runner_pod}" --tail=200 2>/dev/null | \
    grep -E "Interrupt received|Error|tainted" | grep -v "^{" | tail -10 || true
fi

if ! grep -q '^[[:space:]]*backend[[:space:]]*"s3"' <<<"${backend}"; then
  echo "${target} doesn't use an S3 backend configured by its backendConfig.customConfiguration, its lock isn't checked"
else
  load_aws_creds
  bucket="$(backend_setting bucket)"
  key="$(backend_setting key)"
  region="$(backend_setting region)"
  lock_table="$(backend_setting dynamodb_table)"
  use_lockfile="$(backend_setting use_lockfile)"
  if [ -n "${workspace}" ] && [ "${workspace}" != "default" ]; then
    key="$(backend_setting workspace_key_prefix)"
    key="${key:-env:}/${workspace}/$(backend_setting key)"
  fi
  if [ -z "${bucket}" ] || [ -z "${key}" ]; then
    echo "The S3 backend's bucket and key are not set in ${target}'s backendConfig.customConfiguration" >&2
    exit 1
  fi
  region="${region:-${AWS_REGION:-eu-west-1}}"
  if [ -n "$(tofu_pid)" ]; then
    echo "tofu is running again in ${namespace}/${runner_pod}, the lock is not checked" >&2
    exit 1
  fi
  echo "State: s3://${bucket}/${key}"

  if [ -n "${lock_table}" ]; then
    lock="$(aws dynamodb get-item --region "${region}" --table-name "${lock_table}" \
      --key "{\"LockID\":{\"S\":\"${bucket}/${key}\"}}" --query 'Item.Info.S' --output text)"
    if [ -z "${lock}" ] || [ "${lock}" == "None" ]; then
      echo "The state is not locked in ${lock_table}"
    elif [[ "$(jq -r '.Who // ""' <<<"${lock}" 2>/dev/null)" != *"${runner_pod}"* ]]; then
      echo "The state is locked by another tofu or terraform, not the runner, it is not removed: ${lock}" >&2
      exit 1
    else
      echo "Removing the lock left by the runner in ${lock_table}: $(jq -c '{ID, Operation, Who, Created}' <<<"${lock}")"
      aws dynamodb delete-item --region "${region}" --table-name "${lock_table}" \
        --key "{\"LockID\":{\"S\":\"${bucket}/${key}\"}}" --condition-expression "attribute_exists(LockID)"
    fi

    # The S3 backend writes the state, then its MD5 digest to the lock table, and won't use a state that doesn't match
    digest="$(aws dynamodb get-item --region "${region}" --table-name "${lock_table}" \
      --key "{\"LockID\":{\"S\":\"${bucket}/${key}-md5\"}}" --query 'Item.Digest.S' --output text)"
    state_md5="$(aws s3 cp --region "${region}" "s3://${bucket}/${key}" - 2>/dev/null | openssl md5 -r | awk '{print $1}')"
    if [ -z "${digest}" ] || [ "${digest}" == "None" ] || [ "${digest}" == "${state_md5}" ]; then
      echo "The state's digest matches the state in S3"
    elif [ "${fix_digest}" == "1" ]; then
      echo "Setting the state's digest to the state in S3's, ${state_md5}, it was ${digest}"
      aws dynamodb put-item --region "${region}" --table-name "${lock_table}" \
        --item "{\"LockID\":{\"S\":\"${bucket}/${key}-md5\"},\"Digest\":{\"S\":\"${state_md5}\"}}"
    else
      echo "The state's digest, ${digest}, doesn't match the state in S3, ${state_md5}, tofu was stopped while writing it" >&2
      echo "Check the state, aws s3 cp s3://${bucket}/${key} -, then run ${0} --fix-digest ${target} to use it" >&2
      exit 1
    fi
  fi

  if [ "${use_lockfile}" == "true" ]; then
    if aws s3api head-object --region "${region}" --bucket "${bucket}" --key "${key}.tflock" >/dev/null 2>&1; then
      lock="$(aws s3 cp --region "${region}" "s3://${bucket}/${key}.tflock" -)"
      if [[ "$(jq -r '.Who // ""' <<<"${lock}" 2>/dev/null)" != *"${runner_pod}"* ]]; then
        echo "The state is locked by another tofu or terraform, not the runner, it is not removed: ${lock}" >&2
        exit 1
      fi
      echo "Removing the lock file left by the runner in S3: $(jq -c '{ID, Operation, Who, Created}' <<<"${lock}")"
      aws s3 rm --region "${region}" "s3://${bucket}/${key}.tflock"
    else
      echo "The state is not locked by an S3 lock file"
    fi
  fi
fi

namespace="${target%%/*}"
if [ "${resume}" == "1" ]; then
  echo "Resuming ${target}"
  kubectl patch "${tf}" -n "${namespace}" --field-manager=terminate-tf-runner --type merge -p '{"spec":{"suspend":false}}' >/dev/null
else
  echo "${target} is suspended, resume it with:"
  echo "  kubectl patch ${tf} -n ${namespace} --type merge -p '{\"spec\":{\"suspend\":false}}'"
fi
