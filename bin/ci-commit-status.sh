#!/usr/bin/env bash

# Checks Flux's github commit status Providers' credentials, see local-cluster/bases/flux/alerts.yaml:
# - builds the Providers and their ExternalSecrets, in local-cluster/bases/flux/alerts.yaml, the namespace template,
#   local-cluster/templates/namespace, and the apps ResourceSet, local-cluster/resourcesets/apps.yaml, with sample apps,
#   one whose source repository has an owner of its own and one made only of infra, substitutes the cluster-config variables and validates them
#   with kubeconform against the CRD schemas
# - checks every github Provider's secret comes from an ExternalSecret of its own, from github-repo-write-token in Vault,
#   not the token's Secret, github-repo-write-token
# - renders each ExternalSecret's template as External Secrets Operator does, with bin/test/eso-template, and checks it
#   gives the token when Vault only has the token, as before bin/secrets.sh wrote the App, and the App, with the owner
#   of the repository the Provider posts to, and not the token, which Flux would use instead, when Vault has the App
# - checks bin/secrets.sh writes the App to github-repo-write-token, and Flux's and the namespaces' Vault policies,
#   bin/lib.sh, read it
# - builds the apps ResourceSet with an app that has a secret of each kind, and checks a deploy-apps.sh secret and an
#   { external: true } one get ExternalSecrets reading the right Vault paths, and a { pushed: true } one gets none
# - builds it again with the app's deploy-apps.sh pre-deploy and post-deploy scripts, deploy, and checks its objects
#   are unchanged, the ResourceSet ignores them, comparing both builds sorted into a canonical order, as flux-operator
#   doesn't always output the objects in the same order, and checks the build in reverse order sorts the same way
# - runs bin/secrets.sh's Flux image automation App block with a stub vault, and checks it writes
#   github-image-automation, with the App's ID, key and GITHUB_MGMT_ORG as the owner, from stdin and not the command
#   line, and writes nothing when the App's variables aren't set, and renders bin/lib.sh's flux-system Vault policy with
#   a stub vault and checks it reads github-image-automation, issue #230
# - builds the apps ResourceSet with an app that has infra and a sourceSecret, and checks no object it builds copies,
#   copyFrom, a Secret one of its own ExternalSecrets makes, which flux-operator can't resolve when it builds them, so
#   the ResourceSet would never apply, issue #233, and that the infra source's GitRepository's secret is copied by a
#   ResourceSet of its own that waits for the app's Secret, and builds that ResourceSet
# Needs Go, kubectl, yq and jq, installs kubeconform, flux-operator and shellcheck with bin/ci-tools.sh.
# Usage: bin/ci-commit-status.sh
# Version: 1.5

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
CRD_SCHEMAS='https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

"${ROOT_DIR}/bin/ci-tools.sh" kubeconform flux-operator shellcheck
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

failures=0
function fail() {
    echo "FAIL: $*" >&2
    failures=$((failures + 1))
}

# canonical <file>: prints a multi-document YAML file's objects sorted by apiVersion, kind, namespace and name, with
# each object's keys sorted, so two builds of the same objects compare equal whatever order they came out in
function canonical() {
    yq ea --no-doc '[.] | sort_by(.apiVersion, .kind, .metadata.namespace // "", .metadata.name) | .[] | sort_keys(..)
        | split_doc' "$1"
}

echo "--- shellcheck"
shellcheck "${ROOT_DIR}/bin/ci-commit-status.sh" || fail "shellcheck bin/ci-commit-status.sh"

echo "--- Build the commit status Providers and their ExternalSecrets"
cat >"${work}/inputs.yaml" <<'EOF'
- apps:
    - name: other-owner
      namespace: other-owner
      source:
        sourceGitHubOrg: source-org
        sourceGitHubRepo: source-repo
        sourcePath: deploy
      infra:
        path: infra
    - name: infra-only
      namespace: infra-only
      source:
        sourceGitHubOrg: source-org
        sourceGitHubRepo: source-repo
      infra:
        path: infra
    - name: same-owner
      namespace: same-owner
EOF
{
    cat "${ROOT_DIR}/local-cluster/bases/flux/alerts.yaml"
    echo "---"
    kubectl kustomize "${ROOT_DIR}/local-cluster/templates/namespace" || fail "kustomize build local-cluster/templates/namespace"
    echo "---"
    flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/inputs.yaml" ||
        fail "flux-operator build local-cluster/resourcesets/apps.yaml"
} >"${work}/build.yaml"
# The Kustomizations' postBuild substitutes these from cluster-config, resources/cluster-config.yaml, and the namespace
# Kustomization's nameSpace. The ${...} are Flux's variables, not the shell's
# shellcheck disable=SC2016
sed -e 's/\${GitHubServer}/github.com/g' -e 's/\${GitHubOrg}/cluster-org/g' -e 's/\${GitHubRepo}/cluster-repo/g' \
    -e 's/\${globalGitHubOrg}/global-org/g' -e 's/\${globalGitHubRepo}/global-repo/g' \
    -e 's/\${nameSpace}/example-ns/g' -e 's/\${vaultSecretsPrefix:=}/example-cluster\//g' \
    "${work}/build.yaml" | yq 'select(.kind == "Provider" or .kind == "Alert" or .kind == "ExternalSecret")' \
    >"${work}/objects.yaml"
kubeconform -strict -summary -schema-location default -schema-location "${CRD_SCHEMAS}" "${work}/objects.yaml" ||
    fail "kubeconform the Providers, Alerts and ExternalSecrets"
yq -o=json -I=0 'select(.kind == "Provider" and .spec.type == "github")' "${work}/objects.yaml" >"${work}/providers.json"
yq -o=json -I=0 'select(.kind == "ExternalSecret")' "${work}/objects.yaml" | jq -s . >"${work}/externalsecrets.json"

# Each source's Providers, by the owner of the repository they post to: the global configuration repository's, the
# cluster repository's and an app source repository's, both the default one and one with an owner of its own
expected="flux-system/github-status global-org
flux-system/github-status-cluster cluster-org
example-ns/github-status global-org
example-ns/github-status-cluster cluster-org
other-owner/other-owner-source-status source-org
flux-system/other-owner-source-status source-org
flux-system/infra-only-source-status source-org
same-owner/same-owner-source-status global-org"
actual="$(jq -r '"\(.metadata.namespace)/\(.metadata.name) \(.spec.address | split("/")[3])"' "${work}/providers.json")"
[[ "$(sort <<<"${expected}")" == "$(sort <<<"${actual}")" ]] ||
    fail "the github Providers aren't the expected ones, expected:
${expected}
got:
${actual}"

echo "--- Render each Provider's ExternalSecret's template"
key="-----BEGIN RSA PRIVATE KEY-----
line one \"quoted\" \\ backslash
-----END RSA PRIVATE KEY-----"
jq -n '{token: "example-token"}' >"${work}/token.json"
jq -n --arg key "${key}" '{token: "example-token", githubAppID: "12345", githubAppPrivateKey: $key}' >"${work}/app.json"
jq -n '{token: "example-token", githubAppID: "", githubAppPrivateKey: ""}' >"${work}/empty-app.json"
(cd "${ROOT_DIR}/bin/test/eso-template" && go build -o "${work}/eso-template" .) || fail "build bin/test/eso-template"

checked=0
while IFS= read -r provider; do
    namespace="$(jq -r .metadata.namespace <<<"${provider}")"
    name="$(jq -r .metadata.name <<<"${provider}")"
    owner="$(jq -r '.spec.address | split("/")[3]' <<<"${provider}")"
    secret="$(jq -r .spec.secretRef.name <<<"${provider}")"
    id="${namespace}/${name}"
    if [[ "${secret}" == "github-repo-write-token" ]]; then
        fail "${id} uses the token's Secret, github-repo-write-token, which can't post to every owner's repositories"
        continue
    fi
    es="$(jq -c --arg ns "${namespace}" --arg name "${secret}" \
        '[.[] | select(.metadata.namespace == $ns and .spec.target.name == $name)] | first // empty' \
        "${work}/externalsecrets.json")"
    if [[ -z "${es}" ]]; then
        fail "${id}'s secret, ${secret}, isn't made by an ExternalSecret in ${namespace}"
        continue
    fi
    [[ "$(jq -r '.spec.dataFrom[0].extract.key' <<<"${es}")" == "example-cluster/github-repo-write-token" ]] ||
        fail "${id}'s ExternalSecret doesn't read github-repo-write-token from Vault"
    jq -r '.spec.target.template.templateFrom[] | select(.target == "Data") | .literal' <<<"${es}" >"${work}/literal"
    [[ -s "${work}/literal" ]] || { fail "${id}'s ExternalSecret has no templateFrom literal"; continue; }

    if out="$("${work}/eso-template" "${work}/literal" "${work}/token.json")"; then
        [[ "${out}" == '{"token":"example-token"}' ]] || fail "${id}, Vault with only the token: got ${out}"
    else
        fail "${id}, Vault with only the token: the template failed"
    fi
    if out="$("${work}/eso-template" "${work}/literal" "${work}/empty-app.json")"; then
        [[ "${out}" == '{"token":"example-token"}' ]] || fail "${id}, Vault with an empty App ID: got ${out}"
    else
        fail "${id}, Vault with an empty App ID: the template failed"
    fi
    if out="$("${work}/eso-template" "${work}/literal" "${work}/app.json")"; then
        want="$(jq -c -n --arg key "${key}" --arg owner "${owner}" \
            '{githubAppID: "12345", githubAppInstallationOwner: $owner, githubAppPrivateKey: $key}')"
        [[ "${out}" == "${want}" ]] || fail "${id}, Vault with the App: expected ${want}, got ${out}"
    else
        fail "${id}, Vault with the App: the template failed"
    fi
    checked=$((checked + 1))
done <"${work}/providers.json"
echo "Checked ${checked} Providers' ExternalSecrets"
[[ "${checked}" -gt 0 ]] || fail "found no github Providers"

echo "--- The apps' secrets' ExternalSecrets"
cat >"${work}/secrets-inputs.yaml" <<'EOF'
- apps:
    - name: grafana
      namespace: grafana
      secrets:
        grafana-admin:
          admin-user: admin
        apps/shared/External-Token: { external: true }
        claude-grafana-viewer-token: { pushed: true }
EOF
if flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/secrets-inputs.yaml" \
    >"${work}/secrets-build.yaml"; then
    # <ExternalSecret name> <its Vault key>, and the commit status Provider's, the ${...} is Flux's variable, not the
    # shell's
    # shellcheck disable=SC2016
    want='external-token apps/shared/External-Token
grafana-admin ${vaultSecretsPrefix:=}apps/grafana/grafana-admin
grafana-source-status ${vaultSecretsPrefix:=}github-repo-write-token'
    got="$(yq --no-doc 'select(.kind == "ExternalSecret" and .metadata.namespace == "grafana") |
        .metadata.name + " " + .spec.dataFrom[0].extract.key' "${work}/secrets-build.yaml" | sort)"
    [[ "${got}" == "${want}" ]] || fail "the grafana app's ExternalSecrets, expected:
${want}
got:
${got}"
    ! grep -q "claude-grafana-viewer-token" "${work}/secrets-build.yaml" ||
        fail "the pushed secret, claude-grafana-viewer-token, is in the ResourceSet's objects"
else
    fail "flux-operator build local-cluster/resourcesets/apps.yaml with each kind of secret"
fi

echo "--- The apps' deploy-apps.sh pre-deploy and post-deploy scripts render nothing"
yq '.[0].apps[0].deploy = {"preScript": "bin/apps/grafana-pre.sh", "postScript": "bin/apps/grafana-post.sh"}' \
    "${work}/secrets-inputs.yaml" >"${work}/deploy-inputs.yaml"
if flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" --inputs-from "${work}/deploy-inputs.yaml" \
    >"${work}/deploy-build.yaml"; then
    if canonical "${work}/secrets-build.yaml" >"${work}/secrets-canonical.yaml" &&
        canonical "${work}/deploy-build.yaml" >"${work}/deploy-canonical.yaml"; then
        [[ -s "${work}/secrets-canonical.yaml" ]] || fail "the apps ResourceSet built no objects"
        # the comparison mustn't depend on the order flux-operator outputs the objects in
        yq ea '[.] | reverse | .[] | split_doc' "${work}/secrets-build.yaml" >"${work}/secrets-reversed.yaml"
        diff -u "${work}/secrets-canonical.yaml" <(canonical "${work}/secrets-reversed.yaml") >&2 ||
            fail "canonical doesn't sort the same objects in another order the same way"
        diff -u "${work}/secrets-canonical.yaml" "${work}/deploy-canonical.yaml" >&2 ||
            fail "the apps ResourceSet's objects change when an app has deploy scripts"
    else
        fail "yq couldn't sort the apps ResourceSet's objects"
    fi
else
    fail "flux-operator build local-cluster/resourcesets/apps.yaml with an app's deploy scripts"
fi

echo "--- An app with infra and a sourceSecret, issue #233"
cat >"${work}/infra-secret-inputs.yaml" <<'EOF'
- apps:
    - name: newrelic
      namespace: newrelic-alerts
      source:
        sourceGitHubRepo: observability
        sourceSecret: Observability-Git-Token
      secrets:
        tf-vars:
          region: eu
      infra:
        path: infra
EOF
if flux-operator build rset -f "${ROOT_DIR}/local-cluster/resourcesets/apps.yaml" \
    --inputs-from "${work}/infra-secret-inputs.yaml" >"${work}/infra-secret-build.yaml"; then
    # The Secrets the build's ExternalSecrets make, and the objects it copies, both <namespace>/<name>
    made="$(yq --no-doc 'select(.kind == "ExternalSecret") | .metadata.namespace + "/" + .spec.target.name' \
        "${work}/infra-secret-build.yaml" | sort)"
    copied="$(yq --no-doc 'select(.metadata.annotations["fluxcd.controlplane.io/copyFrom"] != null) |
        .metadata.annotations["fluxcd.controlplane.io/copyFrom"]' "${work}/infra-secret-build.yaml" | sort)"
    both="$(comm -12 <(echo "${made}") <(echo "${copied}") | grep -v '^$' || true)"
    [[ -z "${both}" ]] || fail "the apps ResourceSet copies a Secret its own ExternalSecret makes, it can never apply: ${both}"
    grep -qx "newrelic-alerts/observability-git-token" <<<"${made}" ||
        fail "the newrelic app's sourceSecret has no ExternalSecret in newrelic-alerts"
    ref="$(yq --no-doc 'select(.kind == "Kustomization" and .metadata.name == "newrelic-infra-source") |
        .spec.patches[0].patch | from_yaml | .[0].value.name' "${work}/infra-secret-build.yaml")"
    [[ "${ref}" == "newrelic-observability-git-token" ]] ||
        fail "newrelic-infra-source's GitRepository's secretRef is ${ref}, expected newrelic-observability-git-token"
    yq --no-doc 'select(.kind == "ResourceSet" and .metadata.name == "newrelic-infra-source-secret")' \
        "${work}/infra-secret-build.yaml" >"${work}/infra-secret-rset.yaml"
    if [[ -s "${work}/infra-secret-rset.yaml" ]]; then
        dep="$(yq '.spec.dependsOn[] | select(.kind == "Secret") | .namespace + "/" + .name' "${work}/infra-secret-rset.yaml")"
        [[ "${dep}" == "newrelic-alerts/observability-git-token" ]] ||
            fail "newrelic-infra-source-secret doesn't wait for the Secret newrelic-alerts/observability-git-token: ${dep}"
        if flux-operator build rset -f "${work}/infra-secret-rset.yaml" >"${work}/infra-secret-rset-build.yaml"; then
            got="$(yq --no-doc 'select(.kind == "Secret") | .metadata.namespace + "/" + .metadata.name + " " +
                .metadata.annotations["fluxcd.controlplane.io/copyFrom"]' "${work}/infra-secret-rset-build.yaml")"
            want="flux-system/${ref} newrelic-alerts/observability-git-token"
            [[ "${got}" == "${want}" ]] || fail "newrelic-infra-source-secret's Secret, expected ${want}, got: ${got}"
        else
            fail "flux-operator build the newrelic-infra-source-secret ResourceSet"
        fi
    else
        fail "the apps ResourceSet has no newrelic-infra-source-secret ResourceSet to copy the infra source's Secret"
    fi
else
    fail "flux-operator build local-cluster/resourcesets/apps.yaml with an app that has infra and a sourceSecret"
fi

echo "--- bin/secrets.sh and the Vault policies"
for field in githubAppID githubAppPrivateKey; do
    grep -q "${field}: \\\$" "${ROOT_DIR}/bin/secrets.sh" ||
        fail "bin/secrets.sh doesn't write ${field} to github-repo-write-token"
done
# shellcheck disable=SC2016
grep -q '"${VAULT_SECRETS_PREFIX}github-repo-write-token" -' "${ROOT_DIR}/bin/secrets.sh" ||
    fail "bin/secrets.sh doesn't write github-repo-write-token from stdin"
for policy in namespace-common flux-system; do
    # shellcheck disable=SC2016
    grep -q 'path "${secrets}github-repo-write-token"' <<<"$(sed -n "/VAULT_POLICY_PREFIX}${policy}\"/,/^EOF/p" "${ROOT_DIR}/bin/lib.sh")" ||
        fail "bin/lib.sh's ${policy} Vault policy can't read github-repo-write-token"
done

echo "--- bin/secrets.sh writes the Flux image automation App's secret, and Flux's Vault policy reads it"
# The block that writes github-image-automation, run on its own, as the rest of secrets.sh needs Vault
# shellcheck disable=SC2016
sed -n '/^if \[\[ -n "${GITHUB_FLUX_AUTOMATION_APP_ID:-}"/,/^fi$/p' "${ROOT_DIR}/bin/secrets.sh" >"${work}/image-app.sh"
[[ -s "${work}/image-app.sh" ]] || fail "bin/secrets.sh has no GITHUB_FLUX_AUTOMATION_APP_ID block"
# run_image_app <dir> [VAR=value]...: runs the block with a stub vault that saves its arguments and stdin in <dir>
function run_image_app() {
    local dir="$1"
    shift
    mkdir -p "${dir}"
    env -i PATH="${PATH}" "$@" VAULT_KV_MOUNT=secrets VAULT_SECRETS_PREFIX=test/ STUB_DIR="${dir}" bash -c '
        set -euo pipefail
        tls_skip=""
        function vault() { printf "%s\n" "$@" >"${STUB_DIR}/args"; cat >"${STUB_DIR}/stdin"; }
        source "$1"' _ "${work}/image-app.sh" >"${dir}/out" 2>&1
}
key=$'-----BEGIN PRIVATE KEY-----\nsecret-key\n-----END PRIVATE KEY-----'
if run_image_app "${work}/image-set" GITHUB_FLUX_AUTOMATION_APP_ID=4242 GITHUB_FLUX_AUTOMATION_APP_PRIVATE_KEY="${key}" \
    GITHUB_MGMT_ORG=example-org; then
    [[ "$(jq -c . "${work}/image-set/stdin")" == "$(jq -cn --arg key "${key}" \
        '{githubAppID: "4242", githubAppPrivateKey: $key, githubAppInstallationOwner: "example-org"}')" ]] ||
        fail "bin/secrets.sh writes $(jq -c 'with_entries(.value |= if . == "" then . else "<set>" end)' \
            "${work}/image-set/stdin" 2>/dev/null || echo "no JSON") to github-image-automation, not the App's ID, key and owner"
    [[ "$(cat "${work}/image-set/args")" == $'kv\nput\n-mount=secrets\ntest/github-image-automation\n-' ]] ||
        fail "bin/secrets.sh doesn't run vault kv put -mount=secrets test/github-image-automation -, with nothing else on the command line"
    ! grep -q secret-key "${work}/image-set/args" "${work}/image-set/out" ||
        fail "bin/secrets.sh puts the image automation App's key on the command line or in its output"
else
    fail "bin/secrets.sh's image automation App block failed: $(cat "${work}/image-set/out")"
fi
if run_image_app "${work}/image-unset" GITHUB_MGMT_ORG=example-org; then
    [[ ! -e "${work}/image-unset/args" ]] ||
        fail "bin/secrets.sh writes github-image-automation without GITHUB_FLUX_AUTOMATION_APP_ID and its key"
    grep -q "aren't set, not writing test/github-image-automation" "${work}/image-unset/out" ||
        fail "bin/secrets.sh doesn't say it skips github-image-automation"
else
    fail "bin/secrets.sh's image automation App block fails without the App's variables: $(cat "${work}/image-unset/out")"
fi
# Render the policies with a stub vault, which saves each policy it is given
mkdir -p "${work}/policies"
if env -i PATH="${PATH}" VAULT_KV_MOUNT=secrets VAULT_SECRETS_PREFIX=test/ VAULT_POLICY_PREFIX=p- \
    STUB_DIR="${work}/policies" bash -c '
        set -euo pipefail
        source "$1"
        function vault() { cat >"${STUB_DIR}/${3}"; }
        write_vault_common_policies' _ "${ROOT_DIR}/bin/lib.sh"; then
    grep -q '^path "secrets/data/test/github-image-automation" {$' "${work}/policies/p-flux-system" 2>/dev/null ||
        fail "bin/lib.sh's flux-system Vault policy can't read github-image-automation"
    ! grep -q github-image-automation "${work}/policies/p-namespace-common" ||
        fail "bin/lib.sh's namespace-common Vault policy can read github-image-automation, only Flux needs it"
else
    fail "bin/lib.sh's write_vault_common_policies failed"
fi

if [[ "${failures}" -gt 0 ]]; then
    echo "${failures} check(s) failed" >&2
    exit 1
fi
echo "All commit status checks passed"
