#!/usr/bin/env bash
# The checks pass shell code to run in single quotes, for lib.sh's shell to expand
# shellcheck disable=SC2016

# Tests eks_claude_agent_namespaces in lib.sh, and eks_target_env's EKS_CLAUDE_AGENT_NAMESPACES default: the namespaces
# of the target cluster's apps whose runners run as claude-runner-sa get the Claude agent's read-only AWS role through
# EKS Pod Identity, so the aws-claude-* runner scale sets' agents can read the AWS account, issue #105.
# usage: bin/test/eks-claude-namespaces-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
LIB="$(cd "${SCRIPT_DIR}/.." && pwd)/lib.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/eks-claude-namespaces-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# A cluster repository's target-cluster/apps/inputs/apps.yaml, like pc-dae-gitops/aws-eks-voters': two Claude agent
# apps, one with two releases, an arc-runners app as arc-runner-sa, an app with no releases, a release without values,
# and placeholders Flux substitutes
mkdir -p "${test_dir}/repo/target-cluster/apps/inputs"
cat > "${test_dir}/repo/target-cluster/apps/inputs/apps.yaml" <<'EOF'
apiVersion: fluxcd.controlplane.io/v1
kind: ResourceSetInputProvider
metadata:
  name: apps
  namespace: flux-system
spec:
  type: Static
  defaultValues:
    apps:
      - name: voters
        namespace: voters
        source:
          sourcePath: deploy/eks
      - name: grafana
        namespace: grafana
        releases:
          - name: grafana
            chart: ./grafana/grafana
      - name: arc-pc-dae-voters-voters-runners
        namespace: arc-pc-dae-voters-voters-runners
        releases:
          - name: runners
            values:
              runner:
                serviceAccountName: arc-runner-sa
      - name: claude-pc-dae-observability
        namespace: claude-pc-dae-observability
        releases:
          - name: claude
            values:
              storageClass: ${storageClass}
              runner:
                serviceAccountName: claude-runner-sa
                extraEnv:
                  - name: CLAUDE_AGENT_CLUSTER
                    value: ${clusterName}
      - name: claude-pc-dae-gitops-mac-k8s
        namespace: claude-pc-dae-gitops-mac-k8s
        releases:
          - name: other
            values:
              minRunners: 0
          - name: claude
            values:
              runner:
                serviceAccountName: claude-runner-sa
EOF

# run <EKS_CLAUDE_AGENT_NAMESPACES: unset or a value> <shell code>: runs the code in the cluster repository, with lib.sh
# sourced and set -euo pipefail, as the scripts do
function run() {
  local setting="${1}" code="${2}"
  (
    cd "${test_dir}/repo"
    if [ "${setting}" == "unset" ]; then
      unset EKS_CLAUDE_AGENT_NAMESPACES
    else
      export EKS_CLAUDE_AGENT_NAMESPACES="${setting}"
    fi
    export top_level="${test_dir}/repo" GITHUB_MGMT_REPO=voters EKS_PUBLIC_ACCESS_CIDRS=192.0.2.1/32
    bash -c 'set -euo pipefail; source "$1"; eval "$2"' _ "${LIB}" "${code}"
  )
}

expected="claude-pc-dae-observability,claude-pc-dae-gitops-mac-k8s"

got="$(run unset eks_claude_agent_namespaces)" || fail "eks_claude_agent_namespaces failed"
[ "${got}" == "${expected}" ] || fail "eks_claude_agent_namespaces printed '${got}', expected '${expected}'"

got="$(run unset 'eks_claude_agent_namespaces "${top_level}/target-cluster/apps/inputs/apps.yaml"')" ||
  fail "eks_claude_agent_namespaces <file> failed"
[ "${got}" == "${expected}" ] || fail "eks_claude_agent_namespaces <file> printed '${got}', expected '${expected}'"

got="$(run unset 'eks_claude_agent_namespaces "${top_level}/missing.yaml"')" ||
  fail "eks_claude_agent_namespaces failed without the file"
[ -z "${got}" ] || fail "eks_claude_agent_namespaces printed '${got}' without the file, expected nothing"

echo "apiVersion: v1" > "${test_dir}/empty.yaml"
got="$(run unset "eks_claude_agent_namespaces ${test_dir}/empty.yaml")" ||
  fail "eks_claude_agent_namespaces failed with a file without apps"
[ -z "${got}" ] || fail "eks_claude_agent_namespaces printed '${got}' for a file without apps, expected nothing"

# eks_target_env's default, which eks-target.sh renders into eks-config.yaml's claude_agent_namespaces
got="$(run unset 'eks_target_env; echo "${EKS_CLAUDE_AGENT_NAMESPACES}"')" || fail "eks_target_env failed"
[ "${got}" == "${expected}" ] || fail "eks_target_env defaulted EKS_CLAUDE_AGENT_NAMESPACES to '${got}', expected '${expected}'"

# A value in .envrc wins, and set empty turns the associations off
got="$(run claude-a,claude-b 'eks_target_env; echo "${EKS_CLAUDE_AGENT_NAMESPACES}"')" || fail "eks_target_env failed"
[ "${got}" == "claude-a,claude-b" ] || fail "eks_target_env replaced EKS_CLAUDE_AGENT_NAMESPACES=claude-a,claude-b with '${got}'"
got="$(run '' 'eks_target_env; echo "${EKS_CLAUDE_AGENT_NAMESPACES}"')" || fail "eks_target_env failed"
[ -z "${got}" ] || fail "eks_target_env replaced an empty EKS_CLAUDE_AGENT_NAMESPACES with '${got}'"

# The rendered eks-config.yaml, as eks-target.sh writes it
root="$(cd "${SCRIPT_DIR}/../.." && pwd)"
if command -v envsubst > /dev/null; then
  got="$(run unset "eks_target_env; envsubst < '${root}/resources/eks-config.yaml'" | yq '.data.claude_agent_namespaces')" ||
    fail "rendering resources/eks-config.yaml failed"
  [ "${got}" == "${expected}" ] || fail "eks-config.yaml's claude_agent_namespaces is '${got}', expected '${expected}'"
else
  echo "envsubst isn't installed, not rendering resources/eks-config.yaml"
fi

if [ "${failures}" -ne 0 ]; then
  echo "${failures} eks_claude_agent_namespaces check(s) failed" >&2
  exit 1
fi
echo "eks_claude_agent_namespaces checks passed"
