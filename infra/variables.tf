variable "location" {
  description = "Azure region for all foundation resources."
  type        = string
  default     = "uksouth"

  validation {
    condition     = var.location == "uksouth"
    error_message = "This foundation currently permits UK South only."
  }
}

variable "resource_suffix" {
  description = "Globally distinguishing suffix for the Terraform state storage account."
  type        = string

  validation {
    condition     = can(regex("^[a-z0-9]{4,6}$", var.resource_suffix))
    error_message = "resource_suffix must contain 4-6 lowercase letters or digits."
  }
}

variable "owner" {
  description = "Team or role accountable for the foundation. Do not use personal data."
  type        = string

  validation {
    condition     = length(trimspace(var.owner)) > 0
    error_message = "owner must identify an accountable team or role."
  }
}

variable "cost_center" {
  description = "Non-sensitive cost allocation label."
  type        = string

  validation {
    condition     = length(trimspace(var.cost_center)) > 0
    error_message = "cost_center cannot be empty."
  }
}

variable "github_repository" {
  description = "GitHub repository in owner/name form used in federated credential subjects."
  type        = string

  validation {
    condition     = can(regex("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", var.github_repository))
    error_message = "github_repository must use owner/name form."
  }
}

variable "dev_budget_amount" {
  description = "Optional monthly development budget amount. Set to zero to omit the budget."
  type        = number
  default     = 0

  validation {
    condition     = var.dev_budget_amount >= 0
    error_message = "dev_budget_amount cannot be negative."
  }
}

variable "prod_budget_amount" {
  description = "Optional monthly production budget amount. Set to zero to omit the budget."
  type        = number
  default     = 0

  validation {
    condition     = var.prod_budget_amount >= 0
    error_message = "prod_budget_amount cannot be negative."
  }
}

variable "budget_start_date" {
  description = "First day of a month in RFC3339 format, required when either budget is enabled."
  type        = string
  default     = null
  nullable    = true

  validation {
    condition     = var.budget_start_date == null || can(regex("^[0-9]{4}-[0-9]{2}-01T00:00:00Z$", var.budget_start_date))
    error_message = "budget_start_date must be null or the first day of a month in YYYY-MM-01T00:00:00Z format."
  }
}

variable "budget_contact_emails" {
  description = "Notification recipients supplied at deployment time. Never commit personal addresses."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for email in var.budget_contact_emails : can(regex("^[^@[:space:]]+@[^@[:space:]]+\\.[^@[:space:]]+$", email))])
    error_message = "Each budget contact must be a valid email address."
  }
}

variable "enable_delete_locks" {
  description = "Protect the shared platform and production resource groups from accidental deletion."
  type        = bool
  default     = true
}