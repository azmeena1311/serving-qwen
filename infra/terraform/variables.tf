variable "subscription_id" {
  description = "Azure subscription ID. Leave null to use the one selected in the Azure CLI."
  type        = string
  default     = null
}

variable "prefix" {
  description = "Name prefix for all resources."
  type        = string
  default     = "qwen"
}

variable "location" {
  description = "Azure region. It must have quota for NCasT4_v3 VMs."
  type        = string
  default     = "eastus"
}

variable "allowed_ip" {
  description = "Your public IP. Only it can reach the Kubernetes API and the chat app."
  type        = string

  validation {
    condition     = can(cidrhost("${var.allowed_ip}/32", 0))
    error_message = "allowed_ip must be a single IPv4 address, e.g. 203.0.113.10."
  }
}

variable "kubernetes_version" {
  description = "AKS Kubernetes version. null = AKS default."
  type        = string
  default     = null
}

variable "system_vm_size" {
  description = "VM size for the system node pool (Argo CD, frontend). DSv4 has default quota on new pay-as-you-go subscriptions; DSv5 often has 0."
  type        = string
  default     = "Standard_D4s_v4"
}

variable "accelerator" {
  description = "Where vLLM runs: \"cpu\" (a Standard_D4s_v4 inference node, no GPU quota needed) or \"gpu\" (an NVIDIA T4 node, needs NCASv3_T4 quota). Match the chart values: values-cpu.yaml for cpu."
  type        = string
  default     = "cpu"

  validation {
    condition     = contains(["cpu", "gpu"], var.accelerator)
    error_message = "accelerator must be \"cpu\" or \"gpu\"."
  }
}

variable "cpu_inference_vm_size" {
  description = "VM size for the CPU inference node pool (accelerator = \"cpu\"). Standard_D4s_v4 = 4 vCPU, 16 GB."
  type        = string
  default     = "Standard_D4s_v4"
}

variable "gpu_vm_size" {
  description = "VM size for the GPU node pool. Standard_NC4as_T4_v3 = 1x NVIDIA T4 16 GB."
  type        = string
  default     = "Standard_NC4as_T4_v3"
}

variable "gpu_node_count" {
  description = "Number of GPU nodes when accelerator = \"gpu\". Set to 0 to stop paying for the GPU while keeping the cluster."
  type        = number
  default     = 1
}

variable "argocd_chart_version" {
  description = "argo-cd Helm chart version. null = latest."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags added to every resource."
  type        = map(string)
  default = {
    project = "serving-qwen"
  }
}
