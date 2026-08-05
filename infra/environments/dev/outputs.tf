output "capacity_name" {
  description = "Development Fabric capacity name."
  value       = module.fabric_environment.capacity_name
}

output "workspace_id" {
  description = "Development Fabric workspace ID."
  value       = module.fabric_environment.workspace_id
}

output "workspace_identity_service_principal_id" {
  description = "Development workspace identity service-principal object ID."
  value       = module.fabric_environment.workspace_identity_service_principal_id
}

output "workspace_onelake_endpoints" {
  description = "Development workspace OneLake endpoints."
  value       = module.fabric_environment.workspace_onelake_endpoints
}