variable "resource_suffix" {
  description = "Globally distinguishing suffix shared with the bootstrap configuration."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{4,6}$", var.resource_suffix))
    error_message = "resource_suffix must contain 4-6 lowercase letters or digits."
  }
}

variable "capacity_sku" {
  description = "Development Fabric capacity SKU."
  type        = string
  default     = "F2"
}

variable "additional_capacity_administrators" {
  description = "Optional Entra user UPNs or service-principal object IDs supplied at runtime."
  type        = list(string)
  default     = []
}

variable "workspace_role_assignments" {
  description = "Development Entra group object IDs and least-privilege Fabric workspace roles."
  type = map(object({
    principal_id = string
    role         = string
  }))
}

variable "owner" {
  description = "Team or role accountable for this environment."
  type        = string
}

variable "cost_center" {
  description = "Non-sensitive cost allocation label."
  type        = string
}