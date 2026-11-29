# pattern-tei-infra: shared TEI sidecar images (GPU + CPU lanes).
COMPOSE := docker compose -f docker-compose.yml
COMPOSE_CPU := docker compose -f docker-compose.yml -f docker-compose.cpu.yml

# Release tag for the :$(VERSION) image tags (and the registry pushes).
VERSION ?= 1.2.0

# Local image names: the lane is part of the NAME, never the tag. The -gpu
# pair (CUDA) and the -cpu pair (candle) both carry :$(VERSION) and :latest;
# the compose files default to :latest. Both pairs are published to Docker
# Hub + GHCR under the same $(VERSION), keeping the -gpu/-cpu suffix in the
# repo name.
TEI_EMBED_IMAGE_GPU  := pattern-tei-embed-gpu
TEI_RERANK_IMAGE_GPU := pattern-tei-rerank-gpu
TEI_EMBED_IMAGE_CPU  := pattern-tei-embed-cpu
TEI_RERANK_IMAGE_CPU := pattern-tei-rerank-cpu
TEI_EMBED_HUB_REPO   := olkowa/pattern-tei-embed-gpu
TEI_EMBED_GHCR_REPO  := ghcr.io/olk/pattern-tei-embed-gpu
TEI_RERANK_HUB_REPO  := olkowa/pattern-tei-rerank-gpu
TEI_RERANK_GHCR_REPO := ghcr.io/olk/pattern-tei-rerank-gpu
TEI_EMBED_HUB_REPO_CPU   := olkowa/pattern-tei-embed-cpu
TEI_EMBED_GHCR_REPO_CPU  := ghcr.io/olk/pattern-tei-embed-cpu
TEI_RERANK_HUB_REPO_CPU  := olkowa/pattern-tei-rerank-cpu
TEI_RERANK_GHCR_REPO_CPU := ghcr.io/olk/pattern-tei-rerank-cpu

EMBED_MODEL_REPO   ?= Qwen/Qwen3-Embedding-0.6B
EMBED_POOLING      ?= last-token
EMBED_DTYPE        ?= float32
EMBED_TEI_BASE     ?= ghcr.io/huggingface/text-embeddings-inference:cuda-1.9
EMBED_TEI_BASE_CPU ?= ghcr.io/huggingface/text-embeddings-inference:cpu-1.9
CUDA_COMPUTE_CAP   ?= 61   # minimum arch served by the -gpu pair (sm >= 61 via PTX JIT)

# HF Hub token for authenticated model downloads (higher rate limits, gated repos).
# File holds the raw token only, no key=value. Empty/missing file = anonymous
# download (fine for the pinned public repos, just the huggingface_hub warning).
# Every HF-fetching Dockerfile (tei-embed, tei-rerank) reads it via
# `RUN --mount=type=secret,id=hf_token`; the secret is mounted per-RUN, never baked
# into a layer.
comma := ,
HF_TOKEN_FILE ?= $(HOME)/.cache/hf_token
# Resolve to --secret when the file exists and is non-empty. A missing default
# is fine (anonymous download); but an explicitly-set missing path is a typo,
# so fail instead of silently going anonymous. Recursive (=, not :=) so the
# error fires only when a docker-build recipe expands HF_SECRET_ARG.
HF_SECRET_ARG = $(if $(shell test -s "$(HF_TOKEN_FILE)" && echo yes),--secret id=hf_token$(comma)src=$(HF_TOKEN_FILE),$(if $(filter-out file,$(origin HF_TOKEN_FILE)),$(error HF_TOKEN_FILE="$(HF_TOKEN_FILE)" is missing or empty)))

# Usage: $(call publish-image,$(TEI_EMBED_IMAGE_GPU),$(TEI_EMBED_HUB_REPO),$(TEI_EMBED_GHCR_REPO))
publish-image = \
	docker tag $(1):$(VERSION) $(2):$(VERSION) && \
	docker tag $(1):latest $(2):latest && \
	docker tag $(1):$(VERSION) $(3):$(VERSION) && \
	docker tag $(1):latest $(3):latest && \
	docker push $(2):$(VERSION) && \
	docker push $(2):latest && \
	docker push $(3):$(VERSION) && \
	docker push $(3):latest

.PHONY: help docker-build-tei-embed-gpu docker-build-tei-embed-cpu \
	docker-build-tei-rerank-gpu docker-build-tei-rerank-cpu \
	docker-build-tei docker-build-tei-cpu docker-build-all \
	docker-publish-tei docker-up-gpu docker-up-cpu docker-down docker-logs

.DEFAULT_GOAL := help

help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "\nUsage:\n  make \033[36m<target>\033[0m\n"} /^[a-zA-Z0-9_-]+:.*?##/ { printf "  \033[36m%-30s\033[0m %s\n", $$1, $$2 } /^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } ' $(MAKEFILE_LIST)

##@ Docker

docker-build-tei-embed-gpu: ## Build the GPU TEI embed sidecar image (pattern-tei-embed-gpu)
	docker build -f docker/Dockerfile.tei-embed-gpu $(HF_SECRET_ARG) \
		--build-arg EMBED_MODEL_REPO=$(EMBED_MODEL_REPO) \
		--build-arg EMBED_POOLING=$(EMBED_POOLING) \
		--build-arg EMBED_DTYPE=$(EMBED_DTYPE) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE) \
		--build-arg CUDA_COMPUTE_CAP=$(CUDA_COMPUTE_CAP) \
		-t $(TEI_EMBED_IMAGE_GPU):$(VERSION) -t $(TEI_EMBED_IMAGE_GPU):latest .

docker-build-tei-embed-cpu: ## Build the CPU TEI embed sidecar image (pattern-tei-embed-cpu; same model repo, shared cache)
	docker build -f docker/Dockerfile.tei-embed-cpu $(HF_SECRET_ARG) \
		--build-arg EMBED_MODEL_REPO=$(EMBED_MODEL_REPO) \
		--build-arg EMBED_POOLING=$(EMBED_POOLING) \
		--build-arg EMBED_DTYPE=$(EMBED_DTYPE) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE_CPU) \
		-t $(TEI_EMBED_IMAGE_CPU):$(VERSION) -t $(TEI_EMBED_IMAGE_CPU):latest .

docker-build-tei-rerank-gpu: ## Build the GPU TEI rerank sidecar image (pattern-tei-rerank-gpu)
	docker build -f docker/Dockerfile.tei-rerank-gpu $(HF_SECRET_ARG) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE) \
		--build-arg CUDA_COMPUTE_CAP=$(CUDA_COMPUTE_CAP) \
		-t $(TEI_RERANK_IMAGE_GPU):$(VERSION) -t $(TEI_RERANK_IMAGE_GPU):latest .

docker-build-tei-rerank-cpu: ## Build the CPU TEI rerank sidecar image (pattern-tei-rerank-cpu)
	docker build -f docker/Dockerfile.tei-rerank-cpu $(HF_SECRET_ARG) \
		--build-arg TEI_BASE_IMAGE=$(EMBED_TEI_BASE_CPU) \
		-t $(TEI_RERANK_IMAGE_CPU):$(VERSION) -t $(TEI_RERANK_IMAGE_CPU):latest .

docker-build-tei: docker-build-tei-embed-gpu docker-build-tei-rerank-gpu ## Build both GPU TEI sidecar images (the default lane)

docker-build-tei-cpu: docker-build-tei-embed-cpu docker-build-tei-rerank-cpu ## Build both CPU TEI sidecar images (no GPU needed, runs anywhere)

docker-build-all: docker-build-tei docker-build-tei-cpu ## Build every image: GPU pair + CPU pair

docker-publish-tei: docker-build-all ## Push all four TEI images to Docker Hub + GHCR
	docker login -u olkowa
	docker login ghcr.io -u olk
	$(call publish-image,$(TEI_EMBED_IMAGE_GPU),$(TEI_EMBED_HUB_REPO),$(TEI_EMBED_GHCR_REPO))
	$(call publish-image,$(TEI_RERANK_IMAGE_GPU),$(TEI_RERANK_HUB_REPO),$(TEI_RERANK_GHCR_REPO))
	$(call publish-image,$(TEI_EMBED_IMAGE_CPU),$(TEI_EMBED_HUB_REPO_CPU),$(TEI_EMBED_GHCR_REPO_CPU))
	$(call publish-image,$(TEI_RERANK_IMAGE_CPU),$(TEI_RERANK_HUB_REPO_CPU),$(TEI_RERANK_GHCR_REPO_CPU))
	docker logout ghcr.io

docker-up-gpu: ## Start the shared stack on the GPU pair (requires make docker-build-tei once)
	$(COMPOSE) up -d

docker-up-cpu: ## Start the shared stack on the CPU pair (-cpu images, no GPU needed)
	$(COMPOSE_CPU) up -d

docker-down: ## Stop the shared stack (stop MCP stacks first — see README)
	$(COMPOSE) down

docker-logs: ## Show the TEI sidecar logs (one-time)
	$(COMPOSE) logs pattern-tei-embed pattern-tei-rerank
