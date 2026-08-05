locals {
  environment         = "prod"
  resource_group_name = "rg-ukhealth-fabric-prod-uksouth"

  tags = {
    environment        = local.environment
    workload           = "ukhealth-fabric-demo"
    owner              = var.owner
    costCenter         = var.cost_center
    dataClassification = "synthetic"
    managedBy          = "terraform"
  }
}

module "fabric_environment" {
  source = "../../modules/fabric_environment"

  environment                        = local.environment
  location                           = "uksouth"
  resource_group_name                = local.resource_group_name
  resource_suffix                    = var.resource_suffix
  capacity_sku                       = var.capacity_sku
  additional_capacity_administrators = var.additional_capacity_administrators
  workspace_name                     = "UK Health Fabric Demo - Prod"
  workspace_description              = "Synthetic-data production release workspace managed by Terraform."
  workspace_role_assignments         = var.workspace_role_assignments
  tags                               = local.tags
}