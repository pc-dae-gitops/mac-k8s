#!/usr/bin/env bash

# Tests remove_target_deploy in lib.sh, which setup.sh runs without --target, so Flux doesn't deploy a target cluster
# an earlier setup.sh --target set up, and resume_target_infra, which eks-target.sh --finish runs, so a target cluster
# eks-teardown.sh destroyed is created again. A stub kubectl returns the objects each case needs.
# usage: bin/test/setup-target-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
LIB="$(cd "${SCRIPT_DIR}/.." && pwd)/lib.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/setup-target-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# STUB_CRDS: CRD names kubectl get crd prints, STUB_TF: Terraform objects, STUB_FAIL=true: kubectl fails, as it does
# when the cluster can't be reached. Each call is logged to ${test_dir}/kubectl.log
mkdir -p "${test_dir}/stubs"
cat > "${test_dir}/stubs/kubectl" <<'EOT'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}"
if [ "${STUB_FAIL:-false}" == "true" ]; then
  echo "The connection to the server was refused" >&2
  exit 1
fi
case "$1 $2" in
  "get crd") for crd in ${STUB_CRDS:-}; do echo "customresourcedefinition.apiextensions.k8s.io/${crd}"; done ;;
  "get terraforms.infra.contrib.fluxcd.io") for tf in ${STUB_TF:-}; do echo "terraform.infra.contrib.fluxcd.io/${tf}"; done ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOT
chmod +x "${test_dir}/stubs/kubectl"

TF_CRD=terraforms.infra.contrib.fluxcd.io

# run_case <with target-deploy.yaml: true|false> <CRDs> <Terraform objects> [<kubectl fails: true|false>]
# Runs remove_target_deploy as setup.sh does, with set -euo pipefail, the output is in ${test_dir}/output
function run_case() {
  local with_deploy="${1}" status=0
  rm -rf "${test_dir}/flux" "${test_dir}/kubectl.log"
  mkdir -p "${test_dir}/flux"
  echo "kind: ConfigMap" > "${test_dir}/flux/cluster-config.yaml"
  echo "kind: ConfigMap" > "${test_dir}/flux/eks-config.yaml"
  if [ "${with_deploy}" == "true" ]; then
    echo "kind: Kustomization" > "${test_dir}/flux/target-deploy.yaml"
  fi
  PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/kubectl.log" STUB_CRDS="${2}" STUB_TF="${3}" \
    STUB_FAIL="${4:-false}" bash -c 'set -euo pipefail; source "$1"; remove_target_deploy "$2"' _ \
    "${LIB}" "${test_dir}/flux" > "${test_dir}/output" 2>&1 || status=$?
  return ${status}
}

function deploy_exists() {
  [ -f "${test_dir}/flux/target-deploy.yaml" ]
}

function others_kept() {
  [ -f "${test_dir}/flux/eks-config.yaml" ] && [ -f "${test_dir}/flux/cluster-config.yaml" ]
}

echo "Test: nothing to do when there is no target-deploy.yaml"
if run_case false "" ""; then
  others_kept || fail "no target-deploy.yaml: the other files should be kept"
  [ ! -f "${test_dir}/kubectl.log" ] || fail "no target-deploy.yaml: the cluster should not be queried"
else
  fail "no target-deploy.yaml: remove_target_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: target-deploy.yaml is removed from a cluster without tofu-controller, e.g. a new kind cluster"
if run_case true "kustomizations.kustomize.toolkit.fluxcd.io" ""; then
  deploy_exists && fail "no tofu-controller: target-deploy.yaml should be removed"
  others_kept || fail "no tofu-controller: eks-config.yaml and cluster-config.yaml should be kept"
  grep -q "No --target, removing" "${test_dir}/output" || fail "no tofu-controller: expected a message"
else
  fail "no tofu-controller: remove_target_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: target-deploy.yaml is removed when the cluster has no Terraform objects, e.g. after eks-teardown.sh"
if run_case true "${TF_CRD}" ""; then
  deploy_exists && fail "no Terraform objects: target-deploy.yaml should be removed"
  others_kept || fail "no Terraform objects: eks-config.yaml and cluster-config.yaml should be kept"
else
  fail "no Terraform objects: remove_target_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: target-deploy.yaml is kept when the cluster has the eks Terraform object, removing it destroys the cluster"
if run_case true "${TF_CRD}" "eks"; then
  deploy_exists || fail "eks Terraform object: target-deploy.yaml should be kept"
  others_kept || fail "eks Terraform object: eks-config.yaml and cluster-config.yaml should be kept"
  grep -q "WARNING: no --target" "${test_dir}/output" || fail "eks Terraform object: expected a warning"
  grep -q "terraform.infra.contrib.fluxcd.io/eks" "${test_dir}/output" || fail "eks Terraform object: expected it listed"
else
  fail "eks Terraform object: remove_target_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: setup.sh stops, keeping target-deploy.yaml, when the cluster can't be reached"
if run_case true "" "" true; then
  fail "kubectl fails: remove_target_deploy should fail"
else
  deploy_exists || fail "kubectl fails: target-deploy.yaml should be kept"
fi

echo "Test: setup.sh calls remove_target_deploy only without --target"
SETUP="$(cd "${SCRIPT_DIR}/.." && pwd)/setup.sh"
# shellcheck disable=SC2016 # the patterns match setup.sh's text, not expansions
sed -n '/^if \[ -n "\$target" \]; then$/,/^fi$/p' "${SETUP}" | grep -A3 '^else$' |
  grep -q '^  remove_target_deploy "${target_path}/flux"$' ||
  fail "setup.sh: expected remove_target_deploy in the else branch of an if [ -n \"\$target\" ] block"

# resume_target_infra: a second stub kubectl. STUB_KS: absent, or the eks-infra Kustomization's spec.suspend, STUB_DELETING:
# the eks Terraform object's deletionTimestamp, empty if it isn't being deleted
mkdir -p "${test_dir}/resume-stubs"
cat > "${test_dir}/resume-stubs/kubectl" <<'EOT'
#!/usr/bin/env bash
echo "$*" >> "${STUB_LOG}"
case "$*" in
  "get kustomizations.kustomize.toolkit.fluxcd.io eks-infra -n flux-system")
    [ "${STUB_KS}" != "absent" ] || { echo "not found" >&2; exit 1; } ;;
  "get kustomizations.kustomize.toolkit.fluxcd.io eks-infra -n flux-system -o jsonpath={.spec.suspend}")
    echo -n "${STUB_KS}" ;;
  "get terraforms.infra.contrib.fluxcd.io eks -n flux-system --ignore-not-found -o jsonpath={.metadata.deletionTimestamp}")
    echo -n "${STUB_DELETING:-}" ;;
  "patch kustomizations.kustomize.toolkit.fluxcd.io eks-infra -n flux-system --type merge -p "*) ;;
  *) echo "unexpected kubectl $*" >&2; exit 1 ;;
esac
EOT
chmod +x "${test_dir}/resume-stubs/kubectl"

# run_resume <eks-infra spec.suspend, or absent> [<eks Terraform object's deletionTimestamp>]
function run_resume() {
  local status=0
  rm -f "${test_dir}/kubectl.log"
  touch "${test_dir}/kubectl.log"
  PATH="${test_dir}/resume-stubs:${PATH}" STUB_LOG="${test_dir}/kubectl.log" STUB_KS="${1}" STUB_DELETING="${2:-}" \
    bash -c 'set -euo pipefail; source "$1"; resume_target_infra eks' _ "${LIB}" > "${test_dir}/output" 2>&1 || status=$?
  return ${status}
}

function resumed() {
  grep -q '^patch kustomizations.kustomize.toolkit.fluxcd.io eks-infra -n flux-system --type merge -p {"spec":{"suspend":false}}$' \
    "${test_dir}/kubectl.log"
}

echo "Test: resume_target_infra resumes eks-infra when eks-teardown.sh left it suspended"
if run_resume true; then
  resumed || fail "suspended: eks-infra should be resumed"
  grep -q "Resuming the eks-infra Kustomization" "${test_dir}/output" || fail "suspended: expected a message"
else
  fail "suspended: resume_target_infra failed"; cat "${test_dir}/output" >&2
fi

echo "Test: resume_target_infra leaves eks-infra alone when it isn't suspended"
for suspend in false ""; do
  if run_resume "${suspend}"; then
    resumed && fail "suspend '${suspend}': eks-infra should not be patched"
  else
    fail "suspend '${suspend}': resume_target_infra failed"; cat "${test_dir}/output" >&2
  fi
done

echo "Test: resume_target_infra does nothing before Flux has created eks-infra"
if run_resume absent; then
  resumed && fail "no eks-infra: nothing should be patched"
else
  fail "no eks-infra: resume_target_infra failed"; cat "${test_dir}/output" >&2
fi

echo "Test: resume_target_infra fails, without resuming, while a teardown is still deleting the eks Terraform object"
if run_resume true "2026-12-18T14:56:06Z"; then
  fail "being deleted: resume_target_infra should fail"
else
  resumed && fail "being deleted: eks-infra should not be resumed"
  grep -q "still being deleted" "${test_dir}/output" || fail "being deleted: expected a message"
fi

echo "Test: eks-target.sh --finish resumes eks-infra before it waits for the eks Terraform object"
EKS_TARGET="$(cd "${SCRIPT_DIR}/.." && pwd)/eks-target.sh"
resume_line="$(grep -n '^  resume_target_infra eks$' "${EKS_TARGET}" | cut -d: -f1 || true)"
wait_line="$(grep -n 'wait_for 2700 Ready terraforms.infra.contrib.fluxcd.io eks flux-system' "${EKS_TARGET}" | cut -d: -f1 || true)"
if [ -z "${resume_line}" ] || [ -z "${wait_line}" ] || [ "${resume_line}" -ge "${wait_line}" ]; then
  fail "eks-target.sh: expected resume_target_infra eks before the wait for the eks Terraform object"
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All remove_target_deploy and resume_target_infra tests passed"
