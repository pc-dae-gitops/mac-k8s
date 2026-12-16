# The image is pushed to CORP_REGISTRY if it is set, otherwise Docker Hub. Override with REGISTRY=...
REGISTRY    ?= $(or $(CORP_REGISTRY),docker.io)
IMAGE_REPO  ?= paulcarltondae/claude-monitor
# Base images, the mirror's copies of Docker Hub's node and golang images if CORP_MIRROR is set. Mirrors keep the
# upstream path, Docker Hub's official images are under library/
BASE_IMAGE  ?= $(if $(CORP_MIRROR),$(CORP_MIRROR)/library/node:24-bookworm-slim,node:24-bookworm-slim)
GO_IMAGE    ?= $(if $(CORP_MIRROR),$(CORP_MIRROR)/library/golang:1.26-bookworm,golang:1.26-bookworm)
EXTRA_BUILD_ARGS ?=
# The image's version, in VERSION, which CI checks is raised when the image changes, see bin/ci-claude-monitor.sh
TAG         ?= $(shell cat VERSION)
BUILD_ARGS  = --build-arg BASE_IMAGE=$(BASE_IMAGE) --build-arg GO_IMAGE=$(GO_IMAGE) --build-arg VERSION=$(TAG) $(EXTRA_BUILD_ARGS)
IMAGE       ?= $(REGISTRY)/$(IMAGE_REPO)
# Also tag the image latest, false for a pre-release, e.g. the CD workflow's pull request builds
LATEST      ?= true
TAGS        = -t $(IMAGE):$(TAG) $(if $(filter true,$(LATEST)),-t $(IMAGE):latest)
KIND_REGISTRY_PORT ?= 5001
KIND_IMAGE  ?= localhost:$(KIND_REGISTRY_PORT)/claude-monitor:$(TAG)
PLATFORMS   ?= linux/amd64
BUILDER     ?= claude-monitor-builder

.DEFAULT_GOAL := help

.PHONY: help test build push kind-push builder login clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-10s %s\n", $$1, $$2}'

test: ## Check formatting, vet and run the tests
	@test -z "$$(gofmt -l .)" || { gofmt -l .; echo "run gofmt -w ." >&2; exit 1; }
	go vet ./...
	go test -race ./...

build: ## Build a single $(PLATFORMS) image locally into Docker
	docker buildx build --load --provenance=false --platform $(PLATFORMS) $(BUILD_ARGS) $(TAGS) .

builder: ## Create the multi-platform buildx builder if missing
	@docker buildx inspect $(BUILDER) >/dev/null 2>&1 || \
		docker buildx create --name $(BUILDER) --driver docker-container

login: ## Log in to $(REGISTRY) (uses CORP_REGISTRY_USER/TOKEN if set)
	@if [ -n "$$CORP_REGISTRY_TOKEN" ]; then \
		printf '%s\n' "$$CORP_REGISTRY_TOKEN" | docker login $(REGISTRY) -u "$$CORP_REGISTRY_USER" --password-stdin; \
	else \
		docker login $(REGISTRY); \
	fi

push: builder ## Build for $(PLATFORMS) and push to $(REGISTRY)
	docker buildx build --builder $(BUILDER) --platform $(PLATFORMS) $(BUILD_ARGS) --push $(TAGS) .

kind-push: ## Build and push the image to the local kind registry (localhost:$(KIND_REGISTRY_PORT))
	docker buildx build --load --provenance=false $(BUILD_ARGS) -t $(KIND_IMAGE) .
	docker push $(KIND_IMAGE)

clean: ## Remove the buildx builder and local image
	-docker buildx rm $(BUILDER)
	-docker image rm $(IMAGE):$(TAG) $(IMAGE):latest
