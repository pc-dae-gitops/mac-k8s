#!/usr/bin/env bash

# Checks the kind-storage chart, issue #172, against a real Kubernetes API server: envtest's kube-apiserver and etcd, at
# the kind cluster's Kubernetes version, with the cluster's state as kind creates it, its standard class and
# local-path-provisioner's ConfigMap, and the chart's RBAC applied. As the chart's ServiceAccount, the Job's script,
# local-cluster/core/charts/k8s/kind-storage/files/kind-storage.sh, run from the chart's rendered ConfigMap:
# - creates the hostpath and local-node classes, and gives config.json a storageClassConfigs entry per local-path class
#   and per class a local-path volume has, local-node on /var/local-path-node and the others on
#   /var/local-path-provisioner, leaving another provisioner's class out
# - leaves the ConfigMap alone when it runs again, and adds a local-path class created since
# - can't change another ConfigMap or delete a storage class, so the RBAC is no wider than the script needs
# Installs envtest with bin/ci-tools.sh. Needs helm, yq, jq, openssl and python3.
# Usage: bin/test/kind-storage-test.sh
# Version: 1.0

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." &>/dev/null && pwd)"
CHART="${ROOT_DIR}/local-cluster/core/charts/k8s/kind-storage"
ENVTEST_VERSION="${ENVTEST_VERSION:-1.37.0}"

"${ROOT_DIR}/bin/ci-tools.sh" envtest
ENVTEST="${HOME}/.local/envtest/${ENVTEST_VERSION}"

work="$(mktemp -d)"
pids=()
# Stops the API server before etcd, the reverse of starting them, and kills whatever hasn't stopped after 10 seconds
function cleanup() {
    local i pid
    for ((i = ${#pids[@]} - 1; i >= 0; i--)); do
        pid="${pids[i]}"
        kill "${pid}" 2> /dev/null || continue
        for _ in $(seq 20); do kill -0 "${pid}" 2> /dev/null || break; sleep 0.5; done
        kill -9 "${pid}" 2> /dev/null || true
    done
    rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

function free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

echo "--- starting etcd and kube-apiserver ${ENVTEST_VERSION}"
etcd_port="$(free_port)"
peer_port="$(free_port)"
api_port="$(free_port)"
"${ENVTEST}/etcd" --data-dir "${work}/etcd" --listen-client-urls "http://127.0.0.1:${etcd_port}" \
    --advertise-client-urls "http://127.0.0.1:${etcd_port}" --listen-peer-urls "http://127.0.0.1:${peer_port}" \
    --initial-advertise-peer-urls "http://127.0.0.1:${peer_port}" \
    --initial-cluster "default=http://127.0.0.1:${peer_port}" > "${work}/etcd.log" 2>&1 &
pids+=($!)
openssl genrsa -out "${work}/sa.key" 2048 2> /dev/null
openssl rsa -in "${work}/sa.key" -pubout -out "${work}/sa.pub" 2> /dev/null
admin_token="$(openssl rand -hex 16)"
sa_token="$(openssl rand -hex 16)"
# The admin, and the chart's ServiceAccount as the API server sees it, by a static token
cat > "${work}/tokens.csv" <<TOKENS
${admin_token},admin,admin,"system:masters"
${sa_token},system:serviceaccount:local-path-storage:kind-storage,kind-storage-uid,"system:serviceaccounts,system:serviceaccounts:local-path-storage,system:authenticated"
TOKENS
"${ENVTEST}/kube-apiserver" --etcd-servers "http://127.0.0.1:${etcd_port}" --cert-dir "${work}/certs" \
    --bind-address 127.0.0.1 --secure-port "${api_port}" --token-auth-file "${work}/tokens.csv" \
    --authorization-mode RBAC --service-account-issuer https://kubernetes.default.svc \
    --service-account-key-file "${work}/sa.pub" --service-account-signing-key-file "${work}/sa.key" \
    --service-cluster-ip-range 10.0.0.0/24 --disable-admission-plugins ServiceAccount > "${work}/apiserver.log" 2>&1 &
pids+=($!)

function k() {
    "${ENVTEST}/kubectl" --server "https://127.0.0.1:${api_port}" --insecure-skip-tls-verify --token "${admin_token}" "$@"
}
# kubectl as the chart's ServiceAccount, on the PATH of the script under test, as the Job's in-cluster kubectl is
mkdir -p "${work}/bin"
cat > "${work}/bin/kubectl" <<EOT
#!/usr/bin/env bash
exec "${ENVTEST}/kubectl" --server "https://127.0.0.1:${api_port}" --insecure-skip-tls-verify --token "${sa_token}" "\$@"
EOT
chmod +x "${work}/bin/kubectl"
function as_sa() {
    "${work}/bin/kubectl" "$@"
}
ready=false
for _ in $(seq 120); do
    if k get --raw /readyz > /dev/null 2>&1; then ready=true; break; fi
    sleep 0.5
done
if [[ "${ready}" != true ]]; then
    tail -20 "${work}/apiserver.log" >&2
    echo "FAIL: the API server didn't start" >&2
    exit 1
fi

echo "--- the cluster as kind creates it, and the chart's RBAC"
k create namespace local-path-storage > /dev/null
k apply -f - > /dev/null <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: standard
provisioner: rancher.io/local-path
volumeBindingMode: WaitForFirstConsumer
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: gp3
provisioner: ebs.csi.aws.com
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: local-path-config
  namespace: local-path-storage
data:
  config.json: |-
    {
            "nodePathMap":[
            {
                    "node":"DEFAULT_PATH_FOR_NON_LISTED_NODES",
                    "paths":["/var/local-path-provisioner"]
            }
            ]
    }
  setup: "#!/bin/sh\nset -eu\nmkdir -m 0777 -p \"$VOL_DIR\"\n"
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: other
  namespace: local-path-storage
data: {}
---
# A local-path volume whose class has been deleted
apiVersion: v1
kind: PersistentVolume
metadata:
  name: pvc-old
  annotations:
    pv.kubernetes.io/provisioned-by: rancher.io/local-path
spec:
  storageClassName: old
  capacity:
    storage: 1Gi
  accessModes: [ReadWriteOnce]
  hostPath:
    path: /var/local-path-provisioner/pvc-old
EOF

helm dependency build "${CHART}" > /dev/null
helm template kind-storage "${CHART}" --set kindCluster=true > "${work}/chart.yaml"
yq 'select(.kind == "ServiceAccount" or .kind == "ClusterRole" or .kind == "ClusterRoleBinding" or .kind == "Role" or
    .kind == "RoleBinding")' "${work}/chart.yaml" | k apply -f - > /dev/null
# The script and storage classes the Job runs, from the rendered ConfigMap, at the paths the Job's command gives
mkdir -p "${work}/kind-storage"
for key in kind-storage.sh storageclasses.yaml; do
    yq "select(.kind == \"ConfigMap\") | .data[\"${key}\"]" "${work}/chart.yaml" > "${work}/kind-storage/${key}"
done
command="$(yq -o json -I0 'select(.kind == "Job") | .spec.template.spec.containers[0].command' "${work}/chart.yaml")"
[[ "${command}" == '["bash","/kind-storage/kind-storage.sh","/kind-storage/storageclasses.yaml"]' ]] ||
    fail "the Job's command: ${command}"

function run_job() {
    PATH="${work}/bin:${PATH}" bash "${work}/kind-storage/kind-storage.sh" "${work}/kind-storage/storageclasses.yaml"
}
function class_path() {
    k -n local-path-storage get configmap local-path-config -o jsonpath='{.data.config\.json}' |
        jq -r --arg class "${1}" '.storageClassConfigs[$class].nodePathMap // [] |
            map(select(.node == "DEFAULT_PATH_FOR_NON_LISTED_NODES") | .paths | join(",")) | join(";")'
}
function config_classes() {
    k -n local-path-storage get configmap local-path-config -o jsonpath='{.data.config\.json}' |
        jq -c '.storageClassConfigs // {} | keys'
}

echo "--- a cluster without the local-node class gets it, and the paths"
run_job > "${work}/run1.log" 2>&1 || { cat "${work}/run1.log" >&2; fail "the script failed as the ServiceAccount"; }
for class in hostpath local-node; do
    [[ "$(k get storageclass "${class}" -o jsonpath='{.provisioner}' 2> /dev/null)" == "rancher.io/local-path" ]] ||
        fail "storage class ${class} not created"
done
[[ "$(class_path local-node)" == "/var/local-path-node" ]] || fail "local-node's path: $(class_path local-node)"
for class in standard hostpath old; do
    [[ "$(class_path "${class}")" == "/var/local-path-provisioner" ]] || fail "${class}'s path: $(class_path "${class}")"
done
[[ "$(config_classes)" == '["hostpath","local-node","old","standard"]' ]] ||
    fail "storageClassConfigs lists $(config_classes), expected only the local-path classes"
[[ "$(k -n local-path-storage get configmap local-path-config -o jsonpath='{.data.setup}')" == *mkdir* ]] ||
    fail "the ConfigMap's other keys changed"

echo "--- running it again leaves the ConfigMap alone"
before="$(k -n local-path-storage get configmap local-path-config -o jsonpath='{.metadata.resourceVersion}')"
run_job > "${work}/run2.log" 2>&1 || { cat "${work}/run2.log" >&2; fail "the second run failed"; }
[[ "$(k -n local-path-storage get configmap local-path-config -o jsonpath='{.metadata.resourceVersion}')" == "${before}" ]] ||
    fail "the second run changed the ConfigMap"

echo "--- a local-path class created since is added"
k apply -f - > /dev/null <<'EOF'
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: added
provisioner: rancher.io/local-path
EOF
run_job > "${work}/run3.log" 2>&1 || { cat "${work}/run3.log" >&2; fail "the third run failed"; }
[[ "$(class_path added)" == "/var/local-path-provisioner" ]] || fail "added's path: $(class_path added)"

echo "--- the ServiceAccount can't do more than the script needs"
as_sa -n local-path-storage patch configmap other --type merge -p '{"data":{"x":"y"}}' > /dev/null 2>&1 &&
    fail "the ServiceAccount patched another ConfigMap"
as_sa -n local-path-storage get configmap other > /dev/null 2>&1 && fail "the ServiceAccount read another ConfigMap"
as_sa delete storageclass added > /dev/null 2>&1 && fail "the ServiceAccount deleted a storage class"
as_sa -n local-path-storage get secrets > /dev/null 2>&1 && fail "the ServiceAccount listed Secrets"

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All kind-storage tests passed"
