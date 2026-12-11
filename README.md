# Qwen chat on vLLM

A Qwen model (`Qwen/Qwen2.5-1.5B-Instruct`) served by [vLLM](https://docs.vllm.ai) through its
OpenAI-compatible API, with a small Streamlit chat frontend, running on Azure Kubernetes Service (AKS)
with a GPU node.

There are two repos:

| Repo | Holds |
|---|---|
| **serving-qwen** (this one) | Application code, the two Docker images, Terraform for AKS, CI and release workflows |
| [**serving-qwen-deployments**](https://github.com/azmeena1311/serving-qwen-deployments) | What runs in the cluster: the Argo CD Application, the Helm chart and image tags, in the folder `serving-qwen/` |

```
 serving-qwen ── CI (lint, tests, scans) ── Release: build + push to ghcr.io
                                                 │ commits the new image tag
                                                 ▼
 serving-qwen-deployments/serving-qwen ◄── Argo CD (in AKS) watches it ──► namespace qwen-chat
                                              ├─ qwen-chat-vllm      :8000  GPU node (T4), internal only
                                              └─ qwen-chat-frontend  :80    LoadBalancer, your IP only
```

## Layout

```
frontend/                 image qwen-frontend: Streamlit UI (talks to VLLM_BASE_URL)
  app.py, Dockerfile, requirements*.txt, tests/
vllm-server/Dockerfile    image qwen-vllm-gpu: vLLM (NVIDIA GPU, vllm/vllm-openai) with the model baked in
infra/terraform/          AKS (system + T4 GPU pool), NVIDIA device plugin, Argo CD
infra/deploy.sh           terraform apply + register the Argo CD Application from the deployments repo
infra/destroy.sh          delete all Azure resources
.github/workflows/        ci.yml (checks), release.yml (images to GHCR, tag into the deployments repo)
```

Both images run as a non-root user (uid 10001). vLLM is the OpenAI-compatible server, and the frontend
only needs its URL. vLLM runs only on the AKS GPU node; there is no local vLLM setup.

## Work on the frontend locally

Run the tests (they use a fake vLLM server, no GPU needed):

```bash
python3 -m venv .venv && .venv/bin/pip install -r frontend/requirements-dev.txt
```
```bash
.venv/bin/pytest && .venv/bin/ruff check . && .venv/bin/ruff format --check .
```

To try the UI against the real model, port-forward vLLM from AKS (see "Deploy to AKS") and run:

```bash
VLLM_BASE_URL=http://localhost:8000/v1 .venv/bin/streamlit run frontend/app.py
```

## CI and releases (GitHub Actions)

**`ci.yml`** runs on every push and pull request:

| Job | Checks |
|---|---|
| Python | `ruff check`, `ruff format --check`, `pytest` (frontend against a fake vLLM server) |
| Dockerfiles | hadolint, `docker buildx build --check`, build and health-check the frontend image |
| ShellCheck | `infra/*.sh` |
| Terraform | `fmt -check`, `validate`, tflint (with the azurerm ruleset) |
| Security | Trivy misconfiguration scan (HIGH/CRITICAL fail the build) |
| Workflows | actionlint |

The chart and Argo CD Application are checked by the deployments repo's own CI.

**`release.yml`** runs after CI passes on `main`, or when you start it manually:
1. Builds `qwen-frontend` and `qwen-vllm-gpu` for linux/amd64.
2. Pushes them to `ghcr.io/azmeena1311/` with the commit's short SHA and `latest` as tags.
3. Commits the new tag to `serving-qwen/values-aks.yaml` in the deployments repo.

Argo CD picks up that commit and rolls out the new images.

Step 3 needs a repo secret, because the workflow's built-in `GITHUB_TOKEN` can't push to another repo:
- Create a fine-grained token with **Contents: Read and write** on `azmeena1311/serving-qwen-deployments` only.
- Add it in this repo under *Settings → Secrets and variables → Actions* as `DEPLOYMENTS_REPO_TOKEN`.

Without it, the images are still pushed, and the workflow shows a warning instead of updating the tag.

GHCR packages start out private. Either make both packages public (on GitHub, under *Packages → package settings*),
or give the cluster a pull secret: set `GHCR_USERNAME` and `GHCR_TOKEN` (a token with `read:packages`)
when you run `deploy.sh`.

## Deploy to AKS

Terraform (`infra/terraform/`) creates:
- a resource group
- an AKS cluster with RBAC and Calico network policy, whose Kubernetes API only your IP can reach
- a system node pool and a GPU node pool (`Standard_NC4as_T4_v3`, one NVIDIA T4 with 16 GB). The GPU nodes are labelled `accelerator=nvidia` and carry the taint `nvidia.com/gpu=present:NoSchedule`, so only GPU workloads run there.
- the NVIDIA device plugin, so pods can request `nvidia.com/gpu`
- Argo CD

The chart in the deployments repo then deploys:
- vLLM on the GPU node
- the frontend behind a LoadBalancer that only accepts your IP
- a NetworkPolicy so only the frontend can call vLLM
- pod security settings on both: non-root, read-only root filesystem, all Linux capabilities dropped, the default seccomp profile

### Steps

1. Install the tools, then sign in to Azure:
   ```bash
   brew install azure-cli terraform kubectl helm
   ```
   ```bash
   az login
   ```
2. **GPU quota:** in the Azure portal, go to *Quotas → Compute*, find **Standard NCASv3_T4 Family vCPUs**
   in your region (default `eastus`), and request at least 4. New subscriptions usually have 0.
3. Clone the deployments repo next to this one, if you haven't already:
   ```bash
   git clone https://github.com/azmeena1311/serving-qwen-deployments.git ../serving-qwen-deployments
   ```
4. Give Argo CD read access to the deployments repo, which is private. Create a fine-grained token with
   *Contents: read* on `azmeena1311/serving-qwen-deployments`, and export it as `GIT_TOKEN`
   (with `GIT_USERNAME=azmeena1311`) before the next step.
5. Deploy. This takes about 20 minutes: about 15 for AKS, then the model load.
   ```bash
   ./infra/deploy.sh
   ```
   It shows you the Terraform plan to approve, connects `kubectl`, applies
   `serving-qwen/application.yaml` from the deployments repo, limits the chat app to your IP, and prints
   the chat URL. Use `deploy.sh` rather than applying the Application by hand: without that IP limit,
   the chat app's load balancer is open to anyone.
6. Look around:
   ```bash
   kubectl -n qwen-chat get pods -w
   ```
   ```bash
   kubectl -n argocd port-forward svc/argocd-server 8080:443
   ```
   The Argo CD UI is then at https://localhost:8080. The user is `admin`, and the password is printed by `deploy.sh`.
7. Call the vLLM API:
   ```bash
   kubectl -n qwen-chat port-forward svc/qwen-chat-vllm 8000:8000
   ```
   Then use `http://localhost:8000/v1`.

**Day to day:**
- Code changes: push to `main` here. CI, then Release, update the image tag in the deployments repo, and Argo CD rolls it out.
- Settings changes (replicas, GPU memory, context length and so on): edit the deployments repo and push. Argo CD applies it within about 3 minutes.

**Costs:** the T4 node is roughly $0.5 an hour, plus the system node.
- To keep the cluster with no GPU node, set `gpu_node_count = 0` in `infra/terraform/terraform.tfvars` (copy `terraform.tfvars.example`) and run `terraform -chdir=infra/terraform apply`.
- To delete everything:
  ```bash
  ./infra/destroy.sh
  ```

**GPU driver:** the latest vLLM images use CUDA 13 and need NVIDIA driver 580 or newer on the node.
If the AKS GPU node has an older driver, build with `--build-arg VLLM_IMAGE=vllm/vllm-openai:v0.32.0`
(CUDA 12.9) in `release.yml`.

Bigger models on a 16 GB T4: `Qwen/Qwen2.5-3B-Instruct` fits, and `Qwen/Qwen2.5-7B-Instruct-AWQ` fits
(a quantized version, smaller in memory). Change `MODEL` in `vllm-server/Dockerfile` and push.
