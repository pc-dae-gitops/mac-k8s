#!/usr/bin/env bash

# Tests bin/registry-gc.sh against a real registry, the distribution project's registry binary, the version in the
# registry:2 image, with a stub docker command that runs its garbage collector. Pushes single and multi-platform images
# with curl and checks the newest are kept, the rest and their layers removed, that --dry-run deletes nothing, and that
# a registry container without deletes on is recreated with them.
# usage: bin/test/registry-gc-test.sh, needs curl, jq, python3 and sha256sum, installs registry with bin/ci-tools.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/../.." &>/dev/null && pwd)"
GC="${ROOT_DIR}/bin/registry-gc.sh"

"${ROOT_DIR}/bin/ci-tools.sh" registry
REGISTRY_BIN="${HOME}/.local/bin/registry"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/registry-gc-test.XXXXXX")"
registry_pid=""
trap '[[ -z "${registry_pid}" ]] || kill "${registry_pid}" 2>/dev/null || true; rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
URL="http://127.0.0.1:${port}"
cat > "${test_dir}/config.yml" <<EOT
version: 0.1
storage:
  filesystem:
    rootdirectory: ${test_dir}/data
  delete:
    enabled: true
http:
  addr: 127.0.0.1:${port}
log:
  level: error
EOT
"${REGISTRY_BIN}" serve "${test_dir}/config.yml" > "${test_dir}/registry.log" 2>&1 &
registry_pid=$!
for _ in $(seq 1 50); do
  curl -fsS -o /dev/null "${URL}/v2/" 2>/dev/null && break
  sleep 0.2
done

# The stub docker: the container exists, has deletes on unless STUB_NO_DELETE is set, and its garbage collector is the
# registry binary's, on the test registry's storage. Other commands are recorded in STUB_LOG
mkdir -p "${test_dir}/stubs"
cat > "${test_dir}/stubs/docker" <<'EOT'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}"
case "${1:-}" in
  inspect)
    case "$*" in
      *Config.Env*) [[ -n "${STUB_NO_DELETE:-}" ]] || echo REGISTRY_STORAGE_DELETE_ENABLED=true; echo PATH=/usr/bin ;;
      *PortBindings*) echo "127.0.0.1:5001:5000/tcp " ;;
      *Networks*) echo "bridge kind " ;;
    esac ;;
  exec) exec "${REGISTRY_BIN}" garbage-collect "${STUB_CONFIG}" ;;
esac
EOT
chmod +x "${test_dir}/stubs/docker"

function run_gc() {
  : > "${test_dir}/docker.log"
  PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/docker.log" STUB_CONFIG="${test_dir}/config.yml" \
    REGISTRY_BIN="${REGISTRY_BIN}" KIND_REGISTRY_URL="${URL}" "${GC}" "$@" > "${test_dir}/gc.log" 2>&1
}

# Uploads a blob from stdin, prints its digest and size
function push_blob() {
  local repo="${1}" file="${test_dir}/blob" digest location
  cat > "${file}"
  digest="sha256:$(sha256sum "${file}" | awk '{print $1}')"
  # registry:2 doesn't take a blob in the POST, it starts an upload that a PUT to its Location completes
  location="$(curl -fsS -o /dev/null -X POST -D - "${URL}/v2/${repo}/blobs/uploads/" |
    tr -d '\r' | awk -F': ' 'tolower($1) == "location" {print $2}')"
  [[ "${location}" == http* ]] || location="${URL}${location}"
  [[ "${location}" == *\?* ]] && location="${location}&" || location="${location}?"
  curl -fsS -o /dev/null -X PUT -H "Content-Type: application/octet-stream" --data-binary "@${file}" \
    "${location}digest=${digest}"
  echo "${digest} $(wc -c < "${file}" | tr -d ' ')"
}

# Pushes a manifest from stdin by tag or digest, prints its digest
function push_manifest() {
  local repo="${1}" reference="${2}" type="${3}" file="${test_dir}/manifest" digest
  cat > "${file}"
  digest="sha256:$(sha256sum "${file}" | awk '{print $1}')"
  curl -fsS -o /dev/null -X PUT -H "Content-Type: ${type}" --data-binary "@${file}" \
    "${URL}/v2/${repo}/manifests/${reference:-${digest}}"
  echo "${digest}"
}

# Pushes a single platform image built at <created> with a layer of its own, prints its digest, LAYER is the layer's
function push_image() {
  local repo="${1}" reference="${2}" created="${3}" arch="${4:-amd64}" config config_size layer_size
  read -r LAYER layer_size < <(head -c 1024 /dev/urandom | push_blob "${repo}")
  read -r config config_size < <(jq -cn --arg c "${created}" --arg a "${arch}" \
    '{created: $c, architecture: $a, os: "linux", rootfs: {type: "layers", diff_ids: []}}' | push_blob "${repo}")
  jq -n --arg c "${config}" --argjson cs "${config_size}" --arg l "${LAYER}" --argjson ls "${layer_size}" '{schemaVersion: 2,
    mediaType: "application/vnd.docker.distribution.manifest.v2+json",
    config: {mediaType: "application/vnd.docker.container.image.v1+json", digest: $c, size: $cs},
    layers: [{mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip", digest: $l, size: $ls}]}' |
    push_manifest "${repo}" "${reference}" application/vnd.docker.distribution.manifest.v2+json
}

# Pushes a multi-platform index of the given platform manifest digests
function push_index() {
  local repo="${1}" tag="${2}"
  shift 2
  local digest size
  for digest in "$@"; do
    size="$(curl -fsS -H "Accept: application/vnd.docker.distribution.manifest.v2+json" "${URL}/v2/${repo}/manifests/${digest}" | wc -c | tr -d ' ')"
    jq -n --arg d "${digest}" --argjson s "${size}" '{mediaType: "application/vnd.docker.distribution.manifest.v2+json",
      digest: $d, size: $s, platform: {architecture: "amd64", os: "linux"}}'
  done | jq -s '{schemaVersion: 2,
    mediaType: "application/vnd.docker.distribution.manifest.list.v2+json", manifests: .}' |
    push_manifest "${repo}" "${tag}" application/vnd.docker.distribution.manifest.list.v2+json
}

function tags() {
  curl -fsS "${URL}/v2/${1}/tags/list" | jq -r '.tags // [] | sort | join(" ")'
}

function status() {
  curl -s -o /dev/null -w '%{http_code}' -H "Accept: application/vnd.docker.distribution.manifest.v2+json" "${URL}/v2/${1}"
}

# app: five images, a day apart, pushed oldest last so the push order isn't the build order, latest is the newest
declare -A layers
for day in 5 4 3 2 1; do
  push_image app "1.0.${day}" "2026-12-0${day}T10:00:00Z" > /dev/null
  layers[${day}]="${LAYER}"
done
curl -fsS -H "Accept: application/vnd.docker.distribution.manifest.v2+json" "${URL}/v2/app/manifests/1.0.5" |
  push_manifest app latest application/vnd.docker.distribution.manifest.v2+json > /dev/null

# multi: four two-platform images, the oldest shares its arm64 manifest with the newest
shared="$(push_image multi "" "2026-11-01T10:00:00Z" arm64)"
old_amd64="$(push_image multi "" "2026-11-01T10:00:00Z")"
push_index multi 1 "${old_amd64}" "${shared}" > /dev/null
for n in 2 3; do
  push_index multi "${n}" "$(push_image multi "" "2026-11-0${n}T10:00:00Z")" "$(push_image multi "" "2026-11-0${n}T10:00:00Z" arm64)" > /dev/null
done
push_index multi 4 "$(push_image multi "" "2026-11-04T10:00:00Z")" "${shared}" > /dev/null

echo "Test: --dry-run deletes nothing"
if run_gc --dry-run; then
  [[ "$(tags app)" == "1.0.1 1.0.2 1.0.3 1.0.4 1.0.5 latest" ]] || fail "dry run: app's tags changed, $(tags app)"
  [[ "$(tags multi)" == "1 2 3 4" ]] || fail "dry run: multi's tags changed, $(tags multi)"
  grep -q "would delete app:1.0.1" "${test_dir}/gc.log" || fail "dry run: expected it to say app:1.0.1 would go"
  ! grep -q "exec" "${test_dir}/docker.log" || fail "dry run: the garbage collector ran"
else
  fail "dry run: registry-gc.sh failed"; cat "${test_dir}/gc.log" >&2
fi

echo "Test: keeps the newest 3 images of each repository and removes the rest's layers"
if run_gc; then
  [[ "$(tags app)" == "1.0.3 1.0.4 1.0.5 latest" ]] || fail "app: expected 1.0.3 1.0.4 1.0.5 latest, $(tags app)"
  [[ "$(tags multi)" == "2 3 4" ]] || fail "multi: expected 2 3 4, $(tags multi)"
  [[ "$(status "app/blobs/${layers[1]}")" == "404" ]] || fail "app: 1.0.1's layer wasn't garbage collected"
  [[ "$(status "app/blobs/${layers[3]}")" == "200" ]] || fail "app: 1.0.3's layer was removed"
  [[ "$(status "multi/manifests/${old_amd64}")" == "404" ]] || fail "multi: the deleted image's own platform manifest is still there"
  [[ "$(status "multi/manifests/${shared}")" == "200" ]] || fail "multi: the platform manifest a kept image shares was deleted"
  grep -q "exec kind-registry registry garbage-collect" "${test_dir}/docker.log" || fail "the garbage collector didn't run"
else
  fail "keep 3: registry-gc.sh failed"; cat "${test_dir}/gc.log" >&2
fi

echo "Test: --keep 1"
if run_gc --keep 1; then
  [[ "$(tags app)" == "1.0.5 latest" ]] || fail "keep 1: expected 1.0.5 latest, $(tags app)"
else
  fail "keep 1: registry-gc.sh failed"; cat "${test_dir}/gc.log" >&2
fi

echo "Test: --keep 0 is refused"
if run_gc --keep 0; then
  fail "keep 0: registry-gc.sh should fail"
fi

echo "Test: a registry without deletes on is recreated with them, on its port, volume and networks"
if STUB_NO_DELETE=1 run_gc; then
  grep -qx "rm -f kind-registry" "${test_dir}/docker.log" || fail "recreate: the container wasn't removed"
  grep -qx "run -d --restart=always --name kind-registry -v kind-registry:/var/lib/registry -p 127.0.0.1:5001:5000 -e REGISTRY_STORAGE_DELETE_ENABLED=true registry:2" \
    "${test_dir}/docker.log" || fail "recreate: the container wasn't run with its port, volume and deletes on"
  grep -qx "network connect kind kind-registry" "${test_dir}/docker.log" || fail "recreate: it wasn't reconnected to the kind network"
  ! grep -q "network connect bridge" "${test_dir}/docker.log" || fail "recreate: it was connected to the bridge network again"
else
  fail "recreate: registry-gc.sh failed"; cat "${test_dir}/gc.log" >&2
fi

if [[ "${failures}" -gt 0 ]]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All registry-gc.sh tests passed"
