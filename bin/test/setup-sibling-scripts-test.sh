#!/usr/bin/env bash

# Tests that setup.sh runs the other mac-k8s scripts from its own bin folder, not whichever copy comes first on PATH,
# issue #212. An older mac-k8s bin on PATH otherwise runs old scripts that quietly write old Vault policies and secrets.
# - setup.sh is copied into a scratch bin folder, next to stub sibling scripts that log they ran. A folder first on
#   PATH holds stubs with the same names that log they ran from PATH. setup.sh runs with stub envs.sh and lib.sh, and
#   PATH holds only those stubs and a few harmless tools, every other command, e.g. kubectl, git, helm or a lib.sh
#   function, is logged and succeeds, so nothing outside the scratch folder is changed
# - every script in bin is checked for a sibling script run by its bare name
# usage: bin/test/setup-sibling-scripts-test.sh

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
BIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/setup-sibling-scripts-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

BASH_BIN="$(command -v bash)"
siblings=()
for script in "${BIN_DIR}"/*.sh; do
  name="$(basename "${script}")"
  case "${name}" in
    setup.sh|envs.sh|lib.sh) ;;
    *) siblings+=("${name}") ;;
  esac
done

# The scratch bin folder: setup.sh, stub envs.sh and lib.sh, and a stub for each sibling that logs "bin <name> <args>"
mkdir -p "${test_dir}/bin" "${test_dir}/path" "${test_dir}/tools" "${test_dir}/work/resources"
cp "${BIN_DIR}/setup.sh" "${test_dir}/bin/setup.sh"
for name in "${siblings[@]}"; do
  # The stubs expand $* and STUB_LOG when they run
  # shellcheck disable=SC2016
  printf '#!%s\necho "bin %s $*" >> "${STUB_LOG}"\n' "${BASH_BIN}" "${name}" > "${test_dir}/bin/${name}"
  # shellcheck disable=SC2016
  printf '#!%s\necho "path %s $*" >> "${STUB_LOG}"\n' "${BASH_BIN}" "${name}" > "${test_dir}/path/${name}"
  chmod +x "${test_dir}/bin/${name}" "${test_dir}/path/${name}"
done
cat > "${test_dir}/bin/envs.sh" <<'EOT'
export target_path=./local-cluster
export VAULT_INIT_FILE="${STUB_DIR}/vault-init.json"
export EXTERNAL_VAULT="${EXTERNAL_VAULT:-false}"
export GITHUB_TOKEN_GITOPS_READ=token
EOT
# Every command that isn't a stub or one of the tools below, including lib.sh's functions, is logged and succeeds
cat > "${test_dir}/bin/lib.sh" <<'EOT'
function command_not_found_handle() {
  echo "cmd $*" >> "${STUB_LOG}"
  return 0
}
EOT
# kubectl returns what setup.sh needs to carry on: a default storage class and a started vault-0
cat > "${test_dir}/path/kubectl" <<EOT
#!${BASH_BIN}
echo "cmd kubectl \$*" >> "\${STUB_LOG}"
case "\$*" in
  "get storageclass "*) echo standard ;;
  "get pod/vault-0 "*) echo '{"status":{"containerStatuses":[{"started":true}]}}' ;;
esac
exit 0
EOT
chmod +x "${test_dir}/path/kubectl"
echo '{"root_token":"root"}' > "${test_dir}/vault-init.json"
echo "CA" > "${test_dir}/work/resources/CA.cer"
echo "key" > "${test_dir}/work/resources/CA.key"
# setup.sh reads /tmp/flux-instance.yaml, which the stubbed cp doesn't write, an empty one is created if there's none
if [ ! -e /tmp/flux-instance.yaml ]; then
  : > /tmp/flux-instance.yaml
  trap 'rm -rf "${test_dir}" /tmp/flux-instance.yaml' EXIT
fi
# The tools setup.sh needs to really run, everything else is stubbed
for tool in bash cat jq mkdir dirname rm grep sed; do
  ln -s "$(command -v "${tool}")" "${test_dir}/tools/${tool}"
done

# run_case <name> <EXTERNAL_VAULT> <setup.sh args...>: runs setup.sh, the log is in ${test_dir}/<name>.log and its
# output in ${test_dir}/<name>.out
function run_case() {
  local name="${1}" external="${2}" status=0
  shift 2
  : > "${test_dir}/${name}.log"
  (cd "${test_dir}/work" && env -i HOME="${test_dir}" PATH="${test_dir}/path:${test_dir}/tools" \
    STUB_LOG="${test_dir}/${name}.log" STUB_DIR="${test_dir}" EXTERNAL_VAULT="${external}" \
    "${BASH_BIN}" "${test_dir}/bin/setup.sh" "$@" < /dev/null > "${test_dir}/${name}.out" 2>&1) || status=$?
  return ${status}
}

# check_case <name> <scripts that should run from setup.sh's bin...>
function check_case() {
  local name="${1}" script
  shift
  if grep -q '^path ' "${test_dir}/${name}.log"; then
    fail "${name}: setup.sh ran scripts from PATH rather than its own bin:"
    grep '^path ' "${test_dir}/${name}.log" | sed 's/^/  /' >&2
  fi
  for script in "$@"; do
    grep -q "^bin ${script}" "${test_dir}/${name}.log" || fail "${name}: setup.sh didn't run ${script} from its own bin"
  done
}

echo "Test: setup.sh --kind runs the in-cluster Vault scripts and deploy-apps.sh from its own bin, not PATH"
if run_case kind false --kind --no-wait; then
  check_case kind kind-cluster.sh vault-init.sh vault-unseal.sh vault-secrets-config.sh secrets.sh deploy-apps.sh
else
  fail "kind: setup.sh failed"; cat "${test_dir}/kind.out" >&2
fi

echo "Test: setup.sh with an external Vault runs its Vault scripts and deploy-apps.sh from its own bin, not PATH"
if run_case external true --no-wait; then
  check_case external external-vault-config.sh secrets.sh deploy-apps.sh
  grep -q '^bin vault-init.sh' "${test_dir}/external.log" && fail "external: vault-init.sh should not run"
else
  fail "external: setup.sh failed"; cat "${test_dir}/external.out" >&2
fi

# A bare name in command position: at the start of a line, or after if, !, then, else, do, $(, &&, ||, ; or |
echo "Test: no script in bin runs a sibling script by its bare name"
names="$(printf '%s\n' "${siblings[@]}" setup.sh | sed 's/\.sh$//; s/[.]/\\./g' | paste -sd'|' -)"
bare="$(grep -nE "(^[[:space:]]*((if|then|else|do|!)[[:space:]]+)*|(\\\$\(|&&|\|\||;|\|)[[:space:]]*)(${names})\.sh([[:space:]]|$|\))" \
  "${BIN_DIR}"/*.sh | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(#|echo |printf |fail )' || true)"
if [ -n "${bare}" ]; then
  fail "run sibling scripts as \"\${SCRIPT_DIR}/<script>.sh\", not by bare name:"
  # shellcheck disable=SC2001
  echo "${bare}" | sed 's/^/  /' >&2
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} test(s) failed" >&2
  exit 1
fi
echo "All tests passed"
