#!/usr/bin/env bash

# Tests bin/deploy-apps.sh's Vault policies against a Vault dev server, at the version the kind cluster runs, installed
# by bin/ci-tools.sh. The script is copied into a test folder with stub envs.sh and lib.sh, as in deploy-apps-test.sh,
# but runs the real vault command, as for an external Vault, with the caller's VAULT_ADDR and VAULT_TOKEN.
# An app with a { pushed: true } secret:
# - deploy-apps.sh writes nothing at the pushed path, and writes the app's other secrets
# - a token with the app's policy can push the secret as External Secrets' Vault provider, v0.12.1, does for KV v2: the
#   first push writes the metadata, with managed-by, then the data, a later push reads the data and metadata first
# - it can't write a sibling path, another app's path or the app's other secrets, delete the secret or its metadata,
#   or destroy its versions
# - it can still read the app's own secrets and its external secret, and nothing else
# usage: bin/test/deploy-apps-vault-test.sh, needs yq, python3 and curl

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"

"${ROOT_DIR}/bin/ci-tools.sh" vault
PATH="${HOME}/.local/bin:${PATH}"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/deploy-apps-vault-test.XXXXXX")"
vault_pid=""
function cleanup() {
  if [[ -n "${vault_pid}" ]]; then
    kill "${vault_pid}" 2>/dev/null || true
  fi
  rm -rf "${test_dir}"
}
trap cleanup EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
export VAULT_ADDR="http://127.0.0.1:${port}"
root_token="root-$(python3 -c 'import secrets; print(secrets.token_hex(8))')"
vault server -dev -dev-root-token-id="${root_token}" -dev-listen-address="127.0.0.1:${port}" \
  > "${test_dir}/vault.log" 2>&1 &
vault_pid=$!
export VAULT_TOKEN="${root_token}"
for _ in $(seq 1 50); do
  vault status >/dev/null 2>&1 && break
  sleep 0.2
done
vault status >/dev/null || { cat "${test_dir}/vault.log" >&2; echo "FAIL: the Vault dev server didn't start" >&2; exit 1; }
vault auth enable kubernetes >/dev/null

mkdir -p "${test_dir}/bin" "${test_dir}/cluster/apps/inputs"
cp "${ROOT_DIR}/bin/deploy-apps.sh" "${test_dir}/bin/deploy-apps.sh"
cat > "${test_dir}/bin/envs.sh" <<'EOT'
export target_path="${STUB_TARGET_PATH}"
export EXTERNAL_VAULT=true VAULT_POLICY="" CLUSTER_TYPE=kind CLUSTER_NAME=test
EOT
cat > "${test_dir}/bin/lib.sh" <<'EOT'
function print_scripts_commit() { :; }
function check_mgmt_branch() { :; }
function check_checkouts_current() { :; }
function default_cluster_name() { echo test; }
function configure_vault_environment() {
  export VAULT_KV_MOUNT=secret VAULT_SECRETS_PREFIX="" VAULT_AUTH_MOUNT=kubernetes VAULT_POLICY_PREFIX=""
}
function export_vault_cacert() { :; }
function combined_ca_certs() { :; }
function ensure_namespace() { :; }
function add_mirror_image_pull_secret() { :; }
function proxy_cert() { :; }
EOT
cat > "${test_dir}/cluster/apps/inputs/apps.yaml" <<'EOT'
spec:
  defaultValues:
    apps:
      - name: grafana
        namespace: grafana
        secrets:
          claude-grafana-viewer-token: { pushed: true }
          grafana-admin:
            admin-user: admin
          apps/shared/external: { external: true }
      - name: other
        namespace: other
        secrets:
          creds:
            user: other
EOT
vault kv put -mount=secret apps/shared/external value=shared >/dev/null
vault kv put -mount=secret apps/shared/unrelated value=unrelated >/dev/null

echo "Test: deploy-apps.sh configures the apps"
if STUB_TARGET_PATH="${test_dir}/cluster" "${test_dir}/bin/deploy-apps.sh" > "${test_dir}/output" 2>&1; then
  vault kv get -mount=secret apps/grafana/grafana-admin >/dev/null 2>&1 || fail "deploy-apps.sh didn't write grafana-admin"
  ! vault kv get -mount=secret apps/grafana/claude-grafana-viewer-token >/dev/null 2>&1 ||
    fail "deploy-apps.sh wrote the pushed secret"
else
  fail "deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

# A token with the grafana app's policy, as the grafana namespace's vault-secrets service account gets from its role
app_token="$(vault token create -policy=app-grafana -field=token)"

# as_app <description> <expect: allowed|denied|missing> <vault arguments>...
function as_app() {
  local description="${1}" expect="${2}" status=0
  shift 2
  VAULT_TOKEN="${app_token}" vault "$@" > "${test_dir}/as-app" 2>&1 || status=$?
  if [[ "${expect}" == "allowed" && "${status}" -ne 0 ]]; then
    fail "${description}: expected it to be allowed"; cat "${test_dir}/as-app" >&2
  elif [[ "${expect}" == "missing" ]] && ! grep -q "^No value found at " "${test_dir}/as-app"; then
    fail "${description}: expected no value found"; cat "${test_dir}/as-app" >&2
  elif [[ "${expect}" == "denied" ]]; then
    if [[ "${status}" -eq 0 ]]; then
      fail "${description}: expected it to be denied"
    elif ! grep -q "permission denied" "${test_dir}/as-app"; then
      fail "${description}: expected permission denied"; cat "${test_dir}/as-app" >&2
    fi
  fi
}

pushed="secret/data/apps/grafana/claude-grafana-viewer-token"
pushed_meta="secret/metadata/apps/grafana/claude-grafana-viewer-token"
echo '{"custom_metadata": {"managed-by": "external-secrets"}}' > "${test_dir}/metadata.json"

echo "Test: the app pushes its secret as External Secrets does"
# The first push: the secret doesn't exist yet, so it writes the metadata, then the data
# Vault says it's missing, 404, not denied, 403, External Secrets then treats it as a new secret
as_app "read the missing secret" missing read "${pushed}"
as_app "write the metadata" allowed write "${pushed_meta}" @"${test_dir}/metadata.json"
echo '{"data": {"token": "first"}}' > "${test_dir}/data.json"
as_app "write the secret" allowed write "${pushed}" @"${test_dir}/data.json"
# A later push: reads the data and the metadata's managed-by, then writes both
as_app "read the secret" allowed read "${pushed}"
as_app "read the metadata" allowed read "${pushed_meta}"
as_app "update the metadata" allowed write "${pushed_meta}" @"${test_dir}/metadata.json"
echo '{"data": {"token": "second"}}' > "${test_dir}/data.json"
as_app "update the secret" allowed write "${pushed}" @"${test_dir}/data.json"
[[ "$(vault kv get -mount=secret -field=token apps/grafana/claude-grafana-viewer-token)" == "second" ]] ||
  fail "the pushed secret doesn't have the pushed value"
[[ "$(vault kv metadata get -mount=secret -format=json apps/grafana/claude-grafana-viewer-token |
  python3 -c 'import json, sys; print(json.load(sys.stdin)["data"]["custom_metadata"]["managed-by"])')" == "external-secrets" ]] ||
  fail "the pushed secret's metadata doesn't have managed-by"

echo "Test: the app can't write or delete anything else"
as_app "write a sibling path" denied write secret/data/apps/grafana/claude-grafana-viewer-token-2 @"${test_dir}/data.json"
as_app "write a sibling path's metadata" denied write secret/metadata/apps/grafana/other @"${test_dir}/metadata.json"
as_app "write the app's other secret" denied write secret/data/apps/grafana/grafana-admin @"${test_dir}/data.json"
as_app "write a sub path" denied write secret/data/apps/grafana/claude-grafana-viewer-token/x @"${test_dir}/data.json"
as_app "write another app's path" denied write secret/data/apps/other/creds @"${test_dir}/data.json"
as_app "write the external secret" denied write secret/data/apps/shared/external @"${test_dir}/data.json"
as_app "delete the secret" denied delete "${pushed}"
as_app "delete the metadata" denied delete "${pushed_meta}"
as_app "delete versions" denied write secret/delete/apps/grafana/claude-grafana-viewer-token versions=1
as_app "destroy versions" denied write secret/destroy/apps/grafana/claude-grafana-viewer-token versions=1

echo "Test: the app reads what it read before, and nothing else"
as_app "read the app's secret" allowed read secret/data/apps/grafana/grafana-admin
as_app "read the external secret" allowed read secret/data/apps/shared/external
as_app "read an unrelated secret" denied read secret/data/apps/shared/unrelated
as_app "read another app's secret" denied read secret/data/apps/other/creds

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All deploy-apps.sh Vault policy tests passed"
