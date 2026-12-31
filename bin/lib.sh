#!/usr/bin/env bash

# Library of functions
# Version: 1.0
# Author: Paul Carlton (mailto:paul.carlton@dae.mn)

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

# Add a folder to PATH
# usage: add_to_path [--top] <dir>
# Without --top, <dir> is put first only when it isn't on PATH yet. With --top, every <dir> entry, with or without a
# trailing /, is removed and <dir> is put first, so it comes before an older copy of the same scripts elsewhere on PATH,
# issue #220. --top leaves no empty entry, which would put the current folder on PATH: it drops any it finds, and
# keeps the other entries in their order
function add_to_path() {
    local top=false
    if [ "${1:-}" == "--top" ]; then
        top=true
        shift
    fi
    new_path="${1:-}"
    if [ -z "${new_path}" ]; then
        echo "no path provided"
        return 1
    fi

    if [ "${top}" == "true" ]; then
        local rest="${PATH}" entry new="${new_path}" trimmed="${new_path%/}"
        # Split on : by hand, read -a drops a trailing empty entry
        while true; do
            entry="${rest%%:*}"
            if [ -n "${entry}" ] && [ "${entry}" != "${new_path}" ] && [ "${entry%/}" != "${trimmed}" ]; then
                new="${new}:${entry}"
            fi
            [ "${rest}" == "${entry}" ] && break
            rest="${rest#*:}"
        done
        PATH="${new}"
        return
    fi

    if { $SCRIPT_DIR/show-path.sh | grep -q "^${new_path}$"; }; then
        return
    fi
    PATH="${new_path}:$PATH"
}

# Print the mac-k8s commit the calling script runs from, so a log shows which copy of the scripts ran
# usage: print_scripts_commit <script name>
function print_scripts_commit() {
    local commit
    commit="$(git -C "${SCRIPT_DIR}" rev-parse --short HEAD 2>/dev/null || echo "unknown, not a git checkout")"
    echo "${1:-$(basename "${0}")} from ${SCRIPT_DIR}, mac-k8s commit ${commit}"
}

function local_or_global() {
    local_file="${1:-}"
    if [ -e "${local_file}" ]; then
        echo "./${local_file}"
    else 
        echo "${config_dir}/${local_file}"
    fi
}

# Configure the Vault CLI to trust the CA generated for this repository.
function export_vault_cacert() {
    # An external Vault's certificate is trusted through the system trust store
    if [[ "${EXTERNAL_VAULT:-false}" == "true" ]]; then
        return 0
    fi

    local ca_file="${top_level}/resources/CA.cer"
    if [ -f "${ca_file}" ]; then
        export VAULT_CACERT="${ca_file}"
    fi
}

# Trust a CA certificate on the local machine so tools (vault CLI, browser, curl) verify
# TLS served by a cert signed by it. macOS: System keychain; Linux: /usr/local/share/ca-certificates.
# Usage: trust_ca_cert <absolute-path-to-ca-cert-pem>
function trust_ca_cert() {
    local ca_cert="${1:?usage: trust_ca_cert <ca-cert-path>}"
    if [ ! -f "${ca_cert}" ]; then
        echo "trust_ca_cert: CA certificate not found: ${ca_cert}" >&2
        return 1
    fi
    if [[ "$OSTYPE" == "linux"* ]]; then
        # Idempotency guard (rotation-safe byte compare): skip if the exact cert is already installed
        local dest=/usr/local/share/ca-certificates/CA.crt
        if [ -f "${dest}" ] && cmp -s "${ca_cert}" "${dest}"; then
            echo "trust_ca_cert: already trusted (byte-identical): ${dest}"
            return 0
        fi
        sudo cp "${ca_cert}" "${dest}"
        sudo chmod 644 "${dest}"
        sudo update-ca-certificates
    else
        # Idempotency guard (presence by exact SHA-256; no sudo so no password prompt): skip if already trusted.
        # Matches the full fingerprint, so a rotated CN=root-ca (same CN, new key) is correctly re-imported.
        local input_sha kc_dump
        input_sha=$(openssl x509 -in "${ca_cert}" -noout -fingerprint -sha256 2>/dev/null \
                    | sed 's/^.*=//; s/://g' | tr 'a-f' 'A-F')
        if [ -z "${input_sha}" ]; then
            echo "trust_ca_cert: could not compute SHA-256 of ${ca_cert}" >&2
            return 1
        fi
        kc_dump=$(security find-certificate -a -Z /Library/Keychains/System.keychain 2>/dev/null)
        if printf '%s' "${kc_dump}" | grep -iq "SHA-256 hash: ${input_sha}$"; then
            echo "trust_ca_cert: already trusted (SHA-256 ${input_sha} present in System keychain); skipping import"
            return 0
        fi
        if ! sudo -k -n -l security >/dev/null 2>&1; then
            echo "Password required for sudo security command"
            read -rp "Admin username to trust the CA cert [admin]: " admin_user
            admin_user=${admin_user:-admin}
            su "${admin_user}" -c "sudo security add-trusted-cert -d -r trustRoot -p ssl -p basic -k /Library/Keychains/System.keychain ${ca_cert}"
        else
            sudo security add-trusted-cert -d -r trustRoot -p ssl -p basic -k /Library/Keychains/System.keychain "${ca_cert}"
        fi
    fi
}

# Cluster name used to tell clusters apart when several send telemetry to the same New Relic, Splunk,
# VictoriaMetrics or Loki, e.g. kind-paul-carlton-pauls-macbook-air.
# <cluster type>-<GitHub user>-<machine name>, lower case and limited to 63 characters. Set CLUSTER_NAME to override it.
# The machine name is MACHINE if set, otherwise the macOS local host name or the short host name.
function default_cluster_name() {
    local machine
    if [[ -n "${MACHINE:-}" ]]; then
        machine="${MACHINE}"
    elif [[ "$OSTYPE" == "darwin"* ]]; then
        machine="$(scutil --get LocalHostName 2>/dev/null || hostname -s)"
    else
        machine="$(hostname -s)"
    fi
    echo "${CLUSTER_TYPE:-k8s}-${GITHUB_USER:-$(id -un)}-${machine}" | tr '[:upper:]' '[:lower:]' | \
        sed -E 's/[^a-z0-9]+/-/g; s/^-+//' | cut -c1-63 | sed -E 's/-+$//'
}

# Return the sanitised leading DNS label used to isolate a cluster in external Vault.
function default_vault_cluster_id() {
    local cluster_name="${1:?usage: default_vault_cluster_id <cluster-name>}"
    printf '%s\n' "${cluster_name%%.*}" | tr '[:upper:]' '[:lower:]' | \
        sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//'
}

# Set the Vault naming contract shared by setup and standalone secret scripts.
function configure_vault_environment() {
    export EXTERNAL_VAULT="${EXTERNAL_VAULT:-false}"

    if [[ "${CLUSTER_TYPE:-k8s}" == "osc" && "${EXTERNAL_VAULT}" != "true" ]]; then
        echo "ERROR: EXTERNAL_VAULT=true is required for OSC clusters" >&2
        return 1
    fi

    if [[ "${EXTERNAL_VAULT}" == "true" ]]; then
        # External Vault uses the system/keychain trust store for its corporate certificate.
        unset VAULT_CACERT
        if [[ -z "${VAULT_ADDR:-}" ]]; then
            echo "ERROR: VAULT_ADDR is required when EXTERNAL_VAULT=true" >&2
            return 1
        fi
        if [[ -z "${VAULT_NAMESPACE:-}" ]]; then
            echo "ERROR: VAULT_NAMESPACE is required when EXTERNAL_VAULT=true" >&2
            return 1
        fi
        if [[ -z "${CLUSTER_NAME:-}" ]]; then
            echo "ERROR: CLUSTER_NAME is required when EXTERNAL_VAULT=true" >&2
            return 1
        fi

        export VAULT_CLUSTER_ID="${VAULT_CLUSTER_ID:-$(default_vault_cluster_id "${CLUSTER_NAME}")}"
        if [[ -z "${VAULT_CLUSTER_ID}" || ${#VAULT_CLUSTER_ID} -gt 63 || ! "${VAULT_CLUSTER_ID}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ ]]; then
            echo "ERROR: VAULT_CLUSTER_ID must be a non-empty lowercase DNS label" >&2
            return 1
        fi

        # Squeeze repeated slashes (tr is portable, bash 3.2 mishandles escaped slashes in ${var//}), then strip
        # leading and trailing slashes
        local secrets_path
        secrets_path="$(printf '%s' "${VAULT_SECRETS_PATH:-}" | tr -s '/')"
        secrets_path="${secrets_path#/}"
        secrets_path="${secrets_path%/}"
        # The path and mount are interpolated into Vault and SecretStore paths, reject glob (* +) and quoting characters
        if [[ -n "${secrets_path}" && ! "${secrets_path}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]]; then
            echo "ERROR: VAULT_SECRETS_PATH may only contain letters, digits, '.', '_', '-' and '/'" >&2
            return 1
        fi
        if [[ -n "${secrets_path}" ]]; then
            secrets_path="${secrets_path}/"
        fi

        export VAULT_KV_MOUNT="${VAULT_KV_MOUNT:-kv}"
        if [[ ! "${VAULT_KV_MOUNT}" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]]; then
            echo "ERROR: VAULT_KV_MOUNT may only contain letters, digits, '.', '_', '-' and '/'" >&2
            return 1
        fi
        export VAULT_SERVER="${VAULT_ADDR}"
        # Selects the local-cluster/secrets-external and local-cluster/templates/namespace-external overlays, which
        # add the Vault Enterprise namespace (cluster-config vaultNamespace) to the SecretStores
        export VAULT_STORE_SUFFIX="-external"
        export VAULT_AUTH_MOUNT="${VAULT_CLUSTER_ID}"
        export VAULT_SECRETS_PREFIX="${secrets_path}${VAULT_CLUSTER_ID}/"
        # The Vault namespace is shared, so the policies setup writes are named after the cluster
        export VAULT_POLICY_PREFIX="${VAULT_CLUSTER_ID}-"
        # An existing shared policy attached instead of the per-cluster policies, empty to write them
        export VAULT_POLICY="${VAULT_POLICY:-}"
        export VAULT_NAMESPACE
    else
        # In-cluster Vault, fixed to what vault-secrets-config.sh configures, environment overrides are ignored so the
        # rendered SecretStores are unchanged
        export VAULT_KV_MOUNT="secrets"
        export VAULT_SERVER="https://vault.vault.svc:8200"
        export VAULT_STORE_SUFFIX=""
        export VAULT_AUTH_MOUNT="kubernetes"
        export VAULT_SECRETS_PREFIX=""
        export VAULT_POLICY_PREFIX=""
        export VAULT_POLICY=""
        export VAULT_NAMESPACE="${VAULT_NAMESPACE:-}"
    fi
}

# Write the Vault policies for the secrets written by secrets.sh and aws-creds.sh, using the settings set by
# configure_vault_environment. namespace-common is attached to every app namespace's role, see deploy-apps.sh, for the
# ExternalSecrets in local-cluster/templates/namespace/vault.yaml. flux-system is attached to the flux-system role,
# for the ExternalSecrets in local-cluster/bases/flux/secrets.yaml and local-cluster/targets/eks/credentials
# Usage: write_vault_common_policies [vault option]...
function write_vault_common_policies() {
    local secrets="${VAULT_KV_MOUNT}/data/${VAULT_SECRETS_PREFIX}"
    vault policy write "$@" "${VAULT_POLICY_PREFIX}namespace-common" - >/dev/null <<EOF
path "${secrets}github-repo-read-credentials" {
  capabilities = ["read"]
}
path "${secrets}github-repo-write-token" {
  capabilities = ["read"]
}
EOF
    vault policy write "$@" "${VAULT_POLICY_PREFIX}flux-system" - >/dev/null <<EOF
path "${secrets}github-repo-write-token" {
  capabilities = ["read"]
}
path "${secrets}receiver-token" {
  capabilities = ["read"]
}
# The alerts GitHub App's credentials, for the github-alerts Provider, see alerts/flux
path "${secrets}github-alerts" {
  capabilities = ["read"]
}
# The Flux image automation GitHub App's credentials, for the GitRepository image-automation-controller pushes with,
# see bin/secrets.sh
path "${secrets}github-image-automation" {
  capabilities = ["read"]
}
# Target cluster credentials, see aws-creds.sh
path "${secrets}aws-credentials" {
  capabilities = ["read"]
}
# The Terraform variables of an app's infrastructure, its tf-vars secret in apps.yaml, see
# local-cluster/resourcesets/apps.yaml
path "${secrets}apps/+/tf-vars" {
  capabilities = ["read"]
}
EOF
}

# Fail if the cluster repository's checked out branch isn't GITHUB_MGMT_BRANCH, the branch Flux deploys.
# The setup scripts commit and push generated files to the checked out branch.
function check_mgmt_branch() {
    local branch
    branch="$(git branch --show-current)"
    if [ "${branch}" != "${GITHUB_MGMT_BRANCH:-main}" ]; then
        echo "The cluster repository has branch ${branch} checked out, but Flux deploys GITHUB_MGMT_BRANCH ${GITHUB_MGMT_BRANCH:-main}." >&2
        echo "Check out ${GITHUB_MGMT_BRANCH:-main}, or set GITHUB_MGMT_BRANCH in .envrc." >&2
        return 1
    fi
}

# check_checkout_current <description> <dir> <branch> [<pathspec>...]
# Fail if the checkout in <dir> is behind origin/<branch>, naming the commits it's missing, or has uncommitted changes
# to the pathspecs. Warn, without failing, when origin can't be fetched, e.g. offline
function check_checkout_current() {
    local description="${1}" dir="${2}" branch="${3}" missing dirty status=0
    shift 3
    if ! git -C "${dir}" fetch --quiet origin "${branch}" >/dev/null 2>&1 ||
        ! git -C "${dir}" rev-parse --verify --quiet "refs/remotes/origin/${branch}" >/dev/null; then
        echo "Warning: couldn't fetch origin/${branch} for ${description}, ${dir}, not checking it is up to date" >&2
        return 0
    fi
    missing="$(git -C "${dir}" log --oneline "HEAD..refs/remotes/origin/${branch}")"
    if [ -n "${missing}" ]; then
        echo "${description}, ${dir}, is behind origin/${branch}, it is missing:" >&2
        echo "${missing}" | sed 's/^/  /' >&2
        status=1
    fi
    if [ "$#" -gt 0 ]; then
        dirty="$(git -C "${dir}" status --porcelain -- "$@")"
        if [ -n "${dirty}" ]; then
            echo "${description}, ${dir}, has uncommitted changes, which Flux doesn't deploy:" >&2
            echo "${dirty}" | sed 's/^/  /' >&2
            status=1
        fi
    fi
    return ${status}
}

# Fail if the cluster repository is behind origin/GITHUB_MGMT_BRANCH or has uncommitted changes to an apps.yaml, or the
# mac-k8s checkout holding these scripts is behind its origin/main, MAC_K8S_BRANCH. The scripts write Vault policies
# and roles from them, so a stale checkout quietly writes old ones. ALLOW_STALE=true, the scripts' --allow-stale,
# skips the check, e.g. offline
function check_checkouts_current() {
    if [[ "${ALLOW_STALE:-false}" == "true" ]]; then
        echo "Warning: --allow-stale, not checking the cluster repository and mac-k8s checkouts are up to date" >&2
        return 0
    fi
    local status=0 cluster_top lib_top
    cluster_top="$(git rev-parse --show-toplevel)"
    check_checkout_current "The cluster repository" "${cluster_top}" "${GITHUB_MGMT_BRANCH:-main}" \
        '*/apps/inputs/apps.yaml' || status=1
    # This file's checkout, BASH_SOURCE is lib.sh even when called from another script
    if lib_top="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2>/dev/null)"; then
        if [ "${lib_top}" != "${cluster_top}" ]; then
            check_checkout_current "The mac-k8s checkout" "${lib_top}" "${MAC_K8S_BRANCH:-main}" || status=1
        fi
    else
        echo "Warning: $(dirname "${BASH_SOURCE[0]}") isn't in a git checkout, not checking it is up to date" >&2
    fi
    if [ "${status}" -ne 0 ]; then
        echo "Pull the latest changes, and commit and push apps.yaml changes, or run with --allow-stale to use them as they are." >&2
    fi
    return ${status}
}

function route_crc_ca() {
  # Extract the ingress CA from the live TLS chain (CRC often does not publish a CA bundle)
  local host
  host="$(oc get route console -n openshift-console -o jsonpath='{.spec.host}')"

  if [ -z "$host" ]; then
    echo "Error: could not determine console route host to extract ingress cert chain." >&2
    return 1
  fi

  rm -f /tmp/ingress-cert-*.pem >/dev/null 2>&1 || true
  rm -f /tmp/combined-router-ca.pem >/dev/null 2>&1 || true

  # Write only PEM blocks to files /tmp/ingress-cert-1.pem, /tmp/ingress-cert-2.pem, ...
  echo | openssl s_client -showcerts -servername "$host" -connect "${host}:443" 2>/dev/null \
    | awk '
      /BEGIN CERTIFICATE/ {i++; out=sprintf("/tmp/ingress-cert-%d.pem", i); writing=1}
      writing {print > out}
      /END CERTIFICATE/ {writing=0}
    '

  # Append every CA cert we find (root + intermediates) into a single bundle.
  local ca_found=""
  for f in /tmp/ingress-cert-*.pem; do
    if openssl x509 -in "$f" -noout -text 2>/dev/null | grep -q "CA:TRUE"; then
      cat "$f" >> /tmp/combined-router-ca.pem
      echo "" >> /tmp/combined-router-ca.pem
      ca_found="yes"
    fi
  done

  if [ -z "$ca_found" ]; then
    echo "Error: could not find a CA certificate (CA:TRUE) in the TLS chain from $host" >&2
    exit 1
  fi
}

# Image pull secret used by the core addons, IMAGE_PULL_SECRET_NAME, see cluster-config imagePullSecretName.
# Creates one pull secret with auths for CORP_MIRROR and/or CORP_REGISTRY, or Docker Hub when neither is set.
function add_mirror_image_pull_secret() {
  local namespace="${1:-}"
  if [ -z "$namespace" ]; then
    echo "usage: add_mirror_image_pull_secret <namespace>"
    exit 1
  fi
  if [[ -z "${IMAGE_PULL_SECRET_NAME:-}" ]]; then
    return
  fi

  local xtrace_was_enabled=false
  [[ $- == *x* ]] && xtrace_was_enabled=true
  set +x

  local dockerconfigjsons=()
  local server
  local user
  local token
  if [[ -n "${CORP_MIRROR:-}" ]]; then
    server="https://${CORP_MIRROR}"
    user="${CORP_MIRROR_USER:-}"
    token="${CORP_MIRROR_TOKEN:-}"
    dockerconfigjsons+=("$(kubectl create secret docker-registry "${IMAGE_PULL_SECRET_NAME}" --docker-server="${server}" --docker-username="${user}" --docker-password="${token}" --docker-email="${USER_EMAIL}" --dry-run=client -o json | jq -r '.data[".dockerconfigjson"]' | base64 -d)")
  fi

  if [[ -n "${CORP_REGISTRY:-}" ]]; then
    server="https://${CORP_REGISTRY}"
    user="${CORP_REGISTRY_USER:-}"
    token="${CORP_REGISTRY_TOKEN:-}"
    dockerconfigjsons+=("$(kubectl create secret docker-registry "${IMAGE_PULL_SECRET_NAME}" --docker-server="${server}" --docker-username="${user}" --docker-password="${token}" --docker-email="${USER_EMAIL}" --dry-run=client -o json | jq -r '.data[".dockerconfigjson"]' | base64 -d)")
  fi

  if [[ -z "${CORP_MIRROR:-}" && -z "${CORP_REGISTRY:-}" ]]; then
    server="https://index.docker.io/v1/"
    user="${DOCKERHUB_USER:-}"
    token="${DOCKERHUB_TOKEN:-}"
    dockerconfigjsons+=("$(kubectl create secret docker-registry "${IMAGE_PULL_SECRET_NAME}" --docker-server="${server}" --docker-username="${user}" --docker-password="${token}" --docker-email="${USER_EMAIL}" --dry-run=client -o json | jq -r '.data[".dockerconfigjson"]' | base64 -d)")
  fi

  local merged_dockerconfigjson
  merged_dockerconfigjson="$(printf '%s\n' "${dockerconfigjsons[@]}" | jq -s 'reduce .[] as $o ({}; .auths += $o.auths) | {auths: .auths}')"
  kubectl create secret generic "${IMAGE_PULL_SECRET_NAME}" -n "${namespace}" \
    --type=kubernetes.io/dockerconfigjson \
    --from-file=.dockerconfigjson=<(printf '%s' "${merged_dockerconfigjson}") \
    --dry-run=client -o yaml | kubectl apply -f -

  if [[ "${xtrace_was_enabled}" == "true" ]]; then
    set -x
  fi
}

function proxy_cert() {
  local namespace="${1:-}"
  if [ -z "$namespace" ]; then
    echo "usage: proxy_cert <namespace>"
    exit 1
  fi
  PROXY_FILE="${top_level}/${target_path:-./local-cluster}/local-config/proxy.yaml"
  CERTS_FILE="/tmp/combined-certs.yaml"
  CORP_CA_FILE="${config_dir}/local-cluster/core/osc/certs/corp-ca.yaml"

  # Apply with envsubst, targeting the namespace
  export NAMESPACE="$namespace"
  if [ -f "${PROXY_FILE}" ]; then
      envsubst < $PROXY_FILE | kubectl apply -f -
  fi
  if [ -f "${CERTS_FILE}" ]; then
      envsubst < $CERTS_FILE | kubectl apply --server-side --force-conflicts -f -
  fi
  if [ "$CLUSTER_TYPE" == "osc" ]; then
      # On osc, also the corp-ca ConfigMap, which OpenShift injects the trusted CA bundle into, used as the external
      # Vault's CA by the SecretStores, see setup.sh
      if [ ! -f "${CORP_CA_FILE}" ]; then
          echo "ERROR: proxy_cert: ${CORP_CA_FILE} not found" >&2
          exit 1
      fi
      envsubst < "${CORP_CA_FILE}" | kubectl apply --server-side --force-conflicts -f -
  fi
}

function combined_ca_certs() {
  rm -f /tmp/combined-certs.pem >/dev/null 2>&1 || true

  if [ -f ./resources/root-ca.crt ]; then
    cat ./resources/root-ca.crt >> /tmp/combined-certs.pem
  fi

  if [ "$CLUSTER_TYPE" == "crc" ]; then
    route_crc_ca
    cat /tmp/combined-router-ca.pem >> /tmp/combined-certs.pem
    echo "" >> /tmp/combined-certs.pem
  fi

  if [ "$CLUSTER_TYPE" == "osc" ]; then
    # The corporate proxy re-signs external TLS with the self-signed corp Root CA.
    # source-controller (and the addons) already trust the public Mozilla roots via their
    # baked-in bundle, so custom-ca only needs the corp Root CA itself. Pull it from
    # openshift-config/ldap-ca, which holds a single clean copy of the corp Root CA.
    # (user-ca-bundle contains the same CA duplicated plus ~146 public roots, ~235KB, which
    # overflows the kubectl last-applied-configuration annotation limit on apply.)
    local osc_ca
    osc_ca="$(kubectl -n openshift-config get configmap ldap-ca -o jsonpath='{.data.ca\.crt}' 2>/dev/null)"
    if [[ "$osc_ca" != *"BEGIN CERTIFICATE"* ]]; then
      echo "ERROR: combined_ca_certs: openshift-config/ldap-ca (key ca.crt) is missing or contains no certificate." >&2
      echo "       On osc, CERTS=true mounts this bundle into addon pods; refusing to build an empty custom-ca ConfigMap." >&2
      exit 1
    fi
    printf '%s\n' "$osc_ca" >> /tmp/combined-certs.pem
    echo "" >> /tmp/combined-certs.pem

    # resources/CA.cer must let the LOCAL vault CLI (VAULT_CACERT) and the mac keychain/browser
    # trust the vault ROUTE. The Route leaf (CN=openshift-ingress) is signed by the cluster-internal
    # self-signed CN=root-ca, which lives in kube-root-ca.crt (NOT ldap-ca/corp Root CA, which
    # re-signs the proxy, not the Route). Extract the single self-signed CN=root-ca cert.
    rm -f /tmp/_rootca-*.pem >/dev/null 2>&1 || true
    kubectl -n openshift-config-managed get configmap kube-root-ca.crt -o jsonpath='{.data.ca\.crt}' \
      | awk 'BEGIN{n=0} /BEGIN CERTIFICATE/{n++; f="/tmp/_rootca-"n".pem"} n>0{print > f} /END CERTIFICATE/{close(f)}'
    local rootca_file=""
    for f in /tmp/_rootca-*.pem; do
      [ -e "$f" ] || break
      local subj issuer
      subj="$(openssl x509 -in "$f" -noout -subject 2>/dev/null)"
      issuer="$(openssl x509 -in "$f" -noout -issuer 2>/dev/null)"
      if [[ "${subj#subject=}" == "${issuer#issuer=}" && "$subj" == *"CN=root-ca"* ]]; then
        rootca_file="$f"
        break
      fi
    done
    if [[ -z "$rootca_file" ]]; then
      echo "ERROR: combined_ca_certs: no self-signed CN=root-ca found in kube-root-ca.crt (openshift-config-managed)." >&2
      echo "       resources/CA.cer would not trust the vault Route; aborting." >&2
      rm -f /tmp/_rootca-*.pem >/dev/null 2>&1 || true
      exit 1
    fi
    cp "$rootca_file" "${top_level}/resources/CA.cer"
    rm -f /tmp/_rootca-*.pem >/dev/null 2>&1 || true
    commit_and_push "add CA certificate" resources/CA.cer

    trust_ca_cert "${top_level}/resources/CA.cer"
    export_vault_cacert
  fi

#   if [ -n "${POC_DNS_SUFFIX:-}" ]; then
#     if [ ! -e ${top_level}/resources/$POC_DNS_SUFFIX.crt ]; then
#       echo "POC_DNS_SUFFIX="$POC_DNS_SUFFIX" but router CA file resources/$POC_DNS_SUFFIX.crt is missing"
#       exit 1
#     fi
#     cat ${top_level}/resources/$POC_DNS_SUFFIX.crt >> /tmp/combined-certs.pem
#     echo "" >> /tmp/combined-certs.pem
#   fi

  local out_file="/tmp/combined-certs.yaml"
  local ca_file="/tmp/combined-certs.pem"

  # No additional CAs, e.g. a kind cluster without resources/root-ca.crt, so no custom-ca ConfigMap, see proxy_cert
  if [ ! -s "$ca_file" ]; then
    rm -f "$out_file"
    return
  fi

  sed -i'' -e '/^[[:space:]]*$/d' "$ca_file"

  cat > "$out_file" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: custom-ca
  namespace: \$NAMESPACE
data:
  ca-bundle.crt: |
$(sed 's/^/    /' "$ca_file")
EOF
}

function show_cm_cert_bundle() {
  local cm="${1:?usage: show_cm_cert_bundle <configmap> <namespace>}"
  local ns="${2:?usage: show_cm_cert_bundle <configmap> <namespace>}"

  local bundle="/tmp/${cm}-${ns}-ca-bundle.crt"
  local normalized="/tmp/${cm}-${ns}-ca-bundle.normalized.pem"

  kubectl -n "$ns" get cm "$cm" -o jsonpath='{.data.ca-bundle\.crt}' > "$bundle"

  # Normalize: ensure BEGIN/END markers are on their own lines before splitting.
  awk '
    {
      gsub(/-----BEGIN CERTIFICATE-----/, "\n-----BEGIN CERTIFICATE-----\n")
      gsub(/-----END CERTIFICATE-----/, "\n-----END CERTIFICATE-----\n")
      print
    }
  ' "$bundle" \
    | sed '/^[[:space:]]*$/d' > "$normalized"

  # Split into /tmp/cm-cert-001.pem, /tmp/cm-cert-002.pem, ...
  rm -f /tmp/cm-cert-*.pem >/dev/null 2>&1 || true
  awk '
    /-----BEGIN CERTIFICATE-----/ {i++; out=sprintf("/tmp/cm-cert-%03d.pem", i)}
    out {print > out}
    /-----END CERTIFICATE-----/ {out=""}
  ' "$normalized"

  for f in /tmp/cm-cert-*.pem; do
    [ -e "$f" ] || break

    local basic_constraints
    basic_constraints="$(openssl x509 -in "$f" -noout -text 2>/dev/null | awk '
      /X509v3 Basic Constraints/ {inbc=1; next}
      inbc && /^[[:space:]]*X509v3/ {exit}
      inbc && NF {print; exit}
    ')"

    local is_ca="no"
    if echo "$basic_constraints" | grep -q "CA:TRUE"; then
      is_ca="yes"
    fi

    echo "===== $f (CA: $is_ca) ====="
    if [ -n "$basic_constraints" ]; then
      echo "basicConstraints:${basic_constraints}"
    else
      echo "basicConstraints: <missing>"
    fi

    openssl x509 -in "$f" -noout -subject -issuer -serial -startdate -enddate -fingerprint -sha256
    echo
  done
}

function route_wildcard_ca() {
  # Add router and issuing certs chain to a file
  kubectl -n openshift-ingress get secret ingress-wildcard-cert \
    -o jsonpath='{.data.tls\.crt}' | base64 -d > /tmp/router-chain.pem
  kubectl -n openshift-ingress get secret ingress-wildcard-cert \
    -o jsonpath='{.data.ca\.crt}' | base64 -d > /tmp/router-root.pem

  cat /tmp/router-chain.pem /tmp/router-root.pem > /tmp/combined-router-ca.pem
#   if [ "${CLUSTER_TYPE:-}" == "poc" ]; then
#     cp /tmp/combined-router-ca.pem ${top_level}/resources/$DNS_SUFFIX.crt
#     git add ../../resources/$DNS_SUFFIX.crt
#     commit_and_push "Add poc cluster: $CLUSTER_REGION-$CLUSTER_NAME router CA certs"
#   fi
  cat /tmp/combined-router-ca.pem >> /tmp/combined-certs.pem
}

function ensure_crc_trusted_ca() {
  # For CRC we inject our trusted CA into openshift-config and restart marketplace pods
  # so catalog sources re-trust and re-pull as needed.
  #
  # Only do this if the trusted-ca ConfigMap does not already exist.
  local cm_name="trusted-ca"
  local cm_ns="openshift-config"
  local ca_manifest="${config_dir}/local-cluster/core/crc/proxy/proxy.yaml"

  if kubectl get configmap "${cm_name}" -n "${cm_ns}" >/dev/null 2>&1; then
    echo "CRC trusted CA ConfigMap ${cm_ns}/${cm_name} already exists; skipping apply/restart."
    return 0
  fi

  echo "Applying CRC trusted CA ConfigMap ${cm_ns}/${cm_name}..."
  out_file="$(generate_crc_trusted_ca_yaml /tmp/ca.yaml)" || return 1
  kubectl apply -f "$out_file"
  kubectl apply -f "${ca_manifest}"

  # Give the CM a moment to persist before restarting pods
  sleep 10

  echo "Restarting openshift-marketplace pods to pick up trusted CA changes..."
  kubectl delete pod -n openshift-marketplace --all

  # Give marketplace time to come back before continuing
  sleep 10

  scp -i ~/.crc/machines/crc/id_ed25519 -P 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null ${top_level}/resources/root-ca.crt  core@127.0.0.1:
  ssh -i ~/.crc/machines/crc/id_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null core@127.0.0.1 "sudo cp root-ca.crt /etc/pki/ca-trust/source/anchors"
  ssh -i ~/.crc/machines/crc/id_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null core@127.0.0.1 "sudo update-ca-trust extract"

  echo "CRC detected: pruning unused container images to reduce DiskPressure..."
  ssh -i ~/.crc/machines/crc/id_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null core@127.0.0.1 "sudo crictl rmi --prune || true"
  ssh -i ~/.crc/machines/crc/id_ed25519 -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null core@127.0.0.1 "sudo journalctl --vacuum-time=2d || true"
}

function generate_crc_trusted_ca_yaml() {
  local out_file=${1:-/tmp/ca.yaml}
  local ca_file="${top_level}/resources/root-ca.crt"

  if [ ! -f "$ca_file" ]; then
    echo "Missing CA file: $ca_file" >&2
    return 1
  fi

  cat > "$out_file" <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: trusted-ca
  namespace: openshift-config
data:
  ca-bundle.crt: |
$(sed 's/^/    /' "$ca_file")
EOF

  echo "$out_file"
}

function check_dns() {
  # Warn if the ingress host names do not resolve, they need to resolve to the ingress controller, i.e. 127.0.0.1
  local host_name="vault.${local_dns}"
  local resolved=""
  if [[ "$OSTYPE" == "darwin"* ]]; then
    resolved="$(dscacheutil -q host -a name "${host_name}" | grep ip_address || true)"
  else
    resolved="$(getent hosts "${host_name}" || true)"
  fi
  if [ -z "${resolved}" ]; then
    echo "WARNING: ${host_name} does not resolve, add ingress host names to /etc/hosts, e.g." >&2
    echo "127.0.0.1        vault.${local_dns}" >&2
  fi
}

# Helm values for the flux-operator chart, the mirror, image pull secret, proxy and additional root CAs, see
# local-cluster/core/charts/lib/addon-lib. The proxy-config and custom-ca ConfigMaps and the image pull secret must
# already exist in flux-system.
function flux_operator_values() {
  local out_file="${1:-/tmp/flux-operator-values.yaml}"
  : > "$out_file"
  if [[ -n "${CORP_MIRROR:-}" || -n "${IMAGE_PULL_SECRET_NAME:-}" ]]; then
    echo "image:" >> "$out_file"
  fi
  if [[ -n "${CORP_MIRROR:-}" ]]; then
    echo "  repository: ${CORP_MIRROR}/controlplaneio-fluxcd/flux-operator" >> "$out_file"
  fi
  if [[ -n "${IMAGE_PULL_SECRET_NAME:-}" ]]; then
    printf '  pullSecrets:\n    - name: %s\n' "${IMAGE_PULL_SECRET_NAME}" >> "$out_file"
  fi
  if [[ "${PROXY:-false}" == "true" ]]; then
    cat >> "$out_file" <<'VALUES'
extraEnvs:
  - name: HTTP_PROXY
    valueFrom:
      configMapKeyRef:
        name: proxy-config
        key: HTTP_PROXY
  - name: HTTPS_PROXY
    valueFrom:
      configMapKeyRef:
        name: proxy-config
        key: HTTPS_PROXY
  - name: PROXY_CONFIG_NO_PROXY
    valueFrom:
      configMapKeyRef:
        name: proxy-config
        key: NO_PROXY
  - name: NO_PROXY
    value: "$(PROXY_CONFIG_NO_PROXY),$(KUBERNETES_SERVICE_HOST),localhost,127.0.0.1,.svc,.svc.cluster.local,.cluster.local,.svc.cluster.local.,.cluster.local."
VALUES
  fi
  if [[ "${CERTS:-false}" == "true" ]]; then
    cat >> "$out_file" <<'VALUES'
extraVolumes:
  - name: custom-ca
    configMap:
      name: custom-ca
extraVolumeMounts:
  - name: custom-ca
    mountPath: /etc/ssl/certs/custom-ca.crt
    subPath: ca-bundle.crt
    readOnly: true
VALUES
  fi
  echo "$out_file"
}

# Wait for a resource to be created, then for a condition, e.g. resources created by an operator or Flux
# Usage: wait_for <timeout seconds> <condition> <kind> <name> [namespace]
function wait_for() {
  local timeout_secs="${1}" condition="${2}" kind="${3}" name="${4}" namespace="${5:-}"
  local ns_args=()
  if [ -n "${namespace}" ]; then
    ns_args=(-n "${namespace}")
  fi
  local end=$((SECONDS + timeout_secs))
  echo "Waiting for ${kind} ${namespace:+${namespace}/}${name} to be ${condition}"
  # kubectl wait fails if the resource, or its kind, does not exist yet
  until kubectl get "${kind}" "${name}" "${ns_args[@]}" >/dev/null 2>&1; do
    if (( SECONDS >= end )); then
      echo "Timed out waiting for ${kind} ${namespace:+${namespace}/}${name} to be created" >&2
      return 1
    fi
    sleep 5
  done
  local remaining=$((end - SECONDS))
  kubectl wait --timeout=$(( remaining > 1 ? remaining : 1 ))s --for=condition=${condition} "${kind}" "${name}" "${ns_args[@]}"
}

# Create a namespace if it does not exist, kubectl apply warns about namespaces it did not create
function ensure_namespace() {
  local namespace="${1:?usage: ensure_namespace <namespace>}"
  if ! kubectl get namespace "${namespace}" >/dev/null 2>&1; then
    kubectl create namespace "${namespace}"
  fi
}

# Prints the namespaces of the target cluster's Claude agent runner scale sets, comma separated: the apps in the cluster
# repository's target-cluster/apps/inputs/apps.yaml, or the file given, with a release whose runner runs as
# claude-runner-sa, e.g. the aws-claude-<owner>-<repository> arc-runners apps. Nothing when the file doesn't exist or
# has none. eks_target_env uses it as EKS_CLAUDE_AGENT_NAMESPACES' default, so each of them gets the Claude agent's
# read-only AWS role through EKS Pod Identity, see terraform/aws/eks/claude-agent.tf
function eks_claude_agent_namespaces() {
  local apps="${1:-${top_level:-.}/target-cluster/apps/inputs/apps.yaml}"
  [ -f "${apps}" ] || return 0
  yq '[.spec.defaultValues.apps[]? | select([.releases[]?.values.runner.serviceAccountName] | any_c(. == "claude-runner-sa")) | .namespace // .name] | unique | join(",")' "${apps}"
}

# Settings for an EKS target cluster, see setup.sh --target eks and resources/target-eks-config.yaml.
# Set any of them in the cluster repository's .envrc to override the defaults
function eks_target_env() {
  export AWS_REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-eu-west-1}}"
  export EKS_CLUSTER_NAME="${EKS_CLUSTER_NAME:-${GITHUB_MGMT_REPO}}"
  # Not the latest, changing it upgrades the cluster, see aws eks describe-cluster-versions
  export EKS_K8S_VERSION="${EKS_K8S_VERSION:-1.36}"
  export EKS_VPC_CIDR="${EKS_VPC_CIDR:-10.0.0.0/16}"
  export EKS_NODE_INSTANCE_TYPES="${EKS_NODE_INSTANCE_TYPES:-t3.large}"
  export EKS_NODE_MIN="${EKS_NODE_MIN:-2}"
  export EKS_NODE_MAX="${EKS_NODE_MAX:-4}"
  export EKS_NODE_DESIRED="${EKS_NODE_DESIRED:-3}"
  # Comma separated namespaces on the EKS cluster whose claude-runner-sa gets the Claude agent's read-only AWS role
  # through EKS Pod Identity, e.g. claude-<org>-<repo> for the aws-claude-* runner scale sets. By default the namespaces
  # of the target cluster's apps that run as claude-runner-sa, see eks_claude_agent_namespaces, set it empty for none
  export EKS_CLAUDE_AGENT_NAMESPACES="${EKS_CLAUDE_AGENT_NAMESPACES-$(eks_claude_agent_namespaces)}"
  # The Claude agent's read-only role, named by terraform/aws/eks/claude-agent.tf, see aws-creds.sh
  export EKS_CLAUDE_AGENT_ROLE="${EKS_CLUSTER_NAME}-claude-agent-read"
  # The EKS API endpoint is only reachable from this machine by default
  if [ -z "${EKS_PUBLIC_ACCESS_CIDRS:-}" ]; then
    set_public_ip_cidr
    export EKS_PUBLIC_ACCESS_CIDRS="${PUBLIC_IP_CIDR}"
  fi
}

# Set PUBLIC_IP_CIDR to this machine's public IP address as a CIDR block, e.g. 81.2.3.4/32, the only address that can
# reach the EKS API endpoint, ingress load balancer and VMs by default. It is looked up each time setup.sh is run, so a
# changed address, e.g. ISPs change home broadband addresses, is put in the cluster repository's config
function set_public_ip_cidr() {
  if [ -n "${PUBLIC_IP_CIDR:-}" ]; then
    return
  fi
  local ip
  ip="$(curl -sf --max-time 10 https://checkip.amazonaws.com || true)"
  if [[ ! "${ip}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Can't find this machine's public IP address, https://checkip.amazonaws.com returned '${ip}'" >&2
    exit 1
  fi
  export PUBLIC_IP_CIDR="${ip}/32"
  echo "Public IP address: ${PUBLIC_IP_CIDR}" >&2
}

# Succeeds if the EKS cluster's public API endpoint allows this machine, PUBLIC_IP_CIDR, and the cluster isn't being
# updated, e.g. its endpoint access being changed. Needs valid AWS credentials
function eks_endpoint_allows_this_machine() {
  local status cidrs out
  set_public_ip_cidr
  if ! out="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" \
      --query 'cluster.[status,join(`,`,resourcesVpcConfig.publicAccessCidrs)]' --output text 2>&1)"; then
    echo "Can't describe the EKS cluster ${EKS_CLUSTER_NAME}, if the AWS credentials have expired run aws-creds.sh: ${out}" >&2
    return 1
  fi
  read -r status cidrs <<< "${out}"
  [[ "${status:-}" == "ACTIVE" && ",${cidrs:-}," == *",${PUBLIC_IP_CIDR},"* ]]
}

# Wait for the EKS cluster's API endpoint to allow this machine. When this machine's public IP address has changed
# setup.sh --target eks updates the target-config ConfigMap, the eks Terraform object is run now, rather than at its
# next interval, to apply it. The current context is the local cluster running tofu-controller
# Usage: eks_wait_endpoint_access [timeout seconds]
function eks_wait_endpoint_access() {
  local timeout_secs="${1:-1800}" end
  if load_aws_creds && eks_endpoint_allows_this_machine; then
    return
  fi
  echo "Updating the EKS API endpoint's allowed CIDR blocks to ${EKS_PUBLIC_ACCESS_CIDRS}"
  flux reconcile kustomization flux-system -n flux-system --with-source
  kubectl annotate terraforms.infra.contrib.fluxcd.io eks -n flux-system --overwrite \
    reconcile.fluxcd.io/requestedAt="$(date +%s)" >/dev/null
  end=$((SECONDS + timeout_secs))
  # Reload the credentials each time, they may have been refreshed by aws-creds.sh while waiting
  until load_aws_creds && eks_endpoint_allows_this_machine; do
    if (( SECONDS >= end )); then
      echo "Timed out waiting for the EKS API endpoint to allow ${PUBLIC_IP_CIDR}, see kubectl describe terraform eks -n flux-system" >&2
      return 1
    fi
    echo "Waiting for the EKS API endpoint to allow ${PUBLIC_IP_CIDR}"
    sleep 20
  done
}

# Latest EKS optimized Amazon Linux 2023 node AMI release version for EKS_K8S_VERSION, the node group's ami_type, see
# terraform/aws/eks/main.tf. Needs valid AWS credentials
function eks_latest_ami_release() {
  aws ssm get-parameter --region "${AWS_REGION}" --query Parameter.Value --output text \
    --name "/aws/service/eks/optimized-ami/${EKS_K8S_VERSION}/amazon-linux-2023/x86_64/standard/recommended/release_version"
}

# Node AMI release version in the cluster repository's local-cluster/flux/eks-config.yaml, empty if it isn't set
function eks_pinned_ami_release() {
  local config="${top_level}/local-cluster/flux/eks-config.yaml"
  if [ -f "${config}" ]; then
    sed -n 's/^  node_ami_release_version: "\(.*\)"$/\1/p' "${config}"
  fi
}

# AWS credentials used for the EKS target, the cluster repository's creds/aws.sh, which is not in git, see aws-creds.sh
function aws_creds_file() {
  echo "${AWS_CREDS_FILE:-${top_level}/creds/aws.sh}"
}

# Use the creds/aws.sh credentials, so the AWS CLI uses the same account and identity as tofu-controller
function load_aws_creds() {
  local creds_file
  creds_file="$(aws_creds_file)"
  if [ -f "${creds_file}" ]; then
    # Not set by long term credentials, don't use the session's
    unset AWS_SESSION_TOKEN AWS_CREDENTIAL_EXPIRATION
    source "${creds_file}"
  fi
}

# S3 bucket and DynamoDB lock table holding the EKS target's Terraform state, created by aws-tf-backend.sh.
# Bucket names are global, so the default includes the account and region. Needs valid AWS credentials
function tf_backend_env() {
  eks_target_env
  if [ -z "${AWS_ACCOUNT_ID:-}" ]; then
    AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
    export AWS_ACCOUNT_ID
  fi
  export TF_STATE_BUCKET="${TF_STATE_BUCKET:-$(echo "tfstate-${AWS_ACCOUNT_ID}-${AWS_REGION}-${EKS_CLUSTER_NAME}" | \
    tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g' | cut -c1-63 | sed -E 's/-+$//')}"
  export TF_LOCK_TABLE="${TF_LOCK_TABLE:-tfstate-lock-${EKS_CLUSTER_NAME}}"
}

# Commit and push the given files if they have changed, e.g. files generated by setup.sh. Other changes in the working
# tree are not committed, so a rerun with nothing to commit, or with unrelated local changes, doesn't fail
# Usage: commit_and_push <message> <path>...
# setup.sh without --target: remove target-deploy.yaml, written to <flux dir> by an earlier setup.sh --target <type>,
# so Flux doesn't deploy the target's Terraform objects, see tofu_controller_deploy for tofu-controller. setup.sh
# commits and pushes the removal. The file is kept if the cluster has Terraform objects in flux-system, e.g. the eks
# object, as Flux pruning one makes tofu-controller destroy the target cluster, use eks-teardown.sh to destroy it first. <type>-config.yaml, e.g.
# eks-config.yaml, only holds the target-config ConfigMap, it is kept so the target's settings, e.g. its pinned node
# AMI, are used if setup.sh --target <type> is run again
# Usage: remove_target_deploy <flux dir>
function remove_target_deploy() {
  local flux_dir="${1:?usage: remove_target_deploy <flux dir>}" crds tf_objects=""
  local deploy="${flux_dir}/target-deploy.yaml"
  if [ ! -f "${deploy}" ]; then
    return
  fi
  # Fails, stopping setup.sh, if the cluster can't be reached, rather than assuming it has no Terraform objects
  crds="$(kubectl get crd -o name)"
  if grep -qx "customresourcedefinition.apiextensions.k8s.io/terraforms.infra.contrib.fluxcd.io" <<<"${crds}"; then
    tf_objects="$(kubectl get terraforms.infra.contrib.fluxcd.io -n flux-system -o name)"
  fi
  if [ -n "${tf_objects}" ]; then
    echo "WARNING: no --target, but ${deploy} is kept, as the cluster has Terraform objects:" >&2
    echo "${tf_objects}" | sed 's/^/  /' >&2
    echo "Removing it would make tofu-controller destroy the resources they created, e.g. the EKS cluster. Run" >&2
    echo "eks-teardown.sh to destroy the target cluster, then setup.sh again to remove it, or use --target to manage it" >&2
    return
  fi
  echo "No --target, removing ${deploy}, written by an earlier setup.sh --target, so Flux doesn't deploy a target cluster"
  rm -f "${deploy}"
}

# Prints true if the apps ResourceSetInputProvider file, e.g. local-cluster/apps/inputs/apps.yaml, has an app with infra,
# whose Terraform objects need tofu-controller, otherwise false, also when the file doesn't exist. Fails if yq can't
# read it
# Usage: apps_have_infra <apps file>
function apps_have_infra() {
  local apps_file="${1:?usage: apps_have_infra <apps file>}" count
  if [ ! -f "${apps_file}" ]; then
    echo false
    return
  fi
  count="$(yq '[.spec.defaultValues.apps[]? | select(has("infra"))] | length' "${apps_file}")"
  if [ "${count}" -gt 0 ]; then echo true; else echo false; fi
}

# setup.sh on a cluster that isn't EKS, whose core deploys tofu-controller: write or remove tofu-controller.yaml in
# <flux dir>, the tofu-controller Kustomization rendered from resources/tofu-controller-deploy.yaml. <wanted> is true
# when the cluster needs tofu-controller, setup.sh --target, TOFU_CONTROLLER=true or apps with infra. A
# target-deploy.yaml an earlier setup.sh --target rendered before tofu-controller had its own file has its own
# tofu-controller Kustomization, that one is removed from it, as Flux can't build a folder with the same object twice.
# When it isn't wanted the file is removed, so Flux uninstalls tofu-controller, unless the cluster has Terraform
# objects, as without tofu-controller nothing would destroy their resources when they are deleted. setup.sh commits
# and pushes the change
# Usage: tofu_controller_deploy <flux dir> <wanted: true|false>
function tofu_controller_deploy() {
  local flux_dir="${1:?usage: tofu_controller_deploy <flux dir> <wanted>}" wanted="${2:?usage: tofu_controller_deploy <flux dir> <wanted>}"
  local deploy="${flux_dir}/tofu-controller.yaml" target_deploy="${flux_dir}/target-deploy.yaml" crds tf_objects=""
  if [ "${wanted}" == "true" ]; then
    mkdir -p "${flux_dir}"
    envsubst < "$(local_or_global resources/tofu-controller-deploy.yaml)" > "${deploy}"
    if [ -f "${target_deploy}" ] && [ "$(yq ea '[select(.kind == "Kustomization" and .metadata.name == "tofu-controller")] | length' \
        "${target_deploy}")" -gt 0 ]; then
      echo "Moving the tofu-controller Kustomization from ${target_deploy} to ${deploy}"
      yq -i 'select(.kind != "Kustomization" or .metadata.name != "tofu-controller")' "${target_deploy}"
    fi
    return
  fi
  if [ ! -f "${deploy}" ]; then
    return
  fi
  # Fails, stopping setup.sh, if the cluster can't be reached, rather than assuming it has no Terraform objects
  crds="$(kubectl get crd -o name)"
  if grep -qx "customresourcedefinition.apiextensions.k8s.io/terraforms.infra.contrib.fluxcd.io" <<<"${crds}"; then
    tf_objects="$(kubectl get terraforms.infra.contrib.fluxcd.io -A -o name)"
  fi
  if [ -n "${tf_objects}" ]; then
    echo "WARNING: no --target or apps with infra, but ${deploy} is kept, as the cluster has Terraform objects:" >&2
    echo "${tf_objects}" | sed 's/^/  /' >&2
    echo "Without tofu-controller nothing would destroy their resources. Delete them, suspending the Kustomizations that" >&2
    echo "apply them, e.g. <app>-infra, wait for tofu-controller to destroy their resources, then run setup.sh again" >&2
    return
  fi
  echo "No --target or apps with infra, removing ${deploy}, so Flux doesn't deploy tofu-controller"
  rm -f "${deploy}"
}

# setup.sh --target <type>: resume the <type>-infra Kustomization if it is suspended. eks-teardown.sh suspends it, so
# Flux doesn't recreate the Terraform object it deletes, and while it is suspended Flux never creates the object, so
# setup.sh would wait for it until it timed out. Fails if the Terraform object is still being deleted, i.e. a teardown
# is still destroying the target cluster
# Usage: resume_target_infra <type>
function resume_target_infra() {
  local type="${1:?usage: resume_target_infra <type>}" suspended deleting
  local ks="${type}-infra"
  # Flux hasn't created the Kustomization yet, e.g. target-deploy.yaml was only just pushed, it isn't suspended
  if ! kubectl get kustomizations.kustomize.toolkit.fluxcd.io "${ks}" -n flux-system >/dev/null 2>&1; then
    return
  fi
  suspended="$(kubectl get kustomizations.kustomize.toolkit.fluxcd.io "${ks}" -n flux-system \
    -o jsonpath='{.spec.suspend}')"
  if [ "${suspended}" != "true" ]; then
    return
  fi
  deleting="$(kubectl get terraforms.infra.contrib.fluxcd.io "${type}" -n flux-system --ignore-not-found \
    -o jsonpath='{.metadata.deletionTimestamp}')"
  if [ -n "${deleting}" ]; then
    echo "The ${type} Terraform object is still being deleted, since ${deleting}, a teardown is destroying the target" >&2
    echo "cluster. Wait for it to finish, kubectl wait --for=delete terraforms.infra.contrib.fluxcd.io/${type} -n" >&2
    echo "flux-system --timeout=45m, then run setup.sh --target ${type} again" >&2
    return 1
  fi
  echo "Resuming the ${ks} Kustomization, suspended by eks-teardown.sh, so Flux creates the ${type} Terraform object"
  kubectl patch kustomizations.kustomize.toolkit.fluxcd.io "${ks}" -n flux-system --type merge \
    -p '{"spec":{"suspend":false}}' >/dev/null
}

function commit_and_push() {
  local message="${1:?usage: commit_and_push <message> <path>...}"
  shift
  git add -- "$@"
  if ! git diff --cached --quiet -- "$@"; then
    git commit -m "${message}" -- "$@"
    # --autostash, so unrelated local changes, e.g. edits not yet committed, do not stop the pull
    git pull --no-edit --autostash
    git push
  fi
}

# Settings for an EKS cluster's ingress load balancer, from the AWS resources created by terraform/aws/eks:
#   INGRESS_EIP_ALLOCATIONS: the Elastic IP addresses the AWS Load Balancer Controller gives the load balancer
#   local_dns:               the ingress domain, <first Elastic IP address>.sslip.io, it doesn't change when the load
#                            balancer is replaced, so it is known before the load balancer is created
#   AWS_VPC_ID:              the cluster's VPC, used by the AWS Load Balancer Controller
#   INGRESS_VPC_SOURCE_RANGES: the CIDR blocks of the VPC and the VPCs peered with it, which reach the load balancer's
#                            private IP addresses, see eks_ingress_private_dns. VPCs peered later are added when
#                            setup.sh is run again
#   INGRESS_PRIVATE_ZONE_ID: the ingress domain's private hosted zone, created by terraform/aws/eks
# Needs valid AWS credentials
function eks_ingress_env() {
  local eips
  # Sorted by name, <cluster>-ingress-<n>, so the first is always the same
  eips="$(aws ec2 describe-addresses --region "${AWS_REGION}" \
    --filters "Name=tag:Name,Values=${EKS_CLUSTER_NAME}-ingress-*" \
    --query 'Addresses[].[Tags[?Key==`Name`]|[0].Value,AllocationId,PublicIp]' --output text | sort)"
  if [ -z "${eips}" ]; then
    echo "The ingress Elastic IP addresses, ${EKS_CLUSTER_NAME}-ingress-*, don't exist. Run setup.sh --target eks in the" >&2
    echo "cluster repository's root folder to update the EKS cluster's Terraform" >&2
    exit 1
  fi
  INGRESS_EIP_ALLOCATIONS="$(awk '{print $2}' <<<"${eips}" | paste -sd, -)"
  export INGRESS_EIP_ALLOCATIONS
  export local_dns="$(head -1 <<<"${eips}" | awk '{print $3}').sslip.io"
  AWS_VPC_ID="$(aws eks describe-cluster --region "${AWS_REGION}" --name "${EKS_CLUSTER_NAME}" \
    --query cluster.resourcesVpcConfig.vpcId --output text)"
  export AWS_VPC_ID
  INGRESS_VPC_SOURCE_RANGES="$( {
    aws ec2 describe-vpcs --region "${AWS_REGION}" --vpc-ids "${AWS_VPC_ID}" --query 'Vpcs[].CidrBlock' --output text
    aws ec2 describe-vpc-peering-connections --region "${AWS_REGION}" \
      --filters "Name=requester-vpc-info.vpc-id,Values=${AWS_VPC_ID}" "Name=status-code,Values=active" \
      --query 'VpcPeeringConnections[].AccepterVpcInfo.CidrBlock' --output text
    aws ec2 describe-vpc-peering-connections --region "${AWS_REGION}" \
      --filters "Name=accepter-vpc-info.vpc-id,Values=${AWS_VPC_ID}" "Name=status-code,Values=active" \
      --query 'VpcPeeringConnections[].RequesterVpcInfo.CidrBlock' --output text
  } | tr '\t' '\n' | grep -v '^$' | sort -u | paste -sd, -)"
  export INGRESS_VPC_SOURCE_RANGES
  INGRESS_PRIVATE_ZONE_ID="$(aws route53 list-hosted-zones-by-vpc --region "${AWS_REGION}" --vpc-id "${AWS_VPC_ID}" \
    --vpc-region "${AWS_REGION}" --query "HostedZoneSummaries[?Name=='${local_dns}.'].HostedZoneId" --output text)"
  if [ -z "${INGRESS_PRIVATE_ZONE_ID}" ]; then
    echo "The ingress domain's private hosted zone, ${local_dns}, doesn't exist. Run setup.sh --target eks in the" >&2
    echo "cluster repository's root folder to update the EKS cluster's Terraform" >&2
    exit 1
  fi
  export INGRESS_PRIVATE_ZONE_ID
}

# Set the ingress domain's private hosted zone records, <domain> and *.<domain>, to the ingress load balancer's private
# IP addresses, so in the cluster's VPC, and VPCs associated with the zone, the ingress host names resolve to them,
# see terraform/aws/eks. Waits for the AWS Load Balancer Controller to create the load balancer. Its private IP
# addresses, one in each public subnet, don't change unless it is replaced, e.g. Traefik's Service is deleted, then
# run setup.sh again. Needs eks_ingress_env's settings
# Usage: eks_ingress_private_dns [timeout seconds]
function eks_ingress_private_dns() {
  local timeout_secs="${1:-900}" lb_host="" lb_arn="" lb_state="" ips="" end
  end=$((SECONDS + timeout_secs))
  until [ -n "${ips}" ]; do
    if (( SECONDS >= end )); then
      echo "Timed out waiting for the ingress load balancer's private IP addresses" >&2
      return 1
    fi
    lb_host="$(kubectl get service -n traefik traefik \
      -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null || true)"
    if [ -n "${lb_host}" ]; then
      read -r lb_arn lb_state < <(aws elbv2 describe-load-balancers --region "${AWS_REGION}" \
        --query "LoadBalancers[?DNSName=='${lb_host}'].[LoadBalancerArn,State.Code]" --output text || true)
      if [ "${lb_state:-}" == "active" ]; then
        # The load balancer's network interfaces are described as ELB net/<name>/<id>, from its ARN
        ips="$(aws ec2 describe-network-interfaces --region "${AWS_REGION}" \
          --filters "Name=description,Values=ELB ${lb_arn#*:loadbalancer/}" \
          --query 'NetworkInterfaces[].PrivateIpAddress' --output text | tr '\t' '\n' | grep -v '^$' | sort)"
      fi
    fi
    if [ -z "${ips}" ]; then
      echo "Waiting for the ingress load balancer ${lb_host:-to be created} ${lb_state:-}"
      sleep 10
    fi
  done
  echo "Ingress private IP addresses: $(paste -sd, - <<<"${ips}")"
  aws route53 change-resource-record-sets --hosted-zone-id "${INGRESS_PRIVATE_ZONE_ID}" --change-batch "$(
    jq -n --arg domain "${local_dns}" --arg ips "${ips}" '
      ($ips | split("\n") | map({Value: .})) as $records |
      {Changes: [$domain, "*." + $domain] | map({Action: "UPSERT", ResourceRecordSet:
        {Name: ., Type: "A", TTL: 60, ResourceRecords: $records}})}')" >/dev/null
}

# Wait for an https endpoint to respond, any HTTP status, e.g. vault via the ingress once the DNS name is in use
# Usage: wait_for_url <url> [timeout seconds]
function wait_for_url() {
  local url="${1:?usage: wait_for_url <url> [timeout seconds]}" timeout_secs="${2:-600}" end code out
  end=$((SECONDS + timeout_secs))
  while (( SECONDS < end )); do
    # curl's error, e.g. the name doesn't resolve, followed by the status code, 000 if there's no response
    out="$(curl -sSk -o /dev/null -w '%{http_code}' --max-time 5 "${url}" 2>&1 || true)"
    code="${out: -3}"
    # The ingress controller's default backend returns 404 for hosts no ingress matches
    if [[ "${code}" != "000" && "${code}" != "404" ]]; then
      return
    fi
    if [[ "${code}" == "404" ]]; then
      echo "Waiting for ${url}, the ingress controller returned 404, no ingress matches the host yet" >&2
    else
      echo "Waiting for ${url}, ${out%000}" >&2
    fi
    sleep 10
  done
  echo "Timed out waiting for ${url}" >&2
  return 1
}

# Set local_dns in a target cluster's .envrc, written by <target>-target.sh, and commit it
# Usage: set_envrc_local_dns <envrc file> <dns suffix>
function set_envrc_local_dns() {
  local envrc="${1:?usage: set_envrc_local_dns <envrc file> <dns suffix>}" dns="${2:?usage: set_envrc_local_dns <envrc file> <dns suffix>}"
  if [ ! -f "${envrc}" ] || ! grep -q '^export local_dns=' "${envrc}"; then
    return
  fi
  # Not sed -i, which makes a backup file on macOS
  sed "s|^export local_dns=.*|export local_dns=\"${dns}\"|" "${envrc}" > "${envrc}.tmp"
  mv "${envrc}.tmp" "${envrc}"
  commit_and_push "update target cluster ingress domain" "${envrc}"
}

# Ingress domain of the target cluster, local_dns in the cluster repository's target-cluster/.envrc, see
# eks-target.sh. Empty if there is no target cluster or its ingress domain isn't set
function target_dns_suffix() {
  local envrc="${top_level}/target-cluster/.envrc"
  if [ -f "${envrc}" ]; then
    sed -n 's/^export local_dns="\(.*\)"$/\1/p' "${envrc}"
  fi
}

# Set targetDnsSuffix in the cluster running tofu-controller's cluster-config, local-cluster/flux/cluster-config.yaml
# in the cluster repository, when the target cluster's ingress domain is set, so its apps use the new domain
# Usage: set_target_dns_suffix <dns suffix>
function set_target_dns_suffix() {
  local dns="${1:-}" config="${top_level}/local-cluster/flux/cluster-config.yaml"
  if [ -z "${dns}" ] || [ ! -f "${config}" ]; then
    return
  fi
  if grep -q '^  targetDnsSuffix:' "${config}"; then
    sed "s|^  targetDnsSuffix:.*|  targetDnsSuffix: \"${dns}\"|" "${config}" > "${config}.tmp"
  else
    { cat "${config}"; echo "  targetDnsSuffix: \"${dns}\""; } > "${config}.tmp"
  fi
  mv "${config}.tmp" "${config}"
  commit_and_push "update target cluster ingress domain" "${config}"
}
