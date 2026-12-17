#!/usr/bin/env bash

# Removes old images from the kind clusters' local registry, the registry kind extra's kind-registry container at
# localhost:${KIND_REGISTRY_PORT}. registry:2 keeps every tag forever, so this keeps the newest KIND_REGISTRY_KEEP
# images of each repository, by the time they were built, deletes the rest's manifests, and runs the registry's garbage
# collector to remove the layers nothing refers to any more. Tags that point at the same image count as one image. A
# multi-platform image's platform manifests are deleted with it, unless an image that's kept has them too. It doesn't
# use the garbage collector's --delete-untagged, which deletes the platform manifests of the images it keeps too.
# The registry needs deletes on, REGISTRY_STORAGE_DELETE_ENABLED=true, which the registry extra sets when it creates the
# container. A container created before it did is recreated with them on, keeping its images, which are in the
# kind-registry volume, and reconnected to the kind network.
# The garbage collector runs while the registry is up, don't push to it while this runs.
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

set -euo pipefail

function usage()
{
    echo "usage ${0} [--debug] [--dry-run] [--keep <count>]" >&2
    echo "Removes all but the newest images of each repository in the kind local registry" >&2
    echo "  --debug: emit debugging information" >&2
    echo "  --dry-run: print what would be deleted, delete nothing" >&2
    echo "  --keep <count>: images to keep in each repository, default \$KIND_REGISTRY_KEEP or 3" >&2
    echo "Environment variables:" >&2
    echo "  KIND_REGISTRY_PORT: the registry's host port, default 5001" >&2
    echo "  KIND_REGISTRY_NAME: the registry's container, default kind-registry" >&2
    echo "  KIND_REGISTRY_URL: the registry's URL, default http://localhost:\$KIND_REGISTRY_PORT" >&2
}

KEEP="${KIND_REGISTRY_KEEP:-3}"
DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug) set -x ;;
        --dry-run) DRY_RUN=1 ;;
        --keep) KEEP="${2:?--keep needs a count}"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "invalid argument: $1" >&2; usage; exit 1 ;;
    esac
    shift
done
if [[ ! "${KEEP}" =~ ^[0-9]+$ ]] || [[ "${KEEP}" -lt 1 ]]; then
    echo "--keep must be 1 or more: ${KEEP}" >&2
    exit 1
fi

KIND_REGISTRY_PORT="${KIND_REGISTRY_PORT:-5001}"
NAME="${KIND_REGISTRY_NAME:-kind-registry}"
URL="${KIND_REGISTRY_URL:-http://localhost:${KIND_REGISTRY_PORT}}"
ACCEPT="application/vnd.oci.image.index.v1+json,application/vnd.docker.distribution.manifest.list.v2+json"
ACCEPT="${ACCEPT},application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.v2+json"

if ! docker inspect "${NAME}" >/dev/null 2>&1; then
    echo "no ${NAME} container, nothing to clean up"
    exit 0
fi

# Recreates a registry created without deletes on, the images are in its volume, which is kept
env_vars="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "${NAME}")"
if ! grep -qx 'REGISTRY_STORAGE_DELETE_ENABLED=true' <<<"${env_vars}"; then
    if [[ "${DRY_RUN}" == "1" ]]; then
        echo "${NAME} doesn't have deletes on, it would be recreated with REGISTRY_STORAGE_DELETE_ENABLED=true"
        exit 0
    fi
    echo "Recreating ${NAME} with deletes on, keeping its images"
    ports="$(docker inspect -f '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostIp}}:{{.HostPort}}:{{$p}} {{end}}{{end}}' "${NAME}")"
    networks="$(docker inspect -f '{{range $n, $c := .NetworkSettings.Networks}}{{$n}} {{end}}' "${NAME}")"
    docker rm -f "${NAME}" >/dev/null
    port_args=()
    for port in ${ports}; do
        port_args+=(-p "${port%/tcp}")
    done
    docker run -d --restart=always --name "${NAME}" -v "${NAME}:/var/lib/registry" ${port_args[@]+"${port_args[@]}"} \
        -e REGISTRY_STORAGE_DELETE_ENABLED=true registry:2 >/dev/null
    for network in ${networks}; do
        if [[ "${network}" != "bridge" ]]; then
            docker network connect "${network}" "${NAME}"
        fi
    done
fi

for attempt in $(seq 1 30); do
    if curl -fsS -o /dev/null "${URL}/v2/"; then
        break
    fi
    if [[ "${attempt}" == "30" ]]; then
        echo "the registry at ${URL} isn't answering" >&2
        exit 1
    fi
    sleep 1
done

# The digest of a tag's manifest, from the registry's Docker-Content-Digest header
function digest_of() {
    curl -fsS -I -H "Accept: ${ACCEPT}" "${URL}/v2/$1/manifests/$2" |
        tr -d '\r' | awk -F': ' 'tolower($1) == "docker-content-digest" {print $2}'
}

# When the image was built, its config's created time, the first platform's for a multi-platform index. Empty when
# the image has none, those sort as the oldest
function created_of() {
    local repo="$1" reference="$2" manifest config
    manifest="$(curl -fsS -H "Accept: ${ACCEPT}" "${URL}/v2/${repo}/manifests/${reference}")"
    if [[ "$(jq -r 'has("manifests")' <<<"${manifest}")" == "true" ]]; then
        reference="$(jq -r '[.manifests[] | select(.platform.os != "unknown")][0].digest // .manifests[0].digest // empty' <<<"${manifest}")"
        [[ -n "${reference}" ]] || return 0
        manifest="$(curl -fsS -H "Accept: ${ACCEPT}" "${URL}/v2/${repo}/manifests/${reference}")"
    fi
    config="$(jq -r '.config.digest // empty' <<<"${manifest}")"
    [[ -n "${config}" ]] || return 0
    curl -fsSL "${URL}/v2/${repo}/blobs/${config}" | jq -r '.created // empty'
}

# The platform manifests of a multi-platform image, none for a single platform image
function children_of() {
    curl -fsS -H "Accept: ${ACCEPT}" "${URL}/v2/$1/manifests/$2" | jq -r '.manifests // [] | .[].digest'
}

function delete_manifest() {
    curl -fsS -o /dev/null -X DELETE "${URL}/v2/$1/manifests/$2"
}

deleted=0
repos="$(curl -fsS "${URL}/v2/_catalog?n=1000" | jq -r '.repositories // [] | .[]')"
for repo in ${repos}; do
    tags="$(curl -fsS "${URL}/v2/${repo}/tags/list" | jq -r '.tags // [] | .[]')"
    [[ -n "${tags}" ]] || continue
    # <created> <digest> <tag> per tag, then one line per digest, newest first
    images="$(for tag in ${tags}; do
        digest="$(digest_of "${repo}" "${tag}")"
        [[ -n "${digest}" ]] || continue
        created="$(created_of "${repo}" "${digest}")"
        echo "${created:-0000} ${digest} ${tag}"
    done | sort -r | awk '!seen[$2]++')"
    old="$(tail -n +$((KEEP + 1)) <<<"${images}")"
    [[ -n "${old}" ]] || continue
    kept_children="$(head -n "${KEEP}" <<<"${images}" | while read -r _ digest _; do children_of "${repo}" "${digest}"; done)"
    while read -r created digest tag; do
        if [[ "${DRY_RUN}" == "1" ]]; then
            echo "would delete ${repo}:${tag} ${digest}, built ${created}"
            continue
        fi
        echo "Deleting ${repo}:${tag} ${digest}, built ${created}"
        children="$(children_of "${repo}" "${digest}")"
        delete_manifest "${repo}" "${digest}"
        for child in ${children}; do
            if ! grep -qxF "${child}" <<<"${kept_children}"; then
                delete_manifest "${repo}" "${child}"
            fi
        done
        deleted=$((deleted + 1))
    done <<<"${old}"
done

if [[ "${DRY_RUN}" == "1" ]]; then
    exit 0
fi
echo "Deleted ${deleted} image(s), collecting garbage"
docker exec "${NAME}" registry garbage-collect /etc/docker/registry/config.yml
