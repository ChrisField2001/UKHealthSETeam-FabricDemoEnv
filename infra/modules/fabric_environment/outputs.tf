output "capacity_arm_id" {
  description = "Azure Resource Manager ID of the Fabric capacity."
  value       = azurerm_fabric_capacity.this.id
}

output "capacity_fabric_id" {
  description = "Fabric GUID of the capacity used by Fabric APIs."
  value       = data.fabric_capacity.this.id
}

output "capacity_name" {
  description = "Name of the Fabric capacity."
  value       = azurerm_fabric_capacity.this.name
}

output "workspace_id" {
  description = "Fabric workspace ID."
  value       = fabric_workspace.this.id
}

output "workspace_identity_application_id" {
  description = "Application ID of the system-assigned Fabric workspace identity."
  value       = fabric_workspace.this.identity.application_id
}

output "workspace_identity_service_principal_id" {
  description = "Service-principal object ID of the Fabric workspace identity."
  value       = fabric_workspace.this.identity.service_principal_id
}

output "workspace_onelake_endpoints" {
  description = "OneLake Blob and DFS endpoints for the workspace."
  value       = fabric_workspace.this.onelake_endpoints
}