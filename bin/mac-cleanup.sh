#!/usr/bin/env bash

# Frees the disk space Docker and the kind clusters use on a Mac, what doesn't clean up after itself:
#  - the kind local registry's old images, with registry-gc.sh
#  - Docker images no container uses that are older than MAC_CLEANUP_IMAGE_AGE
#  - the build cache of every buildx builder, e.g. the default and images/arc-runner's arc-runner-builder, entries
#    older than MAC_CLEANUP_IMAGE_AGE, then down to MAC_CLEANUP_BUILD_CACHE_MAX
#  - the arc-runners chart's runner caches, runner.cache, each scale set's removed when it's bigger than
#    MAC_CLEANUP_RUNNER_CACHE_MAX_MB, the runners fill it again
# --install runs it weekly with launchd, as the current user, see usage. Docker Desktop hands the space freed back to
# macOS, Settings, Resources, Disk usage limit caps what it can take.
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

LABEL="mn.dae.mac-k8s.cleanup"

function usage()
{
    echo "usage ${0} [--debug] [--dry-run] [--install|--uninstall]" >&2
    echo "Removes old images, build cache and runner caches Docker and the kind clusters keep" >&2
    echo "  --debug: emit debugging information" >&2
    echo "  --dry-run: print what would be removed, remove nothing" >&2
    echo "  --install: run this weekly, Sundays at 03:00 or when the Mac next wakes, with a launchd agent," >&2
    echo "             ~/Library/LaunchAgents/${LABEL}.plist, which keeps the settings below that are set now," >&2
    echo "             logging to ~/Library/Logs/mac-k8s-cleanup.log" >&2
    echo "  --uninstall: remove the launchd agent" >&2
    echo "Environment variables:" >&2
    echo "  MAC_CLEANUP_IMAGE_AGE: remove unused images and build cache older than this, default 168h" >&2
    echo "  MAC_CLEANUP_BUILD_CACHE_MAX: then prune each builder's cache down to this, default 20gb" >&2
    echo "  MAC_CLEANUP_RUNNER_CACHE_MAX_MB: remove a scale set's runner cache bigger than this, default 10240" >&2
    echo "  KIND_DATA_DIR: the kind cluster's data folder, default \$HOME/.kind/\${KIND_CLUSTER_NAME:-local}" >&2
    echo "  KIND_REGISTRY_PORT, KIND_REGISTRY_KEEP: see registry-gc.sh" >&2
}

DRY_RUN=0
action=run
debug=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) set -x; debug=(--debug) ;;
        --dry-run) DRY_RUN=1 ;;
        --install) action=install ;;
        --uninstall) action=uninstall ;;
        -h|--help) usage; exit 0 ;;
        *) echo "invalid argument: $1" >&2; usage; exit 1 ;;
    esac
    shift
done

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
IMAGE_AGE="${MAC_CLEANUP_IMAGE_AGE:-168h}"
BUILD_CACHE_MAX="${MAC_CLEANUP_BUILD_CACHE_MAX:-20gb}"
RUNNER_CACHE_MAX_MB="${MAC_CLEANUP_RUNNER_CACHE_MAX_MB:-10240}"
KIND_DATA_DIR="${KIND_DATA_DIR:-${HOME}/.kind/${KIND_CLUSTER_NAME:-local}}"
LAUNCH_AGENTS_DIR="${LAUNCH_AGENTS_DIR:-${HOME}/Library/LaunchAgents}"
PLIST="${LAUNCH_AGENTS_DIR}/${LABEL}.plist"

function xml_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$1"
}

if [[ "${action}" == "uninstall" ]]; then
    launchctl bootout "gui/$(id -u)" "${PLIST}" 2>/dev/null || true
    rm -f "${PLIST}"
    echo "Removed ${PLIST}"
    exit 0
fi

if [[ "${action}" == "install" ]]; then
    mkdir -p "${LAUNCH_AGENTS_DIR}" "${HOME}/Library/Logs"
    # launchd starts jobs with a minimal PATH, docker is in /usr/local/bin, or Homebrew's /opt/homebrew/bin
    env_entries="    <key>PATH</key>
    <string>$(xml_escape "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH}")</string>"
    for var in KIND_DATA_DIR KIND_REGISTRY_PORT KIND_REGISTRY_KEEP MAC_CLEANUP_IMAGE_AGE MAC_CLEANUP_BUILD_CACHE_MAX \
        MAC_CLEANUP_RUNNER_CACHE_MAX_MB DOCKER_HOST DOCKER_CONTEXT; do
        if [[ -n "${!var:-}" || "${var}" == "KIND_DATA_DIR" ]]; then
            value="${!var:-}"
            [[ "${var}" != "KIND_DATA_DIR" ]] || value="${KIND_DATA_DIR}"
            env_entries="${env_entries}
    <key>${var}</key>
    <string>$(xml_escape "${value}")</string>"
        fi
    done
    cat > "${PLIST}" <<EOT
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$(xml_escape "${SCRIPT_DIR}/mac-cleanup.sh")</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
${env_entries}
  </dict>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Weekday</key>
    <integer>0</integer>
    <key>Hour</key>
    <integer>3</integer>
    <key>Minute</key>
    <integer>0</integer>
  </dict>
  <key>StandardOutPath</key>
  <string>$(xml_escape "${HOME}/Library/Logs/mac-k8s-cleanup.log")</string>
  <key>StandardErrorPath</key>
  <string>$(xml_escape "${HOME}/Library/Logs/mac-k8s-cleanup.log")</string>
</dict>
</plist>
EOT
    launchctl bootout "gui/$(id -u)" "${PLIST}" 2>/dev/null || true
    launchctl bootstrap "gui/$(id -u)" "${PLIST}"
    echo "Installed ${PLIST}, it runs ${SCRIPT_DIR}/mac-cleanup.sh weekly, run it now with:"
    echo "  launchctl kickstart gui/$(id -u)/${LABEL}"
    exit 0
fi

echo "mac-k8s clean-up, $(date)"
if ! docker info >/dev/null 2>&1; then
    echo "Docker isn't running, nothing to clean up"
    exit 0
fi

dry_run=()
[[ "${DRY_RUN}" == "0" ]] || dry_run=(--dry-run)
# A failing step doesn't stop the others
status=0

echo "--- the kind local registry"
"${SCRIPT_DIR}/registry-gc.sh" ${debug[@]+"${debug[@]}"} ${dry_run[@]+"${dry_run[@]}"} || status=1

echo "--- unused images older than ${IMAGE_AGE}"
if [[ "${DRY_RUN}" == "1" ]]; then
    echo "would run: docker image prune --all --force --filter until=${IMAGE_AGE}"
else
    docker image prune --all --force --filter "until=${IMAGE_AGE}" || status=1
fi

echo "--- build cache"
builders="$(docker buildx ls --format '{{.Name}}' 2>/dev/null | sed 's/\*$//' | sort -u || true)"
for builder in ${builders:-default}; do
    # Only running builders, pruning a stopped docker-container builder would start it
    if ! grep -Eq '^Status: +running' <<<"$(docker buildx inspect "${builder}" 2>/dev/null || true)"; then
        echo "${builder} isn't running, skipping it"
        continue
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "would prune ${builder}'s build cache older than ${IMAGE_AGE}, then down to ${BUILD_CACHE_MAX}"
        continue
    fi
    echo "${builder}"
    docker buildx prune --builder "${builder}" --all --force --filter "until=${IMAGE_AGE}" || status=1
    # --max-used-space is Docker 28's, --keep-storage the older name
    docker buildx prune --builder "${builder}" --all --force --max-used-space "${BUILD_CACHE_MAX}" 2>/dev/null ||
        docker buildx prune --builder "${builder}" --all --force --keep-storage "${BUILD_CACHE_MAX}" || status=1
done

echo "--- runner caches over ${RUNNER_CACHE_MAX_MB}MB in ${KIND_DATA_DIR}/storage/arc-runner-cache"
for cache in "${KIND_DATA_DIR}"/storage/arc-runner-cache/*/*; do
    [[ -d "${cache}" ]] || continue
    size_mb=$(( $(du -sk "${cache}" | awk '{print $1}') / 1024 ))
    if [[ "${size_mb}" -le "${RUNNER_CACHE_MAX_MB}" ]]; then
        echo "keeping ${cache}, ${size_mb}MB"
        continue
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "would empty ${cache}, ${size_mb}MB"
        continue
    fi
    echo "Emptying ${cache}, ${size_mb}MB"
    # Go makes its module cache read only
    chmod -R u+w "${cache}" 2>/dev/null || true
    find "${cache}" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || status=1
done

docker system df || true
exit "${status}"
