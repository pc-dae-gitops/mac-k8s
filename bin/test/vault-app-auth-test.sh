#!/usr/bin/env bash

# Tests the vault-app-auth Job, which writes the app namespaces' Vault policies and Kubernetes auth roles from the apps
# list, issue #145, against a Vault dev server:
# - builds the apps ResourceSet, local-cluster/resourcesets/apps.yaml, with the in-cluster Vault's cluster-config
#   settings substituted as Flux does, and checks its vault-app-auth objects with kubeconform and its Job's script
#   with shellcheck
# - writes the policies and roles with deploy-apps.sh and the root token, then with the Job's script and a token with
#   only the vault-app-auth policy, write_vault_app_auth_writer in bin/lib.sh, and checks the Job's script succeeds and
#   writes the same policies and roles, so a new namespace gets its role and policy without deploy-apps.sh
# - checks the vault-app-auth policy can't write anything else: other policies, the flux-system role or its own, roles
#   with other service accounts, namespaces, policies, settings or more than one item, or secrets
# - checks the ResourceSet renders no vault-app-auth objects for an external Vault, and fails for an external secret
#   path that could widen a policy
# Needs flux, yq and jq, installs flux-operator, vault, kubeconform and shellcheck with bin/ci-tools.sh.
# Usage: bin/test/vault-app-auth-test.sh

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." &>/dev/null && pwd)"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" flux-operator vault kubeconform shellcheck
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d "${TMPDIR:-/tmp}/vault-app-auth-test.XXXXXX")"
vault_pid=""
function cleanup() {
  if [[ -n "${vault_pid}" ]]; then
    kill "${vault_pid}" 2>/dev/null || true
  fi
  rm -rf "${work}"
}
trap cleanup EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

# The cluster-config settings the ResourceSet uses, as setup.sh writes them for the in-cluster Vault
in_cluster=(externalVault=false vaultStoreSuffix= vaultKvMount=secrets vaultSecretsPrefix= vaultAuthMount=kubernetes
  vaultCaConfigMap=local-ca vaultCaKey=CA.cer vaultServer=https://vault.vault.svc:8200 mirrorRegistry=
  imagePullSecretName= clusterType=k8s)

# build <inputs file> <output file> <cluster-config setting>..., substitutes the settings, as the apps Kustomization's
# postBuild does, then builds the ResourceSet
function build() {
  local inputs="${1}" output="${2}"
  shift 2
  env -i PATH="${PATH}" "$@" flux envsubst <"${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" >"${work}/resourceset.yaml" &&
    flux-operator build rset -f "${work}/resourceset.yaml" --inputs-from "${inputs}" >"${output}"
}

# The apps: two sharing a namespace, one with an external-only secret, an arc-runners release with targetReader
# enabled and one with it disabled, and an app with no secrets
cat >"${work}/inputs.yaml" <<'EOF'
- apps:
    - name: app1
      namespace: shared
      secrets:
        creds:
          user: ${STUB_USER}
        team/shared-token:
          external: true
        another/external:
          external: true
    - name: app2
      namespace: shared
    - name: claude-a
      namespace: claude-a
      releases:
        - name: claude
          chart: ./local-cluster/apps/arc-runners/chart
          values:
            targetReader:
              enabled: true
    - name: runners-b
      namespace: runners-b
      releases:
        - name: runners
          chart: ./local-cluster/apps/arc-runners/chart
          values:
            targetReader:
              enabled: false
    - name: plain
      namespace: plain
EOF
namespaces="shared claude-a runners-b plain"
# The apps.yaml deploy-apps.sh reads, the same apps
yq '{"spec": {"defaultValues": {"apps": .[0].apps}}}' "${work}/inputs.yaml" >"${work}/apps.yaml"

echo "Test: the ResourceSet renders the vault-app-auth objects for the in-cluster Vault"
if ! build "${work}/inputs.yaml" "${work}/build.yaml" "${in_cluster[@]}"; then
  fail "the ResourceSet didn't build"
  exit 1
fi
yq 'select(.metadata.namespace == "vault-app-auth" or (.kind == "Namespace" and .metadata.name == "vault-app-auth"))' \
  "${work}/build.yaml" >"${work}/vault-app-auth.yaml"
for object in Namespace/vault-app-auth ServiceAccount/vault-app-auth ConfigMap/local-ca ConfigMap/vault-app-auth Job/vault-app-auth; do
  OBJECT="${object}" yq -e 'select(.kind + "/" + .metadata.name == strenv(OBJECT))' "${work}/vault-app-auth.yaml" >/dev/null 2>&1 ||
    fail "the ResourceSet has no ${object} in vault-app-auth"
done
kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" "${work}/vault-app-auth.yaml" ||
  fail "kubeconform the vault-app-auth objects"
yq 'select(.kind == "Job") | .spec.template.spec.containers[0].command[2]' "${work}/vault-app-auth.yaml" >"${work}/job.sh"
shellcheck -s sh "${work}/job.sh" || fail "shellcheck the Job's script"
grep -q 'auth/kubernetes/login role=vault-app-auth' "${work}/job.sh" || fail "the Job's script doesn't log in as vault-app-auth"
# The ConfigMap's files, as the Job mounts them
mkdir -p "${work}/auth"
yq -o=json 'select(.kind == "ConfigMap" and .metadata.name == "vault-app-auth") | .data' "${work}/vault-app-auth.yaml" |
  jq -r 'keys[]' | while read -r key; do
    KEY="${key}" yq 'select(.kind == "ConfigMap" and .metadata.name == "vault-app-auth") | .data[strenv(KEY)]' \
      "${work}/vault-app-auth.yaml" >"${work}/auth/${key}"
  done
for ns in ${namespaces}; do
  [[ -f "${work}/auth/ns-${ns}.policy.hcl" && -f "${work}/auth/${ns}.role.json" ]] ||
    fail "the ConfigMap has no policy or role for ${ns}"
done

echo "Start a Vault dev server"
port="$(python3 -I -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
export VAULT_ADDR="http://127.0.0.1:${port}"
vault server -dev -dev-root-token-id=root -dev-listen-address="127.0.0.1:${port}" >"${work}/vault.log" 2>&1 &
vault_pid=$!
for _ in $(seq 1 30); do
  VAULT_TOKEN=root vault status >/dev/null 2>&1 && break
  sleep 1
done
export VAULT_TOKEN=root
vault auth enable kubernetes >/dev/null
vault write auth/kubernetes/config kubernetes_host=https://127.0.0.1:6443 >/dev/null
vault secrets enable -path=secrets kv-v2 >/dev/null

# The real lib.sh functions, with the in-cluster Vault's settings
# shellcheck source=/dev/null
source "${ROOT_DIR}/bin/lib.sh"
CLUSTER_TYPE=kind EXTERNAL_VAULT=false configure_vault_environment
write_vault_common_policies
write_vault_app_auth_writer

# snapshot <file>, each app namespace's policy and role, as Vault returns them
function snapshot() {
  local ns
  for ns in ${namespaces}; do
    echo "== ns-${ns}"
    vault policy read "ns-${ns}" 2>&1 || true
    echo "== role ${ns}"
    vault read -format=json "auth/kubernetes/role/${ns}" 2>&1 | jq -S '.data | {bound_service_account_names,
      bound_service_account_namespaces, token_policies, token_ttl}' 2>&1 || true
  done >"${1}"
}

echo "Test: deploy-apps.sh writes the policies and roles"
# deploy-apps.sh with stub envs.sh and the real lib.sh, whose cluster functions are stubbed, and the dev server's root
# token as the init file's
mkdir -p "${work}/deploy/bin" "${work}/deploy/cluster/apps/inputs"
cp "${ROOT_DIR}/bin/deploy-apps.sh" "${work}/deploy/bin/"
cp "${work}/apps.yaml" "${work}/deploy/cluster/apps/inputs/apps.yaml"
echo '{"root_token": "root"}' >"${work}/vault-init.json"
cat >"${work}/deploy/bin/envs.sh" <<EOF
export target_path="${work}/deploy/cluster" VAULT_INIT_FILE="${work}/vault-init.json" EXTERNAL_VAULT=false
EOF
{
  cat "${ROOT_DIR}/bin/lib.sh"
  cat <<'EOF'
function check_mgmt_branch() { :; }
function default_cluster_name() { echo test; }
function export_vault_cacert() { :; }
function combined_ca_certs() { :; }
function ensure_namespace() { :; }
function add_mirror_image_pull_secret() { :; }
function proxy_cert() { :; }
EOF
} >"${work}/deploy/bin/lib.sh"
if STUB_USER=test-user CLUSTER_TYPE=kind CLUSTER_NAME=test "${work}/deploy/bin/deploy-apps.sh" >"${work}/deploy.log" 2>&1; then
  snapshot "${work}/deploy-apps.txt"
else
  fail "deploy-apps.sh failed"
  cat "${work}/deploy.log" >&2
fi

echo "Test: the Job writes the same policies and roles with only the vault-app-auth policy"
# A clean slate, so the comparison only passes if the Job wrote them
for ns in ${namespaces}; do
  vault policy delete "ns-${ns}" >/dev/null
  vault delete "auth/kubernetes/role/${ns}" >/dev/null
done
writer_token="$(vault token create -policy=vault-app-auth -field=token)"
if VAULT_TOKEN="${writer_token}" VAULT_APP_AUTH_DIR="${work}/auth" sh "${work}/job.sh" >"${work}/job.log" 2>&1; then
  snapshot "${work}/job.txt"
  if ! diff -u "${work}/deploy-apps.txt" "${work}/job.txt" >&2; then
    fail "the Job's policies and roles differ from deploy-apps.sh's"
  fi
  for ns in ${namespaces}; do
    grep -q "^Wrote Vault role: ${ns}, " "${work}/job.log" || fail "the Job didn't say it wrote the ${ns} role"
  done
else
  fail "the Job's script failed"
  cat "${work}/job.log" >&2
fi
# What the namespaces got, so a change to it is a deliberate one
# section <first line> <last line>, the snapshot's lines between them
function section() {
  sed -n "/^${1}\$/,/^${2}\$/p" "${work}/job.txt"
}
shared="$(section "== ns-shared" "== role shared")"
for rule in 'path "secrets/data/github-repo-read-credentials"' 'path "secrets/data/apps/app1/\*"' \
    'path "secrets/data/apps/app2/\*"' 'path "secrets/data/team/shared-token"'; do
  grep -q "^${rule} {$" <<<"${shared}" || fail "the shared namespace's policy doesn't have ${rule}"
done
grep -q 'secrets/data/claude-agent-eks-kubeconfig' <<<"$(section "== ns-claude-a" "== role claude-a")" ||
  fail "claude-a's policy doesn't grant the targetReader kubeconfig"
if grep -q 'claude-agent' <<<"$(section "== ns-runners-b" "== role runners-b")"; then
  fail "runners-b's policy grants the targetReader secrets"
fi
grep -q '"arc-runner-sa"' <<<"$(section "== role runners-b" "== ns-plain")" || fail "runners-b's role isn't bound to arc-runner-sa"
if grep -q '"arc-runner-sa"' <<<"$(sed -n '/^== role plain$/,$p' "${work}/job.txt")"; then
  fail "plain's role is bound to arc-runner-sa"
fi

echo "Test: the vault-app-auth policy can't write anything else"
# denied <description> <vault argument>..., the JSON for a write is read from stdin
function denied() {
  local description="${1}"
  shift
  if VAULT_TOKEN="${writer_token}" vault "$@" >/dev/null 2>"${work}/denied.err"; then
    fail "the vault-app-auth policy allowed: ${description}"
  elif ! grep -q "permission denied\|403" "${work}/denied.err"; then
    fail "${description}: expected permission denied, got: $(cat "${work}/denied.err")"
  fi
}
# role <service accounts> <namespaces> <policies> [ttl]
function role() {
  jq -cn --arg a "${1}" --arg n "${2}" --arg p "${3}" --arg t "${4:-1h}" \
    '{bound_service_account_names: $a, bound_service_account_namespaces: $n, policies: $p, ttl: $t}'
}
denied "a second namespace" write auth/kubernetes/role/x - <<<"$(role vault-secrets x,kube-system ns-x)"
denied "every namespace" write auth/kubernetes/role/x - <<<"$(role vault-secrets '*' ns-x)"
denied "a namespace glob" write auth/kubernetes/role/x - <<<"$(role vault-secrets 'x*' ns-x)"
for ns in flux-system vault vault-app-auth external-secrets kube-system; do
  denied "a role bound to ${ns}" write auth/kubernetes/role/x - <<<"$(role vault-secrets "${ns}" ns-x)"
done
denied "a second policy" write auth/kubernetes/role/x - <<<"$(role vault-secrets x ns-x,admin)"
denied "a policy that isn't ns-*" write auth/kubernetes/role/x - <<<"$(role vault-secrets x namespace-common)"
denied "another service account" write auth/kubernetes/role/x - <<<"$(role default x ns-x)"
denied "a third service account" write auth/kubernetes/role/x - <<<"$(role vault-secrets,arc-runner-sa,default x ns-x)"
denied "a longer ttl" write auth/kubernetes/role/x - <<<"$(role vault-secrets x ns-x 768h)"
denied "policies as a list" write auth/kubernetes/role/x - \
  <<<'{"bound_service_account_names": "vault-secrets", "bound_service_account_namespaces": "x", "policies": ["ns-x", "admin"]}'
denied "token_policies" write auth/kubernetes/role/x - \
  <<<'{"bound_service_account_names": "vault-secrets", "bound_service_account_namespaces": "x", "policies": "ns-x", "token_policies": "admin"}'
denied "the flux-system role" write auth/kubernetes/role/flux-system - <<<"$(role vault-secrets x ns-x)"
denied "its own role" write auth/kubernetes/role/vault-app-auth - <<<"$(role vault-secrets x ns-x)"
denied "deleting a role" delete auth/kubernetes/role/shared
for policy in admin namespace-common flux-system vault-app-auth app-x; do
  denied "the ${policy} policy" policy write "${policy}" - <<<'path "*" { capabilities = ["read"] }'
done
denied "a secret" kv put -mount=secrets x a=b
denied "the auth method's config" write auth/kubernetes/config kubernetes_host=https://example.com

echo "Test: no vault-app-auth objects for an external Vault"
if build "${work}/inputs.yaml" "${work}/external.yaml" externalVault=true vaultStoreSuffix=-external vaultKvMount=kv \
    vaultSecretsPrefix=test/ vaultAuthMount=test vaultCaConfigMap=local-ca vaultCaKey=CA.cer; then
  ! grep -q "vault-app-auth" "${work}/external.yaml" || fail "the ResourceSet renders vault-app-auth objects for an external Vault"
else
  fail "the ResourceSet didn't build for an external Vault"
fi

echo "Test: an external secret path that could widen the policy fails the ResourceSet"
cat >"${work}/invalid.yaml" <<'EOF'
- apps:
    - name: bad
      namespace: bad
      secrets:
        'team/*':
          external: true
EOF
if build "${work}/invalid.yaml" "${work}/invalid-build.yaml" "${in_cluster[@]}" 2>"${work}/invalid.err"; then
  fail "the ResourceSet accepted the external secret team/*"
elif ! grep -q "external secret team/\* may only contain" "${work}/invalid.err"; then
  fail "the ResourceSet failed for team/*, but not with its own message: $(cat "${work}/invalid.err")"
fi

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All vault-app-auth tests passed"
