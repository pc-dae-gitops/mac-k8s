#!/usr/bin/env bash

# Keeps a cluster in step with Git: every SYNC_INTERVAL seconds, 300 by default, pulls the configuration repository and
# the mac-k8s clone and runs the mac-k8s clone's setup.sh, issue #220.
# Run it in the configuration repository, with the arguments setup.sh needs, e.g. sync.sh --kind. Each pass:
# - runs git pull in the configuration repository, the current folder's top level folder, and in the mac-k8s clone,
#   ${utils_dir}, or else the clone this script is in
# - when the pull changed the configuration repository's .envrc, runs direnv allow and loads its environment, so the
#   new settings apply to this pass
# - when the pull changed bin/sync.sh in the mac-k8s clone, runs the new sync.sh with the same arguments instead
# - prints the time and both clones' commits, and runs "${mac_k8s_dir}/bin/setup.sh" with the arguments, by its full
#   path, never a setup.sh found first on PATH, which may be an older copy
# A failed pass is reported and the next one runs as usual. Ctrl-C stops it.
# usage: sync.sh [setup.sh arguments...]
# Version: 1.0

set -uo pipefail

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "usage: ${0} [setup.sh arguments...]" >&2
  echo "Every SYNC_INTERVAL seconds, ${SYNC_INTERVAL:-300} now, pulls the configuration repository, the current folder's," >&2
  echo "and the mac-k8s clone, \${utils_dir} or the clone this script is in, then runs that clone's bin/setup.sh with" >&2
  echo "the arguments given, e.g. ${0} --kind. When a pull changed .envrc, runs direnv allow and loads it first." >&2
  exit 0
fi

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd -P )
SELF="${SCRIPT_DIR}/$(basename -- "${BASH_SOURCE[0]}")"
SYNC_INTERVAL="${SYNC_INTERVAL:-300}"
if ! [[ "${SYNC_INTERVAL}" =~ ^[0-9]+$ ]]; then
  echo "SYNC_INTERVAL must be a number of seconds, not ${SYNC_INTERVAL}" >&2
  exit 1
fi

if ! config_dir_top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
  echo "sync.sh must run in the configuration repository, $(pwd) isn't in a git repository" >&2
  exit 1
fi
cd "${config_dir_top}" || exit 1

# The mac-k8s clone: utils_dir, set by the configuration repository's .envrc, or the clone this script is in
function mac_k8s_clone() {
  if [ -n "${utils_dir:-}" ] && [ -d "${utils_dir}/bin" ]; then
    (cd "${utils_dir}" && pwd -P)
  else
    git -C "${SCRIPT_DIR}" rev-parse --show-toplevel
  fi
}

# A file's checksum, or "missing", to see whether a pull changed it
function file_sum() {
  if [ -f "${1}" ]; then cksum < "${1}"; else echo missing; fi
}

function commit_of() {
  git -C "${1}" rev-parse --short HEAD 2>/dev/null || echo unknown
}

mac_k8s_dir="$(mac_k8s_clone)"
# When this isn't the mac-k8s clone's sync.sh, e.g. an older copy found first on PATH, run that one instead
if [ -f "${mac_k8s_dir}/bin/sync.sh" ] && [ "${mac_k8s_dir}/bin/sync.sh" != "${SELF}" ]; then
  echo "sync.sh: running ${mac_k8s_dir}/bin/sync.sh rather than ${SELF}"
  exec "${mac_k8s_dir}/bin/sync.sh" "$@"
fi

sleep_pid=""
function stop() {
  [ -n "${sleep_pid}" ] && kill "${sleep_pid}" 2>/dev/null
  echo
  echo "sync.sh: stopped at $(date '+%Y-%m-%d %H:%M:%S')"
  exit 130
}
trap stop INT TERM

# One pass, returns non-zero when a step failed
function sync_pass() {
  local status=0 envrc_before sync_before
  envrc_before="$(file_sum "${config_dir_top}/.envrc")"
  sync_before="$(file_sum "${mac_k8s_dir}/bin/sync.sh")"

  if ! git -C "${config_dir_top}" pull; then
    echo "sync.sh: git pull failed in ${config_dir_top}" >&2
    status=1
  fi
  if ! git -C "${mac_k8s_dir}" pull; then
    echo "sync.sh: git pull failed in ${mac_k8s_dir}" >&2
    status=1
  fi

  if [ "$(file_sum "${config_dir_top}/.envrc")" != "${envrc_before}" ]; then
    echo "sync.sh: .envrc changed, running direnv allow and loading it"
    local direnv_env
    if direnv allow "${config_dir_top}" && direnv_env="$(direnv export bash)"; then
      eval "${direnv_env}"
      # .envrc may have moved the mac-k8s clone
      mac_k8s_dir="$(mac_k8s_clone)"
    else
      echo "sync.sh: direnv failed to load ${config_dir_top}/.envrc" >&2
      status=1
    fi
  fi

  if [ "$(file_sum "${mac_k8s_dir}/bin/sync.sh")" != "${sync_before}" ]; then
    echo "sync.sh: ${mac_k8s_dir}/bin/sync.sh changed, running the new one"
    exec "${mac_k8s_dir}/bin/sync.sh" ${args[@]+"${args[@]}"}
  fi

  echo "sync.sh: configuration repository ${config_dir_top} commit $(commit_of "${config_dir_top}"), mac-k8s ${mac_k8s_dir} commit $(commit_of "${mac_k8s_dir}")"
  if ! "${mac_k8s_dir}/bin/setup.sh" ${args[@]+"${args[@]}"}; then
    echo "sync.sh: ${mac_k8s_dir}/bin/setup.sh failed" >&2
    status=1
  fi
  return "${status}"
}

args=( "$@" )
while true; do
  echo "sync.sh: pass started at $(date '+%Y-%m-%d %H:%M:%S')"
  if sync_pass; then
    echo "sync.sh: pass finished at $(date '+%Y-%m-%d %H:%M:%S'), next in ${SYNC_INTERVAL}s"
  else
    echo "sync.sh: pass failed at $(date '+%Y-%m-%d %H:%M:%S'), carrying on, next in ${SYNC_INTERVAL}s" >&2
  fi
  # In the background, so Ctrl-C stops it at once
  sleep "${SYNC_INTERVAL}" &
  sleep_pid=$!
  wait "${sleep_pid}"
  sleep_pid=""
done
