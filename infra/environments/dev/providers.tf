terraform {
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "= 5.0.1"
    }

    fabric = {
      source  = "microsoft/fabric"
      version = "= 1.12.0"
    }
  }
}

provider "azurerm" {
  features {}

  resource_provider_registrations = "none"
}

provider "fabric" {
  preview = false
}