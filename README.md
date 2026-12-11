# serving-qwen

A Qwen model (`Qwen/Qwen2.5-0.5B-Instruct`) served by [vLLM](https://docs.vllm.ai) through its
OpenAI-compatible API, with a small Streamlit chat frontend. It runs on Azure Kubernetes Service (AKS)
and is deployed by Argo CD.

vLLM can run on a **CPU** node (the default; no GPU quota needed) or an **NVIDIA T4 GPU** node. One
Terraform variable and one Argo CD values file switch between them.

## How it fits together

Two repos:

| Repo | Holds |
|---|---|
| **serving-qwen** (this one) | Code, the Docker images, the Helm chart (including image tags), Terraform for AKS, CI and release workflows |
| [**deployments**](https://github.com/azmeena1311/deployments) | Argo CD manifests only, one folder per project. This project's is [`serving-qwen/application.yaml`](https://github.com/azmeena1311/deployments/blob/main/serving-qwen/application.yaml) |

```
 push to main
   │
   ▼
 CI ──► Release ──► ghcr.io/azmeena1311/qwen-frontend:<sha>, qwen-vllm-cpu:<sha>, qwen-vllm-gpu:<sha>
                └─► commits <sha> to charts/qwen-chat/values.yaml
                                 │
                                 ▼
 Argo CD in AKS (configured by deployments/serving-qwen/application.yaml)
   syncs charts/qwen-chat ──► namespace qwen-chat
                                ├─ qwen-chat-vllm      vLLM on the inference node (CPU or GPU), :8000, cluster-internal
                                └─ qwen-chat-frontend  Streamlit on the system node, LoadBalancer :80, your IP only
```

## Repo layout

```
frontend/                 image qwen-frontend: Streamlit UI, talks to VLLM_BASE_URL
  app.py, Dockerfile, requirements.txt, requirements-dev.txt, tests/
vllm-server/
  Dockerfile.cpu          image qwen-vllm-cpu: vllm/vllm-openai-cpu (x86_64) with the model baked in
  Dockerfile.gpu          image qwen-vllm-gpu: vllm/vllm-openai (CUDA) with the model baked in
charts/qwen-chat/         Helm chart for both components
  values.yaml             GPU defaults and image tags (tags are written by the Release workflow)
  values-cpu.yaml         overrides to run vLLM on the CPU inference node
  templates/              vllm.yaml, frontend.yaml, networkpolicy.yaml, NOTES.txt
infra/terraform/          AKS (system pool + CPU or GPU inference pool), Argo CD, NVIDIA device plugin (GPU)
infra/deploy.sh           terraform apply, then register the Argo CD Application
infra/destroy.sh          delete all Azure resources
.github/workflows/        ci.yml (checks), release.yml (build, push, bump chart tag)
```

## Components

- **vLLM** (`vllm-server/`):
  - Both images bake the model in at build time, so the pod starts without internet access.
  - Both serve the OpenAI API on port 8000 as model `qwen`.
  - **CPU** (`Dockerfile.cpu`): `bfloat16`, a 2 GiB KV cache in RAM. Allows 3 CPUs and 4 to 8 GiB of memory on a `Standard_D4s_v4` node.
  - **GPU** (`Dockerfile.gpu`): `float16`, because the T4 has no `bfloat16`. One GPU per pod.
  - Both have health checks on `/health` (up to 15 minutes allowed for start-up), a `/dev/shm` volume, and a Recreate rollout.
- **Frontend** (`frontend/app.py`):
  - a Streamlit chat page with streaming replies, a model picker, the system prompt, temperature and reply length
  - talks to `VLLM_BASE_URL`, which the chart sets to `http://qwen-chat-vllm:8000/v1`
- **Security:**
  - all images run as uid 10001
  - pods run non-root with a read-only root filesystem, all Linux capabilities dropped, and the default seccomp profile
  - a NetworkPolicy lets only the frontend call vLLM
  - the Kubernetes API and the chat app accept only your IP

## Develop the frontend

The tests run the app against a fake vLLM server, so no model is needed:

```bash
python3 -m venv .venv && .venv/bin/pip install -r frontend/requirements-dev.txt
```
```bash
.venv/bin/pytest && .venv/bin/ruff check . && .venv/bin/ruff format --check .
```

To try the UI against the real model, port-forward vLLM from AKS (step 7 below), then:

```bash
VLLM_BASE_URL=http://localhost:8000/v1 .venv/bin/streamlit run frontend/app.py
```

## CI and releases

**`ci.yml`** runs on every pull request, and on every push to `main` except pushes that only change Markdown files:

| Job | Checks |
|---|---|
| Python | `ruff check`, `ruff format --check`, `pytest` |
| Dockerfiles | hadolint and `docker buildx build --check` on all three Dockerfiles; build and health-check the frontend image |
| ShellCheck | `infra/*.sh` |
| Terraform | `fmt -check`, `validate`, tflint (with the azurerm ruleset) |
| Kubernetes | `helm lint --strict` and kubeconform, with the GPU defaults and with `values-cpu.yaml` |
| Security | Trivy misconfiguration scan; HIGH or CRITICAL findings fail the build |
| Workflows | actionlint |

The Argo CD Application is validated by the deployments repo's own CI.

**`release.yml`** runs after CI passes on `main`, or when you start it manually (*Actions → Release → Run workflow*):
1. Builds `qwen-frontend`, `qwen-vllm-cpu` and `qwen-vllm-gpu` for linux/amd64. The GPU image's CUDA base is about 10 GB compressed, so that job first frees disk space on the runner and builds with the default Docker builder.
2. Pushes all three to `ghcr.io/azmeena1311/`, tagged with the commit's short SHA and `latest`.
3. Commits that SHA to `charts/qwen-chat/values.yaml`, as "Deploy images `<sha>` [skip ci]". `values-cpu.yaml` only swaps the vLLM repository to `qwen-vllm-cpu`, so both modes use the same tag.

Argo CD sees that commit and rolls out the new images.

## Deploy to AKS

### What gets created

Everything goes into one Azure subscription, set as `subscription_id` in `infra/terraform/terraform.tfvars`
(git-ignored; copy `terraform.tfvars.example`). For the GPU option, the subscription must be
**pay-as-you-go**, because free-trial subscriptions can't run GPU VMs.

Terraform (`infra/terraform/`) creates two resource groups:
- **`qwen-vllm-rg`**, which holds the project resources: the AKS cluster, its node pools and, through the cluster, Argo CD
- **`qwen-vllm-nodes-rg`**, which AKS manages itself: node VMs, disks, the load balancer and the public IP

`./infra/destroy.sh` removes both. Terraform also creates:
- an AKS cluster with RBAC and Calico network policy, whose Kubernetes API only your IP can reach
- a **system node pool** (`Standard_D4s_v4`) for Argo CD and the frontend
- an **inference node pool** for vLLM, depending on `accelerator`:
  - `cpu` (default): one `Standard_D4s_v4`, labelled `inference=cpu`, with the taint `inference=cpu:NoSchedule`
  - `gpu`: one `Standard_NC4as_T4_v3` (NVIDIA T4, 16 GB), labelled `accelerator=nvidia`, with the taint `nvidia.com/gpu=present:NoSchedule`. Also installs the NVIDIA device plugin.
- Argo CD, with its UI kept private

Main Terraform variables (in `infra/terraform/terraform.tfvars`):

| Variable | Default | |
|---|---|---|
| `subscription_id` | (none) | the subscription to deploy into |
| `allowed_ip` | your current public IP (filled in by `deploy.sh`) | only this IP reaches the Kubernetes API and the chat app |
| `location` | `eastus` | |
| `accelerator` | `cpu` | `cpu` or `gpu`; must match the Argo CD Application (see below) |
| `system_vm_size` | `Standard_D4s_v4` | DSv4 has quota by default on new subscriptions |
| `cpu_inference_vm_size` | `Standard_D4s_v4` | used when `accelerator = "cpu"` |
| `gpu_vm_size` / `gpu_node_count` | `Standard_NC4as_T4_v3` / `1` | used when `accelerator = "gpu"`; `gpu_node_count = 0` removes the GPU node and stops its cost |

### CPU or GPU

| | CPU (default) | GPU |
|---|---|---|
| Terraform | `accelerator = "cpu"` | `accelerator = "gpu"` |
| Argo CD Application `valueFiles` | `values.yaml` + `values-cpu.yaml` | `values.yaml` only |
| Azure quota | DSv4 vCPUs: 8 (new subscriptions have 10) | DSv4: 4, **NCASv3_T4: 4**. The automatic request can be refused on new subscriptions; then open a support ticket |
| Speed | fine for chat with the 0.5B model | much faster, and fits larger models |
| Cost (approx.) | about $0.4/h for two D4s_v4 | about $0.7/h for D4s_v4 plus T4 |

`deploy.sh` stops if the two settings don't match.

### Access you need

| For | What | How |
|---|---|---|
| Running `deploy.sh` | **Contributor** or **Owner** on the subscription | The subscription's creator is Owner already. A teammate who only manages this project needs Contributor on `qwen-vllm-rg` (`az role assignment create --assignee <email> --role Contributor --scope /subscriptions/<sub-id>/resourceGroups/qwen-vllm-rg`). For `kubectl` only, they need *Azure Kubernetes Service Cluster User Role* on the cluster. |
| Azure services | `Microsoft.ContainerService`, `Microsoft.Compute`, `Microsoft.Network` registered | Once per subscription: `az provider register -n <name>` |
| Argo CD to read the chart | nothing while the repo is public | if you make `azmeena1311/serving-qwen` private again: `GIT_USERNAME` + `GIT_TOKEN`, a fine-grained token with *Contents: read* on it |
| AKS to pull images | public packages, or `GHCR_USERNAME` + `GHCR_TOKEN` | make `qwen-frontend` and `qwen-vllm-cpu` (and `qwen-vllm-gpu`) public under *GitHub → Packages*, or use a token with `read:packages` |

### Steps

1. Install the tools, then sign in to Azure:
   ```bash
   brew install azure-cli terraform kubectl helm
   ```
   ```bash
   az login
   ```
2. Copy `infra/terraform/terraform.tfvars.example` to `terraform.tfvars`, then set `subscription_id` and `accelerator`.
3. Make sure a Release has finished (*Actions → Release*), so `charts/qwen-chat/values.yaml` points at images that exist. Then run `git pull`.
4. Clone the deployments repo next to this one, and check that its `serving-qwen/application.yaml` matches `accelerator` (see "CPU or GPU"):
   ```bash
   git clone https://github.com/azmeena1311/deployments.git ../deployments
   ```
5. Only if the repo or the packages are private, export the tokens from the table above
   (`GIT_USERNAME` + `GIT_TOKEN`, `GHCR_USERNAME` + `GHCR_TOKEN`). `deploy.sh` asks for `GIT_TOKEN` if it's
   unset; press Enter to skip it for a public repo.
6. Deploy. This takes about 20 minutes: about 15 for AKS, then the model load.
   ```bash
   ./infra/deploy.sh
   ```
   It does the following:
   - runs `terraform apply` and shows you the plan to approve
   - checks that the CPU/GPU settings match
   - connects `kubectl` to the cluster
   - creates the pull secret and the Argo CD repo credentials
   - applies `../deployments/serving-qwen/application.yaml`
   - limits the chat app to your IP
   - installs monitoring from `../deployments/monitoring` (see "Monitoring"), with a random Grafana password
   - prints the chat URL and how to open Grafana

   Use `deploy.sh` rather than `kubectl apply` on the Application by hand: without the IP limit, the chat app's load balancer is open to anyone.
7. Use it:
   ```bash
   kubectl -n qwen-chat get pods -w
   ```
   ```bash
   kubectl -n qwen-chat port-forward svc/qwen-chat-vllm 8000:8000
   ```
   With that port-forward running, the vLLM API is at `http://localhost:8000/v1`.
   ```bash
   kubectl -n argocd port-forward svc/argocd-server 8080:443
   ```
   The Argo CD UI is then at https://localhost:8080. The user is `admin`, and `deploy.sh` prints the password.

`deploy.sh` settings: `DEPLOYMENTS_DIR` (default `../deployments`) and `ALLOWED_IP` (default: your current public IP).

### Day to day

| Change | Do | Reaches the cluster |
|---|---|---|
| Code (`frontend/`, `vllm-server/`) | push to `main` | CI → Release → tag commit → Argo CD |
| Settings (replicas, `MAX_MODEL_LEN`, KV cache, resources…) | edit `charts/qwen-chat/values.yaml` (GPU) or `values-cpu.yaml` (CPU), push | Argo CD, within about 3 minutes |
| Model | change `ARG MODEL` in `vllm-server/Dockerfile.cpu` and `Dockerfile.gpu`, push | CI → Release → Argo CD |
| CPU to GPU | set `accelerator = "gpu"`, remove `values-cpu.yaml` from the Application, push the deployments repo, run `./infra/deploy.sh` | when `deploy.sh` runs |
| Branch, namespace or sync policy | edit `serving-qwen/application.yaml` in the deployments repo, push, then run `./infra/deploy.sh` again | when `deploy.sh` applies it |

Argo CD has prune and self-heal turned on. Anything you change in the cluster by hand is reverted to what Git says.

Bigger models: `Qwen/Qwen2.5-1.5B-Instruct` still runs on CPU, just slower. On a 16 GB T4, `Qwen/Qwen2.5-3B-Instruct`
fits, and so does `Qwen/Qwen2.5-7B-Instruct-AWQ` (a quantized version, smaller in memory).

### Monitoring

Prometheus, Grafana and Loki run in the `monitoring` namespace. They're defined as three Argo CD
Applications in the deployments repo (`monitoring/`), installed from the upstream Helm charts:

| Piece | What it does |
|---|---|
| Prometheus (`kube-prometheus-stack`) | Collects metrics every 15-30 s: nodes, pods, Kubernetes objects, and vLLM's `/metrics`. Kept 7 days on a 10 GiB disk |
| Loki + Alloy | Alloy reads every pod's logs and sends them to Loki, dropping vLLM's `GET /health` probe lines. Kept 7 days on a 10 GiB disk |
| Grafana | Dashboards and log search over both |

Open Grafana:
```bash
kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80
```
Then go to http://localhost:3000, user `admin`. Copy the password to your clipboard with:
```bash
kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d | pbcopy
```

Where to look:
- **Dashboards → Qwen chat → Qwen chat: vLLM**: requests running and waiting, KV cache use, tokens per
  second, end-to-end latency and time to first token (p50/p95), pod CPU and memory, and the logs of
  all `qwen-chat` pods together.
- **Dashboards → Kubernetes / Compute Resources / …**: the standard cluster, node and pod dashboards.
- **Explore → Loki**: search the logs of every pod, for example `{namespace="qwen-chat"}`,
  `{namespace="qwen-chat", component="vllm"} |= "ERROR"`, or `{namespace="argocd"}`. Logs stay after a pod is replaced.

vLLM's NetworkPolicy lets in only the frontend and, for `/metrics`, Prometheus pods in the `monitoring`
namespace (`networkPolicy.prometheusNamespace` in the chart).

### Costs and cleanup

About $0.4 an hour on CPU (two `D4s_v4`). The GPU option is about $0.7 an hour. The load balancer and the two
10 GiB monitoring disks (Prometheus, Loki) add a few dollars a month.
- With the GPU option, to keep the cluster without the GPU, set `gpu_node_count = 0` and run `terraform -chdir=infra/terraform apply`.
- To delete everything:
  ```bash
  ./infra/destroy.sh
  ```

### Troubleshooting

| Symptom | Likely cause |
|---|---|
| vLLM pod `Pending` | CPU: the inference node is missing or full (`kubectl get nodes -l inference=cpu`). GPU: check the quota, `gpu_node_count`, and that `kubectl describe node` shows `nvidia.com/gpu` |
| `ImagePullBackOff` | The GHCR packages are private and there's no `ghcr-pull` secret, or the tag in `values.yaml` was never pushed |
| Argo CD app `Unknown` / repository not accessible | `GIT_TOKEN` is missing or can't read `azmeena1311/serving-qwen`; re-run `deploy.sh` with it set |
| CPU: vLLM killed (`OOMKilled`) | Raise `resources.limits.memory` or lower `VLLM_CPU_KVCACHE_SPACE` in `values-cpu.yaml` |
| GPU: vLLM fails with a CUDA or driver error | The latest vLLM images need NVIDIA driver 580 or newer. Pin an older base: add `build-args: VLLM_IMAGE=vllm/vllm-openai:v0.32.0` (CUDA 12.9) to the `qwen-vllm-gpu` build step in `release.yml` |
| Grafana's vLLM panels are empty | Prometheus can't scrape vLLM: check *Status → Targets* in Prometheus (`kubectl -n monitoring port-forward svc/kube-prometheus-stack-prometheus 9090`) and that the vLLM NetworkPolicy has the Prometheus rule |
| Chat app shows "Can't reach vLLM" | vLLM is still loading the model: `kubectl -n qwen-chat logs deploy/qwen-chat-vllm -f` |
