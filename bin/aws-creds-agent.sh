#!/usr/bin/env bash

# Utility to refresh the EKS target's AWS credentials periodically, using a macOS launchd agent
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--install|--uninstall] [--interval <minutes>]" >&2
    echo "This script runs aws-creds.sh, so the aws-credentials secret used by the tofu-controller runner pods always" >&2
    echo "has credentials that don't expire for at least 45 minutes. AWS SSO role credentials last an hour, new ones" >&2
    echo "are got without a browser login until the SSO session ends, then a notification asks you to run aws sso login" >&2
    echo "It does nothing when the kind cluster isn't running. Run it in the cluster repository's root folder" >&2
    echo "  --debug: emmit debugging information" >&2
    echo "  --install: install a launchd agent that runs it every 15 minutes, using the current AWS_PROFILE and PATH" >&2
    echo "    and removes other cluster repositories' aws-creds launchd agents" >&2
    echo "  --uninstall: remove the launchd agent" >&2
    echo "  --interval: minutes between runs of the launchd agent, default 15" >&2
    echo "The launchd agent's output is in ~/Library/Logs/aws-creds-<cluster repository>.log" >&2
}

function args()
{
  action="run"
  interval=15
  debug_str=""
  arg_list=( "$@" )
  arg_count=${#arg_list[@]}
  arg_index=0
  while (( arg_index < arg_count )); do
    case "${arg_list[${arg_index}]}" in
          "--debug") set -x; debug_str="--debug";;
        "--install") action="install";;
      "--uninstall") action="uninstall";;
       "--interval") (( arg_index+=1 )); interval="${arg_list[${arg_index}]}";;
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

repo_name="$(basename "${top_level}")"
label="com.github.${GITHUB_MGMT_ORG:-local}.aws-creds.${repo_name}"
plist="${HOME}/Library/LaunchAgents/${label}.plist"
log_file="${HOME}/Library/Logs/aws-creds-${repo_name}.log"
kind_context="kind-${KIND_CLUSTER_NAME:-local}"

function notify() {
  osascript -e "display notification \"$1\" with title \"aws-creds ${repo_name}\"" >/dev/null 2>&1 || true
}

if [ "$action" == "uninstall" ]; then
  launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
  rm -f "${plist}"
  echo "Removed the launchd agent ${label}"
  exit
fi

if [ "$action" == "install" ]; then
  if [[ "$OSTYPE" != "darwin"* ]]; then
    echo "The launchd agent is only supported on macOS" >&2
    exit 1
  fi
  # Other cluster repositories' agents would refresh the credentials of whichever kind cluster is running, with their
  # own Vault token, so only one is installed
  for other_plist in "$(dirname "${plist}")"/com.github.*.aws-creds.*.plist; do
    if [ -f "${other_plist}" ] && [ "${other_plist}" != "${plist}" ]; then
      other_label="$(basename "${other_plist}" .plist)"
      launchctl bootout "gui/$(id -u)/${other_label}" 2>/dev/null || true
      rm -f "${other_plist}"
      echo "Removed the launchd agent ${other_label}"
    fi
  done
  mkdir -p "$(dirname "${plist}")" "$(dirname "${log_file}")"
  cat > "${plist}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${label}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${SCRIPT_DIR}/aws-creds-agent.sh</string>
  </array>
  <key>WorkingDirectory</key>
  <string>${top_level}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>${PATH}</string>
    <key>AWS_PROFILE</key>
    <string>${AWS_PROFILE:-default}</string>
  </dict>
  <key>StartInterval</key>
  <integer>$(( interval * 60 ))</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${log_file}</string>
  <key>StandardErrorPath</key>
  <string>${log_file}</string>
</dict>
</plist>
EOF
  launchctl bootout "gui/$(id -u)/${label}" 2>/dev/null || true
  launchctl bootstrap "gui/$(id -u)" "${plist}"
  echo "Installed the launchd agent ${label}, it runs every ${interval} minutes, output in ${log_file}"
  exit
fi

echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) refreshing AWS credentials"
# Vault and the aws-credentials secret are on the kind cluster
if ! kind get clusters 2>/dev/null | grep -qx "${KIND_CLUSTER_NAME:-local}"; then
  echo "The kind cluster ${KIND_CLUSTER_NAME:-local} isn't running, nothing to do"
  exit
fi
# Use the kind cluster, whatever the current context is, e.g. the EKS cluster
kube_dir="$(mktemp -d)"
trap 'rm -rf "${kube_dir}"' EXIT
( umask 077; kubectl config view --minify --flatten --context "${kind_context}" > "${kube_dir}/config" )
export KUBECONFIG="${kube_dir}/config"
if ! $SCRIPT_DIR/aws-creds.sh $debug_str; then
  notify "Failed to refresh the AWS credentials, if the SSO session has ended run aws sso login, see ${log_file}"
  exit 1
fi
