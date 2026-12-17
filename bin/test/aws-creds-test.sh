#!/usr/bin/env bash

# Tests bin/aws-creds.sh's Claude agent part, issue #81: once the read-only role exists, it assumes it and writes its
# credentials to Vault at <prefix>claude-agent-aws-read, without printing them, writes the EKS cluster's kubeconfig,
# which has no credentials, from the eks-outputs secret, at <prefix>claude-agent-eks-kubeconfig, only when it changes,
# and refreshes the agents' ExternalSecrets. Before the role exists it writes neither, and a failure to check the role
# fails the script. The script is copied into a test folder with stub envs.sh and lib.sh, and stub aws, vault and
# kubectl commands, which log their calls, so it runs without AWS, a cluster or Vault.
# usage: bin/test/aws-creds-test.sh, needs jq and yq

set -euo pipefail

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
AWS_CREDS="$(cd "${SCRIPT_DIR}/.." && pwd)/aws-creds.sh"

test_dir="$(mktemp -d "${TMPDIR:-/tmp}/aws-creds-test.XXXXXX")"
trap 'rm -rf "${test_dir}"' EXIT

failures=0
function fail() {
  echo "FAIL: ${1}" >&2
  failures=$((failures + 1))
}

mkdir -p "${test_dir}/bin" "${test_dir}/stubs" "${test_dir}/vault"
cp "${AWS_CREDS}" "${test_dir}/bin/aws-creds.sh"
echo ': # the settings are in the test' > "${test_dir}/bin/envs.sh"
cat > "${test_dir}/bin/lib.sh" <<'EOT'
function eks_target_env() {
  export AWS_REGION=eu-west-1 EKS_CLUSTER_NAME=voters EKS_CLAUDE_AGENT_ROLE=voters-claude-agent-read
}
function aws_creds_file() { echo "${STUB_DIR}/aws.sh"; }
function load_aws_creds() { source "${STUB_DIR}/aws.sh"; }
function default_cluster_name() { echo test; }
function configure_vault_environment() { export VAULT_KV_MOUNT=secrets VAULT_SECRETS_PREFIX=clusters/test/; }
function export_vault_cacert() { :; }
EOT
cat > "${test_dir}/aws.sh" <<'EOT'
export AWS_ACCESS_KEY_ID=AKIASTUBCREATOR AWS_SECRET_ACCESS_KEY=stub-creator-secret
EOT

cat > "${test_dir}/stubs/aws" <<'EOT'
#!/usr/bin/env bash
echo "aws $*" >> "${STUB_DIR}/log"
case "$*" in
  "sts get-caller-identity"*) echo arn:aws:sts::123456789012:assumed-role/AWSReservedSSO_Admin/me ;;
  "iam get-role"*)
    case "${STUB_ROLE}" in
      exists) echo arn:aws:iam::123456789012:role/voters-claude-agent-read ;;
      missing) echo "An error occurred (NoSuchEntity) when calling the GetRole operation" >&2; exit 254 ;;
      *) echo "An error occurred (ExpiredToken) when calling the GetRole operation" >&2; exit 254 ;;
    esac ;;
  "sts assume-role"*)
    echo '{"Credentials": {"AccessKeyId": "AKIASTUBAGENT", "SecretAccessKey": "stub-agent-secret",
           "SessionToken": "stub-agent-token", "Expiration": "2026-12-17T16:00:00+00:00"}}' ;;
  *) exit 1 ;;
esac
EOT
# kv put saves the JSON from stdin as <path>.json, kv get -field reads it
cat > "${test_dir}/stubs/vault" <<'EOT'
#!/usr/bin/env bash
echo "vault $*" >> "${STUB_DIR}/log"
path="${*: -1}"
case "$1 $2" in
  "kv put") path="${*: -2:1}"; cat > "${STUB_DIR}/vault/$(echo "${path}" | tr / _).json" ;;
  "kv get")
    field="$(sed -n 's/.*-field=\([^ ]*\).*/\1/p' <<< "$*")"
    file="${STUB_DIR}/vault/$(echo "${path}" | tr / _).json"
    [[ -f "${file}" ]] || exit 2
    jq -r --arg f "${field}" '.[$f]' "${file}" ;;
esac
EOT
cat > "${test_dir}/stubs/kubectl" <<'EOT'
#!/usr/bin/env bash
echo "kubectl $*" >> "${STUB_DIR}/log"
case "$*" in
  "get secret eks-outputs -n flux-system -o json")
    [[ -n "${STUB_OUTPUTS:-}" ]] || exit 1
    jq -n --arg endpoint "${STUB_OUTPUTS}" '{data: {cluster_name: ("voters" | @base64), region: ("eu-west-1" | @base64),
      cluster_endpoint: ($endpoint | @base64), cluster_certificate_authority_data: ("Q0EK" | @base64)}}' ;;
  "get externalsecrets.external-secrets.io -A -l app.kubernetes.io/component=claude-agent-target"*)
    echo "claude-voters/claude-target" ;;
  "annotate "*) ;;
  *) exit 1 ;;
esac
EOT
chmod +x "${test_dir}/stubs/"*

# run_case <role: exists, missing or error> [<eks endpoint>], the output is in ${test_dir}/output
function run_case() {
  local status=0
  : > "${test_dir}/log"
  PATH="${test_dir}/stubs:${PATH}" STUB_DIR="${test_dir}" STUB_ROLE="$1" STUB_OUTPUTS="${2:-}" \
    "${test_dir}/bin/aws-creds.sh" > "${test_dir}/output" 2>&1 || status=$?
  return ${status}
}
agent_creds="${test_dir}/vault/clusters_test_claude-agent-aws-read.json"
agent_kubeconfig="${test_dir}/vault/clusters_test_claude-agent-eks-kubeconfig.json"

echo "Test: before the role exists, nothing is written for the agent"
if run_case missing; then
  grep -q "doesn't exist yet, not writing its credentials" "${test_dir}/output" || fail "no role: expected the message"
  [[ ! -e "${agent_creds}" && ! -e "${agent_kubeconfig}" ]] || fail "no role: the agent's secrets were written"
  [[ -e "${test_dir}/vault/clusters_test_aws-credentials.json" ]] || fail "no role: the aws-credentials weren't written"
else
  fail "no role: aws-creds.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: a failure to check the role fails the script"
if run_case error; then
  fail "role check error: aws-creds.sh should fail"
else
  grep -q "Can't check the Claude agent's read-only role" "${test_dir}/output" || fail "role check error: expected the error"
fi

echo "Test: the role exists but the cluster doesn't, the credentials are written, not the kubeconfig"
if run_case exists; then
  jq -e '. == {AWS_ACCESS_KEY_ID: "AKIASTUBAGENT", AWS_SECRET_ACCESS_KEY: "stub-agent-secret",
    AWS_SESSION_TOKEN: "stub-agent-token", AWS_REGION: "eu-west-1", expiration: "2026-12-17T16:00:00+00:00",
    role_arn: "arn:aws:iam::123456789012:role/voters-claude-agent-read"}' "${agent_creds}" >/dev/null ||
    fail "role: the agent's credentials in Vault are wrong: $(cat "${agent_creds}")"
  grep -q "^aws sts assume-role --role-arn arn:aws:iam::123456789012:role/voters-claude-agent-read --role-session-name claude-agent --duration-seconds 3600 " "${test_dir}/log" ||
    fail "role: it didn't assume the role for an hour"
  [[ ! -e "${agent_kubeconfig}" ]] || fail "role: a kubeconfig was written without eks-outputs"
  grep -q "eks-outputs secret doesn't exist yet" "${test_dir}/output" || fail "role: expected the no eks-outputs message"
  ! grep -q "stub-agent-secret\|stub-agent-token\|AKIASTUBAGENT" "${test_dir}/output" || fail "role: the output has the credentials"
else
  fail "role: aws-creds.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: with the cluster, the kubeconfig is written, without credentials, and the ExternalSecrets refreshed"
if run_case exists https://ABC.gr7.eu-west-1.eks.amazonaws.com; then
  kubeconfig="$(jq -r .kubeconfig "${agent_kubeconfig}")"
  [[ "$(yq '.clusters[0].cluster.server + " " + .clusters[0].cluster."certificate-authority-data" + " " + ."current-context"' <<< "${kubeconfig}")" == \
     "https://ABC.gr7.eu-west-1.eks.amazonaws.com Q0EK voters" ]] || fail "kubeconfig: the cluster is wrong: ${kubeconfig}"
  [[ "$(yq '.users[0].user.exec | .command + " " + (.args | join(" "))' <<< "${kubeconfig}")" == \
     "aws eks get-token --cluster-name voters --region eu-west-1 --output json" ]] || fail "kubeconfig: the user doesn't run aws eks get-token: ${kubeconfig}"
  [[ "$(yq '[.users[0].user | keys | .[] | select(. != "exec")] | length' <<< "${kubeconfig}")" == "0" ]] ||
    fail "kubeconfig: the user has credentials"
  grep -q "^kubectl annotate externalsecrets.external-secrets.io -n claude-voters claude-target --overwrite force-sync=" "${test_dir}/log" ||
    fail "kubeconfig: the agent's ExternalSecret wasn't refreshed"
else
  fail "kubeconfig: aws-creds.sh failed"; cat "${test_dir}/output" >&2
fi

echo "Test: an unchanged kubeconfig isn't written again, a changed one is"
run_case exists https://ABC.gr7.eu-west-1.eks.amazonaws.com || fail "unchanged: aws-creds.sh failed"
! grep -q "^vault kv put .*claude-agent-eks-kubeconfig" "${test_dir}/log" || fail "unchanged: the kubeconfig was written again"
run_case exists https://DEF.gr7.eu-west-1.eks.amazonaws.com || fail "changed: aws-creds.sh failed"
grep -q "^vault kv put .*claude-agent-eks-kubeconfig" "${test_dir}/log" || fail "changed: the kubeconfig wasn't written"
[[ "$(jq -r .kubeconfig "${agent_kubeconfig}" | yq '.clusters[0].cluster.server')" == "https://DEF.gr7.eu-west-1.eks.amazonaws.com" ]] ||
  fail "changed: the kubeconfig has the old endpoint"

if [ "${failures}" -gt 0 ]; then
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "All aws-creds.sh tests passed"
