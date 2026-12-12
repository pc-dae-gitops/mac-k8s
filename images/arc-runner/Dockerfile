# syntax=docker/dockerfile:1

# GitHub Actions ARC runner for none-mode jobs. All downloaded tool versions
# are pinned and can be overridden with --build-arg when upgrading.
FROM mcr.microsoft.com/dotnet/runtime-deps:8.0-jammy AS build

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

RUN apt-get update -y \
    && apt-get install -y --no-install-recommends ca-certificates curl unzip tar gzip \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /tmp/downloads

RUN case "${TARGETOS}" in \
      linux) ;; \
      *) echo "unsupported operating system: ${TARGETOS}" >&2; exit 1 ;; \
    esac \
    && case "${TARGETARCH}" in \
      amd64) RUNNER_ARCH=x64; TOOL_ARCH=amd64 ;; \
      arm64) RUNNER_ARCH=arm64; TOOL_ARCH=arm64 ;; \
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
    && install -m 755 "gh_${GH_VERSION}_linux_${TOOL_ARCH}/bin/gh" /opt/tools/gh

FROM mcr.microsoft.com/dotnet/runtime-deps:8.0-jammy

ARG RUNNER_UID=1001

# RUNNER_MANUALLY_TRAP_SIG, ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT and ImageOS match
# the upstream ghcr.io/actions/actions-runner image this replaces: run.sh (PID 1)
# forwards SIGTERM to the listener, and runner logs reach pod stdout.
ENV DEBIAN_FRONTEND=noninteractive \
    HOME=/home/runner \
    PATH=/home/runner/.local/bin:${PATH} \
    RUNNER_MANUALLY_TRAP_SIG=1 \
    ACTIONS_RUNNER_PRINT_LOG_TO_STDOUT=1 \
    ImageOS=ubuntu22

RUN apt-get update -y \
    && apt-get install -y --no-install-recommends \
      bash \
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
      tar \
      unzip \
      wget \
    && rm -rf /var/lib/apt/lists/* \
    && git lfs install --system

COPY --from=build /opt/runner/ /home/runner/
COPY --from=build /opt/tools/helm /opt/tools/yq /opt/tools/kubectl /opt/tools/flux /opt/tools/gh /usr/local/bin/

# Corporate/zscaler CA is injected at runtime via the chart's customCA ConfigMap mount, not baked.
RUN ln -sf /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-bundle.crt \
    && useradd --uid "${RUNNER_UID}" --gid 0 --home-dir /home/runner --no-create-home \
      --shell /bin/bash runner \
    && mkdir -p /home/runner/.local/bin /home/runner/_work \
    && chown -R "${RUNNER_UID}":0 /home/runner \
    && chmod -R g+rwX /home/runner

WORKDIR /home/runner

# The ARC scale set invokes /home/runner/run.sh and pins UID 1001, so this
# image needs neither an entrypoint nor nss-wrapper handling for random UIDs.
USER ${RUNNER_UID}:0
