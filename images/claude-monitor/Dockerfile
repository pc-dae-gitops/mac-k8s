# The Claude monitor, see README.md: the monitor's Go binary, the Claude Code CLI it triages with, and the read-only
# kubectl and flux commands Claude may run. Built for linux/amd64 and linux/arm64 by the CD workflow, see the Makefile.
# The base images are the CORP_MIRROR's copies when the Makefile is given one, the tool downloads are direct.

ARG GO_IMAGE=golang:1.26-bookworm
ARG BASE_IMAGE=node:24-bookworm-slim

FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS build
ARG TARGETOS=linux
ARG TARGETARCH
ARG VERSION=dev
ARG KUBECTL_VERSION=1.37.4
ARG FLUX_VERSION=2.10.2
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/claude-monitor .
# The pinned kubectl and flux CLIs, for the target platform, checked against their published checksums
WORKDIR /tmp
RUN set -eux; \
    curl -fsSLo /out/kubectl "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/${TARGETOS}/${TARGETARCH}/kubectl"; \
    echo "$(curl -fsSL "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/${TARGETOS}/${TARGETARCH}/kubectl.sha256")  /out/kubectl" | sha256sum -c -; \
    chmod 755 /out/kubectl; \
    flux="flux_${FLUX_VERSION}_${TARGETOS}_${TARGETARCH}.tar.gz"; \
    curl -fsSLo "/tmp/${flux}" "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/${flux}"; \
    curl -fsSL "https://github.com/fluxcd/flux2/releases/download/v${FLUX_VERSION}/flux_${FLUX_VERSION}_checksums.txt" \
      | grep " ${flux}\$" | sha256sum -c -; \
    tar -xzf "/tmp/${flux}" -C /out flux

FROM ${BASE_IMAGE}
ARG CLAUDE_CODE_VERSION=2.1.348
RUN npm install -g "@anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}" && npm cache clean --force
COPY --from=build /out/claude-monitor /out/kubectl /out/flux /usr/local/bin/
# A non-root user, the chart mounts writable emptyDirs at its home, for Claude Code's settings, and /tmp
RUN useradd --uid 10001 --create-home --home-dir /home/monitor --shell /usr/sbin/nologin monitor
USER 10001
ENV HOME=/home/monitor \
    DISABLE_AUTOUPDATER=1
WORKDIR /home/monitor
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/claude-monitor"]
