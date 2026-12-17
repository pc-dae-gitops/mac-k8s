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
# The image's version, in VERSION, which CI checks is bumped when the image changes, see bin/ci-arc-runner-version.sh
TAG         ?= $(shell cat VERSION)
# Also tag the image latest, false for a pre-release, e.g. the CD workflow's pull request builds
LATEST      ?= true
TAGS        = -t $(IMAGE):$(TAG) $(if $(filter true,$(LATEST)),-t $(IMAGE):latest)
KIND_REGISTRY_PORT ?= 5001
KIND_IMAGE ?= localhost:$(KIND_REGISTRY_PORT)/arc-runner:$(TAG)
PLATFORMS   ?= linux/amd64
BUILDER     ?= arc-runner-builder
# The most build cache the $(BUILDER) builder keeps, BuildKit removes the oldest when it has more. The multi-platform
# build takes more than 20GB, without a cap the builder's cache fills Docker's disk. Docker's own builder, which build
# and kind-push use, is capped by Docker Desktop's builder.gc settings, see the README's Disk space on a Mac
BUILD_CACHE_MAX ?= 20GB
BUILDKITD_CONFIG = [worker.oci]\n  gc = true\n  maxUsedSpace = "$(BUILD_CACHE_MAX)"\n

.DEFAULT_GOAL := help

.PHONY: help build push kind-push builder buildkitd-config login prune clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-17s %s\n", $$1, $$2}'

build: ## Build a single $(PLATFORMS) image locally into Docker
	docker buildx build --load --provenance=false --platform $(PLATFORMS) $(BUILD_ARGS) \
		$(TAGS) .

builder: ## Create the multi-platform buildx builder if missing, its cache capped at $(BUILD_CACHE_MAX)
	@docker buildx inspect $(BUILDER) >/dev/null 2>&1 || { \
		config="$$(mktemp)"; \
		printf '$(BUILDKITD_CONFIG)' > "$$config"; \
		docker buildx create --name $(BUILDER) --driver docker-container --buildkitd-config "$$config"; \
		status=$$?; rm -f "$$config"; exit $$status; }

buildkitd-config: ## Print the builder's BuildKit configuration, a builder made before it had one needs make clean
	@printf '$(BUILDKITD_CONFIG)'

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
		$(TAGS) .

kind-push: ## Build and push the image to the local kind registry (localhost:$(KIND_REGISTRY_PORT)), not keeping it in Docker
	docker buildx build --load --provenance=false $(BUILD_ARGS) -t $(KIND_IMAGE) .
	docker push $(KIND_IMAGE)
	docker image rm $(KIND_IMAGE)

prune: ## Remove the local images of other versions, and prune the builder's cache to $(BUILD_CACHE_MAX)
	@for image in $$(docker image ls --format '{{.Repository}}:{{.Tag}}' | \
		grep -E '^($(patsubst docker.io/%,%,$(IMAGE))|localhost:$(KIND_REGISTRY_PORT)/arc-runner):' | grep -Ev ':($(TAG)|latest)$$'); do \
		docker image rm "$$image"; \
	done
	-docker buildx prune --builder $(BUILDER) --all --force --max-used-space $(BUILD_CACHE_MAX)

clean: ## Remove the buildx builder and local image
	-docker buildx rm $(BUILDER)
	-docker image rm $(IMAGE):$(TAG) $(IMAGE):latest
