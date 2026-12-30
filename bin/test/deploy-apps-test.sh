#!/usr/bin/env bash

# Tests bin/deploy-apps.sh's handling of the apps list in apps.yaml: an empty list, apps: [], or a missing one says
# there are no apps to configure rather than exit silently, and a list of apps configures each and says how many.
# The script is copied into a test folder with stub envs.sh and lib.sh, which set the environment and stub the cluster
# functions, and a stub vault command, which logs its calls, so it runs without a cluster or Vault.
# An arc-runners release with targetReader enabled gets read access to the Claude agent's EKS credentials and
# kubeconfig in its app's Vault policy, and a key that isn't a plain path is rejected.
# A { pushed: true } secret is not written and its app's policy may create, update and read only its data and metadata,
# and a pushed or external secret name that isn't a plain path, or a secret that is both, is rejected.
# An app's deploy.preScript and deploy.postScript run before and after its corporate settings, secrets, policy and
# role, with the app's settings exported, a failing one stops the run, one that isn't a tracked, executable file in the
# cluster repository, or is given as an absolute or .. path, is rejected before any app is configured, and
# --skip-hooks skips them. realpath is stubbed to behave as macOS's BSD realpath, so a GNU only option fails the test.
# It runs check_checkouts_current, see check-checkouts-test.sh, before it writes anything, and stops when it fails,
# unless --allow-stale is given, and prints what each app's policy grants.
# usage: bin/test/deploy-apps-test.sh, needs yq and git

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
function print_scripts_commit() { :; }
function check_mgmt_branch() { :; }
# Fails, as for a stale checkout, when STUB_STALE is true, unless ALLOW_STALE is
function check_checkouts_current() {
  echo "check_checkouts_current ALLOW_STALE=${ALLOW_STALE:-}" >> "${STUB_LOG}"
  if [[ "${STUB_STALE:-}" == "true" && "${ALLOW_STALE:-}" != "true" ]]; then
    echo "The cluster repository is behind origin/main" >&2
    return 1
  fi
}
function default_cluster_name() { echo test; }
function configure_vault_environment() {
  export VAULT_KV_MOUNT=secret VAULT_SECRETS_PREFIX="" VAULT_AUTH_MOUNT=kubernetes VAULT_POLICY_PREFIX=""
}
function export_vault_cacert() { :; }
function combined_ca_certs() { echo "combined_ca_certs" >> "${STUB_LOG}"; }
function ensure_namespace() { echo "ensure_namespace $*" >> "${STUB_LOG}"; }
function add_mirror_image_pull_secret() { echo "add_mirror_image_pull_secret $*" >> "${STUB_LOG}"; }
function proxy_cert() { echo "proxy_cert $*" >> "${STUB_LOG}"; }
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

# realpath behaves as macOS's BSD realpath, whose only option is -q and which fails for a path that doesn't exist, so a
# GNU only option, e.g. -m, fails here as it does on a Mac
cat > "${test_dir}/stubs/realpath" <<'EOT'
#!/usr/bin/env bash
paths=()
for arg in "$@"; do
  case "${arg}" in
    -q|--) ;;
    -*) echo "realpath: illegal option -- ${arg#-}" >&2; echo "usage: realpath [-q] [path ...]" >&2; exit 1 ;;
    *) paths+=("${arg}") ;;
  esac
done
for path in "${paths[@]}"; do
  [[ -e "${path}" ]] || { echo "realpath: ${path}: No such file or directory" >&2; exit 1; }
done
exec env PATH="$(getconf PATH)" realpath -- "${paths[@]}"
EOT
chmod +x "${test_dir}/stubs/realpath"

# The cluster repository, deploy-apps.sh runs from its top level folder, as envs.sh makes it
git -C "${test_dir}/cluster" init -q

# run_case <apps.yaml content> [deploy-apps.sh argument...], the output is in ${test_dir}/output, the stubs' calls in ${test_dir}/calls.log
function run_case() {
  local status=0
  printf '%s\n' "${1}" > "${test_dir}/cluster/apps/inputs/apps.yaml"
  shift
  : > "${test_dir}/calls.log"
  (cd "${test_dir}/cluster" && PATH="${test_dir}/stubs:${PATH}" STUB_LOG="${test_dir}/calls.log" \
    STUB_TARGET_PATH="${test_dir}/cluster" "${test_dir}/bin/deploy-apps.sh" "$@") > "${test_dir}/output" 2>&1 || status=$?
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
  grep -qx "check_checkouts_current ALLOW_STALE=" "${test_dir}/calls.log" || fail "one app: the checkouts weren't checked"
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
  sed -n '/^vault policy write app-claude-a /,/^vault /p' "${test_dir}/calls.log" > "${test_dir}/policy-a"
  sed -n '/^vault policy write app-claude-b /,/^vault /p' "${test_dir}/calls.log" > "${test_dir}/policy-b"
  for key in claude-agent-aws-read claude-agent-eks-kubeconfig; do
    grep -q "^  path \"secret/data/${key}\" {$" "${test_dir}/policy-a" ||
      { fail "targetReader enabled: the policy doesn't grant ${key}"; cat "${test_dir}/calls.log" >&2; }
    ! grep -q "${key}" "${test_dir}/policy-b" || fail "targetReader disabled: the policy grants ${key}"
  done
  ! grep -q "^vault policy write app-claude-c " "${test_dir}/calls.log" || fail "targetReader: the invalid key's policy was written"
fi

echo "Test: a pushed secret isn't written, and its app's policy may write only its path"
if run_case "spec:
  defaultValues:
    apps:
      - name: grafana
        namespace: grafana
        secrets:
          claude-grafana-viewer-token: { pushed: true }
          grafana-admin:
            admin-user: admin
          apps/other/shared: { external: true }"; then
  ! grep -q "^Create Vault secret: .*claude-grafana-viewer-token\|^Warning: .*claude-grafana-viewer-token" "${test_dir}/output" ||
    fail "pushed: it should be neither written nor warned about"
  ! grep -q "^vault kv put .*claude-grafana-viewer-token" "${test_dir}/calls.log" || fail "pushed: it was written to Vault"
  grep -q "^vault kv put -mount=secret apps/grafana/grafana-admin -$" "${test_dir}/calls.log" ||
    fail "pushed: the app's other secret wasn't written"
  sed -n '/^vault policy write app-grafana /,/^vault /p' "${test_dir}/calls.log" | grep '^  ' > "${test_dir}/policy"
  cat > "${test_dir}/policy-want" <<'EOT'
  path "secret/data/apps/grafana/*" {
    capabilities = ["read"]
  }
  path "secret/data/apps/other/shared" {
    capabilities = ["read"]
  }
  path "secret/data/apps/grafana/claude-grafana-viewer-token" {
    capabilities = ["create", "update", "read"]
  }
  path "secret/metadata/apps/grafana/claude-grafana-viewer-token" {
    capabilities = ["create", "update", "read"]
  }
EOT
  diff -u "${test_dir}/policy-want" "${test_dir}/policy" >&2 || fail "pushed: the app's policy isn't as expected"
  sed -n '/^Vault policy app-grafana grants:$/,/^Create Vault role/p' "${test_dir}/output" | grep '^  ' > "${test_dir}/grants"
  cat > "${test_dir}/grants-want" <<'EOT'
  read secret/data/apps/grafana/*
  read secret/data/apps/other/shared
  create,update,read secret/data/apps/grafana/claude-grafana-viewer-token
  create,update,read secret/metadata/apps/grafana/claude-grafana-viewer-token
EOT
  diff -u "${test_dir}/grants-want" "${test_dir}/grants" >&2 || fail "pushed: the policy's grants aren't printed as expected"
else
  fail "pushed: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

for bad in 'bad*name' 'bad+name' '../other/x' 'a/../b' './x' 'bad"name' "bad'name"; do
  for marker in pushed external; do
    echo "Test: the ${marker} secret name ${bad} is rejected"
    if run_case "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1
        secrets:
          '${bad//\'/\'\'}': { ${marker}: true }"; then
      fail "${marker} ${bad}: deploy-apps.sh should fail"
    else
      grep -qF "${marker} secret ${bad} may only contain" "${test_dir}/output" ||
        { fail "${marker} ${bad}: expected the invalid name error"; cat "${test_dir}/output" >&2; }
      ! grep -q "^vault policy write " "${test_dir}/calls.log" || fail "${marker} ${bad}: a policy was written"
    fi
  done
done

echo "Test: a secret that is both external and pushed is rejected"
if run_case "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1
        secrets:
          both: { external: true, pushed: true }"; then
  fail "both markers: deploy-apps.sh should fail"
else
  grep -q "secret both can't be both external and pushed" "${test_dir}/output" ||
    { fail "both markers: expected the error"; cat "${test_dir}/output" >&2; }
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

# hook <path> [exit status], writes a tracked, executable hook that logs its call and the variables it gets
function hook() {
  mkdir -p "$(dirname "${test_dir}/cluster/${1}")"
  cat > "${test_dir}/cluster/${1}" <<EOT
#!/usr/bin/env bash
echo "hook ${1} pwd=\${PWD} app=\${appName} ns=\${nameSpace} type=\${CLUSTER_TYPE} cluster=\${CLUSTER_NAME} kv=\${VAULT_KV_MOUNT} prefix=\${VAULT_SECRETS_PREFIX} auth=\${VAULT_AUTH_MOUNT} policy=\${VAULT_POLICY_PREFIX}" >> "\${STUB_LOG}"
exit ${2:-0}
EOT
  chmod +x "${test_dir}/cluster/${1}"
  git -C "${test_dir}/cluster" add "${1}"
}
hook bin/apps/app1-pre.sh
hook bin/apps/app1-post.sh
hook bin/apps/fail.sh 3
hook bin/apps/not-executable.sh
chmod -x "${test_dir}/cluster/bin/apps/not-executable.sh"
printf '#!/usr/bin/env bash\n' > "${test_dir}/cluster/bin/apps/untracked.sh"
chmod +x "${test_dir}/cluster/bin/apps/untracked.sh"
ln -s /bin/true "${test_dir}/cluster/bin/apps/outside.sh"
git -C "${test_dir}/cluster" add bin/apps/outside.sh
cluster_dir="$(cd "${test_dir}/cluster" && pwd -P)"

# hooks_apps <preScript> <postScript>, an apps.yaml whose first app has the hooks and whose second app has none
function hooks_apps() {
  printf '%s\n' "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1
        deploy:
          preScript: ${1}
          postScript: ${2}
        secrets:
          creds:
            user: \${STUB_USER}
      - name: app2
        namespace: ns2"
}

echo "Test: an app's pre-deploy and post-deploy scripts run before and after it is configured"
if run_case "$(hooks_apps bin/apps/app1-pre.sh ./bin/apps/app1-post.sh)"; then
  grep -E '^(hook|ensure_namespace|vault kv put|vault policy write|vault write)' "${test_dir}/calls.log" |
    sed 's/ pwd=.*//; s/ -$//; s/^\(vault write auth\/kubernetes\/role\/ns[12]\) .*/\1/' > "${test_dir}/order"
  cat > "${test_dir}/order-want" <<'EOT'
hook bin/apps/app1-pre.sh
ensure_namespace ns1
vault kv put -mount=secret apps/app1/creds
vault policy write app-app1
vault write auth/kubernetes/role/ns1
hook bin/apps/app1-post.sh
ensure_namespace ns2
vault policy write app-app2
vault write auth/kubernetes/role/ns2
EOT
  diff -u "${test_dir}/order-want" "${test_dir}/order" >&2 || fail "hooks: the order isn't as expected"
  for name in app1-pre app1-post; do
    grep -q "^hook bin/apps/${name}.sh pwd=${cluster_dir} app=app1 ns=ns1 type=kind cluster=test kv=secret prefix= auth=kubernetes policy=$" \
      "${test_dir}/calls.log" || { fail "hooks: ${name} didn't get the app's variables"; cat "${test_dir}/calls.log" >&2; }
  done
  grep -Eq "^Run pre-deploy script for app1: bin/apps/app1-pre.sh, git blob [0-9a-f]{40}$" "${test_dir}/output" ||
    { fail "hooks: expected the pre-deploy message"; cat "${test_dir}/output" >&2; }
  grep -Eq "^Run post-deploy script for app1: ./bin/apps/app1-post.sh, git blob [0-9a-f]{40}$" "${test_dir}/output" ||
    fail "hooks: expected the post-deploy message"
  ! grep -q "test-user" "${test_dir}/output" || fail "hooks: the environment was printed"
else
  fail "hooks: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: --skip-hooks skips the pre-deploy and post-deploy scripts"
if run_case "$(hooks_apps bin/apps/fail.sh /etc/passwd)" --skip-hooks; then
  ! grep -q "^hook " "${test_dir}/calls.log" || fail "--skip-hooks: a hook ran"
  grep -q "^Skip pre-deploy script for app1: bin/apps/fail.sh, --skip-hooks$" "${test_dir}/output" ||
    fail "--skip-hooks: expected the skip message"
  grep -q "^Configured 2 app(s) from " "${test_dir}/output" || fail "--skip-hooks: the apps weren't configured"
else
  fail "--skip-hooks: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: a failing pre-deploy script stops the run"
if run_case "$(hooks_apps bin/apps/fail.sh bin/apps/app1-post.sh)"; then
  fail "failing hook: deploy-apps.sh should fail"
else
  grep -q "^ERROR: app1 pre-deploy script bin/apps/fail.sh failed$" "${test_dir}/output" ||
    { fail "failing hook: expected the error"; cat "${test_dir}/output" >&2; }
  ! grep -q "^ensure_namespace " "${test_dir}/calls.log" || fail "failing hook: the app was configured"
  ! grep -q "^hook bin/apps/app1-post.sh" "${test_dir}/calls.log" || fail "failing hook: the post-deploy script ran"
  ! grep -q "^Configured " "${test_dir}/output" || fail "failing hook: it reported the apps configured"
fi

echo "Test: a failing post-deploy script stops the run"
if run_case "$(hooks_apps bin/apps/app1-pre.sh bin/apps/fail.sh)"; then
  fail "failing post hook: deploy-apps.sh should fail"
else
  grep -q "^ERROR: app1 post-deploy script bin/apps/fail.sh failed$" "${test_dir}/output" ||
    { fail "failing post hook: expected the error"; cat "${test_dir}/output" >&2; }
  ! grep -q "^ensure_namespace ns2$" "${test_dir}/calls.log" || fail "failing post hook: the next app was configured"
fi

while IFS='|' read -r bad want; do
  echo "Test: the deploy script ${bad} is rejected"
  if run_case "$(hooks_apps bin/apps/app1-pre.sh "${bad}")"; then
    fail "hook ${bad}: deploy-apps.sh should fail"
  else
    grep -qF "ERROR: app1 deploy.postScript ${bad} ${want}" "${test_dir}/output" ||
      { fail "hook ${bad}: expected the error ${want}"; cat "${test_dir}/output" >&2; }
    ! grep -Eq "^(hook|ensure_namespace|vault) " "${test_dir}/calls.log" || fail "hook ${bad}: something ran"
  fi
done <<'EOT'
/etc/passwd|must be a path relative
bin/../bin/apps/app1-post.sh|must be a path relative
../outside.sh|must be a path relative
bin/apps/outside.sh|is outside the cluster repository
bin/apps/missing.sh|not found
bin/apps/untracked.sh|isn't tracked by git
bin/apps/not-executable.sh|isn't executable
EOT

for deploy in "deploy: bin/apps/app1-pre.sh" "deploy: { prescript: bin/apps/app1-pre.sh }" "deploy: { preScript: [bin/apps/app1-pre.sh] }"; do
  echo "Test: ${deploy} is rejected"
  if run_case "spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1
        ${deploy}"; then
    fail "${deploy}: deploy-apps.sh should fail"
  else
    grep -q "^ERROR: invalid deploy settings, .*: app1 deploy" "${test_dir}/output" ||
      { fail "${deploy}: expected the error"; cat "${test_dir}/output" >&2; }
    ! grep -Eq "^(hook|ensure_namespace|vault) " "${test_dir}/calls.log" || fail "${deploy}: something ran"
  fi
done

one_app="spec:
  defaultValues:
    apps:
      - name: app1
        namespace: ns1"
echo "Test: a stale checkout stops it before anything is written"
if STUB_STALE=true run_case "${one_app}"; then
  fail "stale: deploy-apps.sh should fail"
else
  grep -q "is behind origin/main" "${test_dir}/output" || { fail "stale: expected the error"; cat "${test_dir}/output" >&2; }
  ! grep -q "^vault \|^combined_ca_certs\|^ensure_namespace " "${test_dir}/calls.log" || fail "stale: something was written"
fi

echo "Test: --allow-stale configures the apps from a stale checkout"
if STUB_STALE=true run_case "${one_app}" --allow-stale; then
  grep -qx "check_checkouts_current ALLOW_STALE=true" "${test_dir}/calls.log" || fail "allow stale: ALLOW_STALE wasn't set"
  grep -q "^Configured 1 app(s) from " "${test_dir}/output" || fail "allow stale: app1 wasn't configured"
else
  fail "allow stale: deploy-apps.sh failed"; cat "${test_dir}/output" >&2
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All deploy-apps.sh tests passed"
