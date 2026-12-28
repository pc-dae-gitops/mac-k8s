#!/usr/bin/env bash

# Storage classes on the local-path-provisioner kind installs, storageclasses.yaml, and where it puts each class's
# volumes. local-node volumes are on the node container's own disk, /var/local-path-node, which supports extended
# attributes, the other classes' are on /var/local-path-provisioner, the Mac's ${KIND_DATA_DIR}/storage. Once
# config.json has storageClassConfigs, the provisioner refuses to create or delete a volume for a class that isn't in
# it, so it lists every local-path class and every class a local-path volume has. It reloads the ConfigMap itself,
# within 30 seconds. The provisioner's helper pod creates a class's directory on the node, as a DirectoryOrCreate
# hostPath, when it creates the first volume there.
# Safe to run more than once, it only changes the ConfigMap when the paths differ.
# Run by bin/kind-cluster.sh, i.e. setup.sh --kind, and in the cluster by the kind-storage chart's Job, when this file
# or storageclasses.yaml changes, and CronJob, so a merge is enough to change a running cluster. Needs kubectl and jq.
# Usage: kind-storage.sh <storage classes file>
# Version: 1.0

set -euo pipefail

STORAGE_CLASSES="${1:?usage: ${0} <storage classes file>}"
NODE_PATH="${KIND_NODE_STORAGE_PATH:-/var/local-path-node}"
HOST_PATH="${KIND_HOST_STORAGE_PATH:-/var/local-path-provisioner}"

kubectl apply -f "${STORAGE_CLASSES}"
classes="$( (kubectl get storageclass -o json | jq '[.items[] | select(.provisioner == "rancher.io/local-path") | .metadata.name]'
  kubectl get pv -o json | jq '[.items[] | select(.metadata.annotations["pv.kubernetes.io/provisioned-by"] == "rancher.io/local-path") |
    .spec.storageClassName // empty]') | jq -cs 'add | unique')"
config="$(kubectl -n local-path-storage get configmap local-path-config -o jsonpath='{.data.config\.json}')"
new_config="$(jq --argjson classes "${classes}" --arg node_path "${NODE_PATH}" --arg host_path "${HOST_PATH}" '
  del(.sharedFileSystemPath) | .nodePathMap = [] | .storageClassConfigs = ($classes | map({key: ., value: {nodePathMap: [
    {node: "DEFAULT_PATH_FOR_NON_LISTED_NODES", paths: [if . == "local-node" then $node_path else $host_path end]}]}}) | from_entries)
  ' <<< "${config}")"
if [ "$(jq -cS . <<< "${config}")" == "$(jq -cS . <<< "${new_config}")" ]; then
  echo "local-path-provisioner's paths are up to date for storage classes $(jq -r 'join(", ")' <<< "${classes}")"
  exit 0
fi
echo "Setting local-path-provisioner's paths for storage classes $(jq -r 'join(", ")' <<< "${classes}")"
kubectl -n local-path-storage patch configmap local-path-config --type merge \
  -p "$(jq -n --arg config "${new_config}" '{data: {"config.json": $config}}')"
