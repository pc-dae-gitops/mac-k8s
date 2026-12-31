#!/usr/bin/env bash

# Tests tofu_controller_deploy and apps_have_infra in lib.sh, which setup.sh runs on clusters that aren't EKS, so a
# kind cluster without a target gets tofu-controller when its apps have infra, e.g. New Relic's Terraform, issue #228.
# Renders the cluster repository's local-cluster/flux folder with and without tofu-controller, and with and without a
# target, as setup.sh does, builds it as Flux does, checking there is one tofu-controller Kustomization when there
# should be and none when there shouldn't, and validates it with kubeconform. A stub kubectl returns the CRDs and
# Terraform objects each case needs.
# Needs yq and envsubst, kubectl for kubectl kustomize, installs kubeconform with bin/ci-tools.sh if it isn't on PATH
# usage: bin/test/tofu-controller-deploy-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
LIB="${ROOT_DIR}/bin/lib.sh"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

if ! command -v kubeconform >/dev/null 2>&1; then
  "${ROOT_DIR}/bin/ci-tools.sh" kubeconform
  export PATH="${HOME}/.local/bin:${PATH}"
fi

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/tofu-controller-deploy-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# STUB_CRDS: CRD names kubectl get crd prints, STUB_TF: Terraform objects, STUB_FAIL=true: kubectl fails, as it does
# when the cluster can't be reached. Each call is logged to ${test_dir}/kubectl.log. kubectl kustomize runs the real one
REAL_KUBECTL="$(command -v kubectl)"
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
flux="${test_dir}/repo/local-cluster/flux"

# The target-deploy.yaml an earlier setup.sh --target eks rendered, from resources/target-deploy.yaml, and from the
# resources/target-deploy.yaml before tofu-controller had its own file, which had the tofu-controller Kustomization
TARGET_TYPE=eks envsubst < "${ROOT_DIR}/resources/target-deploy.yaml" > "${test_dir}/target-deploy.yaml"
{
  cat "${ROOT_DIR}/resources/tofu-controller-deploy.yaml"
  echo "---"
  cat "${test_dir}/target-deploy.yaml"
} > "${test_dir}/target-deploy-old.yaml"

# run_case <wanted: true|false> <target-deploy.yaml: none|new|old> <with tofu-controller.yaml: true|false> <CRDs>
#          <Terraform objects> [<kubectl fails: true|false>]
# Runs tofu_controller_deploy as setup.sh does, with set -euo pipefail, from the cluster repository's top level folder,
# the output is in ${test_dir}/output
function run_case() {
  local wanted="${1}" target_deploy="${2}" with_deploy="${3}" status=0
  rm -rf "${test_dir}/repo" "${test_dir}/kubectl.log"
  mkdir -p "${flux}"
  cat > "${flux}/cluster-config.yaml" <<'EOT'
apiVersion: v1
kind: ConfigMap
metadata:
  name: cluster-config
  namespace: flux-system
data:
  clusterType: k8s
EOT
  case "${target_deploy}" in
    new) cp "${test_dir}/target-deploy.yaml" "${flux}/target-deploy.yaml" ;;
    old) cp "${test_dir}/target-deploy-old.yaml" "${flux}/target-deploy.yaml" ;;
  esac
  if [ "${with_deploy}" == "true" ]; then
    cp "${ROOT_DIR}/resources/tofu-controller-deploy.yaml" "${flux}/tofu-controller.yaml"
  fi
  (
    cd "${test_dir}/repo"
    PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/kubectl.log" STUB_CRDS="${4}" STUB_TF="${5}" \
      STUB_FAIL="${6:-false}" config_dir="${ROOT_DIR}" bash -c \
      'set -euo pipefail; source "$1"; tofu_controller_deploy "$2" "$3"' _ "${LIB}" ./local-cluster/flux "${wanted}"
  ) > "${test_dir}/output" 2>&1 || status=$?
  return ${status}
}

function deploy_exists() {
  [ -f "${flux}/tofu-controller.yaml" ]
}

# The number of tofu-controller Kustomizations in the flux folder built as Flux builds a folder without a
# kustomization.yaml, with every manifest in it. Fails if it doesn't build, e.g. an object is in it twice
function built_tofu_controllers() {
  local build="${test_dir}/build"
  rm -rf "${build}"
  mkdir -p "${build}"
  cp "${flux}"/*.yaml "${build}/"
  (cd "${build}" && printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources:\n' \
    > kustomization.yaml && for f in *.yaml; do
      [ "${f}" == "kustomization.yaml" ] || echo "  - ${f}" >> kustomization.yaml
    done)
  "${REAL_KUBECTL}" kustomize "${build}" > "${test_dir}/built.yaml" || return 1
  kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" "${test_dir}/built.yaml" \
    >&2 || return 1
  yq ea '[select(.kind == "Kustomization" and .metadata.name == "tofu-controller")] | length' "${test_dir}/built.yaml"
}

# check_built <case> <expected tofu-controller Kustomizations>
function check_built() {
  local count
  if ! count="$(built_tofu_controllers)"; then
    fail "${1}: the flux folder doesn't build or validate"
    return
  fi
  [ "${count}" == "${2}" ] || fail "${1}: expected ${2} tofu-controller Kustomization(s), got ${count}"
}

echo "Test: wanted, e.g. an app with infra on a kind cluster without a target, writes tofu-controller.yaml"
if run_case true none false "" ""; then
  deploy_exists || fail "wanted: tofu-controller.yaml should be written"
  diff -q "${ROOT_DIR}/resources/tofu-controller-deploy.yaml" "${flux}/tofu-controller.yaml" >/dev/null ||
    fail "wanted: tofu-controller.yaml should be resources/tofu-controller-deploy.yaml rendered"
  [ ! -f "${test_dir}/kubectl.log" ] || fail "wanted: the cluster should not be queried"
  check_built "wanted" 1
else
  fail "wanted: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: wanted with --target, target-deploy.yaml has no tofu-controller Kustomization, it is left as it is"
if run_case true new false "" ""; then
  deploy_exists || fail "--target: tofu-controller.yaml should be written"
  diff -q "${test_dir}/target-deploy.yaml" "${flux}/target-deploy.yaml" >/dev/null ||
    fail "--target: target-deploy.yaml should not be changed"
  check_built "--target" 1
  for ks in eks-credentials eks-infra; do
    yq ea "select(.kind == \"Kustomization\" and .metadata.name == \"${ks}\") | .metadata.name" "${test_dir}/built.yaml" |
      grep -qx "${ks}" || fail "--target: expected the ${ks} Kustomization"
  done
else
  fail "--target: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: wanted, an earlier target-deploy.yaml's tofu-controller Kustomization is moved to tofu-controller.yaml"
if run_case true old false "" ""; then
  deploy_exists || fail "old target-deploy.yaml: tofu-controller.yaml should be written"
  [ "$(yq ea '[select(.metadata.name == "tofu-controller")] | length' "${flux}/target-deploy.yaml")" == "0" ] ||
    fail "old target-deploy.yaml: its tofu-controller Kustomization should be removed"
  [ "$(yq ea '[select(.kind == "Kustomization")] | length' "${flux}/target-deploy.yaml")" == "2" ] ||
    fail "old target-deploy.yaml: its other Kustomizations should be kept"
  grep -q "Moving the tofu-controller Kustomization" "${test_dir}/output" || fail "old target-deploy.yaml: expected a message"
  check_built "old target-deploy.yaml" 1
else
  fail "old target-deploy.yaml: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: not wanted, without tofu-controller.yaml, nothing changes and the cluster isn't queried"
if run_case false none false "" ""; then
  deploy_exists && fail "not wanted: tofu-controller.yaml should not be written"
  [ ! -f "${test_dir}/kubectl.log" ] || fail "not wanted: the cluster should not be queried"
  check_built "not wanted" 0
else
  fail "not wanted: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: not wanted, tofu-controller.yaml is removed from a cluster without the Terraform CRD"
if run_case false none true "kustomizations.kustomize.toolkit.fluxcd.io" ""; then
  deploy_exists && fail "no CRD: tofu-controller.yaml should be removed"
  grep -q "removing" "${test_dir}/output" || fail "no CRD: expected a message"
  check_built "no CRD" 0
else
  fail "no CRD: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: not wanted, tofu-controller.yaml is removed when the cluster has no Terraform objects"
if run_case false none true "${TF_CRD}" ""; then
  deploy_exists && fail "no Terraform objects: tofu-controller.yaml should be removed"
else
  fail "no Terraform objects: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: not wanted, tofu-controller.yaml is kept while the cluster has an app's Terraform objects"
if run_case false none true "${TF_CRD}" "newrelic"; then
  deploy_exists || fail "Terraform objects: tofu-controller.yaml should be kept"
  grep -q "WARNING: no --target or apps with infra" "${test_dir}/output" || fail "Terraform objects: expected a warning"
  grep -q "terraform.infra.contrib.fluxcd.io/newrelic" "${test_dir}/output" ||
    fail "Terraform objects: expected them listed"
  grep -q -- "-A" "${test_dir}/kubectl.log" || fail "Terraform objects: expected every namespace's to be listed"
  check_built "Terraform objects" 1
else
  fail "Terraform objects: tofu_controller_deploy failed"; cat "${test_dir}/output" >&2
fi

echo "Test: not wanted, setup.sh stops, keeping tofu-controller.yaml, when the cluster can't be reached"
if run_case false none true "" "" true; then
  fail "kubectl fails: tofu_controller_deploy should fail"
else
  deploy_exists || fail "kubectl fails: tofu-controller.yaml should be kept"
fi

# run_infra <apps file content, or - for no file>, prints apps_have_infra's output, fails as it does
function run_infra() {
  local apps="${test_dir}/apps.yaml"
  rm -f "${apps}"
  if [ "${1}" != "-" ]; then
    printf '%s\n' "${1}" > "${apps}"
  fi
  bash -c 'set -euo pipefail; source "$1"; apps_have_infra "$2"' _ "${LIB}" "${apps}"
}

APPS_HEAD='apiVersion: fluxcd.controlplane.io/v1
kind: ResourceSetInputProvider
metadata:
  name: apps
  namespace: flux-system
spec:
  type: Static
  defaultValues:
    apps:'

echo "Test: apps_have_infra"
[ "$(run_infra -)" == "false" ] || fail "apps_have_infra: no apps.yaml should be false"
[ "$(run_infra "${APPS_HEAD} []")" == "false" ] || fail "apps_have_infra: no apps should be false"
[ "$(run_infra "${APPS_HEAD}
      - name: voters
        namespace: voters
        config:
          password: \${VOTERS_PGPASSWORD}")" == "false" ] || fail "apps_have_infra: apps without infra should be false"
[ "$(run_infra "${APPS_HEAD}
      - name: voters
        namespace: voters
      - name: newrelic
        namespace: newrelic
        infra:
          path: newrelic/flux
          dependsOn:
            - tofu-controller")" == "true" ] || fail "apps_have_infra: an app with infra should be true"
if run_infra "${APPS_HEAD}
      - name: [broken" >/dev/null 2>&1; then
  fail "apps_have_infra: an apps.yaml yq can't read should fail"
fi

echo "Test: setup.sh runs tofu_controller_deploy after the target block, on clusters that aren't EKS"
SETUP="${ROOT_DIR}/bin/setup.sh"
# shellcheck disable=SC2016 # the patterns match setup.sh's text, not expansions
target_end="$(grep -n '^  remove_target_deploy "${target_path}/flux"$' "${SETUP}" | cut -d: -f1 || true)"
# shellcheck disable=SC2016
deploy_line="$(grep -n '^  tofu_controller_deploy "${target_path}/flux" "${tofu_controller}"$' "${SETUP}" | cut -d: -f1 || true)"
# shellcheck disable=SC2016
commit_line="$(grep -n '^commit_and_push "update cluster config" ${target_path}/flux$' "${SETUP}" | cut -d: -f1 || true)"
if [ -z "${target_end}" ] || [ -z "${deploy_line}" ] || [ -z "${commit_line}" ] || [ "${target_end}" -ge "${deploy_line}" ] ||
   [ "${deploy_line}" -ge "${commit_line}" ]; then
  fail "setup.sh: expected tofu_controller_deploy after remove_target_deploy and before the flux folder is committed"
fi
# shellcheck disable=SC2016
grep -q 'apps_have_infra "${target_path}/apps/inputs/apps.yaml"' "${SETUP}" ||
  fail "setup.sh: expected tofu-controller to be wanted when the cluster's apps.yaml has an app with infra"

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All tofu_controller_deploy and apps_have_infra tests passed"
