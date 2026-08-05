output "state_backend" {
  description = "Non-secret values required to configure the Azure Blob Terraform backend."
  value = {
    resource_group_name  = azurerm_resource_group.platform.name
    storage_account_name = azurerm_storage_account.state.name
    container_name       = azurerm_storage_container.state.name
  }
}

output "github_actions_identity" {
  description = "Non-secret identifiers to configure GitHub environment variables."
  value = {
    client_id       = azurerm_user_assigned_identity.github.client_id
    principal_id    = azurerm_user_assigned_identity.github.principal_id
    tenant_id       = azurerm_user_assigned_identity.github.tenant_id
    subscription_id = data.azurerm_subscription.current.subscription_id
  }
}

output "environment_resource_groups" {
  description = "Resource groups consumed by the independent environment stacks."
  value = {
    dev  = azurerm_resource_group.dev.name
    prod = azurerm_resource_group.prod.name
  }
}