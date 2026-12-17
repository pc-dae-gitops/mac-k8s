#!/usr/bin/env bash

# Checks the arc-runner image, images/arc-runner: lints its Dockerfile with hadolint, and checks the pinned docker CLI and
# buildx plugin it downloads exist for both of its platforms, linux/amd64 and linux/arm64, and run, with a client-side
# docker login, which needs no Docker daemon, as in the runner pod. Checks the pinned mcp-grafana's SHA-256 for both
# platforms are those in the release's checksums file, and that it runs. Checks the pinned AWS CLI's downloads for both
# platforms are signed with images/arc-runner/awscli-public-key.asc, with gpgv, and that it runs. The CI runners have no Docker daemon to build
# the image itself, build it with make in images/arc-runner. Checks the Makefile's builder caps its build cache. Installs
# hadolint and mcp-grafana with bin/ci-tools.sh.
# Usage: bin/ci-arc-runner-image.sh
# Version: 1.3

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." &>/dev/null && pwd)"
DOCKERFILE="${ROOT_DIR}/images/arc-runner/Dockerfile"

"${ROOT_DIR}/bin/ci-tools.sh" hadolint
PATH="${HOME}/.local/bin:${PATH}"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

echo "--- hadolint"
hadolint --failure-threshold error "${DOCKERFILE}"

function arg() {
    sed -n "s/^ARG $1=//p" "${DOCKERFILE}" | head -1
}
docker_version="$(arg DOCKER_VERSION)"
buildx_version="$(arg BUILDX_VERSION)"
if [[ -z "${docker_version}" || -z "${buildx_version}" ]]; then
    echo "FAIL: the Dockerfile doesn't pin DOCKER_VERSION and BUILDX_VERSION" >&2
    exit 1
fi

echo "--- the docker CLI ${docker_version} and buildx ${buildx_version} downloads"
for pair in amd64:x86_64 arm64:aarch64; do
    tool_arch="${pair%%:*}"
    docker_arch="${pair##*:}"
    for url in "https://download.docker.com/linux/static/stable/${docker_arch}/docker-${docker_version}.tgz" \
        "https://github.com/docker/buildx/releases/download/v${buildx_version}/buildx-v${buildx_version}.linux-${tool_arch}"; do
        if ! curl -fsSLI -o /dev/null "${url}"; then
            echo "FAIL: ${url} doesn't exist" >&2
            exit 1
        fi
        echo "ok ${url}"
    done
done

echo "--- the docker CLI and buildx run, as installed in the image"
case "$(uname -m)" in
    x86_64 | amd64) tool_arch=amd64; docker_arch=x86_64 ;;
    aarch64 | arm64) tool_arch=arm64; docker_arch=aarch64 ;;
    *) echo "unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac
mkdir -p "${work}/bin" "${work}/cli-plugins" "${work}/config"
curl -fsSL "https://download.docker.com/linux/static/stable/${docker_arch}/docker-${docker_version}.tgz" |
    tar -xz -C "${work}" docker/docker
install -m 755 "${work}/docker/docker" "${work}/bin/docker"
curl -fsSL -o "${work}/cli-plugins/docker-buildx" \
    "https://github.com/docker/buildx/releases/download/v${buildx_version}/buildx-v${buildx_version}.linux-${tool_arch}"
chmod 755 "${work}/cli-plugins/docker-buildx"
printf '{"cliPluginsExtraDirs": ["%s"]}\n' "${work}/cli-plugins" > "${work}/config/config.json"
export DOCKER_CONFIG="${work}/config"
export DOCKER_HOST="unix://${work}/no-daemon.sock"
"${work}/bin/docker" --version | grep -F "${docker_version}"
"${work}/bin/docker" buildx version | grep -F "v${buildx_version}"
# A remote builder needs no daemon
"${work}/bin/docker" buildx create --name ci-remote --driver remote tcp://127.0.0.1:1 >/dev/null
grep -q ci-remote <<<"$("${work}/bin/docker" buildx ls 2>/dev/null)"
# docker login logs in client side when there's no daemon: bad credentials get the registry's answer, not a daemon error
if login="$(printf 'not-a-token\n' | "${work}/bin/docker" login docker.io --username ci-not-a-user --password-stdin 2>&1)"; then
    echo "FAIL: docker login succeeded with bad credentials" >&2
    exit 1
fi
if ! grep -qi "unauthorized\|incorrect username or password" <<<"${login}"; then
    echo "FAIL: docker login without a daemon didn't reach the registry: ${login}" >&2
    exit 1
fi
echo "ok docker login without a daemon reaches the registry"

mcp_grafana_version="$(arg MCP_GRAFANA_VERSION)"
echo "--- mcp-grafana ${mcp_grafana_version}'s pinned SHA-256"
curl -fsSL -o "${work}/mcp-grafana-checksums.txt" \
    "https://github.com/grafana/mcp-grafana/releases/download/v${mcp_grafana_version}/mcp-grafana_${mcp_grafana_version}_checksums.txt"
for pair in AMD64:x86_64 ARM64:arm64; do
    pinned="$(arg "MCP_GRAFANA_SHA256_${pair%%:*}")"
    asset="mcp-grafana_Linux_${pair##*:}.tar.gz"
    released="$(awk -v asset="${asset}" '$2 == asset {print $1}' "${work}/mcp-grafana-checksums.txt")"
    if [[ -z "${pinned}" || "${pinned}" != "${released}" ]]; then
        echo "FAIL: MCP_GRAFANA_SHA256_${pair%%:*}, ${pinned:-not set}, isn't ${asset}'s SHA-256 in the release, ${released:-not listed}" >&2
        exit 1
    fi
    echo "ok ${asset} ${pinned}"
done

echo "--- mcp-grafana runs, as installed in the image"
"${ROOT_DIR}/bin/ci-tools.sh" mcp-grafana
got="$(mcp-grafana --version)"
if [[ "${got}" != "${mcp_grafana_version}" ]]; then
    echo "FAIL: mcp-grafana --version is ${got}, not ${mcp_grafana_version}" >&2
    exit 1
fi
echo "ok mcp-grafana ${got}"

aws_cli_version="$(arg AWS_CLI_VERSION)"
echo "--- AWS CLI ${aws_cli_version}'s downloads are signed with awscli-public-key.asc, issue #81"
# The key dearmoured, the binary form gpgv reads, as the Dockerfile does
sed '1,/^$/d; /^=/d; /^-----END/d' "${ROOT_DIR}/images/arc-runner/awscli-public-key.asc" | base64 -d > "${work}/awscli.gpg"
for aws_arch in x86_64 aarch64; do
    zip="${work}/awscli-${aws_arch}.zip"
    curl -fsSL -o "${zip}" "https://awscli.amazonaws.com/awscli-exe-linux-${aws_arch}-${aws_cli_version}.zip"
    curl -fsSL -o "${zip}.sig" "https://awscli.amazonaws.com/awscli-exe-linux-${aws_arch}-${aws_cli_version}.zip.sig"
    if ! gpgv --keyring "${work}/awscli.gpg" "${zip}.sig" "${zip}" 2>"${work}/gpgv.log"; then
        cat "${work}/gpgv.log" >&2
        echo "FAIL: the AWS CLI ${aws_cli_version} download for ${aws_arch} isn't signed with images/arc-runner/awscli-public-key.asc" >&2
        exit 1
    fi
    echo "ok AWS CLI ${aws_cli_version} ${aws_arch} signature"
done
cp "${zip}" "${work}/tampered.zip"
echo x >> "${work}/tampered.zip"
if gpgv --keyring "${work}/awscli.gpg" "${zip}.sig" "${work}/tampered.zip" 2>/dev/null; then
    echo "FAIL: gpgv accepted a changed AWS CLI download" >&2
    exit 1
fi

echo "--- the AWS CLI runs, as installed in the image"
case "$(uname -m)" in
    x86_64 | amd64) aws_arch=x86_64 ;;
    aarch64 | arm64) aws_arch=aarch64 ;;
esac
unzip -q "${work}/awscli-${aws_arch}.zip" -d "${work}/awscli"
"${work}/awscli/aws/install" --install-dir "${work}/aws-cli" --bin-dir "${work}/aws-cli/bin" >/dev/null
got="$("${work}/aws-cli/bin/aws" --version)"
if [[ "${got}" != "aws-cli/${aws_cli_version} "* ]]; then
    echo "FAIL: aws --version is ${got}, not aws-cli/${aws_cli_version}" >&2
    exit 1
fi
echo "ok ${got}"

echo "--- the Makefile's builder caps its build cache, issue #64"
config="$(make -s -C "${ROOT_DIR}/images/arc-runner" buildkitd-config BUILD_CACHE_MAX=7GB)"
expected="$(printf '[worker.oci]\n  gc = true\n  maxUsedSpace = "7GB"')"
if [[ "${config}" != "${expected}" ]]; then
    echo "FAIL: make buildkitd-config printed ${config}, expected ${expected}" >&2
    exit 1
fi
builder="$(make -n -C "${ROOT_DIR}/images/arc-runner" builder)"
if [[ "${builder}" != *"docker buildx create"*"--buildkitd-config"* || "${builder}" != *'maxUsedSpace = "20GB"'* ]]; then
    echo "FAIL: make builder doesn't create the builder with the BuildKit configuration: ${builder}" >&2
    exit 1
fi
echo "ok the builder's build cache is capped"

echo "arc-runner image checks passed"
