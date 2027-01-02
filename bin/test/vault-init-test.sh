#!/usr/bin/env bash

# Tests vault-init.sh with a stub vault: the init file, Vault's root token and unseal keys, is written only when
# vault operator init succeeds, and is never emptied when Vault is unreachable or already initialized
# Version: 1.0

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/../.." &>/dev/null && pwd)"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/vault-init-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# A scratch cluster repository, envs.sh needs a git top level folder with an .envrc
repo="${test_dir}/repo"
mkdir -p "${repo}/resources" "${test_dir}/stubs"
git -C "${repo}" init -q
: > "${repo}/.envrc"
init_file="${repo}/resources/.vault-init.json"

# The stub vault: status prints STUB_STATUS and exits STUB_STATUS_RC, operator init prints STUB_INIT and exits
# STUB_INIT_RC
cat > "${test_dir}/stubs/vault" <<'EOT'
#!/usr/bin/env bash
case "${1:-}" in
  status) echo "${STUB_STATUS:-}"; exit "${STUB_STATUS_RC:-0}" ;;
  operator) echo "${STUB_INIT:-}"; exit "${STUB_INIT_RC:-0}" ;;
esac
EOT
chmod +x "${test_dir}/stubs/vault"

function run_init() {
  ( cd "${repo}" && unset CLUSTER_ENV_DIR VAULT_INIT_FILE && PATH="${test_dir}/stubs:${PATH}" \
      "${ROOT_DIR}/bin/vault-init.sh" --tls-skip ) > "${test_dir}/out.log" 2>&1
}

keys='{"root_token":"old","unseal_keys_b64":["a","b","c"]}'
new_keys='{"root_token":"new","unseal_keys_b64":["d","e","f"]}'

# Vault unreachable: fails, the keys are kept
echo "${keys}" > "${init_file}"
if STUB_STATUS="" STUB_STATUS_RC=1 STUB_INIT_RC=1 run_init; then fail "unreachable: should fail"; fi
[ "$(cat "${init_file}")" == "${keys}" ] || fail "unreachable: init file changed"

# Status without an answer: fails, the keys are kept
if STUB_STATUS='{}' STUB_INIT="${new_keys}" run_init; then fail "no answer: should fail"; fi
[ "$(cat "${init_file}")" == "${keys}" ] || fail "no answer: init file changed"

# Already initialized, keys present: succeeds, the keys are kept
STUB_STATUS='{"initialized":true}' STUB_INIT="${new_keys}" run_init || fail "initialized: should succeed"
[ "$(cat "${init_file}")" == "${keys}" ] || fail "initialized: init file changed"

# Already initialized, keys lost: fails and says so
: > "${init_file}"
if STUB_STATUS='{"initialized":true}' run_init; then fail "keys lost: should fail"; fi
grep -q 'missing or empty' "${test_dir}/out.log" || fail "keys lost: no message"

# Uninitialised and sealed, vault status exits 2: initializes and writes the keys, readable by the owner only
rm -f "${init_file}"
STUB_STATUS='{"initialized":false}' STUB_STATUS_RC=2 STUB_INIT="${new_keys}" run_init || fail "init: should succeed"
[ "$(cat "${init_file}" 2>/dev/null)" == "${new_keys}" ] || fail "init: keys not written"
[ -n "$(find "${init_file}" -perm 600)" ] || fail "init: keys readable by others"

# Uninitialised but vault operator init fails: fails, a stale file is kept, no temporary file is left
echo "${keys}" > "${init_file}"
if STUB_STATUS='{"initialized":false}' STUB_STATUS_RC=2 STUB_INIT_RC=1 run_init; then fail "init fails: should fail"; fi
[ "$(cat "${init_file}")" == "${keys}" ] || fail "init fails: init file changed"
[ "$(find "${repo}/resources" -type f | wc -l | tr -d ' ')" == "1" ] || fail "init fails: temporary file left"

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "vault-init.sh tests passed"
