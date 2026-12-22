# Approves kubelet serving certificate signing requests, sourced by kind-cluster.sh
# Approves the requests made when the cluster is created, before Flux deploys kubelet-csr-approver,
# local-cluster/core/charts/k8s/kubelet-csr-approver, which approves later ones, i.e. after a node restart changes its
# IP address and the yearly renewal
# ensure approves any pending ones when setup.sh or kind-cluster.sh is run on an existing cluster, e.g. when
# kubelet-csr-approver isn't running yet

function approve_kubelet_csrs() {
  kubectl get csr -o json | jq -r '.items[] |
    select(.spec.signerName == "kubernetes.io/kubelet-serving" and (.spec.username | startswith("system:node:"))) |
    select((.status.conditions // []) | length == 0) | .metadata.name' | while read -r csr; do
    kubectl certificate approve "${csr}"
  done
}

function post_create() {
  local node_count="$(kubectl get nodes --no-headers | wc -l | tr -d ' ')"
  local approved=0
  for attempt in $(seq 1 60); do
    approve_kubelet_csrs
    approved="$(kubectl get csr -o json | jq '[.items[] | select(.spec.signerName == "kubernetes.io/kubelet-serving") |
      select(any(.status.conditions[]?; .type == "Approved"))] | length')"
    if [ "${approved}" -ge "${node_count}" ]; then
      return
    fi
    sleep 2
  done
  echo "WARNING: only ${approved} of ${node_count} kubelet serving certificates approved" >&2
}

function ensure() {
  approve_kubelet_csrs
}
