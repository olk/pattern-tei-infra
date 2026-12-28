# pattern-tei-rerank-cpu

Offline CPU reranker sidecar for the pattern MCP servers — Hugging Face TEI
(CPU, ONNX Runtime backend) with [`Alibaba-NLP/gte-reranker-modernbert-base`](https://huggingface.co/Alibaba-NLP/gte-reranker-modernbert-base)
(149M params, 8k context, English) baked into the image as ONNX.
No downloads, no API keys at runtime. Same model repo as the `-gpu` lane.

```
┌────────────────────────────────────────────────────────────────┐
│  architecture-pattern-mcp / agent-pattern-mcp                  │
|  design-pattern-mcp / blockchain-pattern-mcp                   |
│        ───────── HTTP /rerank ─────────►                       │
│                                                                │
│      ┌───────────────────────────────┐                         │
│      │    pattern-tei-rerank-cpu     │ ◄── pattern-tei-infra   │
│      │  gte-reranker-modernbert-base │                         │
│      │        :8080 (TEI, CPU)       │                         │
│      └───────────────────────────────┘                         │
└────────────────────────────────────────────────────────────────┘
```

## Architecture

This image is the **reranker only**. It contains no MCP server, no embedder,
and no LLM client. The MCP servers ([olk/architecture-pattern-mcp](https://github.com/olk/architecture-pattern-mcp), [olk/design-pattern-mcp](https://github.com/olk/design-pattern-mcp), [olk/agent-pattern-mcp](https://github.com/olk/agent-pattern-mcp), [olk/blockchain-pattern-mcp](https://github.com/olk/blockchain-pattern-mcp)) reach it via
the shared Docker network `pattern-tei-shared` at the DNS name
`pattern-tei-rerank` (see the [pattern-tei-infra stack](https://github.com/olk/pattern-tei-infra)).

Runtime base is `ghcr.io/huggingface/text-embeddings-inference:cpu-1.9`,
but the router binary is **not stock**: it is self-built from TEI `v1.9.4`
plus unmerged upstream PR [#884](https://github.com/huggingface/text-embeddings-inference/pull/884)
with the ONNX Runtime feature set `ort,http`
(see [Startup and `--warmup-tokens`](#startup-and---warmup-tokens) below).
Pinned invariants: `--model-id /data/reranker-model --dtype float32`
(ONNX Runtime accepts only `float32`; sequence-classification models take no
`--pooling` flag).

No GPU machinery anywhere in this build: no nvcc, no `CUDA_COMPUTE_CAP`,
no compute-cap match patch (that check is compiled in only with the `cuda`
feature), no entrypoint bypass (the `cpu` base has no per-arch dispatcher —
it execs the router directly), and no `USE_FLASH_ATTENTION` (it only concerns
candle on CUDA). Weights live at `/data/reranker-model`; never mount over
`/data` (a named volume would hide later image updates).

## Speed and memory

One request from design-pattern-mcp, which sends 39 pattern texts with 138,000
characters, on a Xeon E5-2620 v4, a server processor from 2016:

| CPU cores | Time |
|---|---|
| 16 | 26 s |
| 4 | 52 s |
| 2 | 89 s |

The other three pattern servers send only short names. Their whole
recommendation, without the LLM, takes about a second on 16 cores.

Images up to `1.2.0` ran the same model with candle and needed 211 to 235 s for
that request, no matter how many cores they had. The results stay the same:
identical top 10, scores within 0.003.

The container uses 1.3 GiB of memory after the start and about 2 GiB in the
stack with design-pattern-mcp. Started with a plain `docker run`, it works in
larger batches and needed 3.3 GiB for the request above. Set
`-e MAX_BATCH_TOKENS=4096` to get the stack's behaviour. ONNX Runtime keeps the
memory for the next request.

## What you get

- **Model**: `Alibaba-NLP/gte-reranker-modernbert-base` — English, 149M params, 8k context, Apache 2.0 (fp32 `onnx/model.onnx` baked in, same repo as the `-gpu` lane)
- **Server**: TEI router `v1.9.4 + PR #884` on `:8080` (ONNX Runtime/CPU, `float32`)
- **Endpoints**: `POST /rerank` (raw TEI) · `GET /health` · `GET /info`
- **Fully offline**: weights baked in at build time, runs with `HF_HUB_OFFLINE=1`
- **Image defaults**: `MAX_CONCURRENT_REQUESTS=64`, `MAX_BATCH_TOKENS=16384`, `MAX_CLIENT_BATCH_SIZE=48`, `AUTO_TRUNCATE=true`, `WARMUP_TOKENS=0`, `PROMETHEUS_PORT=0` (metrics not exposed)
- **Stack override**: pattern-tei-infra runs it at `MAX_BATCH_TOKENS=4096`, which saves memory (see [Configuration](#configuration))
- **Image**: linux/amd64, CPU-only (no CUDA base) · **Runs**: on amd64 Linux hosts; no GPU required

In the stack, TEI warns at the start that it cuts texts at 4,096 tokens. That's
intended: the longest text a pattern server sends has 2,222 tokens.

## CPU lane

The stack's CPU lane (`docker-compose.cpu.yml` overlay) swaps in the `-cpu`
pair and drops the base file's CDI GPU reservation via `deploy: !reset {}`
(Compose `!reset` tag — needs Compose v2.20+; without it the stack would not
start on a GPU-less host). It also sets `TEI_RERANK_MAX_BATCH_TOKENS` to 4096.
Every other `TEI_RERANK_*` default below is identical on both lanes.

## Startup and `--warmup-tokens`

Why this image carries a custom router build instead of stock `cpu-1.9`:

- Stock TEI `cpu-1.9` has **no** `--warmup-tokens` / `WARMUP_TOKENS` flag. It
  always runs a synthetic warmup pass of `min(max_input_length, max_batch_tokens)`
  tokens before serving. With this model on 16 cores, it's ready after 21 s
  instead of 1.5 s. On 2 cores it takes 72 s.
- The only workaround on stock TEI is lowering `MAX_BATCH_TOKENS` (upstream
  issue [#819](https://github.com/huggingface/text-embeddings-inference/issues/819)),
  which caps throughput to buy back startup time.
- Upstream PR [#884](https://github.com/huggingface/text-embeddings-inference/pull/884)
  (open/unmerged) adds `--warmup-tokens` / `WARMUP_TOKENS`.
  This image builds the router from TEI `v1.9.4` + PR #884 (pinned SHA `5806bdc`)
  and sets **`WARMUP_TOKENS=0` (skip the synthetic pass)** by default, so the
  container is ready in seconds (weight load only).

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
| `MAX_CLIENT_BATCH_SIZE` (`TEI_RERANK_MAX_CLIENT_BATCH_SIZE`) | `48` | `48` | Must be ≥ the MCP client's `RERANKER_MAX_BATCH_SIZE` (default 48). Binding invariant: `max_batch_size ≤ min(MAX_CLIENT_BATCH_SIZE, MAX_CONCURRENT_REQUESTS)` |
| `MAX_BATCH_TOKENS` (`TEI_RERANK_MAX_BATCH_TOKENS`) | `16384` | **`4096`** | Limits the memory ONNX Runtime keeps: with design-pattern-mcp about 2 GiB at `4096` and 3.7 GiB at `8192`, at the same scores. Texts are cut at this many tokens; the longest one a pattern server sends has 2,222. The GPU lane uses `8192` |
| `AUTO_TRUNCATE` (`TEI_RERANK_AUTO_TRUNCATE`) | `true` | `true` | Keep on: requirement strings can exceed model input length |
| `PORT` (`TEI_RERANK_PORT`) | `8080` | `8080` | If changed, update `RERANKER_BASE_URL` on the MCP side **and** the stack healthcheck URL (hardcoded to `http://127.0.0.1:8080/health` in `docker-compose.yml`) |
| `PROMETHEUS_PORT` (`TEI_RERANK_PROMETHEUS_PORT`) | `0` | `0` | Disabled; `/metrics` never exposed |
| `HOSTNAME` (`TEI_RERANK_HOSTNAME`) | `0.0.0.0` | `0.0.0.0` | Informational: Docker injects its own `HOSTNAME` at runtime, which TEI rejects as non-IP and falls back to `0.0.0.0` |

The MCP consumer chunks its fused candidate pool into requests of
`RERANKER_MAX_BATCH_SIZE` (default 48, `config.json` → `RERANKER_MAX_BATCH_SIZE`)
against `http://pattern-tei-rerank:8080`, with `keep_retrieval_score` preserving
the stage-1 fusion score alongside the cross-encoder logit.

## Prerequisites

- **Docker** 24+ with compose plugin v2.20+ (`docker compose version`;
  v2.20+ for the `!reset` merge tag in the CPU overlay)
- **Disk**: 0.6 GB to download (weights + CPU base, no CUDA payload)
- **CPU-only**: no GPU required; amd64 Linux host (images are single-arch — no arm64 manifest, emulation aside)

## Quick start

Part of the [pattern-tei-infra](https://github.com/olk/pattern-tei-infra) stack
(recommended — shared Docker network `pattern-tei-shared`, DNS name `pattern-tei-rerank`).
The CPU lane adds the overlay file (`-f docker/docker-compose.cpu.yml`, or `make docker-up-cpu`):

```bash
git clone https://github.com/olk/pattern-tei-infra.git && cd pattern-tei-infra
# Registry deploy: pin BOTH CPU images in docker/.env so up/pull reuse them
# (defaults are local build names, not pullable refs).
# systemd ignores docker/.env — install the same lines plus
# COMPOSE_FILE=docker-compose.yml:docker-compose.cpu.yml in
# /etc/pattern-tei-infra/.env (the unit's WorkingDirectory), or a
# post-reboot start falls back to the unpullable local names.
printf '%s\n' \
  'TEI_IMAGE_CPU=olkowa/pattern-tei-embed-cpu:latest' \
  'TEI_RERANK_IMAGE_CPU=olkowa/pattern-tei-rerank-cpu:latest' > docker/.env
docker compose -f docker/docker-compose.yml -f docker/docker-compose.cpu.yml up -d
# ... or build locally first: make docker-build-tei-cpu && <same up command>
```

Or standalone (no MCP consumer):

```bash
docker run -d --name pattern-tei-rerank -p 8080:8080 \
  olkowa/pattern-tei-rerank-cpu:latest
curl -fsS http://localhost:8080/health
```

> The lane is part of the image **name**, never the tag (`:1.2.1` / `:latest` exist per lane).
> GPU counterpart: `olkowa/pattern-tei-rerank-gpu` (same model repo).

Nothing to configure — no env vars, no model download, no HF token.
The container is ready after about 2 seconds (`WARMUP_TOKENS=0`).

## Operations

```bash
# Update (registry deploy — requires TEI_IMAGE_CPU + TEI_RERANK_IMAGE_CPU in docker/.env,
# or in /etc/pattern-tei-infra/.env under systemd; otherwise compose tries
# to pull the local build names)
docker compose -f pattern-tei-infra/docker/docker-compose.yml -f pattern-tei-infra/docker/docker-compose.cpu.yml pull

# Logs
docker compose -f pattern-tei-infra/docker/docker-compose.yml -f pattern-tei-infra/docker/docker-compose.cpu.yml logs -f pattern-tei-rerank

# Health
docker inspect --format '{{.State.Health.Status}}' pattern-tei-rerank

# Re-enable a warmup pass (e.g. to smooth first-request latency)
TEI_RERANK_WARMUP_TOKENS=512 docker compose -f pattern-tei-infra/docker/docker-compose.yml -f pattern-tei-infra/docker/docker-compose.cpu.yml up -d pattern-tei-rerank

# Rerank texts of up to 8,192 tokens uncut. This needs a lot of memory: two
# texts of that length took 10.5 GiB.
TEI_RERANK_MAX_BATCH_TOKENS=8192 docker compose -f pattern-tei-infra/docker/docker-compose.yml -f pattern-tei-infra/docker/docker-compose.cpu.yml up -d pattern-tei-rerank

# Pin a version (both images — the stack always runs the pair)
TEI_IMAGE_CPU=olkowa/pattern-tei-embed-cpu:1.2.1 \
TEI_RERANK_IMAGE_CPU=olkowa/pattern-tei-rerank-cpu:1.2.1 \
  docker compose -f pattern-tei-infra/docker/docker-compose.yml -f pattern-tei-infra/docker/docker-compose.cpu.yml up -d
```

Healthcheck: `GET /health`, 60 s `start_period`. No `/data` mounts — weights
are baked in; drop stale named volumes from older deploys
(`docker volume rm pattern-tei-infra_tei-rerank-data`).

## Links

- **Stack repo**: [pattern-tei-infra](https://github.com/olk/pattern-tei-infra)
- **Consumers**: [architecture-pattern-mcp](https://github.com/olk/architecture-pattern-mcp) · [olk/design-pattern-mcp](https://github.com/olk/design-pattern-mcp) · [olk/agent-pattern-mcp](https://github.com/olk/agent-pattern-mcp) · [olk/blockchain-pattern-mcp](https://github.com/olk/blockchain-pattern-mcp)
- **Sibling image**: [pattern-tei-embed-cpu](https://hub.docker.com/r/olkowa/pattern-tei-embed-cpu)
- **GPU counterpart**: [pattern-tei-rerank-gpu](https://hub.docker.com/r/olkowa/pattern-tei-rerank-gpu)
- **Upstream warmup PR**: [huggingface/text-embeddings-inference#884](https://github.com/huggingface/text-embeddings-inference/pull/884)
- **Image license**: [MIT](https://github.com/olk/pattern-tei-infra/blob/main/LICENSE)
- **Model license**: Apache 2.0 ([gte-reranker-modernbert-base](https://huggingface.co/Alibaba-NLP/gte-reranker-modernbert-base))
