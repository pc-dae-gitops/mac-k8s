# The Claude monitor, see README.md: a single Go binary, the alert to issue bridge, on a small base with CA
# certificates, for the GitHub API. Built for linux/amd64 and linux/arm64 by the CD workflow, see the Makefile. The
# base images are the CORP_MIRROR's copies when the Makefile is given one.

ARG GO_IMAGE=golang:1.26-bookworm
ARG BASE_IMAGE=alpine:3.25

FROM --platform=$BUILDPLATFORM ${GO_IMAGE} AS build
ARG TARGETOS=linux
ARG TARGETARCH
ARG VERSION=dev
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags "-s -w -X main.version=${VERSION}" -o /out/claude-monitor .

FROM ${BASE_IMAGE}
COPY --from=build /out/claude-monitor /usr/local/bin/claude-monitor
# A non-root user, the chart runs it with a read-only root filesystem
USER 10001:10001
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/claude-monitor"]
