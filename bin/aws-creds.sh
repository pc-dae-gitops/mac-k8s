#!/usr/bin/env bash

# Utility to provide the AWS credentials used by tofu-controller to create an EKS target cluster
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--tls-skip] [--no-vault]" >&2
    echo "This script checks the AWS credentials in the cluster repository's creds/aws.sh, which is not in git" >&2
    echo "If the file is missing or its credentials have expired it is written with the current session's credentials," >&2
    echo "e.g. after aws sso login. Then it writes them to Vault at secrets/aws-credentials, External Secrets creates the" >&2
    echo "aws-credentials secret used by the tofu-controller runner pods, see local-cluster/targets/eks/credentials" >&2
    echo "Run it when temporary credentials expire, e.g. AWS SSO credentials" >&2
    echo "Once the EKS target's Terraform has created the Claude agent's read-only role, <cluster>-claude-agent-read, it" >&2
    echo "assumes it and writes its credentials, which last an hour, to Vault at secrets/claude-agent-aws-read, and the" >&2
    echo "EKS cluster's kubeconfig, without credentials, at secrets/claude-agent-eks-kubeconfig, for the agent's runners" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "  --tls-skip: skip vault TLS verification" >&2
    echo "  --no-vault: only check or refresh creds/aws.sh" >&2
}

function args()
{
  vault=1
  tls_skip=""
  debug_str=""
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
       "--no-vault") vault=0;;
       "--tls-skip") tls_skip="-tls-skip-verify";;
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

eks_target_env
creds_file="$(aws_creds_file)"

# Seconds until temporary credentials expire, AWS_CREDENTIAL_EXPIRATION is an ISO 8601 UTC time, or a large number if
# they don't expire
function seconds_to_expiry()
{
  local expiry="${1:-}" expiry_secs
  if [ -z "${expiry}" ]; then
    echo 999999999
    return
  fi
  expiry="${expiry%%+*}"
  expiry="${expiry%Z}"
  if [[ "$OSTYPE" == "darwin"* ]]; then
    expiry_secs="$(date -j -u -f "%Y-%m-%dT%H:%M:%S" "${expiry}" +%s)"
  else
    expiry_secs="$(date -u -d "${expiry}" +%s)"
  fi
  echo $(( expiry_secs - $(date +%s) ))
}

# Replace credentials expiring within this many minutes, a runner pod keeps the credentials it started with and
# creating an EKS cluster takes 15 to 20 minutes. AWS SSO role credentials last an hour, so it must be less than 60
min_minutes="${AWS_CREDS_MIN_MINUTES:-50}"

# The file's credentials are checked in a subshell, so they don't replace the session's
if [ -f "${creds_file}" ] && ( source "${creds_file}"; aws sts get-caller-identity >/dev/null 2>&1 && \
     (( $(seconds_to_expiry "${AWS_CREDENTIAL_EXPIRATION:-}") > min_minutes * 60 )) ); then
  echo "Using AWS credentials in ${creds_file}"
else
  if [ -f "${creds_file}" ]; then
    echo "AWS credentials in ${creds_file} are invalid or expire within ${min_minutes} minutes, using the current session's credentials"
  fi
  # The AWS CLI reuses its cached SSO role credentials until they are within 15 minutes of expiring, remove them so it
  # gets new ones, which last an hour, using the SSO session's token
  for cache_file in ~/.aws/cli/cache/*.json; do
    if [ -f "${cache_file}" ] && [ "$(jq -r '.ProviderType // ""' "${cache_file}" 2>/dev/null)" == "sso" ]; then
      rm -f "${cache_file}"
    fi
  done
  if ! aws sts get-caller-identity >/dev/null 2>&1; then
    echo "The current session has no valid AWS credentials, e.g. run aws sso login, then run ${0} again" >&2
    exit 1
  fi
  mkdir -p "$(dirname "${creds_file}")"
  ( umask 077; aws configure export-credentials --format env > "${creds_file}" )
  echo "Written current session's AWS credentials to ${creds_file}"
fi

load_aws_creds
echo "AWS identity: $(aws sts get-caller-identity --query Arn --output text)"
if [ -n "${AWS_CREDENTIAL_EXPIRATION:-}" ]; then
  echo "AWS credentials expire at ${AWS_CREDENTIAL_EXPIRATION}, run ${0} again after that"
  if (( $(seconds_to_expiry "${AWS_CREDENTIAL_EXPIRATION}") <= min_minutes * 60 )); then
    echo "WARNING: the AWS credentials expire within ${min_minutes} minutes, a Terraform apply may fail when they do" >&2
  fi
fi

if [ "$vault" == "0" ]; then
  exit
fi

export CLUSTER_NAME="${CLUSTER_NAME:-$(default_cluster_name)}"
configure_vault_environment
export_vault_cacert
# credential_expiry is the eks Terraform object's credential_expiry variable, its plans fail if they expire too soon
jq -n '{AWS_ACCESS_KEY_ID: env.AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY: env.AWS_SECRET_ACCESS_KEY,
        AWS_REGION: env.AWS_REGION, AWS_DEFAULT_REGION: env.AWS_REGION,
        credential_expiry: (env.AWS_CREDENTIAL_EXPIRATION // "")}
       + (if env.AWS_SESSION_TOKEN then {AWS_SESSION_TOKEN: env.AWS_SESSION_TOKEN} else {} end)' | \
  vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}aws-credentials" - >/dev/null
echo "Written AWS credentials to Vault at ${VAULT_KV_MOUNT}/${VAULT_SECRETS_PREFIX}aws-credentials"

# Refresh the secret now, rather than at the ExternalSecret's refresh interval, then retry the Terraform objects
if kubectl get externalsecrets.external-secrets.io aws-credentials -n flux-system >/dev/null 2>&1; then
  kubectl annotate externalsecrets.external-secrets.io aws-credentials -n flux-system --overwrite force-sync="$(date +%s)" >/dev/null
  key_id_b64="$(echo -n "${AWS_ACCESS_KEY_ID}" | base64)"
  for (( i=0; i<30; i++ )); do
    if [ "$(kubectl get secret aws-credentials -n flux-system -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null)" == "${key_id_b64}" ]; then
      break
    fi
    sleep 2
  done
  if [ "$(kubectl get secret aws-credentials -n flux-system -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' 2>/dev/null)" != "${key_id_b64}" ]; then
    echo "The aws-credentials secret has not been updated, see kubectl describe externalsecret aws-credentials -n flux-system" >&2
    exit 1
  fi
fi
# Only the failed ones, e.g. their credentials expired, so running it periodically doesn't run the others' plans
for tf in $(kubectl get terraforms.infra.contrib.fluxcd.io -n flux-system \
    -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' \
    2>/dev/null | sed -n 's/=False$//p' || true); do
  kubectl annotate -n flux-system "terraforms.infra.contrib.fluxcd.io/${tf}" --overwrite \
    reconcile.fluxcd.io/requestedAt="$(date +%s)"
done

# The Claude agents' read-only access to the EKS cluster and its AWS account, see terraform/aws/eks/claude-agent.tf:
# the read-only role's credentials, which last an hour, the most role chaining allows, at
# <prefix>claude-agent-aws-read, and a kubeconfig for the EKS cluster, which has no credentials, its user runs
# aws eks get-token, at <prefix>claude-agent-eks-kubeconfig. The arc-runners chart's targetReader mounts them in the
# agent's runner pods. aws-creds-agent.sh runs this every 15 minutes, so the credentials are replaced well before they
# expire. Nothing is done until the role exists, i.e. the eks Terraform object has created it
agent_secret="${VAULT_SECRETS_PREFIX}claude-agent-aws-read"
agent_kubeconfig="${VAULT_SECRETS_PREFIX}claude-agent-eks-kubeconfig"
if ! role_out="$(aws iam get-role --role-name "${EKS_CLAUDE_AGENT_ROLE}" --query Role.Arn --output text 2>&1)"; then
  if [[ "${role_out}" == *NoSuchEntity* ]]; then
    echo "The Claude agent's read-only role ${EKS_CLAUDE_AGENT_ROLE} doesn't exist yet, not writing its credentials"
    exit
  fi
  echo "Can't check the Claude agent's read-only role ${EKS_CLAUDE_AGENT_ROLE}: ${role_out}" >&2
  exit 1
fi
role_arn="${role_out}"
# Piped, not held in a variable, so --debug's trace doesn't show the credentials
aws sts assume-role --role-arn "${role_arn}" --role-session-name claude-agent --duration-seconds 3600 --output json | \
  jq --arg region "${AWS_REGION}" --arg role "${role_arn}" \
    '{AWS_ACCESS_KEY_ID: .Credentials.AccessKeyId, AWS_SECRET_ACCESS_KEY: .Credentials.SecretAccessKey,
      AWS_SESSION_TOKEN: .Credentials.SessionToken, AWS_REGION: $region, expiration: .Credentials.Expiration,
      role_arn: $role}' | \
  vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${agent_secret}" - >/dev/null
echo "Written the Claude agent's read-only AWS credentials, ${role_arn}, to Vault at ${VAULT_KV_MOUNT}/${agent_secret}"

# The kubeconfig, from the eks Terraform object's outputs, once the cluster exists. Written only when it changes
if outputs="$(kubectl get secret eks-outputs -n flux-system -o json 2>/dev/null)"; then
  kubeconfig="$(jq -r '.data | map_values(@base64d) |
    {apiVersion: "v1", kind: "Config", "current-context": .cluster_name,
     clusters: [{name: .cluster_name, cluster: {server: .cluster_endpoint,
                 "certificate-authority-data": .cluster_certificate_authority_data}}],
     contexts: [{name: .cluster_name, context: {cluster: .cluster_name, user: "claude-agent-read"}}],
     users: [{name: "claude-agent-read", user: {exec: {apiVersion: "client.authentication.k8s.io/v1beta1",
              command: "aws", interactiveMode: "Never",
              args: ["eks", "get-token", "--cluster-name", .cluster_name, "--region", .region, "--output", "json"]}}}]}' \
    <<< "${outputs}" | yq -P '.')"
  if [ "$(vault kv get ${tls_skip} -mount="${VAULT_KV_MOUNT}" -field=kubeconfig "${agent_kubeconfig}" 2>/dev/null || true)" != "${kubeconfig}" ]; then
    jq -n --arg kubeconfig "${kubeconfig}" '{kubeconfig: $kubeconfig}' | \
      vault kv put ${tls_skip} -mount="${VAULT_KV_MOUNT}" "${agent_kubeconfig}" - >/dev/null
    echo "Written the Claude agent's EKS kubeconfig to Vault at ${VAULT_KV_MOUNT}/${agent_kubeconfig}"
  fi
else
  echo "The eks-outputs secret doesn't exist yet, not writing the Claude agent's EKS kubeconfig"
fi

# Refresh the agents' secrets now, rather than at their ExternalSecrets' refresh interval
for es in $(kubectl get externalsecrets.external-secrets.io -A -l app.kubernetes.io/component=claude-agent-target \
    -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' 2>/dev/null || true); do
  kubectl annotate externalsecrets.external-secrets.io -n "${es%%/*}" "${es##*/}" --overwrite force-sync="$(date +%s)" >/dev/null
done
