#!/usr/bin/env bash

# Installs the pinned tools the CI scripts use into ~/.local/bin, from each tool's own releases, if they aren't there.
# mcp-grafana is the version the arc-runner image pins, checked against the image's SHA-256, so the tests run what the
# image has.
# registry is the distribution project's registry, the version in the registry:2 image the kind registry extra runs, for
# bin/test/registry-gc-test.sh, checked against the release's SHA-256.
# tofu is OpenTofu, which tofu-controller runs, for bin/ci-terraform.sh, checked against the release's SHA256SUMS.
# flux-operator is the Flux Operator's CLI, the version the kind cluster ran when it was added, for
# bin/ci-commit-status.sh, which builds the apps ResourceSet with it, checked against the release's checksums.
# envtest is controller-tools' build of kube-apiserver and etcd, at the kind cluster's Kubernetes version, into
# ~/.local/envtest/<version>, for bin/test/claude-orchestrator-admission-test.sh, checked against the release's SHA-512.
# vault is the Vault CLI and server, the version the in-cluster Vault runs, local-cluster/core/charts/common/vault, for
# bin/test/vault-app-auth-test.sh, which runs a dev server, checked against the release's SHA256SUMS.
# Usage: bin/ci-tools.sh <tool>... (kubeconform, hadolint, actionlint, shellcheck, mcp-grafana, registry, tofu,
# flux-operator, envtest, vault)
# Version: 1.7

set -euo pipefail

KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-0.8.0}"
HADOLINT_VERSION="${HADOLINT_VERSION:-2.16.1}"
ACTIONLINT_VERSION="${ACTIONLINT_VERSION:-1.7.12}"
SHELLCHECK_VERSION="${SHELLCHECK_VERSION:-0.12.0}"
REGISTRY_VERSION="${REGISTRY_VERSION:-2.8.3}"
TOFU_VERSION="${TOFU_VERSION:-1.13.12}"
FLUX_OPERATOR_VERSION="${FLUX_OPERATOR_VERSION:-0.65.0}"
ENVTEST_VERSION="${ENVTEST_VERSION:-1.37.0}"
VAULT_VERSION="${VAULT_VERSION:-1.18.1}"

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
function image_arg() {
    sed -n "s/^ARG $1=//p" "${ROOT_DIR}/images/arc-runner/Dockerfile" | head -1
}

BIN_DIR="${HOME}/.local/bin"
mkdir -p "${BIN_DIR}"

case "$(uname -m)" in
    x86_64 | amd64) arch=amd64; hadolint_arch=x86_64; shellcheck_arch=x86_64; mcp_grafana_arch=x86_64 ;;
    aarch64 | arm64) arch=arm64; hadolint_arch=arm64; shellcheck_arch=aarch64; mcp_grafana_arch=arm64 ;;
    *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

for tool in "$@"; do
    if [[ -x "${BIN_DIR}/${tool}" ]] || [[ "${tool}" == envtest && -x "${HOME}/.local/envtest/${ENVTEST_VERSION}/kube-apiserver" ]]; then
        continue
    fi
    case "${tool}" in
        kubeconform)
            curl -fsSL "https://github.com/yannh/kubeconform/releases/download/v${KUBECONFORM_VERSION}/kubeconform-linux-${arch}.tar.gz" \
                | tar -xz -C "${tmp}" kubeconform
            install -m 755 "${tmp}/kubeconform" "${BIN_DIR}/kubeconform" ;;
        hadolint)
            curl -fsSL -o "${BIN_DIR}/hadolint" \
                "https://github.com/hadolint/hadolint/releases/download/v${HADOLINT_VERSION}/hadolint-linux-${hadolint_arch}"
            chmod 755 "${BIN_DIR}/hadolint" ;;
        actionlint)
            curl -fsSL "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_linux_${arch}.tar.gz" \
                | tar -xz -C "${tmp}" actionlint
            install -m 755 "${tmp}/actionlint" "${BIN_DIR}/actionlint" ;;
        shellcheck)
            curl -fsSL "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.linux.${shellcheck_arch}.tar.gz" \
                | tar -xz -C "${tmp}"
            install -m 755 "${tmp}/shellcheck-v${SHELLCHECK_VERSION}/shellcheck" "${BIN_DIR}/shellcheck" ;;
        mcp-grafana)
            version="$(image_arg MCP_GRAFANA_VERSION)"
            sha256="$(image_arg "MCP_GRAFANA_SHA256_${arch^^}")"
            curl -fsSL -o "${tmp}/mcp-grafana.tar.gz" \
                "https://github.com/grafana/mcp-grafana/releases/download/v${version}/mcp-grafana_Linux_${mcp_grafana_arch}.tar.gz"
            echo "${sha256}  ${tmp}/mcp-grafana.tar.gz" | sha256sum -c --quiet -
            tar -xzf "${tmp}/mcp-grafana.tar.gz" -C "${tmp}" mcp-grafana
            install -m 755 "${tmp}/mcp-grafana" "${BIN_DIR}/mcp-grafana" ;;
        registry)
            archive="registry_${REGISTRY_VERSION}_linux_${arch}.tar.gz"
            base="https://github.com/distribution/distribution/releases/download/v${REGISTRY_VERSION}"
            curl -fsSL -o "${tmp}/${archive}" "${base}/${archive}"
            curl -fsSL -o "${tmp}/${archive}.sha256" "${base}/${archive}.sha256"
            echo "$(awk '{print $1}' "${tmp}/${archive}.sha256")  ${tmp}/${archive}" | sha256sum -c --quiet -
            tar -xzf "${tmp}/${archive}" -C "${tmp}" registry
            install -m 755 "${tmp}/registry" "${BIN_DIR}/registry" ;;
        tofu)
            archive="tofu_${TOFU_VERSION}_linux_${arch}.tar.gz"
            base="https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}"
            curl -fsSL -o "${tmp}/${archive}" "${base}/${archive}"
            curl -fsSL -o "${tmp}/SHA256SUMS" "${base}/tofu_${TOFU_VERSION}_SHA256SUMS"
            (cd "${tmp}" && grep " ${archive}\$" SHA256SUMS | sha256sum -c --quiet -)
            tar -xzf "${tmp}/${archive}" -C "${tmp}" tofu
            install -m 755 "${tmp}/tofu" "${BIN_DIR}/tofu" ;;
        flux-operator)
            archive="flux-operator_${FLUX_OPERATOR_VERSION}_linux_${arch}.tar.gz"
            base="https://github.com/controlplaneio-fluxcd/flux-operator/releases/download/v${FLUX_OPERATOR_VERSION}"
            curl -fsSL -o "${tmp}/${archive}" "${base}/${archive}"
            curl -fsSL -o "${tmp}/checksums.txt" "${base}/flux-operator_${FLUX_OPERATOR_VERSION}_checksums.txt"
            (cd "${tmp}" && grep " ${archive}\$" checksums.txt | sha256sum -c --quiet -)
            tar -xzf "${tmp}/${archive}" -C "${tmp}" flux-operator
            install -m 755 "${tmp}/flux-operator" "${BIN_DIR}/flux-operator" ;;
        envtest)
            archive="envtest-v${ENVTEST_VERSION}-linux-${arch}.tar.gz"
            base="https://github.com/kubernetes-sigs/controller-tools/releases/download/envtest-v${ENVTEST_VERSION}"
            curl -fsSL -o "${tmp}/${archive}" "${base}/${archive}"
            curl -fsSL -o "${tmp}/${archive}.sha512" "${base}/${archive}.sha512"
            echo "$(awk '{print $1}' "${tmp}/${archive}.sha512")  ${tmp}/${archive}" | sha512sum -c --quiet -
            tar -xzf "${tmp}/${archive}" -C "${tmp}"
            mkdir -p "${HOME}/.local/envtest/${ENVTEST_VERSION}"
            install -m 755 "${tmp}/controller-tools/envtest/kube-apiserver" "${tmp}/controller-tools/envtest/etcd" \
                "${tmp}/controller-tools/envtest/kubectl" "${HOME}/.local/envtest/${ENVTEST_VERSION}/" ;;
        vault)
            archive="vault_${VAULT_VERSION}_linux_${arch}.zip"
            base="https://releases.hashicorp.com/vault/${VAULT_VERSION}"
            curl -fsSL -o "${tmp}/${archive}" "${base}/${archive}"
            curl -fsSL -o "${tmp}/SHA256SUMS" "${base}/vault_${VAULT_VERSION}_SHA256SUMS"
            (cd "${tmp}" && grep " ${archive}\$" SHA256SUMS | sha256sum -c --quiet -)
            # With python3, so it doesn't depend on unzip being installed
            python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("vault", sys.argv[2])' "${tmp}/${archive}" "${tmp}"
            install -m 755 "${tmp}/vault" "${BIN_DIR}/vault" ;;
        *) echo "unknown tool: ${tool}" >&2; exit 1 ;;
    esac
done
