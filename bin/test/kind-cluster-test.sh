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

# Stubs, kind create cluster copies its configuration to ${STUB_OUT}/kind.yaml, kind get clusters lists STUB_CLUSTERS,
# kubectl logs its arguments to ${STUB_OUT}/kubectl.log and keeps the storage classes, persistent volumes and
# local-path-provisioner's config.json in ${STUB_STATE}
mkdir -p "${test_dir}/stubs"
cat > "${test_dir}/stubs/kind" <<'EOT'
#!/usr/bin/env bash
if [ "${1:-} ${2:-}" == "get clusters" ]; then
  [ -z "${STUB_CLUSTERS:-}" ] || echo "${STUB_CLUSTERS}"
fi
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
echo "$*" >> "${STUB_OUT}/kubectl.log"
case "$*" in
  "get csr"*) echo '{"items":[]}';;
  "get storageclass -o json") cat "${STUB_STATE}/storageclasses.json";;
  "get pv -o json") cat "${STUB_STATE}/pvs.json";;
  "-n local-path-storage get configmap local-path-config "*) cat "${STUB_STATE}/config.json";;
  "-n local-path-storage patch configmap local-path-config "*) jq -r '.data["config.json"]' <<< "${!#}" > "${STUB_STATE}/config.json";;
esac
EOT
chmod +x "${test_dir}/stubs/"*

# An empty .envrc, so envs.sh doesn't read the repository's or a developer's own
mkdir -p "${test_dir}/env"
touch "${test_dir}/env/.envrc"
touch "${test_dir}/CA.cer" "${test_dir}/CA.key"

# The cluster's state as kind creates it: its standard class and local-path-provisioner's default config.json, the
# classes the kind-storage chart's storageclasses.yaml adds, another provisioner's class, and a local-path volume whose
# class has been deleted
function reset_state() {
  rm -rf "${test_dir}/state"
  mkdir -p "${test_dir}/state"
  cat > "${test_dir}/state/storageclasses.json" <<'EOT'
{"items": [
  {"metadata": {"name": "standard"}, "provisioner": "rancher.io/local-path"},
  {"metadata": {"name": "hostpath"}, "provisioner": "rancher.io/local-path"},
  {"metadata": {"name": "local-node"}, "provisioner": "rancher.io/local-path"},
  {"metadata": {"name": "gp3"}, "provisioner": "ebs.csi.aws.com"}
]}
EOT
  cat > "${test_dir}/state/pvs.json" <<'EOT'
{"items": [
  {"metadata": {"name": "pvc-1", "annotations": {"pv.kubernetes.io/provisioned-by": "rancher.io/local-path"}}, "spec": {"storageClassName": "standard"}},
  {"metadata": {"name": "pvc-2", "annotations": {"pv.kubernetes.io/provisioned-by": "rancher.io/local-path"}}, "spec": {"storageClassName": "old"}},
  {"metadata": {"name": "pvc-3", "annotations": {"pv.kubernetes.io/provisioned-by": "ebs.csi.aws.com"}}, "spec": {"storageClassName": "gp2"}}
]}
EOT
  cat > "${test_dir}/state/config.json" <<'EOT'
{
        "nodePathMap":[
        {
                "node":"DEFAULT_PATH_FOR_NON_LISTED_NODES",
                "paths":["/var/local-path-provisioner"]
        }
        ]
}
EOT
}
reset_state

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
    STUB_STATE="${test_dir}/state" \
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

# The storage class and path config.json gives each local-path class, local-node on the node, the others on the Mac
function class_path() {
  jq -r --arg class "${1}" '.storageClassConfigs[$class].nodePathMap // [] |
    map(select(.node == "DEFAULT_PATH_FOR_NON_LISTED_NODES") | .paths | join(",")) | join(";")' "${test_dir}/state/config.json"
}

function check_storage() {
  local name="${1}"
  grep -qx "apply -f .*local-cluster/core/charts/k8s/kind-storage/files/storageclasses.yaml" "${test_dir}/out/kubectl.log" ||
    fail "${name}: expected the kind-storage chart's storageclasses.yaml applied"
  [ "$(jq -c .nodePathMap "${test_dir}/state/config.json")" == "[]" ] || fail "${name}: expected nodePathMap []"
  [ "$(class_path local-node)" == "/var/local-path-node" ] || fail "${name}: expected local-node on /var/local-path-node, got $(class_path local-node)"
  for class in standard hostpath old; do
    [ "$(class_path "${class}")" == "/var/local-path-provisioner" ] ||
      fail "${name}: expected ${class} on /var/local-path-provisioner, got $(class_path "${class}")"
  done
  [ "$(jq -c '.storageClassConfigs | keys' "${test_dir}/state/config.json")" == '["hostpath","local-node","old","standard"]' ] ||
    fail "${name}: expected only the local-path classes in storageClassConfigs, got $(jq -c '.storageClassConfigs | keys' "${test_dir}/state/config.json")"
}

echo "Test: the kind-storage chart's storageclasses.yaml has the local-node class on local-path-provisioner"
yq -e 'select(.metadata.name == "local-node") | .provisioner == "rancher.io/local-path" and
  .volumeBindingMode == "WaitForFirstConsumer" and .reclaimPolicy == "Delete"' \
  "${SCRIPT_DIR}/../../local-cluster/core/charts/k8s/kind-storage/files/storageclasses.yaml" >/dev/null || fail "storageclasses.yaml: local-node class missing or wrong"
[ "$(yq ea '[select(.kind == "StorageClass") | .metadata.name] | sort | join(" ")' "${SCRIPT_DIR}/../../local-cluster/core/charts/k8s/kind-storage/files/storageclasses.yaml")" == "hostpath local-node" ] ||
  fail "storageclasses.yaml: expected the hostpath and local-node classes"

echo "Test: a new cluster gets the storage classes and their paths"
reset_state
if run_kind_cluster "" ""; then
  check_storage "new cluster"
else
  fail "new cluster: kind-cluster.sh failed"; cat "${test_dir}/out/output" >&2
fi

echo "Test: running it again on the cluster leaves config.json alone"
before="$(cat "${test_dir}/state/config.json")"
if STUB_CLUSTERS=local run_kind_cluster "" ""; then
  check_storage "existing cluster, again"
  ! grep -q "patch configmap local-path-config" "${test_dir}/out/kubectl.log" || fail "existing cluster, again: config.json patched again"
  [ "$(cat "${test_dir}/state/config.json")" == "${before}" ] || fail "existing cluster, again: config.json changed"
  [ ! -f "${test_dir}/out/kind.yaml" ] || fail "existing cluster, again: the cluster should not be created"
else
  fail "existing cluster, again: kind-cluster.sh failed"; cat "${test_dir}/out/output" >&2
fi

echo "Test: an existing cluster created before the local-node class gets it, and the paths"
reset_state
if STUB_CLUSTERS=local run_kind_cluster "" ""; then
  check_storage "existing cluster"
  [ ! -f "${test_dir}/out/kind.yaml" ] || fail "existing cluster: the cluster should not be created"
else
  fail "existing cluster: kind-cluster.sh failed"; cat "${test_dir}/out/output" >&2
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All kind-cluster.sh tests passed"
