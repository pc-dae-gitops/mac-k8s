#!/usr/bin/env bash

# Tests kind-cluster.sh's rendering of the kind configuration and its extras, without docker or a cluster. Stub kind,
# docker and kubectl commands record the configuration kind would be given.
# usage: bin/test/kind-cluster-test.sh, needs yq, jq, envsubst and realpath

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
KIND_CLUSTER_SCRIPT="$(realpath "${SCRIPT_DIR}/../kind-cluster.sh")"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/kind-cluster-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# Stubs, kind create cluster copies its configuration to ${STUB_OUT}/kind.yaml
mkdir -p "${test_dir}/stubs"
cat > "${test_dir}/stubs/kind" <<'EOT'
#!/usr/bin/env bash
if [ "${1:-}" == "create" ]; then
  while [ $# -gt 0 ]; do
    if [ "${1}" == "--config" ]; then
      cp "${2}" "${STUB_OUT}/kind.yaml"
    fi
    shift
  done
fi
EOT
cat > "${test_dir}/stubs/docker" <<'EOT'
#!/usr/bin/env bash
# Registry and mirror containers are running and on the kind network
if [ "${1:-}" == "inspect" ]; then
  echo true
fi
EOT
cat > "${test_dir}/stubs/kubectl" <<'EOT'
#!/usr/bin/env bash
if [ "${1:-}" == "get" ] && [ "${2:-}" == "csr" ]; then
  echo '{"items":[]}'
fi
EOT
chmod +x "${test_dir}/stubs/"*

# An empty .envrc, so envs.sh doesn't read the repository's or a developer's own
mkdir -p "${test_dir}/env"
touch "${test_dir}/env/.envrc"
touch "${test_dir}/CA.cer" "${test_dir}/CA.key"

# Runs kind-cluster.sh with the given KIND_EXTRAS and KIND_HOST_DATA_DIR, and KIND_IMAGE_GC_MAX_AGE from
# IMAGE_GC_MAX_AGE, the rendered configuration is in ${test_dir}/out/kind.yaml and its output in ${test_dir}/out/output
function run_kind_cluster() {
  local extras="${1}"
  local host_data_dir="${2}"
  rm -rf "${test_dir}/out" "${test_dir}/data"
  mkdir -p "${test_dir}/out"
  local status=0
  env -u KIND_HOST_DATA_DIR -u KIND_IMAGE_GC_MAX_AGE \
    PATH="${test_dir}/stubs:${PATH}" \
    STUB_OUT="${test_dir}/out" \
    CLUSTER_ENV_DIR="${test_dir}/env" \
    HOME="${test_dir}" \
    KIND_DATA_DIR="${test_dir}/data" \
    KIND_CA_CERT="${test_dir}/CA.cer" \
    KIND_CA_KEY="${test_dir}/CA.key" \
    KIND_EXTRAS="${extras}" \
    ${host_data_dir:+KIND_HOST_DATA_DIR="${host_data_dir}"} \
    ${IMAGE_GC_MAX_AGE:+KIND_IMAGE_GC_MAX_AGE="${IMAGE_GC_MAX_AGE}"} \
    "${KIND_CLUSTER_SCRIPT}" > "${test_dir}/out/output" 2>&1 || status=$?
  return ${status}
}

function mount_count() {
  local container_path="${1}"
  CONTAINER_PATH="${container_path}" yq '[.nodes[] | select(.extraMounts[] | .containerPath == strenv(CONTAINER_PATH))] | length' "${test_dir}/out/kind.yaml"
}

# The value of a KubeletConfiguration setting in the kind configuration's kubeadmConfigPatches
function kubelet_setting() {
  local setting="${1}"
  SETTING="${setting}" yq '[.kubeadmConfigPatches[] | from_yaml | select(.kind == "KubeletConfiguration" and has(strenv(SETTING))) | .[strenv(SETTING)]] | .[0]' "${test_dir}/out/kind.yaml"
}

echo "Test: default extras render"
if run_kind_cluster "ca metrics registry mirror image-gc" ""; then
  [ "$(mount_count /var/local-path-provisioner)" == "3" ] || fail "default extras: expected the storage mount on 3 nodes"
  [ "$(mount_count /etc/containerd/certs.d)" == "3" ] || fail "default extras: expected the certs.d mount on 3 nodes"
  [ "$(mount_count /var/local-host-data)" == "0" ] || fail "default extras: host-data mount should not be added"
  [ "$(kubelet_setting imageMaximumGCAge)" == "72h" ] || fail "default extras: expected image-gc's imageMaximumGCAge 72h"
  [ "$(kubelet_setting serverTLSBootstrap)" == "true" ] || fail "default extras: expected metrics' serverTLSBootstrap kept"
else
  fail "default extras: kind-cluster.sh failed"; cat "${test_dir}/out/output" >&2
fi

echo "Test: the default KIND_EXTRAS include image-gc"
# shellcheck disable=SC2016 # the $ are the script's, not this one's
default_extras="$(sed -n 's/^export KIND_EXTRAS="${KIND_EXTRAS-\(.*\)}"$/\1/p' "${KIND_CLUSTER_SCRIPT}")"
[[ " ${default_extras} " == *" image-gc "* ]] || fail "default KIND_EXTRAS, ${default_extras}, don't include image-gc"

echo "Test: image-gc uses KIND_IMAGE_GC_MAX_AGE"
if IMAGE_GC_MAX_AGE=168h run_kind_cluster "image-gc" ""; then
  [ "$(kubelet_setting imageMaximumGCAge)" == "168h" ] || fail "image-gc: expected imageMaximumGCAge 168h"
else
  fail "image-gc: kind-cluster.sh failed"; cat "${test_dir}/out/output" >&2
fi

echo "Test: host-data mounts the folder read only on every node"
mkdir -p "${test_dir}/host data/sub"
if run_kind_cluster "ca metrics registry mirror host-data" "${test_dir}/host data/sub/.."; then
  [ "$(mount_count /var/local-host-data)" == "3" ] || fail "host-data: expected the mount on 3 nodes"
  [ "$(mount_count /var/local-path-provisioner)" == "3" ] || fail "host-data: expected the storage mount still on 3 nodes"
  [ "$(mount_count /etc/containerd/certs.d)" == "3" ] || fail "host-data: expected the certs.d mount still on 3 nodes"
  expected="$(realpath "${test_dir}/host data")"
  EXPECTED="${expected}" yq -e '[.nodes[].extraMounts[] | select(.containerPath == "/var/local-host-data")] |
    all_c(.hostPath == strenv(EXPECTED) and .readOnly == true)' "${test_dir}/out/kind.yaml" >/dev/null ||
    fail "host-data: expected hostPath ${expected}, the real path, and readOnly true"
else
  fail "host-data: kind-cluster.sh failed"; cat "${test_dir}/out/output" >&2
fi

echo "Test: host-data fails before creating the cluster when KIND_HOST_DATA_DIR is unset"
if run_kind_cluster "host-data" ""; then
  fail "host-data unset: kind-cluster.sh should fail"
else
  [ ! -f "${test_dir}/out/kind.yaml" ] || fail "host-data unset: the cluster should not be created"
  grep -q "needs KIND_HOST_DATA_DIR" "${test_dir}/out/output" || fail "host-data unset: expected an error message"
fi

echo "Test: host-data fails before creating the cluster when KIND_HOST_DATA_DIR doesn't exist"
if run_kind_cluster "host-data" "${test_dir}/missing"; then
  fail "host-data missing: kind-cluster.sh should fail"
else
  [ ! -f "${test_dir}/out/kind.yaml" ] || fail "host-data missing: the cluster should not be created"
  grep -q "needs KIND_HOST_DATA_DIR" "${test_dir}/out/output" || fail "host-data missing: expected an error message"
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All kind-cluster.sh tests passed"
