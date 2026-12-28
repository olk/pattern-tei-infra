# pattern-tei-infra

Shared TEI (Text Embeddings Inference) sidecar stack for four MCP servers that give AI
coding agents a pattern catalog to look things up in:

- [architecture-pattern-mcp](https://github.com/olk/architecture-pattern-mcp): how a system is split up
- [design-pattern-mcp](https://github.com/olk/design-pattern-mcp): how the code inside a component is structured
- [agent-pattern-mcp](https://github.com/olk/agent-pattern-mcp): how AI agents are arranged and kept safe
- [blockchain-pattern-mcp](https://github.com/olk/blockchain-pattern-mcp): how on-chain protocols are built and attacked

## What this does

Runs a single pair of TEI containers — `pattern-tei-embed` (embedder) and
`pattern-tei-rerank` (reranker) — on a shared Docker network `pattern-tei-shared`.
All four MCP **systemd** stacks join this network and reach the sidecars by DNS
name, so only one copy of each model lives in memory.

The servers' **dev** compose files (`docker/docker-compose.yml` in each server
repo) keep their own TEI sidecars with unique container names — they do **not**
depend on this stack.

## Images

The lane is part of the image **name**, never the tag:

| Image | Lane | Model | Notes |
|---|---|---|---|
| `pattern-tei-embed-gpu` | CUDA | `Qwen/Qwen3-Embedding-0.6B` | Serves sm ≥ 61 (Pascal floor via PTX JIT; stock TEI serves 75+ only) |
| `pattern-tei-rerank-gpu` | CUDA | `Alibaba-NLP/gte-reranker-modernbert-base` | Same sm ≥ 61 construction |
| `pattern-tei-embed-cpu` | CPU (candle) | `Qwen/Qwen3-Embedding-0.6B` | Same repo as the GPU embedder — dense cache shared across lanes |
| `pattern-tei-rerank-cpu` | CPU (ONNX) | `Alibaba-NLP/gte-reranker-modernbert-base` | Same repo as the GPU reranker. On a CPU, ONNX is 2 to 9 times faster than candle. Reranker scores are never cached, so the engine may differ |

Weights are baked in at build time; containers run fully offline
(`HF_HUB_OFFLINE=1`). The `-gpu` router is rebuilt from the TEI source tag
with the non-flash CUDA feature set for `CUDA_COMPUTE_CAP` (default `61`) —
see `docker/Dockerfile.tei-embed-gpu` for the construction (entrypoint bypass,
compute-cap match widening, unmerged PR #884 for `WARMUP_TOKENS`).

## Prerequisites

- Docker Engine 24+ with Compose plugin v2.20+ (`docker compose version`;
  the CPU overlay needs the `!reset` merge tag)
- GPU lane: NVIDIA GPU with compute capability ≥ 6.1 (sm_60 and below unsupported) +
  CDI device entries (`nvidia-ctk cdi list` must show `nvidia.com/gpu=all`; the NVIDIA
  Container Toolkit creates them by itself since 1.18) + Docker 28.3+, which reads
  those entries by default
- CPU lane: nothing beyond Docker

## Build

```bash
make docker-build-tei       # GPU pair (needs no GPU at build time — nvcc cross-compiles)
make docker-build-tei-cpu   # CPU pair (runs anywhere)
make docker-build-all       # both pairs
```

Each image is tagged `:$(VERSION)` (default `1.2.1`, override with
`VERSION=x.y.z`) and `:latest`. Build args: `EMBED_MODEL_REPO`,
`EMBED_POOLING`, `EMBED_DTYPE`, `EMBED_TEI_BASE` / `EMBED_TEI_BASE_CPU`,
`CUDA_COMPUTE_CAP` (see `Makefile`). A HuggingFace token for higher rate
limits is read from `~/.cache/hf_token` (raw token, no `key=value`) via a
BuildKit secret — never baked into a layer; anonymous download works for the
pinned public repos. Override with `HF_TOKEN_FILE=...`.

Both pairs are published (the lane suffix stays in the repo name):

```bash
make docker-publish-tei     # builds, then pushes to Docker Hub + GHCR as olkowa/pattern-tei-{embed,rerank}-{gpu,cpu}
```

Docker Hub doesn't read this repository, so update its pages by hand when an image changes.
Paste the file into **Repository overview**, and set the description and the category
*Machine learning & AI*:

| Image | File | Description |
|---|---|---|
| `pattern-tei-embed-gpu` | [docs/dockerhub-embed-gpu.md](docs/dockerhub-embed-gpu.md) | `Qwen3-Embedding-0.6B on Hugging Face TEI, offline, for NVIDIA GPUs. Used by the pattern MCP servers` |
| `pattern-tei-embed-cpu` | [docs/dockerhub-embed-cpu.md](docs/dockerhub-embed-cpu.md) | `Qwen3-Embedding-0.6B on Hugging Face TEI, offline, for CPUs. Used by the pattern MCP servers` |
| `pattern-tei-rerank-gpu` | [docs/dockerhub-rerank-gpu.md](docs/dockerhub-rerank-gpu.md) | `gte-reranker-modernbert-base on Hugging Face TEI, offline, for NVIDIA GPUs. For pattern MCP servers` |
| `pattern-tei-rerank-cpu` | [docs/dockerhub-rerank-cpu.md](docs/dockerhub-rerank-cpu.md) | `gte-reranker-modernbert-base on Hugging Face TEI, offline, for CPUs. For the pattern MCP servers` |

## Start / stop

```bash
# GPU lane (the default):
docker compose -f docker/docker-compose.yml up -d                                    # or: make docker-up-gpu
# CPU lane:
docker compose -f docker/docker-compose.yml -f docker/docker-compose.cpu.yml up -d   # or: make docker-up-cpu

docker compose -f docker/docker-compose.yml down                                     # or: make docker-down (stop MCP stacks first — see below)
```

Via systemd (recommended — auto-starts at boot, orders MCP stacks after it): follow
[systemd/README.md](systemd/README.md). Both ways run the same stack, with the same
container names and network, so use one or the other.

Registry-based deploy (no local build):

```bash
# GPU lane:
TEI_IMAGE=olkowa/pattern-tei-embed-gpu:1.2.1 \
TEI_RERANK_IMAGE=olkowa/pattern-tei-rerank-gpu:1.2.1 \
  docker compose -f docker/docker-compose.yml up -d
# CPU lane:
TEI_IMAGE_CPU=olkowa/pattern-tei-embed-cpu:1.2.1 \
TEI_RERANK_IMAGE_CPU=olkowa/pattern-tei-rerank-cpu:1.2.1 \
  docker compose -f docker/docker-compose.yml -f docker/docker-compose.cpu.yml up -d
```

### CPU lane

The overlay (`docker-compose.cpu.yml`) swaps in the `-cpu` pair and drops the
CDI GPU reservation via `deploy: !reset {}`. Same model repos as the GPU
pair, so the consumers' dense cache is shared — switching lanes never forces
a re-embed. The overlay also halves the reranker's batch
(`TEI_RERANK_MAX_BATCH_TOKENS=4096`), which keeps its memory at about 2 GiB
instead of 3.7 GiB without changing the scores.

- Compose: add `-f docker/docker-compose.cpu.yml` (or `make docker-up-cpu`).
- systemd: select the overlay in `/etc/pattern-tei-infra/.env`, see
  [systemd/README.md](systemd/README.md#cpu-lane).
- Consumers must size their embedder client batch to 4 against this lane
  (candle-on-CPU caps `max_batch_requests` at 4; the GPU default is 8).

## Configuration

All TEI parameters are tunable via environment variables. Defaults are set in the
compose files; the `${VAR:-default}` syntax allows override without editing them. To
keep your values, put them into `docker/.env` (checkout) or `/etc/pattern-tei-infra/.env`
(systemd). Compose doesn't read a `.env` in the repo root.

**Embedder tunables** (`pattern-tei-embed`):

| Variable | Default | Description |
|---|---|---|
| `TEI_IMAGE` | `pattern-tei-embed-gpu:latest` | Embedder image (CPU overlay: `TEI_IMAGE_CPU` → `pattern-tei-embed-cpu:latest`) |
| `TEI_MAX_CONCURRENT_REQUESTS` | `32` | Max parallel inference requests |
| `TEI_MAX_BATCH_TOKENS` | `8192` | Max tokens per batch |
| `TEI_MAX_CLIENT_BATCH_SIZE` | `32` | Max batch size from clients |
| `TEI_AUTO_TRUNCATE` | `true` | Truncate inputs exceeding model max |
| `TEI_WARMUP_TOKENS` | `0` | Synthetic warmup tokens (0 = skip; needs PR #884 router, which the images ship) |
| `TEI_PROMETHEUS_PORT` | `0` | Prometheus metrics port (0 = disabled) |
| `TEI_HOSTNAME` | `0.0.0.0` | Bind address |
| `TEI_PORT` | `8080` | Service port |

**Reranker tunables** (`pattern-tei-rerank`):

| Variable | Default | Description |
|---|---|---|
| `TEI_RERANK_IMAGE` | `pattern-tei-rerank-gpu:latest` | Reranker image (CPU overlay: `TEI_RERANK_IMAGE_CPU` → `pattern-tei-rerank-cpu:latest`) |
| `TEI_RERANK_MAX_CONCURRENT_REQUESTS` | `64` | Max parallel inference requests (one queue slot per reranked text) |
| `TEI_RERANK_MAX_BATCH_TOKENS` | `8192` (CPU overlay: `4096`) | Max tokens per batch (OOM guard — see compose comments) |
| `TEI_RERANK_MAX_CLIENT_BATCH_SIZE` | `48` | Max batch size from clients |
| `TEI_RERANK_AUTO_TRUNCATE` | `true` | Truncate inputs exceeding model max |
| `TEI_RERANK_WARMUP_TOKENS` | `0` | Synthetic warmup tokens (0 = skip) |
| `TEI_RERANK_PROMETHEUS_PORT` | `0` | Prometheus metrics port (0 = disabled) |
| `TEI_RERANK_HOSTNAME` | `0.0.0.0` | Bind address |
| `TEI_RERANK_PORT` | `8080` | Service port |

**Invariants**:
- Embedder: `EMBEDDER_BATCH_SIZE` (client) ≤ `MAX_CLIENT_BATCH_SIZE` ≤ `MAX_CONCURRENT_REQUESTS`
- Reranker: `MAX_CLIENT_BATCH_SIZE` ≥ `bm25_top_k` + `dense_top_k` (up to 40 with both set to 20)

**PORT alignment**: If you change `TEI_RERANK_PORT`, update `RERANKER_BASE_URL` in your
MCP server's compose env or `config.json` to match (default: `http://pattern-tei-rerank:8080`).

## Teardown rule

**Stop MCP stacks before stopping this stack.** Removing `pattern-tei-shared` while
MCP containers are attached breaks their TEI connectivity:

```bash
sudo systemctl stop architecture-pattern-mcp design-pattern-mcp agent-pattern-mcp blockchain-pattern-mcp
sudo systemctl stop pattern-tei-infra
```

## Verification

```bash
docker compose -f docker/docker-compose.yml config -q                                     # GPU lane parses
docker compose -f docker/docker-compose.yml -f docker/docker-compose.cpu.yml config -q    # CPU lane parses
# No output: below the header comments, the systemd/ copies match the ones in docker/.
for f in docker-compose.yml docker-compose.cpu.yml; do
  diff <(sed -n '/^[^#]/,$p' docker/$f) <(sed -n '/^[^#]/,$p' systemd/$f)
done
docker network inspect pattern-tei-shared          # should list 2 TEI containers
docker exec architecture-pattern-mcp curl -fsS http://pattern-tei-embed:8080/health
docker exec architecture-pattern-mcp curl -fsS http://pattern-tei-rerank:8080/health
```

## Files

| File | Purpose |
|---|---|
| `docker/Dockerfile.tei-embed-gpu` | CUDA embedder (sm ≥ 61), model baked in |
| `docker/Dockerfile.tei-rerank-gpu` | CUDA reranker (sm ≥ 61), model baked in |
| `docker/Dockerfile.tei-embed-cpu` | CPU embedder (same model repo as GPU) |
| `docker/Dockerfile.tei-rerank-cpu` | CPU reranker (ONNX file from the same model repo as GPU) |
| `docker/docker-compose.yml` | GPU lane: TEI sidecar definitions + `pattern-tei-shared` network + CDI reservations |
| `docker/docker-compose.cpu.yml` | CPU lane overlay: `-cpu` images, GPU reservation reset |
| `systemd/docker-compose.yml`, `systemd/docker-compose.cpu.yml` | The same two files for the systemd stack (install to `/etc/pattern-tei-infra/`) |
| `systemd/pattern-tei-infra.service` | systemd unit template (install to `/etc/systemd/system/`) |
| `systemd/README.md` | Install, operate and troubleshoot the systemd stack |
| `Makefile` | Build / publish / up targets for both lanes |
