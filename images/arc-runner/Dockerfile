# syntax=docker/dockerfile:1

# The base image, the Makefile sets it to the CORP_MIRROR's copy when that is set
ARG BASE_IMAGE=mcr.microsoft.com/dotnet/runtime-deps:8.0-jammy

# GitHub Actions ARC runner for none-mode jobs. All downloaded tool versions
# are pinned and can be overridden with --build-arg when upgrading.
FROM ${BASE_IMAGE} AS build

ARG TARGETOS
ARG TARGETARCH
ARG RUNNER_VERSION=2.338.2
ARG RUNNER_CONTAINER_HOOKS_VERSION=0.8.1
ARG HELM_VERSION=3.17.1
ARG YQ_VERSION=4.45.1
# Used by the Claude agent workflow, pc-dae-gitops/mac-k8s/.github/workflows/claude-agent.yaml, to diagnose the cluster
# read-only and to work with issues and pull requests
ARG KUBECTL_VERSION=1.33.4
ARG FLUX_VERSION=2.6.4
ARG GH_VERSION=2.74.0
# Build toolchains, so the Claude agent can build and test the changes it makes. Temurin's version is as its release
# names it, e.g. 21.0.13.1+2
ARG JDK_VERSION=21.0.13.1+2
ARG MAVEN_VERSION=3.9.16
ARG GO_VERSION=1.26.12
ARG NODE_VERSION=26.15.0
# The docker CLI and buildx plugin, so CD jobs can log in to a registry and build and push images with the runner's
# BuildKit sidecar, the arc-runners chart's runner.buildkit, through buildx's remote driver. There's no Docker daemon in
# the runner pod, docker login works without one
ARG DOCKER_VERSION=29.10.2
ARG BUILDX_VERSION=0.39.1
# Grafana's MCP server, so the Claude agent can query metrics, logs and alerts read-only through Grafana's data sources,
# see the Claude agent's observability section in pc-dae-gitops/mac-k8s's README. The SHA-256 of each platform's
# release archive, from the release's mcp-grafana_<version>_checksums.txt, change them with the version
ARG MCP_GRAFANA_VERSION=2.7.0
ARG MCP_GRAFANA_SHA256_AMD64=7effe16905cfae78590bea387109fe26cfc0a1d03e79ad2dd260f8b1f0ab9025
ARG MCP_GRAFANA_SHA256_ARM64=2a5032d79419fd6fd5d84a3ebd3c83400ebc6da6dd5d0ba95ca060b0f22b67b4
# AWS CLI v2, so the Claude agent can read the EKS target cluster's AWS account, with the read-only role's credentials,
# and get tokens for its kubeconfig, aws eks get-token, see the Claude agent's EKS section in pc-dae-gitops/mac-k8s's
# README. The download is checked against its signature, with gpgv, which apt needs so the base image has it, and the AWS
# CLI team's public key, awscli-public-key.asc, from
# https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html, fingerprint
# FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C, which expires on 2027-07-01, replace it from there when it does
ARG AWS_CLI_VERSION=2.44.2

# apt-get-update.sh retries apt-get update, e.g. while Ubuntu's mirrors sync, it's bind mounted so it isn't in the image
RUN --mount=type=bind,source=apt-get-update.sh,target=/tmp/apt-get-update.sh \
    sh /tmp/apt-get-update.sh \
    && apt-get install -y --no-install-recommends ca-certificates curl unzip tar gzip xz-utils \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/downloads

# Installed in /opt/aws-cli, its bin directory has the aws command
RUN --mount=type=bind,source=awscli-public-key.asc,target=/tmp/awscli-public-key.asc \
    case "${TARGETARCH}" in \
      amd64) AWS_CLI_ARCH=x86_64 ;; \
      arm64) AWS_CLI_ARCH=aarch64 ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && curl -fsSL -o awscliv2.zip "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_CLI_ARCH}-${AWS_CLI_VERSION}.zip" \
    && curl -fsSL -o awscliv2.zip.sig "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_CLI_ARCH}-${AWS_CLI_VERSION}.zip.sig" \
    && sed '1,/^$/d; /^=/d; /^-----END/d' /tmp/awscli-public-key.asc | base64 -d > awscli-public-key.gpg \
    && gpgv --keyring ./awscli-public-key.gpg awscliv2.zip.sig awscliv2.zip \
    && unzip -q awscliv2.zip \
    && ./aws/install --install-dir /opt/aws-cli --bin-dir /opt/aws-cli/bin \
    && /opt/aws-cli/bin/aws --version \
    && rm -rf awscliv2.zip awscliv2.zip.sig awscli-public-key.gpg aws

RUN case "${TARGETOS}" in \
      linux) ;; \
      *) echo "unsupported operating system: ${TARGETOS}" >&2; exit 1 ;; \
    esac \
    && case "${TARGETARCH}" in \
      amd64) RUNNER_ARCH=x64; TOOL_ARCH=amd64; JDK_ARCH=x64; DOCKER_ARCH=x86_64; \
        MCP_GRAFANA_ARCH=x86_64; MCP_GRAFANA_SHA256="${MCP_GRAFANA_SHA256_AMD64}" ;; \
      arm64) RUNNER_ARCH=arm64; TOOL_ARCH=arm64; JDK_ARCH=aarch64; DOCKER_ARCH=aarch64; \
        MCP_GRAFANA_ARCH=arm64; MCP_GRAFANA_SHA256="${MCP_GRAFANA_SHA256_ARM64}" ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac \
    && mkdir -p /opt/runner /opt/tools \
    && curl -fsSL -o runner.tar.gz \
      "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-${TARGETOS}-${RUNNER_ARCH}-${RUNNER_VERSION}.tar.gz" \
    && tar -xzf runner.tar.gz -C /opt/runner \
    && curl -fsSL -o container-hooks.zip \
      "https://github.com/actions/runner-container-hooks/releases/download/v${RUNNER_CONTAINER_HOOKS_VERSION}/actions-runner-hooks-k8s-${RUNNER_CONTAINER_HOOKS_VERSION}.zip" \
    && mkdir -p /opt/runner/k8s \
    && unzip -q container-hooks.zip -d /opt/runner/k8s \
    && curl -fsSL -o /opt/tools/yq \
      "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${TOOL_ARCH}" \
    && chmod 755 /opt/tools/yq \
    && curl -fsSL -o helm.tar.gz \
      "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${TOOL_ARCH}.tar.gz" \
    && tar -xzf helm.tar.gz -C /tmp/downloads \
    && install -m 755 "linux-${TOOL_ARCH}/helm" /opt/tools/helm \
    && curl -fsSL -o /opt/tools/kubectl \
      "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${TOOL_ARCH}/kubectl" \
    && chmod 755 /opt/tools/kubectl \
    && curl -fsSL -o flux.tar.gz \
      "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_linux_${TOOL_ARCH}.tar.gz" \
    && tar -xzf flux.tar.gz -C /tmp/downloads flux \
    && install -m 755 flux /opt/tools/flux \
    && curl -fsSL -o gh.tar.gz \
      "https://github.com/cli/cli/releases/download/v${GH_VERSION}/gh_${GH_VERSION}_linux_${TOOL_ARCH}.tar.gz" \
    && tar -xzf gh.tar.gz -C /tmp/downloads \
    && install -m 755 "gh_${GH_VERSION}_linux_${TOOL_ARCH}/bin/gh" /opt/tools/gh \
    && curl -fsSL -o docker.tgz \
      "https://download.docker.com/linux/static/stable/${DOCKER_ARCH}/docker-${DOCKER_VERSION}.tgz" \
    && tar -xzf docker.tgz -C /tmp/downloads docker/docker \
    && install -m 755 docker/docker /opt/tools/docker \
    && mkdir -p /opt/cli-plugins \
    && curl -fsSL -o /opt/cli-plugins/docker-buildx \
      "https://github.com/docker/buildx/releases/download/v${BUILDX_VERSION}/buildx-v${BUILDX_VERSION}.linux-${TOOL_ARCH}" \
    && chmod 755 /opt/cli-plugins/docker-buildx \
    && curl -fsSL -o mcp-grafana.tar.gz \
      "https://github.com/grafana/mcp-grafana/releases/download/v${MCP_GRAFANA_VERSION}/mcp-grafana_Linux_${MCP_GRAFANA_ARCH}.tar.gz" \
    && echo "${MCP_GRAFANA_SHA256}  mcp-grafana.tar.gz" | sha256sum -c - \
    && mkdir -p mcp-grafana \
    && tar -xzf mcp-grafana.tar.gz -C mcp-grafana mcp-grafana \
    && install -m 755 mcp-grafana/mcp-grafana /opt/tools/mcp-grafana \
    && mkdir -p /opt/jdk /opt/maven /opt/go /opt/node \
    && curl -fsSL -o jdk.tar.gz \
      "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-$(echo "${JDK_VERSION}" | sed 's/+/%2B/')/OpenJDK21U-jdk_${JDK_ARCH}_linux_hotspot_$(echo "${JDK_VERSION}" | tr + _).tar.gz" \
    && tar -xzf jdk.tar.gz -C /opt/jdk --strip-components=1 \
    && curl -fsSL -o maven.tar.gz \
      "https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/${MAVEN_VERSION}/apache-maven-${MAVEN_VERSION}-bin.tar.gz" \
    && tar -xzf maven.tar.gz -C /opt/maven --strip-components=1 \
    && curl -fsSL -o go.tar.gz "https://go.dev/dl/go${GO_VERSION}.linux-${TOOL_ARCH}.tar.gz" \
    && tar -xzf go.tar.gz -C /opt/go --strip-components=1 \
    && curl -fsSL -o node.tar.xz \
      "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-${RUNNER_ARCH}.tar.xz" \
    && tar -xJf node.tar.xz -C /opt/node --strip-components=1

FROM ${BASE_IMAGE}

ARG RUNNER_UID=1001

# RUNNER_MANUALLY_TRAP_SIG, ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT and ImageOS match
# the upstream ghcr.io/actions/actions-runner image this replaces: run.sh (PID 1)
# forwards SIGTERM to the listener, and runner logs reach pod stdout.
#
# The toolchains are in /opt. A job without root installs more tools in its home directory, which is on the PATH:
# downloaded binaries in ~/.local/bin, `pip install --user`, `npm install -g` and `go install`
ENV DEBIAN_FRONTEND=noninteractive \
    HOME=/home/runner \
    JAVA_HOME=/opt/jdk \
    MAVEN_HOME=/opt/maven \
    GOPATH=/home/runner/go \
    GOBIN=/home/runner/.local/bin \
    NPM_CONFIG_PREFIX=/home/runner/.local \
    PATH=/home/runner/.local/bin:/opt/jdk/bin:/opt/maven/bin:/opt/go/bin:/opt/node/bin:${PATH} \
    RUNNER_MANUALLY_TRAP_SIG=1 \
    ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 \
    ImageOS=ubuntu22

RUN --mount=type=bind,source=apt-get-update.sh,target=/tmp/apt-get-update.sh \
    sh /tmp/apt-get-update.sh \
    && apt-get install -y --no-install-recommends \
      bash \
      build-essential \
      ca-certificates \
      coreutils \
      curl \
      git \
      git-lfs \
      gzip \
      jq \
      openssl \
      python3 \
      python3-pip \
      python3-venv \
      sudo \
      tar \
      unzip \
      wget \
      xz-utils \
      zip \
    && rm -rf /var/lib/apt/lists/* \
    && git lfs install --system

COPY --from=build /opt/runner/ /home/runner/
COPY --from=build /opt/tools/helm /opt/tools/yq /opt/tools/kubectl /opt/tools/flux /opt/tools/gh /opt/tools/docker \
  /opt/tools/mcp-grafana /usr/local/bin/
COPY --from=build /opt/cli-plugins/docker-buildx /usr/local/lib/docker/cli-plugins/docker-buildx
COPY --from=build /opt/jdk/ /opt/jdk/
COPY --from=build /opt/maven/ /opt/maven/
COPY --from=build /opt/go/ /opt/go/
COPY --from=build /opt/node/ /opt/node/
COPY --from=build /opt/aws-cli/ /opt/aws-cli/

# Corporate/zscaler CA is injected at runtime via the chart's customCA ConfigMap mount, not baked.
RUN ln -sf /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-bundle.crt \
    && ln -s /opt/aws-cli/bin/aws /usr/local/bin/aws \
    && ln -s /opt/aws-cli/bin/aws_completer /usr/local/bin/aws_completer \
    && useradd --uid "${RUNNER_UID}" --gid 0 --home-dir /home/runner --no-create-home \
      --shell /bin/bash runner \
    && echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner \
    && chmod 440 /etc/sudoers.d/runner \
    && mkdir -p /home/runner/.local/bin /home/runner/_work \
    && chown -R "${RUNNER_UID}":0 /home/runner \
    && chmod -R g+rwX /home/runner

WORKDIR /home/runner

# sudo works only where the runner container allows privilege escalation and keeps its capabilities, the Claude agent's
# runners, so it can install packages. The other runner scale sets keep allowPrivilegeEscalation false and drop all
# capabilities, the chart's default, so sudo can't elevate there.
# The ARC scale set invokes /home/runner/run.sh and pins UID 1001, so this
# image needs neither an entrypoint nor nss-wrapper handling for random UIDs.
USER ${RUNNER_UID}:0
