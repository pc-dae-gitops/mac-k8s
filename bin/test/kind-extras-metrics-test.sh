#!/usr/bin/env bash
# Tests resources/kind-extras/metrics.sh's ensure hook with a stub kubectl: it approves only the pending
# kubernetes.io/kubelet-serving requests from system:node:*, and nothing when there are none.
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
test_dir="$(mktemp -d)"
trap 'rm -rf "${test_dir}"' EXIT
mkdir -p "${test_dir}/stubs"

cat > "${test_dir}/stubs/kubectl" <<'EOT'
#!/usr/bin/env bash
case "$*" in
  "get csr -o json") cat "${CSR_JSON}" ;;
  "certificate approve "*) echo "$3" >> "${APPROVED}" ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOT
chmod +x "${test_dir}/stubs/kubectl"

cat > "${test_dir}/csrs.json" <<'EOT'
{"items": [
  {"metadata": {"name": "pending-node"}, "spec": {"signerName": "kubernetes.io/kubelet-serving", "username": "system:node:local-control-plane"}, "status": {}},
  {"metadata": {"name": "approved-node"}, "spec": {"signerName": "kubernetes.io/kubelet-serving", "username": "system:node:local-control-plane"}, "status": {"conditions": [{"type": "Approved"}]}},
  {"metadata": {"name": "pending-client"}, "spec": {"signerName": "kubernetes.io/kube-apiserver-client-kubelet", "username": "system:node:local-control-plane"}, "status": {}},
  {"metadata": {"name": "pending-other-user"}, "spec": {"signerName": "kubernetes.io/kubelet-serving", "username": "someone"}, "status": {}}
]}
EOT
echo '{"items": []}' > "${test_dir}/none.json"

failures=0
function check() {
  local name="$1" csrs="$2" expected="$3"
  echo "Test: ${name}"
  : > "${test_dir}/approved"
  if ! (export PATH="${test_dir}/stubs:${PATH}" CSR_JSON="${csrs}" APPROVED="${test_dir}/approved"
        # shellcheck source=/dev/null
        source "${repo_dir}/resources/kind-extras/metrics.sh"
        ensure); then
    echo "FAIL: ${name}: ensure failed"
    failures=$((failures + 1))
    return
  fi
  local actual
  actual="$(cat "${test_dir}/approved")"
  if [ "${actual}" != "${expected}" ]; then
    echo "FAIL: ${name}: approved '${actual}', expected '${expected}'"
    failures=$((failures + 1))
  fi
}

check "ensure approves only pending kubelet serving requests from nodes" "${test_dir}/csrs.json" "pending-node"
check "ensure approves nothing when there are no requests" "${test_dir}/none.json" ""

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed"
  exit 1
fi
echo "All metrics.sh tests passed"
