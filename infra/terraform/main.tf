# Azure resources for the Qwen chat stack on Kubernetes:
#   (images live in GitHub Container Registry, ghcr.io, built by .github/workflows/release.yml)
#   - AKS cluster: a system node pool + an inference node pool for vLLM,
#     either CPU (accelerator = "cpu", default) or GPU (accelerator = "gpu", NVIDIA T4)
#   - NVIDIA device plugin (GPU only), so pods can request nvidia.com/gpu
#   - Argo CD, which deploys the Helm chart in charts/qwen-chat from Git

resource "random_string" "suffix" {
  length  = 6
  upper   = false
  special = false
}

locals {
  name = "${var.prefix}-vllm"
}

resource "azurerm_resource_group" "rg" {
  name     = "${local.name}-rg"
  location = var.location
  tags     = var.tags
}

# ---------- AKS cluster ----------
resource "azurerm_kubernetes_cluster" "aks" {
  name                = "${local.name}-aks"
  resource_group_name = azurerm_resource_group.rg.name
  location            = azurerm_resource_group.rg.location
  dns_prefix          = "${local.name}-${random_string.suffix.result}"
  kubernetes_version  = var.kubernetes_version
  # AKS puts node VMs, disks and the load balancer in its own group; give it a clear name.
  node_resource_group = "${local.name}-nodes-rg"

  default_node_pool {
    name            = "system"
    vm_size         = var.system_vm_size
    node_count      = 1
    os_disk_size_gb = 64

    upgrade_settings {
      max_surge                     = "10%"
      drain_timeout_in_minutes      = 0
      node_soak_duration_in_minutes = 0
    }
  }

  identity {
    type = "SystemAssigned"
  }

  role_based_access_control_enabled = true

  # Only your IP can talk to the Kubernetes API.
  api_server_access_profile {
    authorized_ip_ranges = ["${var.allowed_ip}/32"]
  }

  network_profile {
    network_plugin      = "azure"
    network_plugin_mode = "overlay"
    network_policy      = "calico" # enforces the chart's NetworkPolicy
    load_balancer_sku   = "standard"
  }

  tags = var.tags
}

# CPU inference node for vLLM (accelerator = "cpu"). Only pods that tolerate the taint run here.
resource "azurerm_kubernetes_cluster_node_pool" "cpu_inference" {
  count                 = var.accelerator == "cpu" ? 1 : 0
  name                  = "inference"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.aks.id
  vm_size               = var.cpu_inference_vm_size
  node_count            = 1
  os_disk_size_gb       = 64

  node_labels = {
    inference = "cpu"
  }
  node_taints = ["inference=cpu:NoSchedule"]

  # Azure's defaults, stated explicitly so later plans don't show them as changes.
  upgrade_settings {
    max_surge                     = "10%"
    drain_timeout_in_minutes      = 0
    node_soak_duration_in_minutes = 0
  }

  tags = var.tags
}

# GPU nodes (accelerator = "gpu"). AKS installs the NVIDIA driver; only pods that tolerate the taint run here.
resource "azurerm_kubernetes_cluster_node_pool" "gpu" {
  count                 = var.accelerator == "gpu" ? 1 : 0
  name                  = "gpu"
  kubernetes_cluster_id = azurerm_kubernetes_cluster.aks.id
  vm_size               = var.gpu_vm_size
  node_count            = var.gpu_node_count
  os_disk_size_gb       = 128 # vLLM GPU image + model is ~20 GB

  node_labels = {
    accelerator = "nvidia"
  }
  node_taints = ["nvidia.com/gpu=present:NoSchedule"]

  # Azure's defaults, stated explicitly so later plans don't show them as changes.
  upgrade_settings {
    max_surge                     = "10%"
    drain_timeout_in_minutes      = 0
    node_soak_duration_in_minutes = 0
  }

  tags = var.tags
}

# ---------- In-cluster add-ons ----------
# Advertises the T4 as the `nvidia.com/gpu` resource on GPU nodes.
resource "helm_release" "nvidia_device_plugin" {
  count            = var.accelerator == "gpu" ? 1 : 0
  name             = "nvidia-device-plugin"
  repository       = "https://nvidia.github.io/k8s-device-plugin"
  chart            = "nvidia-device-plugin"
  namespace        = "nvidia-device-plugin"
  create_namespace = true

  values = [yamlencode({
    nodeSelector = { accelerator = "nvidia" }
    affinity     = null # default affinity expects GPU-feature-discovery labels that AKS doesn't add
  })]

  depends_on = [azurerm_kubernetes_cluster_node_pool.gpu]
}

resource "helm_release" "argocd" {
  name             = "argocd"
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = var.argocd_chart_version
  namespace        = "argocd"
  create_namespace = true

  # UI stays private; open it with `kubectl port-forward` (see README).
  values = [yamlencode({
    server = { service = { type = "ClusterIP" } }
  })]
}
