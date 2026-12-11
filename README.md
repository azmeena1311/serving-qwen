# Qwen chat on vLLM

A Qwen model (`Qwen/Qwen2.5-1.5B-Instruct`) served by [vLLM](https://docs.vllm.ai) through its
OpenAI-compatible API, with a small Streamlit chat frontend. There are two Docker images, a Helm chart,
Terraform for Azure Kubernetes Service (AKS) with a GPU node, Argo CD for GitOps, and GitHub Actions for CI and releases.

```
 GitHub ── CI (lint, tests, scans) ── Release: build + push to ghcr.io, bump chart tag
   │
   └── Argo CD (in AKS) watches charts/qwen-chat ──► namespace qwen-chat
          ├─ qwen-chat-vllm      Deployment + Service :8000   GPU node (NVIDIA T4), internal only
          └─ qwen-chat-frontend  Deployment + Service :80     LoadBalancer, your IP only
```

## Layout

```
frontend/                 image qwen-frontend: Streamlit UI (talks to VLLM_BASE_URL)
  app.py, Dockerfile, requirements*.txt, tests/
vllm-server/Dockerfile    image qwen-vllm-gpu: vLLM (NVIDIA GPU, vllm/vllm-openai) with the model baked in
charts/qwen-chat/         Helm chart for both components
  values.yaml             settings for AKS (image tags written by the Release workflow)
gitops/                   Argo CD Application (repo URL + branch Argo CD deploys from)
infra/terraform/          AKS (system + T4 GPU pool), NVIDIA device plugin, Argo CD
infra/deploy.sh           terraform apply + register the Argo CD Application
infra/destroy.sh          delete all Azure resources
.github/workflows/        ci.yml (checks), release.yml (images to GHCR, chart tag bump)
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
| Kubernetes | `helm lint --strict`, kubeconform on rendered manifests and the Argo CD Application |
| Security | Trivy misconfiguration scan (HIGH/CRITICAL fail the build) |
| Workflows | actionlint |

**`release.yml`** runs after CI passes on `main`, or when you start it manually:
1. Builds `qwen-frontend` and `qwen-vllm-gpu` for linux/amd64.
2. Pushes them to `ghcr.io/<owner>/` with the commit's short SHA and `latest` as tags.
3. Commits the new repository and tag to `charts/qwen-chat/values.yaml`.

Argo CD picks up that commit and rolls out the new images.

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

The chart then deploys:
- vLLM on the GPU node, with health checks on `/health` and a shared-memory (`/dev/shm`) volume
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
3. Push this repo to GitHub and wait for the **Release** workflow to finish.
   - It pushes the images and fills in the real `ghcr.io/<owner>` in `values.yaml`. Then run `git pull`.
   - Argo CD deploys `main` of `https://github.com/azmeena1311/serving-qwen.git` (set in
     `gitops/qwen-chat-application.yaml`; change `targetRevision` there to deploy another branch).
   - The repo is private, so give Argo CD read access: set `GIT_USERNAME` and `GIT_TOKEN`
     (a fine-grained token with *Contents: read* on this repo) before deploying.
4. Deploy. This takes about 20 minutes: about 15 for AKS, then the model load.
   ```bash
   ./infra/deploy.sh
   ```
   It shows you the Terraform plan to approve, connects `kubectl`, applies the Argo CD Application,
   limits the chat app to your IP, and prints the chat URL. Use `deploy.sh` rather than applying the
   Application by hand: without that IP limit, the chat app's load balancer is open to anyone.
5. Look around:
   ```bash
   kubectl -n qwen-chat get pods -w
   ```
   ```bash
   kubectl -n argocd port-forward svc/argocd-server 8080:443
   ```
   The Argo CD UI is then at https://localhost:8080. The user is `admin`, and the password is printed by `deploy.sh`.
6. Call the vLLM API:
   ```bash
   kubectl -n qwen-chat port-forward svc/qwen-chat-vllm 8000:8000
   ```
   Then use `http://localhost:8000/v1`.

**Day to day:** push to `main`, and CI, then Release, then Argo CD roll it out. Chart-only changes, such as
`values.yaml` settings, are deployed by Argo CD within about 3 minutes.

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
