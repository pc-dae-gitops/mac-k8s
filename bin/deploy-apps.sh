#!/usr/bin/env bash

# Utility to configure Vault for the apps deployed by the apps ResourceSet
# The ResourceSet (local-cluster/resourcesets/apps.yaml) creates the namespaces and Flux Kustomizations,
# this script writes each app's secrets to Vault and the Vault policies and roles used by External Secrets, and
# creates the image pull secret, proxy-config and custom-ca ConfigMaps used by the apps in a corporate environment
# Version: 2.3
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--skip-hooks] [--allow-stale]" >&2
    echo "This script will write app secrets to Vault, configure Vault Kubernetes auth and add the corporate environment settings for each app" >&2
    echo "Apps and their secrets are read from <target_path>/apps/inputs/apps.yaml, target_path defaults to local-cluster" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "  --skip-hooks: don't run the apps' deploy.preScript and deploy.postScript scripts" >&2
    echo "  --allow-stale: don't fail when the cluster repository is behind origin/GITHUB_MGMT_BRANCH, or has" >&2
    echo "          uncommitted apps.yaml changes, or the mac-k8s checkout is behind origin/main, e.g. offline" >&2
}

function args()
{
  debug_str=""
  skip_hooks=false
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
     "--skip-hooks") skip_hooks=true;;
    "--allow-stale") export ALLOW_STALE=true;;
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

function add_secrets()
{
    # Create a Vault secret at apps/<app name>/<secret name> for each of the app's secrets in apps.yaml
    # Values are expanded from environment variables, yq fails if a referenced variable is unset or empty
    # Values that are not environment variable references are committed to Git as written, so warn about them
    # Output is captured first so set -e catches a yq failure, one line per secret: <secret name> <json data>
    # stdin is redirected so yq and vault do not consume the app list being read by the while loop
    # A secret whose value is the marker { external: true } is external-only, it is read from the Vault path named by the
    # secret name and is not written, see local-cluster/resourcesets/apps.yaml. One whose value is the marker
    # { pushed: true } is written to Vault by the app's own PushSecret, so it is not written here either
    local app_secrets literals secret_name secret_data xtrace_was_enabled=false
    [[ $- == *x* ]] && xtrace_was_enabled=true
    # Command substitution traces include the secret values, so tracing is off while they are read and written
    set +x
    literals="$(yq '.spec.defaultValues.apps[] | select(.name == strenv(appName)) | (.secrets // {}) | to_entries[] |
      select(.value != null and (.value.external // false) != true and (.value.pushed // false) != true) | .key as $s | .value | to_entries[] | select((.value | tostring) | test("^\\$\\{[A-Za-z_][A-Za-z0-9_]*\\}$") | not) |
      $s + "." + .key' "${apps_file}" </dev/null)"
    if [ -n "${literals}" ]; then
      echo "Warning: ${appName} secret values not set from environment variables, check they are not sensitive: ${literals//$'\n'/, }" >&2
    fi
    app_secrets="$(yq '.spec.defaultValues.apps[] | select(.name == strenv(appName)) | (.secrets // {}) | to_entries[] |
      select(.value != null and (.value.external // false) != true and (.value.pushed // false) != true) | .key + " " + (.value | with_entries(.value |= (tostring | envsubst(nu,ne))) | to_json(0))' \
      "${apps_file}" </dev/null)"
    while read -r secret_name secret_data; do
      [ -z "${secret_name}" ] && continue
      echo "Create Vault secret: apps/${appName}/${secret_name}"
      vault kv put -mount="${VAULT_KV_MOUNT}" "${VAULT_SECRETS_PREFIX}apps/${appName}/${secret_name}" - <<< "${secret_data}" >/dev/null
    done <<< "${app_secrets}"
    # An if, not &&, a false && list as the function's last command returns 1 and set -e stops the script
    if [[ "${xtrace_was_enabled}" == "true" ]]; then
      set -x
    fi
}

function add_corp_config()
{
    # The image pull secret, proxy-config and custom-ca ConfigMaps, if IMAGE_PULL_SECRET_NAME, PROXY or CERTS are set,
    # as for the core addon namespaces, see setup.sh. The app releases get the cluster-config settings as global.corp
    # values, see local-cluster/templates/helm-release. The namespace is created if the ResourceSet hasn't yet
    # stdin is redirected so kubectl does not consume the app list being read by the while loop
    ensure_namespace "${nameSpace}" </dev/null
    add_mirror_image_pull_secret "${nameSpace}" </dev/null
    proxy_cert "${nameSpace}" </dev/null
}

function check_secret_path()
{
    # check_secret_path <description> <path>, the path is interpolated into a Vault policy, reject glob (* +) and
    # quoting characters, and . and .. segments, so it can't grant more than the path
    if [[ ! "${2}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ || "/${2}/" =~ /\.\.?/ ]]; then
      echo "ERROR: ${appName} ${1} ${2} may only contain letters, digits, '.', '_', '-' and '/', and no . or .. segments" >&2
      exit 1
    fi
}

function add_vault_auth()
{
    # Give the namespace's vault-secrets service account, used by External Secrets, read access to its apps' secrets,
    # and arc-runner-sa, used by ARC runner job pods that read Vault directly with vault-action, if the namespace has an
    # ARC runner set, the arc-runners chart creates it, see local-cluster/apps/arc-runners/chart
    # One policy per app, covering apps/<app name>/* and the app's external-only secrets, and write access to the app's
    # pushed secrets, { pushed: true }, each only at apps/<app name>/<secret name>
    # One role per namespace, bound to the service accounts, with the policies of every app in that namespace plus
    # namespace-common, so namespaces shared by apps work
    # With an external Vault the policies are named after the cluster, see configure_vault_environment in lib.sh
    # stdin is redirected so yq and vault do not consume the app list being read by the while loop
    local service_accounts="vault-secrets"
    if [[ "$(yq '[.spec.defaultValues.apps[] | select(.namespace == strenv(nameSpace)) | (.releases // [])[] |
        select((.chart // "") | test("(^|/)arc-runners/chart/?$"))] | length' "${apps_file}" </dev/null)" != "0" ]]; then
      service_accounts="${service_accounts},arc-runner-sa"
    fi
    if [[ -n "${VAULT_POLICY}" ]]; then
        # An existing shared policy, for an external Vault namespace where policies cannot be created. It decides what
        # the namespace's service accounts can read, e.g. approle-policy grants every kv secret, including other
        # clusters' and those of the other namespaces, to untrusted CI workflow code running as arc-runner-sa
        echo "Create Vault role: ${nameSpace}, service accounts: ${service_accounts}, policies: ${VAULT_POLICY}"
        vault write "auth/${VAULT_AUTH_MOUNT}/role/${nameSpace}" \
          bound_service_account_names="${service_accounts}" \
          bound_service_account_namespaces="${nameSpace}" \
          policies="${VAULT_POLICY}" \
          ttl=1h >/dev/null </dev/null
        return
    fi

    local policies external_paths external_path pushed_paths pushed_path both policy
    external_paths="$(yq '.spec.defaultValues.apps[] | select(.name == strenv(appName)) | (.secrets // {}) | to_entries[] |
      select(.value != null and (.value.external // false) == true) | .key' "${apps_file}" </dev/null)"
    pushed_paths="$(yq '.spec.defaultValues.apps[] | select(.name == strenv(appName)) | (.secrets // {}) | to_entries[] |
      select(.value != null and (.value.pushed // false) == true) | .key' "${apps_file}" </dev/null)"
    both="$(yq '.spec.defaultValues.apps[] | select(.name == strenv(appName)) | (.secrets // {}) | to_entries[] |
      select(.value != null and (.value.external // false) == true and (.value.pushed // false) == true) | .key' \
      "${apps_file}" </dev/null)"
    if [ -n "${both}" ]; then
      echo "ERROR: ${appName} secret ${both//$'\n'/, } can't be both external and pushed" >&2
      exit 1
    fi
    policy="path \"${VAULT_KV_MOUNT}/data/${VAULT_SECRETS_PREFIX}apps/${appName}/*\" {
  capabilities = [\"read\"]
}"
    while read -r external_path; do
      [ -z "${external_path}" ] && continue
      check_secret_path "external secret" "${external_path}"
      # Verbatim, without VAULT_SECRETS_PREFIX, as the ResourceSet's ExternalSecret reads it
      policy="${policy}
path \"${VAULT_KV_MOUNT}/data/${external_path}\" {
  capabilities = [\"read\"]
}"
    done <<< "${external_paths}"
    # A pushed secret is written by the app's PushSecret, through the namespace's vault SecretStore, as the vault-secrets
    # service account. External Secrets' Vault provider, v0.12.1, reads the secret and, for KV v2, its metadata, to check
    # its managed-by custom metadata, then writes the metadata and the secret. No delete, the PushSecret's
    # deletionPolicy must be None, the default, and no glob, only the one path
    while read -r pushed_path; do
      [ -z "${pushed_path}" ] && continue
      check_secret_path "pushed secret" "${pushed_path}"
      policy="${policy}
path \"${VAULT_KV_MOUNT}/data/${VAULT_SECRETS_PREFIX}apps/${appName}/${pushed_path}\" {
  capabilities = [\"create\", \"update\", \"read\"]
}
path \"${VAULT_KV_MOUNT}/metadata/${VAULT_SECRETS_PREFIX}apps/${appName}/${pushed_path}\" {
  capabilities = [\"create\", \"update\", \"read\"]
}"
    done <<< "${pushed_paths}"
    # The Claude agent's read-only access to the EKS target cluster, an arc-runners release with targetReader enabled
    # reads the credentials and kubeconfig aws-creds.sh writes, at <prefix><key>, see the chart's values.yaml
    local target_paths target_path
    # In an array, a top level comma would apply to the whole document, not the selected releases
    target_paths="$(yq '[.spec.defaultValues.apps[] | select(.name == strenv(appName)) | (.releases // [])[] |
      select((.chart // "") | test("(^|/)arc-runners/chart/?$")) | select((.values.targetReader.enabled // false | tostring) == "true") |
      .values.targetReader | [.awsSecretKey // "claude-agent-aws-read", .kubeconfigSecretKey // "claude-agent-eks-kubeconfig"] | .[]] | .[]' \
      "${apps_file}" </dev/null | sort -u)"
    while read -r target_path; do
      [ -z "${target_path}" ] && continue
      if [[ ! "${target_path}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]]; then
        echo "ERROR: ${appName} targetReader secret key ${target_path} may only contain letters, digits, '.', '_', '-' and '/'" >&2
        exit 1
      fi
      policy="${policy}
path \"${VAULT_KV_MOUNT}/data/${VAULT_SECRETS_PREFIX}${target_path}\" {
  capabilities = [\"read\"]
}"
    done <<< "${target_paths}"
    vault policy write "${VAULT_POLICY_PREFIX}app-${appName}" - >/dev/null <<< "${policy}"
    # What it grants, one line per path, <capabilities> <path>, so the operator can see the policy took effect
    echo "Vault policy ${VAULT_POLICY_PREFIX}app-${appName} grants:"
    awk '/^path /{p=$2; gsub(/"/,"",p)} /capabilities/{c=$0; sub(/.*\[/,"",c); sub(/\].*/,"",c); gsub(/[" ]/,"",c); print "  " c " " p}' \
      <<< "${policy}"
    policies="$(yq '[.spec.defaultValues.apps[] | select(.namespace == strenv(nameSpace)) | strenv(VAULT_POLICY_PREFIX) + "app-" + .name] | join(",")' \
      "${apps_file}" </dev/null)"
    echo "Create Vault role: ${nameSpace}, service accounts: ${service_accounts}, policies: ${VAULT_POLICY_PREFIX}namespace-common,${policies}"
    vault write "auth/${VAULT_AUTH_MOUNT}/role/${nameSpace}" \
      bound_service_account_names="${service_accounts}" \
      bound_service_account_namespaces="${nameSpace}" \
      policies="${VAULT_POLICY_PREFIX}namespace-common,${policies}" \
      ttl=1h >/dev/null </dev/null
}

function check_hooks()
{
    # check_hooks, checks every app's deploy.preScript and deploy.postScript before any app is configured, so a bad
    # one doesn't leave the apps half configured. A hook runs with Vault's root token, so it must be a file tracked by
    # git in the cluster repository, given relative to its top level folder, and executable, see run_hook
    local bad_keys app kind script resolved real_root
    # deploy must be a map, and each setting a preScript or postScript string. Two queries, yq's select doesn't filter
    # inside an array, [select(...)], or a , list
    bad_keys="$(yq '.spec.defaultValues.apps[] | select(.deploy != null and (.deploy | kind) != "map") | .name + " deploy"' \
      "${apps_file}")
$(yq '.spec.defaultValues.apps[] | select((.deploy | kind) == "map") | .name + " " + (.deploy | to_entries |
      map(select((.key != "preScript" and .key != "postScript") or (.value | tag) != "!!str") | "deploy." + .key) | join(","))' \
      "${apps_file}" | grep -v ' $' || true)"
    bad_keys="$(grep -v '^$' <<< "${bad_keys}" || true)"
    if [ -n "${bad_keys}" ]; then
      echo "ERROR: invalid deploy settings, deploy may only have preScript and postScript, each a path: ${bad_keys//$'\n'/, }" >&2
      exit 1
    fi
    hooks="$(yq '.spec.defaultValues.apps[] | select(.deploy != null) | .name as $n | .deploy | to_entries[] |
      $n + " " + .key + " " + (.value | tostring)' "${apps_file}")"
    [ -z "${hooks}" ] && return
    repo_root="$(git rev-parse --show-toplevel)"
    # The repository's real path, so it compares with the hooks' real paths where a parent folder is a link, e.g.
    # macOS's /tmp
    real_root="$(realpath -- "${repo_root}")"
    while read -r app kind script; do
      [ -z "${app}" ] && continue
      if [[ -z "${script}" || "${script}" == /* || "/${script}/" == */../* || "${script}" =~ [[:space:]] ]]; then
        echo "ERROR: ${app} deploy.${kind} ${script} must be a path relative to the cluster repository's top level folder, without .. segments" >&2
        exit 1
      fi
      # realpath resolves symbolic links, so a link can't point outside the repository either. No options, macOS's BSD
      # realpath has only -q, not GNU's -m or -e, and it fails for a path that doesn't exist, as GNU's does when a
      # parent folder doesn't
      if ! resolved="$(realpath -- "${repo_root}/${script}" 2>/dev/null)"; then
        echo "ERROR: ${app} deploy.${kind} ${script} not found" >&2
        exit 1
      fi
      if [[ "${resolved}" != "${real_root}/"* ]]; then
        echo "ERROR: ${app} deploy.${kind} ${script} is outside the cluster repository" >&2
        exit 1
      fi
      if [[ ! -f "${resolved}" ]]; then
        echo "ERROR: ${app} deploy.${kind} ${script} not found" >&2
        exit 1
      fi
      if ! git -C "${repo_root}" ls-files --error-unmatch -- "${resolved#"${real_root}/"}" >/dev/null 2>&1; then
        echo "ERROR: ${app} deploy.${kind} ${script} isn't tracked by git, commit it first" >&2
        exit 1
      fi
      if [[ ! -x "${resolved}" ]]; then
        echo "ERROR: ${app} deploy.${kind} ${script} isn't executable" >&2
        exit 1
      fi
    done <<< "${hooks}"
}

function run_hook()
{
    # run_hook <preScript|postScript>, runs the app's pre-deploy or post-deploy script, checked by check_hooks, with
    # bash, from the cluster repository's top level folder, with this script's environment, i.e. its Vault session and
    # kubeconfig, and appName, nameSpace, CLUSTER_TYPE, CLUSTER_NAME and the VAULT_* settings exported. Its path and git
    # blob hash are printed before it runs, so the operator sees what runs, never the environment
    # stdin is redirected so the script does not consume the app list being read by the while loop
    local kind="${1}" label script hash
    label="${kind%Script}-deploy"
    script="$(yq '.spec.defaultValues.apps[] | select(.name == strenv(appName)) | .deploy.'"${kind}"' // ""' "${apps_file}" </dev/null)"
    [ -z "${script}" ] && return
    if [[ "${skip_hooks}" == "true" ]]; then
      echo "Skip ${label} script for ${appName}: ${script}, --skip-hooks"
      return
    fi
    hash="$(git -C "${repo_root}" hash-object -- "${script}")"
    echo "Run ${label} script for ${appName}: ${script}, git blob ${hash}"
    if ! (cd "${repo_root}" && bash "./${script}") </dev/null; then
      echo "ERROR: ${appName} ${label} script ${script} failed" >&2
      exit 1
    fi
}

args "$@"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
source $SCRIPT_DIR/envs.sh
source $SCRIPT_DIR/lib.sh
print_scripts_commit deploy-apps.sh
check_mgmt_branch
# The Vault policies and roles are written from apps.yaml and these scripts, fail rather than write stale ones
check_checkouts_current

# setup.sh exports these, resolve them when this script is run on its own
export CLUSTER_TYPE="${CLUSTER_TYPE:-$(kubectl get configmap cluster-config -n flux-system -o jsonpath='{.data.clusterType}')}"
export CLUSTER_NAME="${CLUSTER_NAME:-$(default_cluster_name)}"
configure_vault_environment

# The environment is not dumped with --debug, it has the Vault token and GitHub credentials

apps_file="${target_path}/apps/inputs/apps.yaml"

if [ ! -f "${apps_file}" ]; then
  echo "No apps to configure, ${apps_file} not found"
  exit 0
fi

# An external Vault uses the caller's Vault session
if [[ "${EXTERNAL_VAULT}" != "true" ]]; then
  export VAULT_TOKEN="$(jq -r '.root_token' ${VAULT_INIT_FILE})"
  export_vault_cacert
fi

# Fail early, naming the variable, if apps.yaml takes a secret value from one of these and it is unset or empty. The CD
# runner sets' dockerhub-credentials secret, DOCKERHUB_USERNAME from DOCKERHUB_USER and DOCKERHUB_TOKEN from
# DOCKER_HUB_WRITE, is written to Vault below. Only the names are reported, never the values
for docker_var in DOCKERHUB_USER DOCKER_HUB_WRITE; do
  if grep -q "\${${docker_var}}" "${apps_file}" && [[ -z "${!docker_var:-}" ]]; then
    echo "ERROR: ${docker_var} is unset, it is needed for the Docker Hub credentials of the CD runners in ${apps_file}" >&2
    exit 1
  fi
done

# The custom-ca ConfigMap
combined_ca_certs

# An empty or missing apps list, e.g. apps: [] while a cluster's apps are commented out, configures nothing, say so
# rather than exit silently, as if it had configured them
app_count="$(yq '.spec.defaultValues.apps | length' "${apps_file}")"
if [[ "${app_count}" == "0" ]]; then
  echo "No apps to configure, ${apps_file} has an empty apps list"
  exit 0
fi

# The apps' pre-deploy and post-deploy scripts, checked before any app is configured
hooks="" repo_root=""
if [[ "${skip_hooks}" != "true" ]]; then
  check_hooks
fi
export VAULT_KV_MOUNT VAULT_SECRETS_PREFIX VAULT_AUTH_MOUNT VAULT_POLICY_PREFIX

yq '.spec.defaultValues.apps[] | .name + " " + .namespace' "${apps_file}" | \
while read -r APP_NAME NAMESPACE_NAME
do
  echo "Configure Vault for: ${APP_NAME}, in namespace: ${NAMESPACE_NAME}"
  # The external Vault namespace is shared by several clusters and the names are interpolated into Vault secret and
  # role paths, reject glob (* +) and path or quoting characters, so a write cannot land on another cluster's path.
  # Kubernetes requires the same of the namespace and of the objects the apps ResourceSet names after the app
  if [[ "${EXTERNAL_VAULT}" == "true" ]] && [[ ! "${APP_NAME}" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ||
      ! "${NAMESPACE_NAME}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
    echo "ERROR: app name ${APP_NAME} or namespace ${NAMESPACE_NAME} is not a valid Kubernetes name" >&2
    exit 1
  fi
  export nameSpace="${NAMESPACE_NAME}"
  export appName="${APP_NAME}"
  run_hook preScript
  add_corp_config
  add_secrets
  add_vault_auth
  run_hook postScript
done

# The loop runs in a pipeline, set -e and pipefail stop the script if configuring an app fails, so all were configured
echo "Configured ${app_count} app(s) from ${apps_file}"
