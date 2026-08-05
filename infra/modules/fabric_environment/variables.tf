variable "environment" {
  description = "Lifecycle environment represented by this module instance."
  type        = string

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "environment must be either dev or prod."
  }
}

variable "location" {
  description = "Azure region for the Fabric capacity."
  type        = string
  default     = "uksouth"

  validation {
    condition     = var.location == "uksouth"
    error_message = "This foundation currently permits UK South only."
  }
}

variable "resource_group_name" {
  description = "Existing environment resource group created by the bootstrap stack."
  type        = string

  validation {
    condition     = length(var.resource_group_name) >= 1 && length(var.resource_group_name) <= 90 && !endswith(var.resource_group_name, ".")
    error_message = "resource_group_name must satisfy Azure resource group naming rules."
  }
}

variable "resource_suffix" {
  description = "Globally distinguishing lowercase suffix used in Fabric capacity names."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{4,6}$", var.resource_suffix))
    error_message = "resource_suffix must contain 4-6 lowercase letters or digits."
  }
}

variable "capacity_sku" {
  description = "Fabric F SKU for the environment. Start at F2 and resize from measured usage."
  type        = string
  default     = "F2"

  validation {
    condition = contains([
      "F2", "F4", "F8", "F16", "F32", "F64", "F128", "F256", "F512", "F1024", "F2048"
    ], var.capacity_sku)
    error_message = "capacity_sku must be a supported Fabric F SKU."
  }
}

variable "additional_capacity_administrators" {
  description = "Optional Entra user UPNs or service-principal object IDs to add as capacity administrators."
  type        = list(string)
  default     = []
}

variable "workspace_name" {
  description = "Display name for the Fabric workspace."
  type        = string

  validation {
    condition     = length(var.workspace_name) >= 1 && length(var.workspace_name) <= 256 && lower(var.workspace_name) != "admin monitoring"
    error_message = "workspace_name must be 1-256 characters and cannot use the reserved Admin monitoring name."
  }
}

variable "workspace_description" {
  description = "Description for the synthetic-data Fabric workspace."
  type        = string

  validation {
    condition     = length(var.workspace_description) <= 4000
    error_message = "workspace_description cannot exceed 4000 characters."
  }
}

variable "workspace_role_assignments" {
  description = "Group-only Fabric workspace assignments. Exactly one Admin group is required."
  type = map(object({
    principal_id = string
    role         = string
  }))

  validation {
    condition     = alltrue([for assignment in values(var.workspace_role_assignments) : contains(["Admin", "Contributor", "Viewer"], assignment.role)])
    error_message = "Workspace roles must be Admin, Contributor, or Viewer."
  }

  validation {
    condition     = length([for assignment in values(var.workspace_role_assignments) : assignment if assignment.role == "Admin"]) == 1
    error_message = "Exactly one workspace Admin group assignment is required."
  }

  validation {
    condition     = alltrue([for assignment in values(var.workspace_role_assignments) : can(regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$", assignment.principal_id))])
    error_message = "Each principal_id must be an Entra group object ID in GUID format."
  }
}

variable "tags" {
  description = "Common Azure tags applied to the Fabric capacity."
  type        = map(string)
}