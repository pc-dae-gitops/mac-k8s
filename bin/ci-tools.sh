#!/usr/bin/env bash

# Installs the pinned tools the CI scripts use into ~/.local/bin, from each tool's own releases, if they aren't there.
# Usage: bin/ci-tools.sh <tool>... (kubeconform, hadolint, actionlint, shellcheck)
# Version: 1.1

set -euo pipefail

KUBECONFORM_VERSION="${KUBECONFORM_VERSION:-0.8.0}"
HADOLINT_VERSION="${HADOLINT_VERSION:-2.16.1}"
ACTIONLINT_VERSION="${ACTIONLINT_VERSION:-1.7.12}"
SHELLCHECK_VERSION="${SHELLCHECK_VERSION:-0.12.0}"

BIN_DIR="${HOME}/.local/bin"
mkdir -p "${BIN_DIR}"

case "$(uname -m)" in
    x86_64 | amd64) arch=amd64; hadolint_arch=x86_64; shellcheck_arch=x86_64 ;;
    aarch64 | arm64) arch=arm64; hadolint_arch=arm64; shellcheck_arch=aarch64 ;;
    *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

for tool in "$@"; do
    if [[ -x "${BIN_DIR}/${tool}" ]]; then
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
        *) echo "unknown tool: ${tool}" >&2; exit 1 ;;
    esac
done
