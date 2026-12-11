output "resource_group" {
  value = azurerm_resource_group.rg.name
}

output "node_resource_group" {
  value = azurerm_kubernetes_cluster.aks.node_resource_group
}

output "aks_name" {
  value = azurerm_kubernetes_cluster.aks.name
}

output "accelerator" {
  value = var.accelerator
}

output "allowed_ip" {
  value = var.allowed_ip
}

output "get_credentials_command" {
  value = "az aks get-credentials -g ${azurerm_resource_group.rg.name} -n ${azurerm_kubernetes_cluster.aks.name} --overwrite-existing"
}
