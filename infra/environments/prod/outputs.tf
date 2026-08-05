output "capacity_name" {
  description = "Production Fabric capacity name."
  value       = module.fabric_environment.capacity_name
}

output "workspace_id" {
  description = "Production Fabric workspace ID."
  value       = module.fabric_environment.workspace_id
}

output "workspace_identity_service_principal_id" {
  description = "Production workspace identity service-principal object ID."
  value       = module.fabric_environment.workspace_identity_service_principal_id
}

output "workspace_onelake_endpoints" {
  description = "Production workspace OneLake endpoints."
  value       = module.fabric_environment.workspace_onelake_endpoints
}