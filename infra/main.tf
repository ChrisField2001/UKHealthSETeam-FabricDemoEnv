data "azurerm_client_config" "current" {}
data "azurerm_subscription" "current" {}

locals {
  platform_resource_group_name = "rg-ukhealth-fabric-platform-uksouth"
  dev_resource_group_name      = "rg-ukhealth-fabric-dev-uksouth"
  prod_resource_group_name     = "rg-ukhealth-fabric-prod-uksouth"
  state_storage_account_name   = "stukhealthtfstate${var.resource_suffix}"

  common_tags = {
    workload           = "ukhealth-fabric-demo"
    owner              = var.owner
    costCenter         = var.cost_center
    dataClassification = "synthetic"
    managedBy          = "terraform"
  }
}

resource "azurerm_resource_group" "platform" {
  name     = local.platform_resource_group_name
  location = var.location
  tags     = merge(local.common_tags, { environment = "platform" })

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_resource_group" "dev" {
  name     = local.dev_resource_group_name
  location = var.location
  tags     = merge(local.common_tags, { environment = "dev" })
}

resource "azurerm_resource_group" "prod" {
  name     = local.prod_resource_group_name
  location = var.location
  tags     = merge(local.common_tags, { environment = "prod" })

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_storage_account" "state" {
  name                = local.state_storage_account_name
  resource_group_name = azurerm_resource_group.platform.name
  location            = azurerm_resource_group.platform.location

  account_tier                      = "Standard"
  account_replication_type          = "GZRS"
  account_kind                      = "StorageV2"
  min_tls_version                   = "TLS1_2"
  https_traffic_only_enabled        = true
  public_network_access_enabled     = true
  allow_nested_items_to_be_public   = false
  shared_access_key_enabled         = false
  default_to_oauth_authentication   = true
  cross_tenant_replication_enabled  = false
  infrastructure_encryption_enabled = true

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = 30
    }

    container_delete_retention_policy {
      days = 30
    }
  }

  tags = merge(local.common_tags, { environment = "platform" })

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_storage_container" "state" {
  name                  = "tfstate"
  storage_account_id    = azurerm_storage_account.state.id
  container_access_type = "private"

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_log_analytics_workspace" "platform" {
  name                = "log-ukhealth-fabric-platform-uksouth"
  resource_group_name = azurerm_resource_group.platform.name
  location            = azurerm_resource_group.platform.location

  sku                            = "PerGB2018"
  retention_in_days              = 30
  daily_quota_gb                 = 1
  local_authentication_enabled   = false
  internet_ingestion_access_type = "Enabled"
  internet_query_access_type     = "Enabled"

  tags = merge(local.common_tags, { environment = "platform" })
}

data "azurerm_monitor_diagnostic_categories" "state_blob" {
  resource_id = "${azurerm_storage_account.state.id}/blobServices/default"
}

resource "azurerm_monitor_diagnostic_setting" "state_blob" {
  name                           = "diag-terraform-state-blob"
  target_resource_id             = data.azurerm_monitor_diagnostic_categories.state_blob.resource_id
  log_analytics_workspace_id     = azurerm_log_analytics_workspace.platform.id
  log_analytics_destination_type = "Dedicated"

  dynamic "enabled_log" {
    for_each = toset(data.azurerm_monitor_diagnostic_categories.state_blob.log_category_types)

    content {
      category = enabled_log.value
    }
  }

  dynamic "enabled_metric" {
    for_each = toset(data.azurerm_monitor_diagnostic_categories.state_blob.metrics)

    content {
      category = enabled_metric.value
    }
  }
}

resource "azurerm_user_assigned_identity" "github" {
  name                = "id-ukhealth-fabric-github-uksouth"
  resource_group_name = azurerm_resource_group.platform.name
  location            = azurerm_resource_group.platform.location
  tags                = merge(local.common_tags, { environment = "platform" })
}

resource "azurerm_federated_identity_credential" "github" {
  for_each = toset(["dev", "prod"])

  name                      = "github-environment-${each.value}"
  user_assigned_identity_id = azurerm_user_assigned_identity.github.id
  audience                  = ["api://AzureADTokenExchange"]
  issuer                    = "https://token.actions.githubusercontent.com"
  subject                   = "repo:${var.github_repository}:environment:${each.value}"
}

resource "azurerm_role_definition" "fabric_capacity_operator" {
  name        = "UK Health Fabric Capacity Operator"
  scope       = data.azurerm_subscription.current.id
  description = "Manage Fabric capacity lifecycle without general Azure Contributor access."

  permissions {
    actions = [
      "Microsoft.Fabric/capacities/read",
      "Microsoft.Fabric/capacities/write",
      "Microsoft.Fabric/capacities/delete",
      "Microsoft.Fabric/capacities/suspend/action",
      "Microsoft.Fabric/capacities/resume/action",
      "Microsoft.Fabric/capacities/skus/read",
      "Microsoft.Fabric/locations/checkNameAvailability/action",
      "Microsoft.Fabric/locations/operationresults/read",
      "Microsoft.Fabric/locations/operationstatuses/read",
      "Microsoft.Fabric/operations/read",
      "Microsoft.Resources/subscriptions/resourceGroups/read"
    ]
    not_actions = []
  }

  assignable_scopes = [data.azurerm_subscription.current.id]
}

resource "azurerm_role_assignment" "bootstrap_state" {
  scope                = azurerm_storage_container.state.id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = data.azurerm_client_config.current.object_id
  description          = "Allow the bootstrap operator to migrate and recover Terraform state."
}

resource "azurerm_role_assignment" "github_state" {
  scope                            = azurerm_storage_container.state.id
  role_definition_name             = "Storage Blob Data Contributor"
  principal_id                     = azurerm_user_assigned_identity.github.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
  description                      = "Allow GitHub OIDC jobs to access the approved shared state container."
}

resource "azurerm_role_assignment" "github_capacity" {
  for_each = {
    dev  = azurerm_resource_group.dev.id
    prod = azurerm_resource_group.prod.id
  }

  scope                            = each.value
  role_definition_id               = azurerm_role_definition.fabric_capacity_operator.role_definition_resource_id
  principal_id                     = azurerm_user_assigned_identity.github.principal_id
  principal_type                   = "ServicePrincipal"
  skip_service_principal_aad_check = true
  description                      = "Allow GitHub OIDC jobs to manage the ${each.key} Fabric capacity."
}

resource "azurerm_consumption_budget_resource_group" "dev" {
  count = var.dev_budget_amount > 0 ? 1 : 0

  name              = "budget-ukhealth-fabric-dev"
  resource_group_id = azurerm_resource_group.dev.id
  amount            = var.dev_budget_amount
  time_grain        = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 80
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = var.budget_contact_emails
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Forecasted"
    contact_emails = var.budget_contact_emails
  }

  lifecycle {
    precondition {
      condition     = var.budget_start_date != null && length(var.budget_contact_emails) > 0
      error_message = "Enabled budgets require budget_start_date and at least one budget_contact_email."
    }
  }
}

resource "azurerm_consumption_budget_resource_group" "prod" {
  count = var.prod_budget_amount > 0 ? 1 : 0

  name              = "budget-ukhealth-fabric-prod"
  resource_group_id = azurerm_resource_group.prod.id
  amount            = var.prod_budget_amount
  time_grain        = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    threshold      = 80
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Actual"
    contact_emails = var.budget_contact_emails
  }

  notification {
    enabled        = true
    threshold      = 100
    operator       = "GreaterThanOrEqualTo"
    threshold_type = "Forecasted"
    contact_emails = var.budget_contact_emails
  }

  lifecycle {
    precondition {
      condition     = var.budget_start_date != null && length(var.budget_contact_emails) > 0
      error_message = "Enabled budgets require budget_start_date and at least one budget_contact_email."
    }
  }
}

resource "azurerm_management_lock" "platform" {
  count = var.enable_delete_locks ? 1 : 0

  name       = "lock-ukhealth-fabric-platform"
  scope      = azurerm_resource_group.platform.id
  lock_level = "CanNotDelete"
  notes      = "Protects Terraform state, CI identity, and audit resources."

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_management_lock" "prod" {
  count = var.enable_delete_locks ? 1 : 0

  name       = "lock-ukhealth-fabric-prod"
  scope      = azurerm_resource_group.prod.id
  lock_level = "CanNotDelete"
  notes      = "Requires explicit operator action before destructive production changes."

  lifecycle {
    prevent_destroy = true
  }
}