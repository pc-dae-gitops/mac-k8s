# The image is pushed to CORP_REGISTRY if it is set, otherwise Docker Hub. Override with REGISTRY=...
REGISTRY    ?= $(or $(CORP_REGISTRY),docker.io)
IMAGE_REPO  ?= paulcarltondae/arc-runner
# Base image, the mirror's copy of mcr.microsoft.com/dotnet/runtime-deps if CORP_MIRROR is set. Mirrors keep the
# upstream path, so the Microsoft Container Registry's path follows the mirror host
BASE_IMAGE  ?= $(if $(CORP_MIRROR),$(CORP_MIRROR)/dotnet/runtime-deps:8.0-jammy,mcr.microsoft.com/dotnet/runtime-deps:8.0-jammy)
# Extra docker build arguments, e.g. EXTRA_BUILD_ARGS="--build-arg APT_MIRROR=..." for a network without direct access
# to the download hosts
EXTRA_BUILD_ARGS ?=
BUILD_ARGS  = --build-arg BASE_IMAGE=$(BASE_IMAGE) $(EXTRA_BUILD_ARGS)
IMAGE       ?= $(REGISTRY)/$(IMAGE_REPO)
TAG         ?= 0.3.0
KIND_REGISTRY_PORT ?= 5001
KIND_IMAGE ?= localhost:$(KIND_REGISTRY_PORT)/arc-runner:$(TAG)
PLATFORMS   ?= linux/amd64
BUILDER     ?= arc-runner-builder

.DEFAULT_GOAL := help

.PHONY: help build push docker-push kind-push builder login clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-10s %s\n", $$1, $$2}'

build: ## Build a single $(PLATFORMS) image locally into Docker
	docker buildx build --load --provenance=false --platform $(PLATFORMS) $(BUILD_ARGS) \
		-t $(IMAGE):$(TAG) -t $(IMAGE):latest .

builder: ## Create the multi-platform buildx builder if missing
	@docker buildx inspect $(BUILDER) >/dev/null 2>&1 || \
		docker buildx create --name $(BUILDER) --driver docker-container

login: ## Log in to $(REGISTRY) (uses CORP_REGISTRY_USER/TOKEN, or NEXUS_USER/NEXUS_TOKEN, if set)
	@if [ -n "$$CORP_REGISTRY_TOKEN" ]; then \
		printf '%s\n' "$$CORP_REGISTRY_TOKEN" | docker login $(REGISTRY) -u "$$CORP_REGISTRY_USER" --password-stdin; \
	elif [ -n "$$NEXUS_TOKEN" ]; then \
		printf '%s\n' "$$NEXUS_TOKEN" | docker login $(REGISTRY) -u "$$NEXUS_USER" --password-stdin; \
	else \
		docker login $(REGISTRY); \
	fi

push: builder ## Build for $(PLATFORMS) and push to $(REGISTRY)
	docker buildx build --builder $(BUILDER) --platform $(PLATFORMS) $(BUILD_ARGS) --push \
		-t $(IMAGE):$(TAG) -t $(IMAGE):latest .

docker-push: build ## Build into Docker and push with docker push, e.g. to Zot on kind, which the buildx builder can't reach
	docker push $(IMAGE):$(TAG)
	docker push $(IMAGE):latest

kind-push: ## Build and push the image to the local kind registry (localhost:$(KIND_REGISTRY_PORT))
	docker buildx build --load --provenance=false $(BUILD_ARGS) -t $(KIND_IMAGE) .
	docker push $(KIND_IMAGE)

clean: ## Remove the buildx builder and local image
	-docker buildx rm $(BUILDER)
	-docker image rm $(IMAGE):$(TAG) $(IMAGE):latest
