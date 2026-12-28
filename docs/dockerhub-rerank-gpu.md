# pattern-tei-rerank-gpu

Offline CUDA reranker sidecar for the pattern MCP servers — Hugging Face TEI
(CUDA, candle backend) with [`Alibaba-NLP/gte-reranker-modernbert-base`](https://huggingface.co/Alibaba-NLP/gte-reranker-modernbert-base)
(149M params, 8k context, English) baked into the image as `safetensors`.
No downloads, no API keys at runtime. Same model repo as the `-cpu` lane.

```
┌────────────────────────────────────────────────────────────────┐
│  architecture-pattern-mcp / agent-pattern-mcp                  │
│  design-pattern-mcp / blockchain-pattern-mcp                   │
│        ───────── HTTP /rerank ─────────►                       │
│                                                                │
│      ┌───────────────────────────────┐                         │
│      │    pattern-tei-rerank-gpu     │ ◄── pattern-tei-infra   │
│      │  gte-reranker-modernbert-base │                         │
│      │   :8080 (TEI, CUDA sm ≥ 61)   │                         │
│      └───────────────────────────────┘                         │
└────────────────────────────────────────────────────────────────┘
```

## Architecture

This image is the **reranker only**. It contains no MCP server, no embedder,
and no LLM client. The MCP servers ([architecture-pattern-mcp](https://github.com/olk/architecture-pattern-mcp), [design-pattern-mcp](https://github.com/olk/design-pattern-mcp), [agent-pattern-mcp](https://github.com/olk/agent-pattern-mcp), [blockchain-pattern-mcp](https://github.com/olk/blockchain-pattern-mcp)) reach it via
the shared Docker network `pattern-tei-shared` at the DNS name
`pattern-tei-rerank` (see the [pattern-tei-infra stack](https://github.com/olk/pattern-tei-infra)).

Runtime base is `ghcr.io/huggingface/text-embeddings-inference:cuda-1.9`
(CUDA 12.9 user-mode libraries, reused as-is), but the router binary is
**not stock**: it is self-built from TEI `v1.9.4` plus unmerged upstream PR
[#884](https://github.com/huggingface/text-embeddings-inference/pull/884)
with the non-flash CUDA feature set `candle-cuda-volta,static-linking,http`
(see [Startup and `--warmup-tokens`](#startup-and---warmup-tokens) and
[SM coverage](#sm-coverage-sm--61-via-ptx-jit) below).
Pinned invariants: `--model-id /data/reranker-model --dtype float32`
(sequence-classification models take no `--pooling` flag) and
`USE_FLASH_ATTENTION=False` (no flash kernel compiled).

The stock arch dispatcher is bypassed: `ENTRYPOINT` is a minimal
`entrypoint-cuda.sh` that gates on `nvidia-smi` (refuses to start without
CUDA — no silent CPU path) and execs the rebuilt router. Weights live at
`/data/reranker-model`; never mount over `/data` (a named volume would hide
later image updates).

## What you get

- **Model**: `Alibaba-NLP/gte-reranker-modernbert-base` — English, 149M params, 8k context, Apache 2.0 (fp32 `model.safetensors` baked in, same repo as the `-cpu` lane)
- **Server**: TEI router `v1.9.4 + PR #884` on `:8080` (candle/CUDA, `float32`)
- **Endpoints**: `POST /rerank` (raw TEI) · `GET /health` · `GET /info`
- **Fully offline**: weights baked in at build time, runs with `HF_HUB_OFFLINE=1`
- **Image defaults**: `MAX_CONCURRENT_REQUESTS=64`, `MAX_BATCH_TOKENS=16384`, `MAX_CLIENT_BATCH_SIZE=48`, `AUTO_TRUNCATE=true`, `WARMUP_TOKENS=0`, `PROMETHEUS_PORT=0` (metrics not exposed)
- **Stack override**: pattern-tei-infra runs it at `MAX_BATCH_TOKENS=8192` to keep it from running out of GPU memory (see [Configuration](#configuration))
- **Image**: linux/amd64 only, CUDA 12.9 base, 4.1 GB to download · **Serves**: NVIDIA sm ≥ 61

No `config.json` patching is needed: `max_position_embeddings=8192` is at or
below every `MAX_BATCH_TOKENS` this image runs with, so TEI accepts the model
config without a warning.

## SM coverage (sm ≥ 61 via PTX JIT)

Stock `cuda-1.9` serves compute capability 75+ only. This build targets
`CUDA_COMPUTE_CAP=61` (Pascal floor, `nvcc --gpu-architecture=sm_61`):

- nvcc embeds SASS for sm_61 **plus PTX**; the driver JIT-compiles that PTX
  on any newer card (Ampere/Ada/Hopper/Blackwell), so one image serves sm ≥ 61.
- Two stock allow-lists that stop at 75 are widened: the `/entrypoint.sh`
  arch dispatcher (bypassed, see above) and TEI's own
  `backends/candle/src/compute_cap.rs` match table.
- sm_60 and below are unsupported (no SASS or PTX for them).
- **sm_61 is the only hardware tested so far.** First model load on a newer
  card pays a one-time JIT compile.

## Startup and `--warmup-tokens`

Why this image carries a custom router build instead of stock `cuda-1.9`:

- Stock TEI `cuda-1.9` has **no** `--warmup-tokens` / `WARMUP_TOKENS` flag. It
  always runs a synthetic warmup pass of `min(max_input_length, max_batch_tokens)`
  tokens before serving. Measured cost for this 149M model: **~78 s**.
- The only workaround on stock TEI is lowering `MAX_BATCH_TOKENS` (upstream
  issue [#819](https://github.com/huggingface/text-embeddings-inference/issues/819)),
  which caps throughput to buy back startup time.
- Upstream PR [#884](https://github.com/huggingface/text-embeddings-inference/pull/884)
  (open/unmerged) adds `--warmup-tokens` / `WARMUP_TOKENS`.
  This image builds the router from TEI `v1.9.4` + PR #884 (pinned SHA `5806bdc`)
  and sets **`WARMUP_TOKENS=0` (skip the synthetic pass)** by default, so the
  container is ready in seconds (weight load + one-time PTX JIT only).

Semantics of `WARMUP_TOKENS` (this image only — stock TEI ignores the variable):

| Value | Behaviour |
|---|---|
| `0` (default) | Skip the synthetic warmup pass |
| `N > 0` | Warm with `N` tokens instead of the full default |
| `N > MAX_BATCH_TOKENS` | Rejected at startup |

## Configuration

All tunables are environment variables (clap fallbacks; CLI flags win).
Image defaults are overridable per container, e.g.
`docker run -e WARMUP_TOKENS=512 …`, or in the stack via the
`TEI_RERANK_*` compose variables (compose overrides image `ENV`):

| Variable | Image default | Stack default | Notes |
|---|---|---|---|
| `WARMUP_TOKENS` (`TEI_RERANK_WARMUP_TOKENS`) | `0` | `0` | Skip (`0`) / shrink (`N`) the warmup pass. Custom-build flag, see above |
| `MAX_CONCURRENT_REQUESTS` (`TEI_RERANK_MAX_CONCURRENT_REQUESTS`) | `64` | `64` | Must be ≥ texts per rerank request. TEI consumes one queue slot per text |
| `MAX_CLIENT_BATCH_SIZE` (`TEI_RERANK_MAX_CLIENT_BATCH_SIZE`) | `48` | `48` | Must be ≥ the MCP client's `RERANKER_MAX_BATCH_SIZE` (default 48) |
| `MAX_BATCH_TOKENS` (`TEI_RERANK_MAX_BATCH_TOKENS`) | `16384` | **`8192`** | Guard against `CUDA_ERROR_OUT_OF_MEMORY`: the model needs ~3.2 GB of extra memory per 8k-token pair, so two long pairs in one batch overflow an 11 GB card shared with the embedder (the MCP server then reports `ERR_008`). Set `8192` for standalone runs on small cards too |
| `AUTO_TRUNCATE` (`TEI_RERANK_AUTO_TRUNCATE`) | `true` | `true` | Keep on: requirement strings can exceed model input length |
| `USE_FLASH_ATTENTION` | `False` | `False` | Pinned: this build has no flash kernel (stock CUDA base defaults it to `True`) |
| `PORT` (`TEI_RERANK_PORT`) | `8080` | `8080` | If changed, update `RERANKER_BASE_URL` on the MCP side **and** the stack healthcheck URL (hardcoded to `http://127.0.0.1:8080/health` in `docker-compose.yml`) |
| `PROMETHEUS_PORT` (`TEI_RERANK_PROMETHEUS_PORT`) | `0` | `0` | Disabled; `/metrics` never exposed |
| `HOSTNAME` (`TEI_RERANK_HOSTNAME`) | `0.0.0.0` | `0.0.0.0` | Informational: Docker injects its own `HOSTNAME` at runtime, which TEI rejects as non-IP and falls back to `0.0.0.0` |

## Prerequisites

- **Docker** 28.3+ (it reads CDI device entries by default since that version) with compose plugin v2.20+
- **GPU**: NVIDIA, compute capability ≥ 6.1, with CDI device entries
  (`nvidia-ctk cdi list` must show `nvidia.com/gpu=all`; the NVIDIA Container
  Toolkit creates them by itself since 1.18). sm_60 and below unsupported. The container refuses to start without CUDA (`nvidia-smi` gate).
  No GPU? Use [pattern-tei-rerank-cpu](https://hub.docker.com/r/olkowa/pattern-tei-rerank-cpu)
- **Driver**: must support CUDA 12.9+ (driver CUDA ≥ 12.9.1). The custom
  entrypoint deliberately drops TEI's `cuda-compat` `LD_LIBRARY_PATH`
  fallback branch, so an older host driver has no fallback path
- **Disk**: 4.1 GB to download, 6.7 GB unpacked. The embedder image shares the CUDA layers, so the pair is a 5.9 GB download

## Quick start

Part of the [pattern-tei-infra](https://github.com/olk/pattern-tei-infra) stack
(recommended — shared Docker network `pattern-tei-shared`, DNS name `pattern-tei-rerank`):

```bash
git clone https://github.com/olk/pattern-tei-infra.git && cd pattern-tei-infra
# Registry deploy: pin BOTH images in docker/.env so up/pull reuse them
# (defaults are local build names, not pullable refs).
# systemd ignores docker/.env — install the same two lines in
# /etc/pattern-tei-infra/.env (the unit's WorkingDirectory), or a
# post-reboot start falls back to the unpullable local names.
printf '%s\n' \
  'TEI_IMAGE=olkowa/pattern-tei-embed-gpu:1.2.1' \
  'TEI_RERANK_IMAGE=olkowa/pattern-tei-rerank-gpu:1.2.1' > docker/.env
docker compose -f docker/docker-compose.yml up -d
# ... or build locally first: make docker-build-tei && <same up command>
```

Or standalone (no MCP consumer — needs GPU access):

```bash
docker run -d --name pattern-tei-rerank --gpus all -p 8080:8080 \
  -e MAX_BATCH_TOKENS=8192 olkowa/pattern-tei-rerank-gpu:1.2.1
curl -fsS http://localhost:8080/health
```

Then rank two texts against a question. The answer lists them with a score, best first:

```bash
curl -s http://localhost:8080/rerank -H 'Content-Type: application/json' \
  -d '{"query": "decouple producers and consumers", "texts": ["Event-driven: producers emit events, consumers react independently.", "Singleton: one shared instance."]}'
```

> The lane is part of the image **name**, never the tag (`:1.2.1` / `:latest` exist per lane).
> CPU counterpart: `olkowa/pattern-tei-rerank-cpu` (same model repo).

Nothing to configure — no env vars, no model download, no HF token.
Cold start is seconds (`WARMUP_TOKENS=0`); expect ~80 s only if you
explicitly set a large `WARMUP_TOKENS`. First start on a >sm_61 card adds a
one-time PTX JIT compile.

## Operations

```bash
# Update (registry deploy — requires TEI_IMAGE + TEI_RERANK_IMAGE in docker/.env,
# or in /etc/pattern-tei-infra/.env under systemd; otherwise compose tries
# to pull the local build names)
docker compose -f pattern-tei-infra/docker/docker-compose.yml pull

# Logs
docker compose -f pattern-tei-infra/docker/docker-compose.yml logs -f pattern-tei-rerank

# Health
docker inspect --format '{{.State.Health.Status}}' pattern-tei-rerank

# Pin a version (both images — the stack always runs the pair)
TEI_IMAGE=olkowa/pattern-tei-embed-gpu:1.2.1 \
TEI_RERANK_IMAGE=olkowa/pattern-tei-rerank-gpu:1.2.1 \
  docker compose -f pattern-tei-infra/docker/docker-compose.yml up -d
```

Healthcheck: `GET /health`, 60 s `start_period`. No `/data` mounts — weights
are baked in; drop stale named volumes from older deploys
(`docker volume rm pattern-tei-infra_tei-rerank-data`).

## Links

- **Stack repo**: [pattern-tei-infra](https://github.com/olk/pattern-tei-infra)
- **Consumers**: [architecture-pattern-mcp](https://github.com/olk/architecture-pattern-mcp) · [design-pattern-mcp](https://github.com/olk/design-pattern-mcp) · [agent-pattern-mcp](https://github.com/olk/agent-pattern-mcp) · [blockchain-pattern-mcp](https://github.com/olk/blockchain-pattern-mcp)
- **Sibling image**: [pattern-tei-embed-gpu](https://hub.docker.com/r/olkowa/pattern-tei-embed-gpu)
- **CPU counterpart**: [pattern-tei-rerank-cpu](https://hub.docker.com/r/olkowa/pattern-tei-rerank-cpu)
- **Upstream warmup PR**: [huggingface/text-embeddings-inference#884](https://github.com/huggingface/text-embeddings-inference/pull/884)
- **Image license**: [MIT](https://github.com/olk/pattern-tei-infra/blob/main/LICENSE)
- **Model license**: Apache 2.0 ([gte-reranker-modernbert-base](https://huggingface.co/Alibaba-NLP/gte-reranker-modernbert-base))
