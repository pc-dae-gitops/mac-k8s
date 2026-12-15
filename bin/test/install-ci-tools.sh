#!/usr/bin/env bash

# Installs the tools CI needs that the runner image doesn't have into ~/.local/bin, without root, as sudo doesn't work
# on the repository's runner scale set. envsubst and shellcheck come from the Ubuntu archive, actionlint from its
# GitHub releases.
# Usage: bin/test/install-ci-tools.sh <tool>..., tools: envsubst, shellcheck, actionlint

set -euo pipefail

ACTIONLINT_VERSION="1.7.7"
bin_dir="${HOME}/.local/bin"
mkdir -p "${bin_dir}"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ci-tools.XXXXXX")"
trap 'rm -rf "${work_dir}"' EXIT

# Downloads an Ubuntu package with apt-get, using its own package lists so it doesn't need root, and copies a binary
# from it
function install_deb() {
  local package="${1}"
  local binary="${2}"
  local opts=(-o "Dir::State::Lists=${work_dir}/lists" -o "Dir::Cache=${work_dir}/cache" -o Debug::NoLocking=1)
  mkdir -p "${work_dir}/lists/partial" "${work_dir}/cache/archives/partial" "${work_dir}/deb"
  if [ ! -f "${work_dir}/lists/updated" ]; then
    apt-get "${opts[@]}" update -qq
    touch "${work_dir}/lists/updated"
  fi
  (cd "${work_dir}/deb" && apt-get "${opts[@]}" download "${package}")
  dpkg -x "${work_dir}/deb/${package}"_*.deb "${work_dir}/${package}"
  install -m 755 "${work_dir}/${package}/usr/bin/${binary}" "${bin_dir}/${binary}"
}

function install_actionlint() {
  local arch
  case "$(uname -m)" in
    x86_64) arch=amd64;;
    aarch64|arm64) arch=arm64;;
    *) echo "unsupported architecture $(uname -m)" >&2; exit 1;;
  esac
  local base="https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}"
  local archive="actionlint_${ACTIONLINT_VERSION}_linux_${arch}.tar.gz"
  curl -fsSL -o "${work_dir}/${archive}" "${base}/${archive}"
  curl -fsSL -o "${work_dir}/checksums.txt" "${base}/actionlint_${ACTIONLINT_VERSION}_checksums.txt"
  (cd "${work_dir}" && grep " ${archive}\$" checksums.txt | sha256sum -c -)
  tar -xzf "${work_dir}/${archive}" -C "${work_dir}" actionlint
  install -m 755 "${work_dir}/actionlint" "${bin_dir}/actionlint"
}

for tool in "$@"; do
  if command -v "${tool}" >/dev/null; then
    echo "${tool} is already installed"
    continue
  fi
  echo "Installing ${tool}"
  case "${tool}" in
    envsubst) install_deb gettext-base envsubst;;
    shellcheck) install_deb shellcheck shellcheck;;
    actionlint) install_actionlint;;
    *) echo "unknown tool ${tool}" >&2; exit 1;;
  esac
done
