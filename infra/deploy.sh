#!/usr/bin/env bash
# Provision Azure (AKS + CPU or GPU inference pool + Argo CD) with Terraform, then register the Argo CD Application
# from azmeena1311/deployments (folder serving-qwen/). That Application deploys this repo's
# charts/qwen-chat. Images come from GHCR, built by .github/workflows/release.yml, which also
# writes their tag into charts/qwen-chat/values.yaml.
#
#   1. terraform apply   -> resource groups, AKS (system pool + CPU or T4 GPU inference pool), Argo CD
#   2. kubectl           -> optional pull secret for private GHCR images, optional Git credentials
#   3. kubectl apply     -> serving-qwen/application.yaml from the deployments repo; Argo CD syncs it,
#                           then your IP is added as the only source allowed to reach the chat app
#
# Needs: terraform, az (logged in), kubectl, a local clone of the deployments repo, and one
# successful Release run (so charts/qwen-chat/values.yaml names images that exist).
#   DEPLOYMENTS_DIR  default: ../deployments (next to this repo)
#   GIT_USERNAME / GIT_TOKEN     token with read access to this repo (private), where the chart is
#   GHCR_USERNAME / GHCR_TOKEN   private packages only: token with read:packages
# Costs money while it exists (2 x D4s_v4 ~ $0.4/hour on CPU; a T4 GPU node adds ~ $0.5/hour). Remove with ./infra/destroy.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="$ROOT/infra/terraform"
NAMESPACE="qwen-chat"
DEPLOYMENTS_DIR="${DEPLOYMENTS_DIR:-$ROOT/../deployments}"
APP_FILE="$DEPLOYMENTS_DIR/serving-qwen/application.yaml"

for cmd in terraform az kubectl; do
  command -v "$cmd" >/dev/null || { echo "Missing '$cmd'. See README (Deploy to AKS)."; exit 1; }
done
az account show -o none 2>/dev/null || { echo "Run 'az login' first."; exit 1; }

[ -f "$APP_FILE" ] || {
  echo "Missing $APP_FILE"
  echo "Clone the deployments repo next to this one:"
  echo "  git clone https://github.com/azmeena1311/deployments.git \"$ROOT/../deployments\""
  echo "or set DEPLOYMENTS_DIR to your clone."
  exit 1
}
git -C "$DEPLOYMENTS_DIR" pull -q --ff-only || echo "    (could not update the deployments clone; using it as is)"
GIT_REPO_URL="$(sed -n 's/^ *repoURL: *//p' "$APP_FILE")"
GIT_REVISION="$(sed -n 's/^ *targetRevision: *//p' "$APP_FILE")"

# Argo CD needs read access to the (private) repo with the chart. Ask for the token if it isn't
# exported; it is read without echo and only stored in the cluster as Argo CD repo credentials.
if [ -z "${GIT_TOKEN:-}" ] && [ -t 0 ]; then
  echo "Argo CD needs a GitHub token to read $GIT_REPO_URL"
  echo "(fine-grained, Contents: read on that repo; press Enter to skip if the repo is public)."
  read -rsp "GitHub token: " GIT_TOKEN; echo
fi
if [ -n "${GIT_TOKEN:-}" ] && [ -z "${GIT_USERNAME:-}" ]; then
  GIT_USERNAME="$(printf '%s' "$GIT_REPO_URL" | sed -E 's#https://github.com/([^/]+)/.*#\1#')"
fi

echo "==> Subscription: $(az account show --query name -o tsv)"
echo "==> Git source:   $GIT_REPO_URL @ $GIT_REVISION"

TF_VARS=()
if ! grep -qs '^allowed_ip' "$TF_DIR/terraform.tfvars"; then
  TF_VARS+=(-var "allowed_ip=${ALLOWED_IP:-$(curl -fsS https://api.ipify.org)}")
fi

echo "==> [1/3] Terraform (review the plan, then type 'yes'; AKS takes ~10-15 min)"
terraform -chdir="$TF_DIR" init -input=false -upgrade >/dev/null
terraform -chdir="$TF_DIR" apply ${TF_VARS[@]+"${TF_VARS[@]}"}

out() { terraform -chdir="$TF_DIR" output -raw "$1"; }
ALLOWED_IP="$(out allowed_ip)"
ACCELERATOR="$(out accelerator)"

# The Argo CD Application must match the node pool Terraform created.
if [ "$ACCELERATOR" = cpu ] && ! grep -q 'values-cpu.yaml' "$APP_FILE"; then
  echo "accelerator = cpu, but $APP_FILE doesn't list values-cpu.yaml: vLLM would wait for a GPU node."
  exit 1
fi
if [ "$ACCELERATOR" = gpu ] && grep -q 'values-cpu.yaml' "$APP_FILE"; then
  echo "accelerator = gpu, but $APP_FILE lists values-cpu.yaml: remove it to run vLLM on the GPU."
  exit 1
fi

echo "==> [2/3] Connecting kubectl to AKS"
eval "$(out get_credentials_command)"
kubectl get nodes -o wide

kubectl create namespace "$NAMESPACE" --dry-run=client -o yaml | kubectl apply -f -
if [ -n "${GHCR_TOKEN:-}" ]; then
  echo "    Creating GHCR pull secret 'ghcr-pull' (private packages)"
  kubectl -n "$NAMESPACE" create secret docker-registry ghcr-pull \
    --docker-server=ghcr.io \
    --docker-username="${GHCR_USERNAME:?set GHCR_USERNAME to your GitHub username}" \
    --docker-password="$GHCR_TOKEN" \
    --dry-run=client -o yaml | kubectl apply -f -
fi

if [ -n "${GIT_TOKEN:-}" ]; then
  echo "    Giving Argo CD read access to $GIT_REPO_URL"
  kubectl -n argocd apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: qwen-chat-repo
  labels:
    argocd.argoproj.io/secret-type: repository
stringData:
  type: git
  url: $GIT_REPO_URL
  username: ${GIT_USERNAME:-git}
  password: $GIT_TOKEN
EOF
fi

echo "==> [3/3] Creating the Argo CD Application"
kubectl apply -f "$APP_FILE"
# Only your IP may reach the chat app's load balancer (kept out of Git on purpose).
kubectl -n argocd patch application qwen-chat --type merge -p \
  "{\"spec\":{\"source\":{\"helm\":{\"parameters\":[{\"name\":\"frontend.service.loadBalancerSourceRanges[0]\",\"value\":\"$ALLOWED_IP/32\"}]}}}}"

MON_DIR="$DEPLOYMENTS_DIR/monitoring"
if [ -d "$MON_DIR" ]; then
  echo "==> Monitoring: Prometheus, Grafana, Loki, Alloy (from $MON_DIR)"
  kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
  # Grafana's admin login: a random password, created once and never stored in Git.
  if ! kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1; then
    kubectl -n monitoring create secret generic grafana-admin \
      --from-literal=admin-user=admin \
      --from-literal=admin-password="$(openssl rand -base64 24)" >/dev/null
  fi
  kubectl apply -f "$MON_DIR"
fi

echo "    Waiting for the chat app's public IP (vLLM may still be loading the model)..."
LB_IP=""
for _ in $(seq 1 60); do
  LB_IP="$(kubectl -n "$NAMESPACE" get svc qwen-chat-frontend -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)"
  [ -n "$LB_IP" ] && break
  sleep 10
done

echo ""
echo "Done."
echo "  Chat app:    http://${LB_IP:-<pending: kubectl -n $NAMESPACE get svc qwen-chat-frontend>}"
echo "  Pods:        kubectl -n $NAMESPACE get pods -w"
echo "  Argo CD UI:  kubectl -n argocd port-forward svc/argocd-server 8080:443   -> https://localhost:8080"
echo "               user admin, password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d"
echo "  Grafana:     kubectl -n monitoring port-forward svc/kube-prometheus-stack-grafana 3000:80   -> http://localhost:3000"
echo "               user admin, password: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d"
echo "  vLLM runs on: $ACCELERATOR"
echo "  Delete all:  ./infra/destroy.sh"
