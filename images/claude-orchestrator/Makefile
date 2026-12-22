# The image is pushed to CORP_REGISTRY if it is set, otherwise Docker Hub. Override with REGISTRY=...
REGISTRY    ?= $(or $(CORP_REGISTRY),docker.io)
IMAGE_REPO  ?= paulcarltondae/claude-orchestrator
# Base image, the mirror's copy of Docker Hub's python if CORP_MIRROR is set
BASE_IMAGE  ?= $(if $(CORP_MIRROR),$(CORP_MIRROR)/library/python:3.13.18-slim-bookworm,python:3.13.18-slim-bookworm)
EXTRA_BUILD_ARGS ?=
BUILD_ARGS  = --build-arg BASE_IMAGE=$(BASE_IMAGE) $(EXTRA_BUILD_ARGS)
IMAGE       ?= $(REGISTRY)/$(IMAGE_REPO)
# The image's version, in VERSION, which CI checks is raised when the image changes, see bin/ci-arc-runner-version.sh
TAG         ?= $(shell cat VERSION)
# Also tag the image latest, false for a pre-release, e.g. the CD workflow's pull request builds
LATEST      ?= true
TAGS        = -t $(IMAGE):$(TAG) $(if $(filter true,$(LATEST)),-t $(IMAGE):latest)
KIND_REGISTRY_PORT ?= 5001
KIND_IMAGE ?= localhost:$(KIND_REGISTRY_PORT)/claude-orchestrator:$(TAG)
PLATFORMS   ?= linux/amd64
BUILDER     ?= claude-orchestrator-builder
VENV        ?= .venv

.DEFAULT_GOAL := help

.PHONY: help test build push kind-push builder clean

help: ## Show this help
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  %-12s %s\n", $$1, $$2}'

test: ## Run the tests in a virtual environment, $(VENV)
	test -x $(VENV)/bin/python || python3 -m venv $(VENV)
	$(VENV)/bin/pip install -q -r requirements-test.txt
	$(VENV)/bin/python -m pytest -q

build: ## Build a single $(PLATFORMS) image locally into Docker
	docker buildx build --load --provenance=false --platform $(PLATFORMS) $(BUILD_ARGS) $(TAGS) .

builder: ## Create the multi-platform buildx builder if missing
	@docker buildx inspect $(BUILDER) >/dev/null 2>&1 || docker buildx create --name $(BUILDER) --driver docker-container

push: builder ## Build for $(PLATFORMS) and push to $(REGISTRY)
	docker buildx build --builder $(BUILDER) --platform $(PLATFORMS) $(BUILD_ARGS) --push $(TAGS) .

kind-push: ## Build and push the image to the local kind registry (localhost:$(KIND_REGISTRY_PORT))
	docker buildx build --load --provenance=false $(BUILD_ARGS) -t $(KIND_IMAGE) .
	docker push $(KIND_IMAGE)
	docker image rm $(KIND_IMAGE)

clean: ## Remove the buildx builder, local image and virtual environment
	-docker buildx rm $(BUILDER)
	-docker image rm $(IMAGE):$(TAG) $(IMAGE):latest
	rm -rf $(VENV) .pytest_cache
