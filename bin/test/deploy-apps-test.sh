#!/usr/bin/env bash

# Tests bin/deploy-apps.sh's handling of the apps list in apps.yaml: an empty list, apps: [], or a missing one says
# there are no apps to configure rather than exit silently, and a list of apps configures each and says how many.
# The script is copied into a test folder with stub envs.sh and lib.sh, which set the environment and stub the cluster
# functions, and a stub vault command, which logs its calls, so it runs without a cluster or Vault.
# An arc-runners release with targetReader enabled gets read access to the Claude agent's EKS credentials and
# kubeconfig in its namespace's Vault policy, and a key that isn't a plain path is rejected. Apps sharing a namespace
# share its ns-<namespace> policy, which starts with the shared secrets, and its role has only that policy.
# bin/test/vault-app-auth-test.sh runs deploy-apps.sh against a Vault dev server.
# usage: bin/test/deploy-apps-test.sh, needs yq

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
DEPLOY_APPS="$(cd "${SCRIPT_DIR}/.." && pwd)/deploy-apps.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/deploy-apps-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

mkdir -p "${test_dir}/bin" "${test_dir}/stubs" "${test_dir}/cluster/apps/inputs"
cp "${DEPLOY_APPS}" "${test_dir}/bin/deploy-apps.sh"

cat > "${test_dir}/bin/envs.sh" <<'EOT'
export target_path="${STUB_TARGET_PATH}"
export EXTERNAL_VAULT=true VAULT_POLICY="" CLUSTER_TYPE=kind CLUSTER_NAME=test
EOT

# The lib.sh functions deploy-apps.sh calls, each logs its call
cat > "${test_dir}/bin/lib.sh" <<'EOT'
function check_mgmt_branch() { :; }
function default_cluster_name() { echo test; }
function configure_vault_environment() {
  export VAULT_KV_MOUNT=secret VAULT_SECRETS_PREFIX="" VAULT_AUTH_MOUNT=kubernetes VAULT_POLICY_PREFIX=""
}
function export_vault_cacert() { :; }
function combined_ca_certs() { echo "combined_ca_certs" >> "${STUB_LOG}"; }
function ensure_namespace() { echo "ensure_namespace $*" >> "${STUB_LOG}"; }
function add_mirror_image_pull_secret() { echo "add_mirror_image_pull_secret $*" >> "${STUB_LOG}"; }
function proxy_cert() { echo "proxy_cert $*" >> "${STUB_LOG}"; }
function vault_namespace_common_policy() { echo 'path "secret/data/common" {}'; }
EOT

cat > "${test_dir}/stubs/vault" <<'EOT'
#!/usr/bin/env bash
echo "vault $*" >> "${STUB_LOG}"
# The policy, from stdin
if [[ "$1 $2" == "policy write" ]]; then
  sed 's/^/  /' >> "${STUB_LOG}"
fi
EOT
chmod +x "${test_dir}/stubs/vault"

# run_case <apps.yaml content>, the output is in ${test_dir}/output, the stubs' calls in ${test_dir}/calls.log
function run_case() {
  local status=0
  printf '%s\n' "${1}" > "${test_dir}/cluster/apps/inputs/apps.yaml"
  : > "${test_dir}/calls.log"
  PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/calls.log" STUB_TARGET_PATH="${test_dir}/cluster" \
    "${test_dir}/bin/deploy-apps.sh" > "${test_dir}/output" 2>&1 || status=$?
  return ${status}
}

function no_app_configured() {
  ! grep -q "Configure Vault for" "${test_dir}/output" && ! grep -q "^vault " "${test_dir}/calls.log" &&
    ! grep -q "^ensure_namespace " "${test_dir}/calls.log"
}

for apps in "[]" "" "missing"; do
  if [[ "${apps}" == "missing" ]]; then
    content="spec:
  defaultValues: {}"
  else
    content="spec:
  defaultValues:
    apps: ${apps}"
  fi
  echo "Test: apps list ${apps:-null} says there are no apps to configure"
  if run_case "${content}"; then
    grep -q "^No apps to configure, .*apps.yaml has an empty apps list$" "${test_dir}/output" ||
      { fail "apps ${apps:-null}: expected the no apps message"; cat "${test_dir}/output" >&2; }
    no_app_configured || fail "apps ${apps:-null}: nothing should be configured"
    grep -q "^combined_ca_certs$" "${test_dir}/calls.log" || fail "apps ${apps:-null}: the custom-ca ConfigMap should be made"
  else
    fail "apps ${apps:-null}: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
  fi
done

echo "Test: one app is configured"
# The app's secret value is taken from this variable
export STUB_USER=test-user
if run_case "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1
        secrets:
          creds:
            user: \${STUB_USER}"; then
  grep -q "^Configure Vault for: app1, in namespace: ns1$" "${test_dir}/output" || fail "one app: app1 wasn't configured"
  grep -q "^Configured 1 app(s) from .*apps.yaml$" "${test_dir}/output" || fail "one app: expected the count"
  grep -q "^ensure_namespace ns1$" "${test_dir}/calls.log" || fail "one app: ns1 wasn't ensured"
  grep -q "^vault kv put -mount=secret apps/app1/creds -$" "${test_dir}/calls.log" || fail "one app: the secret wasn't written"
  grep -q "^vault write auth/kubernetes/role/ns1 " "${test_dir}/calls.log" || fail "one app: the role wasn't written"
else
  fail "one app: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi
echo "Test: two apps in two namespaces are configured"
if run_case "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1
      - name: app2
        namespace: ns2"; then
  grep -q "^Configure Vault for: app1, in namespace: ns1$" "${test_dir}/output" || fail "two apps: app1 wasn't configured"
  grep -q "^Configure Vault for: app2, in namespace: ns2$" "${test_dir}/output" || fail "two apps: app2 wasn't configured"
  grep -q "^Configured 2 app(s) from .*apps.yaml$" "${test_dir}/output" || fail "two apps: expected the count"
else
  fail "two apps: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: apps sharing a namespace share its policy and role"
if run_case "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: shared
      - name: app2
        namespace: shared"; then
  sed -n '/^vault policy write ns-shared /,/^vault write /p' "${test_dir}/calls.log" | tail -n +2 > "${test_dir}/policy-shared"
  for rule in 'path "secret/data/common" {}' 'path "secret/data/apps/app1/\*" {' 'path "secret/data/apps/app2/\*" {'; do
    grep -q "^  ${rule}$" "${test_dir}/policy-shared" ||
      { fail "shared namespace: the policy doesn't have ${rule}"; cat "${test_dir}/calls.log" >&2; }
  done
  grep -q "^vault write auth/kubernetes/role/shared bound_service_account_names=vault-secrets bound_service_account_namespaces=shared policies=ns-shared ttl=1h$" \
    "${test_dir}/calls.log" || { fail "shared namespace: the role should have only the ns-shared policy"; cat "${test_dir}/calls.log" >&2; }
else
  fail "shared namespace: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: an arc-runners release with targetReader enabled can read the Claude agent's EKS credentials and kubeconfig"
if run_case "spec:
  defaultValues:
    apps:
      - name: claude-a
        namespace: claude-a
        releases:
          - name: claude
            chart: ./local-cluster/apps/arc-runners/chart
            values:
              targetReader:
                enabled: true
      - name: claude-b
        namespace: claude-b
        releases:
          - name: claude
            chart: ./local-cluster/apps/arc-runners/chart
            values:
              targetReader:
                enabled: false
      - name: claude-c
        namespace: claude-c
        releases:
          - name: claude
            chart: ./local-cluster/apps/arc-runners/chart
            values:
              targetReader:
                enabled: true
                awsSecretKey: bad*key"; then
  fail "targetReader: deploy-apps.sh should fail for a key with a glob"
else
  grep -q "targetReader secret key bad\*key may only contain" "${test_dir}/output" ||
    { fail "targetReader: expected the invalid key error"; cat "${test_dir}/output" >&2; }
  sed -n '/^vault policy write ns-claude-a /,/^vault /p' "${test_dir}/calls.log" > "${test_dir}/policy-a"
  sed -n '/^vault policy write ns-claude-b /,/^vault /p' "${test_dir}/calls.log" > "${test_dir}/policy-b"
  for key in claude-agent-aws-read claude-agent-eks-kubeconfig; do
    grep -q "^  path \"secret/data/${key}\" {$" "${test_dir}/policy-a" ||
      { fail "targetReader enabled: the policy doesn't grant ${key}"; cat "${test_dir}/calls.log" >&2; }
    ! grep -q "${key}" "${test_dir}/policy-b" || fail "targetReader disabled: the policy grants ${key}"
  done
  ! grep -q "^vault policy write ns-claude-c " "${test_dir}/calls.log" || fail "targetReader: the invalid key's policy was written"
fi

echo "Test: a failure configuring an app fails the script and doesn't report the apps configured"
if run_case "spec:
  defaultValues:
    apps:
      - name: Bad_Name
        namespace: ns1"; then
  fail "invalid name: deploy-apps.sh should fail"
else
  grep -q "is not a valid Kubernetes name" "${test_dir}/output" || fail "invalid name: expected the error"
  ! grep -q "^Configured " "${test_dir}/output" || fail "invalid name: it shouldn't report the apps configured"
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All deploy-apps.sh tests passed"
