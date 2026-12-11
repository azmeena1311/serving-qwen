# serving-qwen

A Qwen model (`Qwen/Qwen2.5-1.5B-Instruct`) served by [vLLM](https://docs.vllm.ai) through its
OpenAI-compatible API, with a small Streamlit chat frontend. It runs on Azure Kubernetes Service (AKS)
with an NVIDIA T4 GPU node and is deployed by Argo CD.

## How it fits together

Two repos:

| Repo | Holds |
|---|---|
| **serving-qwen** (this one) | Code, the two Docker images, the Helm chart (including image tags), Terraform for AKS, CI and release workflows |
| [**deployments**](https://github.com/azmeena1311/deployments) | Argo CD manifests only, one folder per project. This project's is [`serving-qwen/application.yaml`](https://github.com/azmeena1311/deployments/blob/main/serving-qwen/application.yaml) |

```
 push to main
   │
   ▼
 CI ──► Release ──► ghcr.io/azmeena1311/qwen-frontend:<sha>, qwen-vllm-gpu:<sha>
                └─► commits <sha> to charts/qwen-chat/values.yaml
                                 │
                                 ▼
 Argo CD in AKS (configured by deployments/serving-qwen/application.yaml)
   syncs charts/qwen-chat ──► namespace qwen-chat
                                ├─ qwen-chat-vllm      vLLM on the GPU node, :8000, cluster-internal
                                └─ qwen-chat-frontend  Streamlit, LoadBalancer :80, your IP only
```

## Repo layout

```
frontend/                 image qwen-frontend: Streamlit UI, talks to VLLM_BASE_URL
  app.py, Dockerfile, requirements.txt, requirements-dev.txt, tests/
vllm-server/Dockerfile    image qwen-vllm-gpu: vllm/vllm-openai (CUDA) with the model baked in
charts/qwen-chat/         Helm chart for both components
  values.yaml             settings and image tags (tags are written by the Release workflow)
  templates/              vllm.yaml, frontend.yaml, networkpolicy.yaml, NOTES.txt
infra/terraform/          AKS (system + T4 GPU pool), NVIDIA device plugin, Argo CD
infra/deploy.sh           terraform apply, then register the Argo CD Application
infra/destroy.sh          delete all Azure resources
.github/workflows/        ci.yml (checks), release.yml (build, push, bump chart tag)
```

## Components

- **vLLM** (`vllm-server/Dockerfile`):
  - built from `vllm/vllm-openai`, with the model downloaded at build time so the pod starts without internet access
  - serves the OpenAI API on port 8000 as model `qwen`, using `float16` because the T4 has no `bfloat16`
  - in the chart: one GPU per pod, a `/dev/shm` volume, health checks on `/health` (up to 15 minutes allowed for start-up), and a Recreate rollout so two pods never wait for the same GPU
- **Frontend** (`frontend/app.py`):
  - a Streamlit chat page with streaming replies, a model picker, the system prompt, temperature and reply length
  - talks to `VLLM_BASE_URL`, which the chart sets to `http://qwen-chat-vllm:8000/v1`
- **Security:**
  - both images run as uid 10001
  - pods run non-root with a read-only root filesystem, all Linux capabilities dropped, and the default seccomp profile
  - a NetworkPolicy lets only the frontend call vLLM
  - the Kubernetes API and the chat app accept only your IP

## Develop the frontend

The tests run the app against a fake vLLM server, so no GPU or model is needed:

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
| Dockerfiles | hadolint, `docker buildx build --check`, build and health-check the frontend image |
| ShellCheck | `infra/*.sh` |
| Terraform | `fmt -check`, `validate`, tflint (with the azurerm ruleset) |
| Kubernetes | `helm lint --strict`, kubeconform on the rendered chart |
| Security | Trivy misconfiguration scan; HIGH or CRITICAL findings fail the build |
| Workflows | actionlint |

The Argo CD Application is validated by the deployments repo's own CI.

**`release.yml`** runs after CI passes on `main`, or when you start it manually (*Actions → Release → Run workflow*):
1. Builds `qwen-frontend` and `qwen-vllm-gpu` for linux/amd64.
   - The GPU image is large: about 10 GB compressed for the CUDA base, plus the 3 GB model.
   - So the job first frees disk space on the runner, and builds with the default Docker builder.
2. Pushes both images to `ghcr.io/azmeena1311/`, tagged with the commit's short SHA and `latest`.
3. Commits that SHA to `charts/qwen-chat/values.yaml`, as "Deploy images `<sha>` [skip ci]".

Argo CD sees that commit and rolls out the new images.

## Deploy to AKS

### What gets created

Everything goes into one Azure subscription, set as `subscription_id` in `infra/terraform/terraform.tfvars`
(git-ignored; copy `terraform.tfvars.example`). The subscription must be **pay-as-you-go**, because free-trial
subscriptions can't run GPU VMs.

Terraform (`infra/terraform/`) creates two resource groups:
- **`qwen-vllm-rg`**, which holds the project resources: the AKS cluster, its node pools and, through the cluster, Argo CD and the device plugin
- **`qwen-vllm-nodes-rg`**, which AKS manages itself: node VMs, disks, the load balancer and the public IP

`./infra/destroy.sh` removes both. Terraform also creates:
- an AKS cluster with RBAC and Calico network policy, whose Kubernetes API only your IP can reach
- a system node pool (`Standard_D4s_v4`) for Argo CD and the frontend
- a GPU node pool (`Standard_NC4as_T4_v3`, one NVIDIA T4 with 16 GB). Its nodes are labelled `accelerator=nvidia` and carry the taint `nvidia.com/gpu=present:NoSchedule`, so only GPU workloads run there.
- the NVIDIA device plugin, so pods can request `nvidia.com/gpu`
- Argo CD, with its UI kept private

Main Terraform variables (set them in `infra/terraform/terraform.tfvars`, copied from `terraform.tfvars.example`):

| Variable | Default | |
|---|---|---|
| `allowed_ip` | your current public IP (filled in by `deploy.sh`) | only this IP reaches the Kubernetes API and the chat app |
| `location` | `eastus` | must have T4 quota |
| `gpu_vm_size` | `Standard_NC4as_T4_v3` | |
| `gpu_node_count` | `1` | `0` removes the GPU node and stops its cost |
| `system_vm_size` | `Standard_D4s_v4` | DSv4 has quota by default on new subscriptions |

### Access you need

| For | What | How |
|---|---|---|
| Running `deploy.sh` | **Contributor** or **Owner** on the subscription | The subscription's creator is Owner already. A teammate who only manages this project needs Contributor on `qwen-vllm-rg` (`az role assignment create --assignee <email> --role Contributor --scope /subscriptions/<sub-id>/resourceGroups/qwen-vllm-rg`). For `kubectl` only, they need *Azure Kubernetes Service Cluster User Role* on the cluster. |
| Azure services | `Microsoft.ContainerService`, `Microsoft.Compute`, `Microsoft.Network` registered | Once per subscription: `az provider register -n <name>` |
| Argo CD to read the chart | `GIT_USERNAME` + `GIT_TOKEN` | fine-grained token, *Contents: read* on `azmeena1311/serving-qwen` (the repo is private) |
| AKS to pull images | public packages, or `GHCR_USERNAME` + `GHCR_TOKEN` | make `qwen-frontend` and `qwen-vllm-gpu` public under *GitHub → Packages*, or use a token with `read:packages` |
| A T4 GPU | Azure quota | *Quotas → Compute → Standard NCASv3_T4 Family vCPUs*: request at least 4 in your region |

### Steps

1. Install the tools, then sign in to Azure:
   ```bash
   brew install azure-cli terraform kubectl helm
   ```
   ```bash
   az login
   ```
2. Request the GPU quota (see the table above). New subscriptions usually have 0.
3. Make sure a Release has finished (*Actions → Release*), so `charts/qwen-chat/values.yaml` points at images that exist. Then run `git pull`.
4. Clone the deployments repo next to this one:
   ```bash
   git clone https://github.com/azmeena1311/deployments.git ../deployments
   ```
5. Export the tokens from the table above:
   ```bash
   export GIT_USERNAME=azmeena1311 GIT_TOKEN=<token>
   ```
   If you keep the packages private, also export `GHCR_USERNAME` and `GHCR_TOKEN`.
6. Deploy. This takes about 20 minutes: about 15 for AKS, then the model load.
   ```bash
   ./infra/deploy.sh
   ```
   It does the following:
   - runs `terraform apply` and shows you the plan to approve
   - connects `kubectl` to the cluster
   - creates the pull secret and the Argo CD repo credentials
   - applies `../deployments/serving-qwen/application.yaml`
   - limits the chat app to your IP
   - prints the chat URL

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
| Settings (replicas, `GPU_UTIL`, `MAX_MODEL_LEN`, resources…) | edit `charts/qwen-chat/values.yaml`, push | Argo CD, within about 3 minutes |
| Model | change `MODEL` in `vllm-server/Dockerfile`, push | CI → Release → Argo CD |
| Branch, namespace or sync policy | edit `serving-qwen/application.yaml` in the deployments repo, push, then run `./infra/deploy.sh` again | when `deploy.sh` applies it |

Argo CD has prune and self-heal turned on. Anything you change in the cluster by hand is reverted to what Git says.

Bigger models on a 16 GB T4: `Qwen/Qwen2.5-3B-Instruct` fits, and `Qwen/Qwen2.5-7B-Instruct-AWQ` fits
(a quantized version, smaller in memory).

### Costs and cleanup

The T4 node costs roughly $0.5 an hour, plus the system node.
- To keep the cluster without the GPU, set `gpu_node_count = 0` and run `terraform -chdir=infra/terraform apply`.
- To delete everything:
  ```bash
  ./infra/destroy.sh
  ```

### Troubleshooting

| Symptom | Likely cause |
|---|---|
| vLLM pod `Pending` | No GPU node: check the quota, `gpu_node_count`, and that `kubectl describe node` shows `nvidia.com/gpu` |
| `ImagePullBackOff` | The GHCR packages are private and there's no `ghcr-pull` secret, or the tag in `values.yaml` was never pushed |
| Argo CD app `Unknown` / repository not accessible | `GIT_TOKEN` is missing or can't read `azmeena1311/serving-qwen`; re-run `deploy.sh` with it set |
| vLLM fails with a CUDA or driver error | The latest vLLM images need NVIDIA driver 580 or newer. Pin an older base: add `build-args: VLLM_IMAGE=vllm/vllm-openai:v0.32.0` (CUDA 12.9) to the `qwen-vllm-gpu` build step in `release.yml` |
| Chat app shows "Can't reach vLLM" | vLLM is still loading the model: `kubectl -n qwen-chat logs deploy/qwen-chat-vllm -f` |
