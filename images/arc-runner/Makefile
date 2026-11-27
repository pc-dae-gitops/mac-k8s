REGISTRY    ?= docker.io
IMAGE_REPO  ?= paulcarltondae/arc-runner
IMAGE       ?= $(REGISTRY)/$(IMAGE_REPO)
TAG         ?= 0.1.0
KIND_REGISTRY_PORT ?= 5001
KIND_IMAGE ?= localhost:$(KIND_REGISTRY_PORT)/arc-runner:$(TAG)
PLATFORMS   ?= linux/amd64
BUILDER     ?= arc-runner-builder

.DEFAULT_GOAL := help

.PHONY: help build push kind-push builder login clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-10s %s\n", $$1, $$2}'

build: ## Build a single $(PLATFORMS) image locally into Docker
	docker buildx build --load --provenance=false --platform $(PLATFORMS) \
		-t $(IMAGE):$(TAG) -t $(IMAGE):latest .

builder: ## Create the multi-platform buildx builder if missing
	@docker buildx inspect $(BUILDER) >/dev/null 2>&1 || \
		docker buildx create --name $(BUILDER) --driver docker-container

login: ## Log in to $(REGISTRY) (uses NEXUS_USER/NEXUS_TOKEN if set)
	@if [ -n "$$NEXUS_TOKEN" ]; then \
		printf '%s\n' "$$NEXUS_TOKEN" | docker login $(REGISTRY) -u "$$NEXUS_USER" --password-stdin; \
	else \
		docker login $(REGISTRY); \
	fi

push: builder ## Build for $(PLATFORMS) and push to Nexus
	docker buildx build --builder $(BUILDER) --platform $(PLATFORMS) --push \
		-t $(IMAGE):$(TAG) -t $(IMAGE):latest .

kind-push: ## Build and push the image to the local kind registry (localhost:$(KIND_REGISTRY_PORT))
	docker buildx build --load --provenance=false -t $(KIND_IMAGE) .
	docker push $(KIND_IMAGE)

clean: ## Remove the buildx builder and local image
	-docker buildx rm $(BUILDER)
	-docker image rm $(IMAGE):$(TAG) $(IMAGE):latest
