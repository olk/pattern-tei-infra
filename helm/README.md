# pattern-tei-infra Helm chart

Deploys the shared Text Embeddings Inference (TEI) sidecars for the pattern MCP servers into namespace `ai`:

| Workload | Service URL inside the cluster | Model (baked into image) |
|---|---|---|
| Embedding (`pattern-tei-embed`) | `http://pattern-tei-embed:8080` | `Qwen/Qwen3-Embedding-0.6B` |
| Reranking (`pattern-tei-rerank`) | `http://pattern-tei-rerank:8080` | `Alibaba-NLP/gte-reranker-modernbert-base` |

Both images are pulled from Docker Hub and serve the TEI HTTP API. The chart creates one Deployment and one ClusterIP Service per workload; it does not create Ingresses or other external exposure.

This directory is the `pattern-tei-infra` Helm chart. Its defaults mirror the GPU lane of the source project's `docker/docker-compose.yml` and pin both images to `1.2.1`. A single chart-wide `lane` value switches both workloads between GPU and CPU (default `gpu`); `embed.lane` and `rerank.lane` are optional per-workload overrides.

## Prerequisites

- A Kubernetes cluster and Helm 3.
- Namespace `ai` (the chart renders only into `ai`; create it once if missing):

  ```bash
  kubectl get namespace ai || kubectl create namespace ai
  ```

- Default GPU lane: at least two allocatable `nvidia.com/gpu` devices, exposed through an NVIDIA device plugin / GPU Operator, and a container runtime configured for NVIDIA GPUs. With the default chart-wide `lane: gpu`, each workload requests `gpuCount: 1` (`nvidia.com/gpu: 1`; compose instead reserves the CDI `nvidia.com/gpu=all` capability for both containers) and renders `runtimeClassName: nvidia` (the `nvidia` RuntimeClass exists on this cluster; check with `kubectl get runtimeclass nvidia`). The GPU image entrypoint exits if `nvidia-smi` is not injected into the container; set `runtimeClassName: ""` if the GPU runtime is the cluster default. `lane: cpu` (chart-wide, or an `embed.lane` / `rerank.lane` override) needs no GPU or NVIDIA runtime (see [CPU lane](#cpu-lane-and-mixed-lanes)).
- Network access to Docker Hub to pull (both lanes are public):
  - `docker.io/olkowa/pattern-tei-embed-gpu:1.2.1` and `docker.io/olkowa/pattern-tei-embed-cpu:1.2.1`
  - `docker.io/olkowa/pattern-tei-rerank-gpu:1.2.1` and `docker.io/olkowa/pattern-tei-rerank-cpu:1.2.1`

  All four repositories are public; no image pull secret or Hugging Face token is required at runtime. Model weights are baked into the images and containers run with `HF_HUB_OFFLINE=1`.

The namespace is enforced: Deployment templates call a validation helper that fails the render unless the release namespace matches `values.yaml`'s `namespace: ai`. Always pass `--namespace ai` (or `-n ai`).

## No secrets in this chart

This chart is safe to publish on GitHub: it contains no Kubernetes `Secret` resources and no API keys, passwords, tokens, or private registry credentials in `values.yaml` or `templates/`. All Docker Hub repositories are public and the containers run offline (`HF_HUB_OFFLINE=1`) with model weights baked into the images, so no Hugging Face token is needed at runtime. `imagePullSecrets` is an empty optional list for private registry mirrors; supply any such credentials outside the chart and never commit them to `values.yaml`.

## Install

Run from the chart directory (`pattern-tei-infra/`):

```bash
helm install pattern-tei . --namespace ai
```

Defaults set the chart-wide `lane: gpu` (`embed.lane` and `rerank.lane` are empty, inheriting it): each workload uses its Docker Hub `-gpu:1.2.1` image, requests `nvidia.com/gpu: 1`, and renders `runtimeClassName: nvidia` (the `nvidia` RuntimeClass exists on this cluster). For the CPU lane or a mixed deployment, set `lane: cpu` or an `embed.lane` / `rerank.lane` override (see [CPU lane](#cpu-lane-and-mixed-lanes)); on a cluster where the GPU runtime is the cluster default, set `runtimeClassName: ""` for the GPU workloads.

This creates:

- Deployment `pattern-tei-embed` and Service `pattern-tei-embed` (ClusterIP, port `8080`)
- Deployment `pattern-tei-rerank` and Service `pattern-tei-rerank` (ClusterIP, port `8080`)

Wait for the rollout. Model loading happens at container startup; the startup probes allow roughly 270 s for the embedder and 210 s for the reranker (compose's 120 s / 60 s `start_period` plus its 5 x 30 s retry budget), covering slow initial loads such as one-time PTX JIT:

```bash
kubectl -n ai rollout status deployment/pattern-tei-embed
kubectl -n ai rollout status deployment/pattern-tei-rerank
kubectl -n ai get pods,svc -l app.kubernetes.io/instance=pattern-tei -o wide
```

Render or lint without installing (namespace `ai` is required for both):

```bash
helm lint . --namespace ai
helm template pattern-tei . --namespace ai
```

Without `--namespace ai`, the chart fails closed:

```text
the chart must be installed into namespace "ai" (got "default"): use `helm ... --namespace ai`
```

## Upgrade and uninstall

```bash
# Apply values, lane, image-tag, or environment changes (Recreate rolls the pods)
helm upgrade pattern-tei . --namespace ai

# Remove Deployments and Services (namespace ai is not deleted)
helm uninstall pattern-tei --namespace ai
```

Both Deployments use `strategy: Recreate` so an update does not require a second GPU while the old pod is still running.

## Access the services

The Services are `ClusterIP` only and are reachable from any pod in the cluster. The Service names are fixed (`pattern-tei-embed`, `pattern-tei-rerank`), independent of the Helm release name.

| Workload | In-cluster base URL (same namespace) | FQDN | Port | Endpoint |
|---|---|---|---|---|
| Embedding | `http://pattern-tei-embed:8080` | `pattern-tei-embed.ai.svc.cluster.local` | `8080` | Health: `http://pattern-tei-embed:8080/health` |
| Reranking | `http://pattern-tei-rerank:8080` | `pattern-tei-rerank.ai.svc.cluster.local` | `8080` | Health: `http://pattern-tei-rerank:8080/health` |

Pods in namespace `ai` call the short names (`http://pattern-tei-embed:8080`, `http://pattern-tei-rerank:8080`); pods in other namespaces call the FQDN (`http://pattern-tei-embed.ai.svc.cluster.local:8080`, `http://pattern-tei-rerank.ai.svc.cluster.local:8080`). Use these as the consumer base URLs, for example `EMBEDDER_BASE_URL` and `RERANKER_BASE_URL`. The health endpoint on both services is `/health`:

```bash
# From inside either running TEI pod
kubectl -n ai exec deployment/pattern-tei-embed -- curl -fsS http://127.0.0.1:8080/health
kubectl -n ai exec deployment/pattern-tei-rerank -- curl -fsS http://127.0.0.1:8080/health

# From another pod on the cluster network (for example a debug pod in namespace ai)
kubectl -n ai run curl-check --rm -it --restart=Never --image=curlimages/curl -- \
  curl -fsS http://pattern-tei-embed.ai.svc.cluster.local:8080/health
```

### Local access with port-forward

```bash
# Terminal 1: embedder on localhost:8080
kubectl -n ai port-forward svc/pattern-tei-embed 8080:8080

# Terminal 2: reranker on localhost:8081
kubectl -n ai port-forward svc/pattern-tei-rerank 8081:8080

# Local checks
curl -fsS http://127.0.0.1:8080/health
curl -fsS http://127.0.0.1:8081/health
```

## Configuration

All defaults are in [`values.yaml`](./values.yaml). Common values:

| Value | Default | Purpose |
|---|---|---|
| `namespace` | `ai` | Required install namespace; the render fails for any other namespace. |
| `embed.name` / `rerank.name` | `pattern-tei-embed` / `pattern-tei-rerank` | Deployment and Service names, also used for in-cluster DNS. |
| `lane` | `gpu` | Chart-wide single switch for both workloads: `gpu` or `cpu`. Selects each lane's image repository, adds/removes `nvidia.com/gpu`, and controls `runtimeClassName`; invalid values fail the render. |
| `embed.lane` / `rerank.lane` | `""` (inherit) | Optional per-workload override of `lane` (`gpu` or `cpu`); empty inherits the top-level `lane`. |
| `embed.image.gpuRepository` / `cpuRepository` | `docker.io/olkowa/pattern-tei-embed-gpu` / `docker.io/olkowa/pattern-tei-embed-cpu` | Embedder Docker Hub repositories; `embed.lane` selects one. |
| `rerank.image.gpuRepository` / `cpuRepository` | `docker.io/olkowa/pattern-tei-rerank-gpu` / `docker.io/olkowa/pattern-tei-rerank-cpu` | Reranker Docker Hub repositories; `rerank.lane` selects one. |
| `embed.image.tag` / `rerank.image.tag` | `1.2.1` | Published tag used for both lanes. |
| `embed.containerPort` / `rerank.containerPort` | `8080` | Container port; keep `env.PORT` equal to this value. |
| `embed.service` / `rerank.service` | `type: ClusterIP`, `port: 8080` | In-cluster Service exposure. |
| `embed.env` / `rerank.env` | GPU-lane compose values | TEI runtime settings (see table below). |
| `embed.resources` / `rerank.resources` | CPU/memory assumptions | Requests/limits; the `nvidia.com/gpu` limit is added from `gpuCount` only when `lane: gpu`. |
| `embed.gpuCount` / `rerank.gpuCount` | `1` | `nvidia.com/gpu` limit for `lane: gpu`; must be >= 1 and is ignored for `lane: cpu`. |
| `embed.replicaCount` / `rerank.replicaCount` | `1` | One GPU-consuming pod per GPU workload. |
| `embed.runtimeClassName` / `rerank.runtimeClassName` | `nvidia` | Rendered only for `lane: gpu`; ignored for `lane: cpu`. Set `""` where the GPU runtime is the cluster default. |
| `embed.startupProbe` / `rerank.startupProbe` | `/health`; 27 x 10 s / 21 x 10 s | ~270 s / ~210 s startup allowance (compose `start_period` plus retry budget). |
| `embed.readinessProbe` / `rerank.readinessProbe` | `GET /health`; 60 s timeout, 30 s period, 5 failures | Keeps the Service endpoint while `/health` waits behind an in-flight inference batch. |
| `embed.livenessProbe` / `rerank.livenessProbe` | `tcpSocket` port `http`; 30 s period, 5 failures | Restarts only when the listener is gone, not during long inference batches. |

### CPU/GPU switch in `values.yaml`

The chart-wide switch is the top-level `lane` value in `values.yaml` (`gpu` by default; `cpu` also valid). Changing `lane` alone switches both workloads; `embed.lane` and `rerank.lane` are optional per-workload overrides and stay empty to inherit it.

```yaml
# relevant keys in values.yaml
lane: gpu      # chart-wide: gpu (default) | cpu

embed:
  lane: ""     # optional override; empty inherits lane

rerank:
  lane: ""     # optional override; empty inherits lane
```

Edit `values.yaml` and apply with `helm upgrade pattern-tei . --namespace ai` (or override for one install with `--set lane=cpu`). The effective lane selects the image repository, adds/removes `nvidia.com/gpu: <gpuCount>` in limits, and renders or omits `runtimeClassName`; invalid lane values fail the render.

The model is selected inside the image (`--model-id /data/embedding-model` for the embedder, `--model-id /data/reranker-model` for the reranker); the chart does not expose a model environment variable. Changing the model requires building and publishing different lane images and then overriding `image.gpuRepository` / `image.cpuRepository` and `image.tag`.

### Source configuration

Defaults come from the GPU lane of the source `pattern-tei-infra` project; in this table, `pattern-tei-infra/...` references mean that source project, not this chart's `pattern-tei-infra/` directory. The `[Observed: ...]` references cite the source file and line.

| Item | Embedding (`pattern-tei-embed`) | Reranking (`pattern-tei-rerank`) |
|---|---|---|
| Compose service / container name | `pattern-tei-embed` `[Observed: pattern-tei-infra/docker/docker-compose.yml:38-40]` | `pattern-tei-rerank` `[Observed: pattern-tei-infra/docker/docker-compose.yml:76-78]` |
| Published Docker Hub image (GPU lane) | `olkowa/pattern-tei-embed-gpu:1.2.1` `[Observed: pattern-tei-infra/README.md:101; pattern-tei-infra/Makefile:6,17]` | `olkowa/pattern-tei-rerank-gpu:1.2.1` `[Observed: pattern-tei-infra/README.md:102; pattern-tei-infra/Makefile:6,19]` |
| Published Docker Hub image (CPU lane) | `olkowa/pattern-tei-embed-cpu:1.2.1` `[Observed: pattern-tei-infra/README.md:105; pattern-tei-infra/Makefile:6,21]` | `olkowa/pattern-tei-rerank-cpu:1.2.1` `[Observed: pattern-tei-infra/README.md:106; pattern-tei-infra/Makefile:6,23]` |
| Compose default image fallback | `pattern-tei-embed-gpu:latest` `[Observed: pattern-tei-infra/docker/docker-compose.yml:39]` | `pattern-tei-rerank-gpu:latest` `[Observed: pattern-tei-infra/docker/docker-compose.yml:77]` |
| Container port | `8080`; `PORT=${TEI_PORT:-8080}` `[Observed: pattern-tei-infra/docker/docker-compose.yml:68]` | `8080`; `PORT=${TEI_RERANK_PORT:-8080}` `[Observed: pattern-tei-infra/docker/docker-compose.yml:119]` |
| Bind address | `HOSTNAME=0.0.0.0` `[Observed: pattern-tei-infra/docker/docker-compose.yml:67]` | `HOSTNAME=0.0.0.0` `[Observed: pattern-tei-infra/docker/docker-compose.yml:118]` |
| Health check | `GET /health`, 30s interval, 5s timeout, 5 retries, 120s start period `[Observed: pattern-tei-infra/docker/docker-compose.yml:69-74]` | `GET /health`, 30s interval, 5s timeout, 5 retries, 60s start period `[Observed: pattern-tei-infra/docker/docker-compose.yml:120-125]` |
| GPU requirement | CDI reservation `nvidia.com/gpu=all` `[Observed: pattern-tei-infra/docker/docker-compose.yml:42-52]` | CDI reservation `nvidia.com/gpu=all` `[Observed: pattern-tei-infra/docker/docker-compose.yml:80-88]` |
| Baked model (no runtime model env) | `Qwen/Qwen3-Embedding-0.6B`; CMD `--model-id /data/embedding-model` `[Observed: pattern-tei-infra/Makefile:26; pattern-tei-infra/docker/Dockerfile.tei-embed-gpu:228]` | `Alibaba-NLP/gte-reranker-modernbert-base`; CMD `--model-id /data/reranker-model --dtype float32` `[Observed: pattern-tei-infra/README.md:29; pattern-tei-infra/docker/Dockerfile.tei-rerank-gpu:152-153]` |

Compose places both containers on the same host with the same CDI `nvidia.com/gpu=all` reservation (`pattern-tei-infra/docker/docker-compose.yml:52,88`), and its comments note an 11 GB card shared with the embedder (`pattern-tei-infra/docker/docker-compose.yml:105`). The chart instead requests one `nvidia.com/gpu` per GPU-lane pod (`gpuCount: 1`, from `embed.gpuCount` / `rerank.gpuCount`); both GPU pods need two allocatable GPUs unless the cluster configures GPU sharing, and `lane: cpu` removes the limit.

### Runtime environment defaults

Embedder (`embed.env`):

```text
HF_HUB_OFFLINE=1
HUGGINGFACE_HUB_CACHE=/data
MAX_CONCURRENT_REQUESTS=32
MAX_BATCH_TOKENS=8192
MAX_CLIENT_BATCH_SIZE=32
AUTO_TRUNCATE=true
WARMUP_TOKENS=0
PROMETHEUS_PORT=0
HOSTNAME=0.0.0.0
PORT=8080
```

Reranker (`rerank.env`):

```text
HF_HUB_OFFLINE=1
HUGGINGFACE_HUB_CACHE=/data
MAX_CONCURRENT_REQUESTS=64
MAX_BATCH_TOKENS=8192
MAX_CLIENT_BATCH_SIZE=48
AUTO_TRUNCATE=true
WARMUP_TOKENS=0
PROMETHEUS_PORT=0
HOSTNAME=0.0.0.0
PORT=8080
```

The reranker's `MAX_BATCH_TOKENS=8192` is a compose override of the image default `16384` (`Dockerfile.tei-rerank-gpu:143`), an OOM guard for long pairs.

Keep `env.PORT` equal to `containerPort`. If you change the port, also update the Service port and every consumer's `EMBEDDER_BASE_URL` / `RERANKER_BASE_URL`.

### CPU lane and mixed lanes

The chart-wide `lane` switch (`gpu` default, `cpu`) selects the Docker Hub `-cpu:1.2.1` repositories for both workloads, removes `nvidia.com/gpu` from limits, and omits `runtimeClassName`; no GPU or NVIDIA runtime is needed. The CPU images serve the same model repositories as the GPU lane, and clients must cap embedder batches at 4. Set `embed.lane` or `rerank.lane` only to override one workload.

Both workloads on CPU:

```yaml
# values-cpu.yaml
lane: cpu
rerank:
  env:
    MAX_BATCH_TOKENS: "4096"  # as in docker/docker-compose.cpu.yml: about 2 GiB of memory instead of 3.7 GiB
```

Mixed deployment (embedder on GPU, reranker on CPU; the reverse works with `embed.lane: cpu`):

```yaml
# values-mixed.yaml
lane: gpu
rerank:
  lane: cpu
```

Install or upgrade with a lane file (use the same `-f` file on upgrade):

```bash
helm install pattern-tei . --namespace ai -f values-cpu.yaml
# or
helm upgrade pattern-tei . --namespace ai -f values-cpu.yaml
```

The chart-wide switch also works directly from the command line:

```bash
# Both workloads on CPU
helm install pattern-tei . --namespace ai --set lane=cpu

# Mixed: embedder on GPU, reranker on CPU
helm install pattern-tei . --namespace ai --set rerank.lane=cpu
```

Rendered lane behavior:

- `lane: gpu` -> `docker.io/olkowa/pattern-tei-<service>-gpu:1.2.1`, `nvidia.com/gpu: <gpuCount>` in `limits`, and `runtimeClassName` (`nvidia` by default).
- `lane: cpu` -> `docker.io/olkowa/pattern-tei-<service>-cpu:1.2.1`, no `nvidia.com/gpu`, and no `runtimeClassName`.

## Troubleshooting

- **Pods remain `Pending`** — with `lane: gpu`, no allocatable `nvidia.com/gpu` on a schedulable node. Check `kubectl -n ai describe pod -l app.kubernetes.io/instance=pattern-tei`; switch to the CPU lane (`--set lane=cpu` for both, or `--set embed.lane=cpu` / `--set rerank.lane=cpu` for one; this removes the GPU limit) or free a GPU. Both GPU pods need a GPU allocation (two GPUs total, or GPU sharing configured in the cluster); see [CPU lane](#cpu-lane-and-mixed-lanes).
- **GPU container exits or CUDA is unavailable** — `lane: gpu` renders `runtimeClassName: nvidia` by default, and the GPU image entrypoint requires `nvidia-smi` inside the container. If the cluster does not have the `nvidia` RuntimeClass, use `lane: cpu` or set that workload's `runtimeClassName` to the cluster's GPU RuntimeClass; set `runtimeClassName: ""` only when the GPU runtime is the cluster default.
- **Render error about lane** — valid values for the chart-wide `lane` (and the `embed.lane` / `rerank.lane` overrides) are `gpu` and `cpu`; any other value fails the render.
- **Render error about namespace** — re-run Helm with `--namespace ai`; the chart rejects any other namespace.
- **Slow first start** — model loading happens at container startup; the startup probes allow roughly 270 s for the embedder and 210 s for the reranker.
- **Long inference batches** — readiness (`/health`, 60 s timeout) waits for the queued health check, and liveness checks only the TCP listener, so a long batch does not remove the endpoint or restart the pod. Keep this in mind when overriding probes.
- **Connection refused from another pod** — confirm the caller uses the correct namespace or FQDN (`<service>.ai.svc.cluster.local:8080`) and that the target Service has ready endpoints: `kubectl -n ai get endpoints pattern-tei-embed pattern-tei-rerank`.

## Chart files

```text
pattern-tei-infra/
├── Chart.yaml
├── README.md
├── values.yaml
└── templates/
    ├── _helpers.tpl
    ├── deployment-embed.yaml
    ├── deployment-rerank.yaml
    ├── service-embed.yaml
    └── service-rerank.yaml
```
