data "azurerm_client_config" "current" {}

locals {
  capacity_name = "fcukhealthfabric${var.environment}${var.resource_suffix}"
}

resource "azurerm_fabric_capacity" "this" {
  name                = local.capacity_name
  resource_group_name = var.resource_group_name
  location            = var.location

  administration_members = distinct(concat(
    [data.azurerm_client_config.current.object_id],
    var.additional_capacity_administrators
  ))

  sku {
    name = var.capacity_sku
    tier = "Fabric"
  }

  tags = var.tags
}

data "fabric_capacity" "this" {
  display_name = azurerm_fabric_capacity.this.name

  lifecycle {
    postcondition {
      condition     = self.state == "Active"
      error_message = "The Fabric capacity must be active before workspace assignment."
    }
  }
}

resource "fabric_workspace" "this" {
  display_name = var.workspace_name
  description  = var.workspace_description
  capacity_id  = data.fabric_capacity.this.id

  identity = {
    type = "SystemAssigned"
  }
}

resource "fabric_workspace_role_assignment" "groups" {
  for_each = var.workspace_role_assignments

  workspace_id = fabric_workspace.this.id
  principal = {
    id   = each.value.principal_id
    type = "Group"
  }
  role = each.value.role
}